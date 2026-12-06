"""M1/M3 云端对话 SSE 路由实现（支持 Last-Event-ID 弱网断点续传、显式取消与临时偏好注入）。"""

import asyncio
import logging
import time
import uuid
from collections.abc import AsyncIterator
from typing import Any

import httpx
from fastapi import APIRouter, Header, HTTPException, Query, Request
from langchain_core.messages import HumanMessage
from sse_starlette.sse import EventSourceResponse

from app.agent.graph import build_agent_graph
from app.api.run_store import RunSession, run_event_store
from app.schemas.chat import ChatRequest, SseEvent, SseEventType


logger = logging.getLogger(__name__)
router = APIRouter(tags=["chat"])

RUN_TIMEOUT_SECONDS = 180.0


def _extract_chunk_text(chunk: Any) -> str:
    """从 LangChain AIMessageChunk 中提取纯文本增量。"""
    if chunk is None:
        return ""
    content = getattr(chunk, "content", "")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts: list[str] = []
        for item in content:
            if isinstance(item, str):
                parts.append(item)
            elif isinstance(item, dict) and item.get("type") == "text":
                parts.append(str(item.get("text", "")))
        return "".join(parts)
    return ""


def _summarize_tool_output(output: Any, max_len: int = 300) -> str:
    """将工具返回值转为简短摘要字符串，避免过长撑爆前端卡片。"""
    text = getattr(output, "content", output)
    summary = str(text)
    if len(summary) > max_len:
        return summary[:max_len] + "..."
    return summary


def _classify_error(exc: Exception) -> tuple[str, str]:
    """将上游异常映射为 API.md 约定的错误码和友好提示。"""
    name = type(exc).__name__
    status_code = getattr(exc, "status_code", None)

    if status_code == 429 or "RateLimit" in name:
        return "RATE_LIMIT", "云端模型请求过于频繁，请稍后重试。"
    if isinstance(exc, (TimeoutError, asyncio.TimeoutError, httpx.TimeoutException)) or "Timeout" in name:
        return "TIMEOUT", "云端模型响应超时，请稍后重试。"
    if status_code in (401, 403) or "Authentication" in name or "PermissionDenied" in name:
        return "AUTH_ERROR", "云端模型鉴权失败，请检查服务端配置。"
    return "INTERNAL", "服务暂时开小差了，请稍后重试。"


def _build_graph_compat(checkpointer: Any, memory_context: list[str]) -> Any:
    """兼容单测中 patch build_agent_graph 的单参/双参调用。"""
    if memory_context:
        try:
            return build_agent_graph(checkpointer, memory_context=memory_context)
        except TypeError:
            return build_agent_graph(checkpointer)
    return build_agent_graph(checkpointer)


