"""M1/M3/M4 云端对话 SSE 路由实现（支持 Last-Event-ID 续传、interrupt 挂起与 /resume 恢复）。"""

import asyncio
import logging
import time
import uuid
from collections.abc import AsyncIterator
from typing import Any

import httpx
from fastapi import APIRouter, Header, HTTPException, Query, Request
from langchain_core.messages import AIMessage, HumanMessage
from langgraph.types import Command
from pydantic import ValidationError
from sse_starlette.sse import EventSourceResponse

from app.agent.graph import build_agent_graph
from app.api.run_store import RunSession, run_event_store
from app.schemas.chat import (
    CalendarSearchToolResult,
    ChatRequest,
    FreeSlotsToolResult,
    ResumeRunRequest,
    SanitizedFinancialContextResult,
    SseEvent,
    SseEventType,
)


logger = logging.getLogger(__name__)
router = APIRouter(tags=["chat"])

RUN_TIMEOUT_SECONDS = 180.0
CLIENT_TOOL_TIMEOUT_SECONDS = 15.0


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


async def _extract_pending_interrupt(graph: Any, config: dict[str, Any]) -> dict[str, Any] | None:
    """检查编译图在当前 thread_id 上是否存在 LangGraph interrupt() 挂起载荷。"""
    if not hasattr(graph, "aget_state"):
        return None
    try:
        snapshot = await graph.aget_state(config)
    except Exception:
        return None
    tasks = getattr(snapshot, "tasks", None) or ()
    for task in tasks:
        interrupts = getattr(task, "interrupts", None) or ()
        if interrupts:
            raw_val = getattr(interrupts[0], "value", None)
            if isinstance(raw_val, dict):
                return dict(raw_val)
    return None


async def _watch_client_tool_timeout(
    session: RunSession,
    checkpointer: Any,
    expected_action_id: str,
    timeout_seconds: float,
) -> None:
    """M4b 看门狗：只读客户端工具超时未回传时自动以 timeout 状态恢复图，走降级提示不挂死。"""
    try:
        await asyncio.sleep(timeout_seconds)
    except asyncio.CancelledError:
        return

    waiting = session.waiting_action
    if (
        session.is_finished
        or session.is_cancelled
        or waiting is None
        or waiting.get("action_id") != expected_action_id
    ):
        return

    logger.warning(
        "Client tool timed out (run_id=%s, action_id=%s), triggering degraded resume",
        session.run_id,
        expected_action_id,
    )
    timeout_key = f"timeout_{expected_action_id}"
    await session.resume_from_action(timeout_key)
    session.task = asyncio.create_task(
        _run_graph_wave(
            session=session,
            thread_id=session.thread_id,
            memory_context=session.memory_context,
            graph_input=Command(
                resume={
                    "approved": False,
                    "status": "timeout",
                    "result": {},
                }
            ),
            checkpointer=checkpointer,
            emit_initial_thinking=False,
        )
    )


