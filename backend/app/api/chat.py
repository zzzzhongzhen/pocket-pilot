"""M1 云端对话 SSE 路由实现。"""

import asyncio
import logging
import time
import uuid
from collections.abc import AsyncIterator
from typing import Annotated, Any

import httpx
from fastapi import APIRouter, Depends, Request
from langchain_core.messages import HumanMessage
from pydantic import Field
from sse_starlette.sse import EventSourceResponse

from app.agent.graph import build_agent_graph
from app.schemas.chat import ChatRequest, SseEvent, SseEventType


logger = logging.getLogger(__name__)
router = APIRouter(tags=["chat"])


class _ValidatedChatRequest(ChatRequest):
    """在 ChatRequest 补齐校验前守住 HTTP 接口契约。"""

    user_id: str
    thread_id: str
    message: str = Field(..., min_length=1)


async def _validated_chat_request(payload: _ValidatedChatRequest) -> ChatRequest:
    return payload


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


@router.post("/chat")
async def chat(
    chat_request: Annotated[ChatRequest, Depends(_validated_chat_request)],
    request: Request,
) -> EventSourceResponse:
    """建立一轮云端 Agent 对话的 SSE 流。"""

    async def event_generator() -> AsyncIterator[dict[str, str]]:
        run_id = f"run_{uuid.uuid4().hex[:12]}"
        event_id = 0
        start_time = time.perf_counter()
        prompt_tokens = 0
        completion_tokens = 0

        def next_event(event: SseEventType, payload: dict[str, Any]) -> dict[str, str]:
            nonlocal event_id
            event_id += 1
            return SseEvent(
                event_id=event_id,
                run_id=run_id,
                event=event,
                payload=payload,
            ).to_sse_dict()

        try:
            yield next_event("status", {"stage": "thinking"})

            checkpointer = getattr(request.app.state, "checkpointer", None)
            graph = build_agent_graph(checkpointer)
            stream = graph.astream_events(
                {"messages": [HumanMessage(content=chat_request.message)]},
                config={"configurable": {"thread_id": chat_request.thread_id}},
                version="v2",
            )

            async for ev in stream:
                # 客户端点击「停止」断开连接时，立刻退出循环终止上游 LLM 请求
                if await request.is_disconnected():
                    return

                kind = ev.get("event")
                data = ev.get("data") or {}

                if kind == "on_chat_model_stream":
                    chunk = data.get("chunk")
                    text = _extract_chunk_text(chunk)
                    if text:
                        yield next_event("delta", {"text": text})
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
                    yield next_event("status", {"stage": "tool_calling"})
                    yield next_event("tool_start", {"tool": tool_name, "args": tool_args})

                elif kind == "on_tool_end":
                    tool_name = str(ev.get("name", "unknown"))
                    result_summary = _summarize_tool_output(data.get("output", ""))
                    yield next_event("tool_end", {"tool": tool_name, "result": result_summary})
                    yield next_event("status", {"stage": "summarizing"})

            latency_ms = int((time.perf_counter() - start_time) * 1000)
            yield next_event(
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
            # 客户端主动取消（关闭连接）时静默退出，不再继续消耗上游 token
            return
        except Exception as exc:
            logger.exception("SSE chat stream failed (run_id=%s)", run_id)
            code, message = _classify_error(exc)
            yield next_event("error", {"code": code, "message": message})

    return EventSourceResponse(event_generator())