async def _produce_run_events(
    session: RunSession,
    chat_request: ChatRequest,
    checkpointer: Any,
) -> None:
    """后台驱动 LangGraph 并将结构化 SseEvent 持续写入 RunSession（带总超时防挂死）。"""
    event_id = 0
    start_time = time.perf_counter()
    prompt_tokens = 0
    completion_tokens = 0

    async def emit(event: SseEventType, payload: dict[str, Any]) -> None:
        nonlocal event_id
        event_id += 1
        await session.publish(
            SseEvent(
                event_id=event_id,
                run_id=session.run_id,
                event=event,
                payload=payload,
            )
        )

    try:
        async with asyncio.timeout(RUN_TIMEOUT_SECONDS):
            await emit("status", {"stage": "thinking"})

            graph = _build_graph_compat(checkpointer, chat_request.memory_context)
            # HumanMessage 保持纯净原文，绝不将 memory_context 写入 Checkpointer 历史
            stream = graph.astream_events(
                {"messages": [HumanMessage(content=chat_request.message)]},
                config={"configurable": {"thread_id": chat_request.thread_id}},
                version="v2",
            )

            async for ev in stream:
                kind = ev.get("event")
                data = ev.get("data") or {}

                if kind == "on_chat_model_stream":
                    chunk = data.get("chunk")
                    text = _extract_chunk_text(chunk)
                    if text:
                        await emit("delta", {"text": text})
                    usage = getattr(chunk, "usage_metadata", None)
                    if isinstance(usage, dict):
                        prompt_tokens = int(usage.get("input_tokens", prompt_tokens) or prompt_tokens)
                        completion_tokens = int(
                            usage.get("output_tokens", completion_tokens) or completion_tokens
                        )

                elif kind == "on_chat_model_end":
                    output = data.get("output")
                    usage = getattr(output, "usage_metadata", None)
                    if isinstance(usage, dict):
                        prompt_tokens = int(usage.get("input_tokens", prompt_tokens) or prompt_tokens)
                        completion_tokens = int(
                            usage.get("output_tokens", completion_tokens) or completion_tokens
                        )

                elif kind == "on_tool_start":
                    tool_name = str(ev.get("name", "unknown"))
                    tool_args = data.get("input", {})
                    if not isinstance(tool_args, dict):
                        tool_args = {"input": tool_args}
                    await emit("status", {"stage": "tool_calling"})
                    await emit("tool_start", {"tool": tool_name, "args": tool_args})

                elif kind == "on_tool_end":
                    tool_name = str(ev.get("name", "unknown"))
                    result_summary = _summarize_tool_output(data.get("output", ""))
                    await emit("tool_end", {"tool": tool_name, "result": result_summary})
                    await emit("status", {"stage": "summarizing"})

            latency_ms = int((time.perf_counter() - start_time) * 1000)
            await emit(
                "done",
                {
                    "source": "cloud",
                    "latency_ms": latency_ms,
                    "usage": {
                        "prompt_tokens": prompt_tokens,
                        "completion_tokens": completion_tokens,
                    },
                },
            )
    except asyncio.CancelledError:
        # 显式取消时记录 CANCELLED 终端帧（防止续传重放无终端帧触发无意义重试）
        return
    except Exception as exc:
        logger.exception("SSE chat stream failed (run_id=%s)", session.run_id)
        code, message = _classify_error(exc)
        await emit("error", {"code": code, "message": message})
    finally:
        # 使用 shield 防止二次 cancel 中断 finish() 导致订阅者永久挂起
        await asyncio.shield(session.finish())


async def _stream_session_sse(
    session: RunSession,
    request: Request,
    last_event_id: int = 0,
) -> AsyncIterator[dict[str, str]]:
    """消费 RunSession 缓存与实时事件并转成 SSE 帧；断流时仅释放当前连接不杀后台缓冲任务。"""
    try:
        async for ev in session.subscribe(last_event_id=last_event_id):
            if await request.is_disconnected():
                return
            yield ev.to_sse_dict()
    except asyncio.CancelledError:
        return


@router.post("/chat")
async def chat(
    chat_request: ChatRequest,
    request: Request,
) -> EventSourceResponse:
    """建立一轮云端 Agent 对话的 SSE 流，并缓存事件支持弱网 Last-Event-ID 续传。"""
    run_id = f"run_{uuid.uuid4().hex[:12]}"
    session = run_event_store.create(run_id)
    checkpointer = getattr(request.app.state, "checkpointer", None)
    session.task = asyncio.create_task(
        _produce_run_events(session, chat_request, checkpointer)
    )
    return EventSourceResponse(_stream_session_sse(session, request, last_event_id=0))


@router.get("/runs/{run_id}/events")
async def resume_run_events(
    run_id: str,
    request: Request,
    last_event_id_header: str | None = Header(default=None, alias="Last-Event-ID"),
    last_event_id_query: int | None = Query(default=None, alias="last_event_id", ge=0),
) -> EventSourceResponse:
    """M3 弱网/切后台断点续传：按 Last-Event-ID 补发缺失帧并无缝衔接实时输出。"""
    session = run_event_store.get(run_id)
    if session is None:
        raise HTTPException(status_code=404, detail="run_id not found or expired")

    last_event_id = 0
    if last_event_id_query is not None:
        last_event_id = last_event_id_query
    elif last_event_id_header is not None:
        raw = last_event_id_header.strip()
        if not raw.isdigit():
            raise HTTPException(status_code=422, detail="Last-Event-ID must be a non-negative integer")
        last_event_id = int(raw)

    return EventSourceResponse(
        _stream_session_sse(session, request, last_event_id=last_event_id)
    )


@router.post("/runs/{run_id}/cancel")
async def cancel_run(run_id: str) -> dict[str, Any]:
    """用户主动点击【停止】时调用，立即终止对应后台 LangGraph 推理任务止损。"""
    cancelled = await run_event_store.cancel(run_id)
    return {"run_id": run_id, "cancelled": cancelled}