async def _run_graph_wave(
    session: RunSession,
    thread_id: str,
    memory_context: list[str],
    graph_input: Any,
    checkpointer: Any,
    *,
    emit_initial_thinking: bool = True,
) -> None:
    """执行一次 LangGraph 流式波次（首次对话或 interrupt 后 resume）。"""
    start_time = time.perf_counter()
    prompt_tokens = 0
    completion_tokens = 0
    paused_for_action = False
    saw_stream_delta = False

    async def emit(event: SseEventType, payload: dict[str, Any]) -> None:
        ev_id = session.allocate_event_id()
        await session.publish(
            SseEvent(
                event_id=ev_id,
                run_id=session.run_id,
                event=event,
                payload=payload,
            )
        )

    try:
        async with asyncio.timeout(RUN_TIMEOUT_SECONDS):
            if emit_initial_thinking:
                await emit("status", {"stage": "thinking"})

            graph = _build_graph_compat(checkpointer, memory_context)
            config = {"configurable": {"thread_id": thread_id}}
            stream = graph.astream_events(graph_input, config=config, version="v2")

            async for ev in stream:
                kind = ev.get("event")
                data = ev.get("data") or {}

                if kind == "on_chat_model_stream":
                    chunk = data.get("chunk")
                    text = _extract_chunk_text(chunk)
                    if text:
                        saw_stream_delta = True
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

                elif kind == "on_chain_end" and ev.get("name") in (
                    "planner",
                    "client_action",
                    "verify_reschedule",
                ):
                    out = data.get("output")
                    if isinstance(out, dict):
                        steps = out.get("plan_steps")
                        if isinstance(steps, list) and steps:
                            await emit(
                                "plan_update",
                                {
                                    "goal": str(out.get("plan_goal") or ""),
                                    "steps": steps,
                                },
                            )

                elif kind == "on_chain_end" and ev.get("name") == "chat":
                    # 兼容非流式模型或单测 FakeLLM：若本轮未触发 on_chat_model_stream，兜底输出完整 AIMessage 文本
                    if not saw_stream_delta:
                        out = data.get("output")
                        if isinstance(out, dict):
                            msgs = out.get("messages") or []
                            for msg in msgs:
                                if isinstance(msg, AIMessage) and not getattr(msg, "tool_calls", None):
                                    text = _extract_chunk_text(msg)
                                    if text:
                                        saw_stream_delta = True
                                        await emit("delta", {"text": text})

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

            pending = await _extract_pending_interrupt(graph, config)
            if pending is not None:
                pending_steps = pending.get("plan_steps")
                if isinstance(pending_steps, list) and pending_steps:
                    await emit(
                        "plan_update",
                        {
                            "goal": str(pending.get("summary") or ""),
                            "steps": pending_steps,
                        },
                    )
                action_id = str(pending.get("action_id") or f"act_{uuid.uuid4().hex[:8]}")
                idempotency_key = f"idem_{session.run_id}_{action_id}"
                action_payload = {
                    "action_id": action_id,
                    "kind": str(pending.get("kind", "client_tool_request")),
                    "risk_level": str(pending.get("risk_level", "read_only")),
                    "tool": str(pending.get("tool", "")),
                    "idempotency_key": idempotency_key,
                    "summary": str(pending.get("summary", "")),
                    "args": pending.get("args") if isinstance(pending.get("args"), dict) else {},
                }
                await emit("status", {"stage": "waiting_action"})
                await emit("action_required", action_payload)
                await session.pause_for_action(action_payload)
                paused_for_action = True

                # 只读客户端工具启用自动超时看门狗，防止客户端断线导致会话永远停留在等待态
                if action_payload["kind"] == "client_tool_request":
                    session.timeout_task = asyncio.create_task(
                        _watch_client_tool_timeout(
                            session=session,
                            checkpointer=checkpointer,
                            expected_action_id=action_id,
                            timeout_seconds=CLIENT_TOOL_TIMEOUT_SECONDS,
                        )
                    )
                return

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
        return
    except Exception as exc:
        logger.exception("SSE chat stream failed (run_id=%s)", session.run_id)
        code, message = _classify_error(exc)
        await emit("error", {"code": code, "message": message})
    finally:
        if not paused_for_action:
            await asyncio.shield(session.finish())


async def _produce_run_events(
    session: RunSession,
    chat_request: ChatRequest,
    checkpointer: Any,
) -> None:
    """保持与现有单测兼容的入口：启动首次对话 LangGraph 流式波次。"""
    session.thread_id = chat_request.thread_id
    session.memory_context = list(chat_request.memory_context)
    await _run_graph_wave(
        session=session,
        thread_id=chat_request.thread_id,
        memory_context=chat_request.memory_context,
        graph_input={"messages": [HumanMessage(content=chat_request.message)]},
        checkpointer=checkpointer,
        emit_initial_thinking=True,
    )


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
    """建立一轮云端 Agent 对话的 SSE 流，并缓存事件支持弱网 Last-Event-ID 续传与 interrupt 挂起。"""
    run_id = f"run_{uuid.uuid4().hex[:12]}"
    session = run_event_store.create(
        run_id,
        thread_id=chat_request.thread_id,
        memory_context=chat_request.memory_context,
    )
    checkpointer = getattr(request.app.state, "checkpointer", None)
    session.task = asyncio.create_task(
        _produce_run_events(session, chat_request, checkpointer)
    )
    return EventSourceResponse(_stream_session_sse(session, request, last_event_id=0))


@router.post("/runs/{run_id}/resume")
async def resume_run_action(
    run_id: str,
    resume_request: ResumeRunRequest,
    request: Request,
) -> EventSourceResponse:
    """M4b/M4c 恢复被 LangGraph interrupt() 挂起的运行流（带脱敏硬校验与幂等重放）。"""
    session = run_event_store.get(run_id)
    if session is None:
        raise HTTPException(status_code=404, detail="run_id not found or expired")

    # 幂等重放：同一 idempotency_key 已消费过时，不二次推进图，直接重放该恢复波次之后的 SSE 帧
    if resume_request.idempotency_key in session.consumed_idempotency_keys:
        replay_cursor = session.consumed_idempotency_keys[resume_request.idempotency_key]
        return EventSourceResponse(
            _stream_session_sse(session, request, last_event_id=replay_cursor)
        )

    waiting = session.waiting_action
    if waiting is None:
        raise HTTPException(status_code=409, detail="run is not waiting for a client action")

    if waiting.get("action_id") != resume_request.action_id:
        raise HTTPException(status_code=409, detail="action_id does not match pending action")

    if session.thread_id and session.thread_id != resume_request.thread_id:
        raise HTTPException(status_code=409, detail="thread_id mismatch")

    tool_name = str(waiting.get("tool", ""))
    sanitized_result: dict[str, Any] = dict(resume_request.result)

    # M4b 隐私红线硬校验：get_calendar_free_slots 只允许白名单字段，夹带 title 等字段一律 422 拒收
    if tool_name == "get_calendar_free_slots" and resume_request.status == "ok":
        try:
            validated = FreeSlotsToolResult.model_validate(resume_request.result)
            sanitized_result = validated.model_dump()
        except ValidationError as exc:
            raise HTTPException(
                status_code=422,
                detail=f"free_slots payload violates privacy whitelist: {exc.errors()}",
            ) from exc
    elif tool_name == "search_calendar_events" and resume_request.status == "ok":
        try:
            validated_search = CalendarSearchToolResult.model_validate(
                resume_request.result
            )
            sanitized_result = validated_search.model_dump()
        except ValidationError as exc:
            raise HTTPException(
                status_code=422,
                detail=f"calendar search payload invalid: {exc.errors()}",
            ) from exc
    elif tool_name == "get_sanitized_financial_and_shots_context" and resume_request.status == "ok":
        try:
            validated_ctx = SanitizedFinancialContextResult.model_validate(
                resume_request.result
            )
            sanitized_result = validated_ctx.model_dump()
        except ValidationError as exc:
            raise HTTPException(
                status_code=422,
                detail=f"financial context payload invalid: {exc.errors()}",
            ) from exc

    start_cursor = await session.resume_from_action(resume_request.idempotency_key)
    checkpointer = getattr(request.app.state, "checkpointer", None)
    session.task = asyncio.create_task(
        _run_graph_wave(
            session=session,
            thread_id=resume_request.thread_id,
            memory_context=session.memory_context,
            graph_input=Command(
                resume={
                    "approved": resume_request.approved,
                    "status": resume_request.status,
                    "result": sanitized_result,
                }
            ),
            checkpointer=checkpointer,
            emit_initial_thinking=False,
        )
    )
    return EventSourceResponse(
        _stream_session_sse(session, request, last_event_id=start_cursor)
    )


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
