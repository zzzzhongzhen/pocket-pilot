"""M4b 硬性边界测试：云端脱敏反查手机空闲时段（interrupt 挂起 + /resume 恢复 + 超时降级 + 禁传标题）。"""

import asyncio
import json
from typing import Any
from unittest.mock import patch

import pytest
from httpx import ASGITransport, AsyncClient
from langchain_core.messages import AIMessage
from langgraph.checkpoint.memory import MemorySaver

from app.main import app


def _parse_sse_frames(body: str) -> list[dict[str, Any]]:
    frames: list[dict[str, Any]] = []
    normalized = body.replace("\r\n", "\n")
    for block in normalized.strip().split("\n\n"):
        if not block.strip():
            continue
        frame: dict[str, Any] = {}
        for line in block.split("\n"):
            if line.startswith("id:"):
                frame["id"] = line.split(":", 1)[1].strip()
            elif line.startswith("event:"):
                frame["event"] = line.split(":", 1)[1].strip()
            elif line.startswith("data:"):
                frame["data"] = json.loads(line.split(":", 1)[1].strip())
        if frame:
            frames.append(frame)
    return frames


class _FakeFreeSlotLlm:
    """第一轮发出 get_calendar_free_slots 工具调用，第二轮读取脱敏空闲时段并生成最终规划。"""

    def __init__(self) -> None:
        self.calls = 0

    def bind_tools(self, _tools: Any) -> "_FakeFreeSlotLlm":
        return self

    async def ainvoke(self, messages: list[Any], **_kwargs: Any) -> AIMessage:
        self.calls += 1
        if self.calls == 1:
            return AIMessage(
                content="",
                tool_calls=[
                    {
                        "id": "call_free_1",
                        "name": "get_calendar_free_slots",
                        "args": {
                            "start_date": "2026-12-11",
                            "end_date": "2026-12-12",
                            "window_start": "09:00",
                            "window_end": "21:00",
                            "min_duration_minutes": 30,
                        },
                    }
                ],
            )
        tool_msg_text = str(messages[-1].content)
        if "超时" in tool_msg_text or "timeout" in tool_msg_text.lower():
            return AIMessage(content="未能及时获取手机日历空闲时段，已降级为仅结合天气为您提供备选建议。")
        return AIMessage(content="根据您周六 14:00-18:00 的空闲时段，建议周六下午约老张喝咖啡。")


@pytest.mark.asyncio
async def test_m4b_client_tool_request_interrupt_and_resume_flow() -> None:
    """挂起推 action_required(client_tool_request) 后，/resume 能恢复并输出最终回复。"""
    from app.agent.graph import build_agent_graph

    fake_llm = _FakeFreeSlotLlm()
    saver = MemorySaver()

    def _build_test_graph(_cp: Any = None, memory_context: list[str] | None = None) -> Any:
        with patch("app.agent.graph.get_llm", return_value=fake_llm):
            return build_agent_graph(checkpointer=saver, memory_context=memory_context)

    with patch("app.api.chat.build_agent_graph", side_effect=_build_test_graph):
        async with AsyncClient(
            transport=ASGITransport(app=app),
            base_url="http://test",
        ) as client:
            resp = await client.post(
                "/api/v1/chat",
                json={
                    "user_id": "u1",
                    "thread_id": "t_m4b_ok",
                    "message": "周五或周六约老张吃饭，看看哪天有空",
                },
            )
            assert resp.status_code == 200
            frames = _parse_sse_frames(resp.text)
            action_frames = [f for f in frames if f["event"] == "action_required"]
            assert len(action_frames) == 1
            assert not any(f["event"] == "done" for f in frames)

            run_id = action_frames[0]["data"]["run_id"]
            payload = action_frames[0]["data"]["payload"]
            assert payload["kind"] == "client_tool_request"
            assert payload["tool"] == "get_calendar_free_slots"

            # 回传脱敏空闲时段恢复执行
            resumed = await client.post(
                f"/api/v1/runs/{run_id}/resume",
                json={
                    "thread_id": "t_m4b_ok",
                    "action_id": payload["action_id"],
                    "idempotency_key": payload["idempotency_key"],
                    "approved": True,
                    "status": "ok",
                    "result": {
                        "timezone": "Asia/Shanghai",
                        "busy_event_count": 2,
                        "free_slots": [
                            {
                                "start_iso": "2026-12-12T14:00:00+08:00",
                                "end_iso": "2026-12-12T18:00:00+08:00",
                                "duration_minutes": 240,
                            }
                        ],
                    },
                },
            )
            assert resumed.status_code == 200
            resumed_frames = _parse_sse_frames(resumed.text)
            assert any(f["event"] == "done" for f in resumed_frames)
            full_text = "".join(
                f["data"]["payload"]["text"]
                for f in resumed_frames
                if f["event"] == "delta"
            )
            assert "周六" in full_text


@pytest.mark.asyncio
async def test_m4b_resume_rejects_calendar_title_in_free_slots_payload() -> None:
    """硬性隐私红线：回传空闲时段 payload 若夹带日程标题字段，服务端必须 422 拒收。"""
    from app.agent.graph import build_agent_graph

    fake_llm = _FakeFreeSlotLlm()
    saver = MemorySaver()

    def _build_test_graph(_cp: Any = None, memory_context: list[str] | None = None) -> Any:
        with patch("app.agent.graph.get_llm", return_value=fake_llm):
            return build_agent_graph(checkpointer=saver, memory_context=memory_context)

    with patch("app.api.chat.build_agent_graph", side_effect=_build_test_graph):
        async with AsyncClient(
            transport=ASGITransport(app=app),
            base_url="http://test",
        ) as client:
            resp = await client.post(
                "/api/v1/chat",
                json={
                    "user_id": "u1",
                    "thread_id": "t_m4b_leak",
                    "message": "看看周六有空吗",
                },
            )
            frames = _parse_sse_frames(resp.text)
            action = next(f for f in frames if f["event"] == "action_required")
            run_id = action["data"]["run_id"]
            payload = action["data"]["payload"]

            # 夹带敏感 title 字段，必须被 Pydantic extra="forbid" 拦截返回 422
            bad_resp = await client.post(
                f"/api/v1/runs/{run_id}/resume",
                json={
                    "thread_id": "t_m4b_leak",
                    "action_id": payload["action_id"],
                    "idempotency_key": payload["idempotency_key"],
                    "approved": True,
                    "status": "ok",
                    "result": {
                        "timezone": "Asia/Shanghai",
                        "busy_event_count": 1,
                        "free_slots": [],
                        "title": "某公司机密终面",
                    },
                },
            )
            assert bad_resp.status_code == 422

            # free_slots 项内夹带 title 也必须被 422 拦截
            bad_slot_resp = await client.post(
                f"/api/v1/runs/{run_id}/resume",
                json={
                    "thread_id": "t_m4b_leak",
                    "action_id": payload["action_id"],
                    "idempotency_key": payload["idempotency_key"],
                    "approved": True,
                    "status": "ok",
                    "result": {
                        "timezone": "Asia/Shanghai",
                        "busy_event_count": 1,
                        "free_slots": [
                            {
                                "start_iso": "2026-12-12T14:00:00+08:00",
                                "end_iso": "2026-12-12T18:00:00+08:00",
                                "duration_minutes": 240,
                                "title": "不应出现的标题",
                            }
                        ],
                    },
                },
            )
            assert bad_slot_resp.status_code == 422


@pytest.mark.asyncio
async def test_m4b_client_tool_timeout_triggers_degraded_fallback() -> None:
    """超时未回传时，服务端自动走降级提示并结束会话，不永久挂死。"""
    from app.agent.graph import build_agent_graph

    fake_llm = _FakeFreeSlotLlm()
    saver = MemorySaver()

    def _build_test_graph(_cp: Any = None, memory_context: list[str] | None = None) -> Any:
        with patch("app.agent.graph.get_llm", return_value=fake_llm):
            return build_agent_graph(checkpointer=saver, memory_context=memory_context)

    with (
        patch("app.api.chat.build_agent_graph", side_effect=_build_test_graph),
        patch("app.api.chat.CLIENT_TOOL_TIMEOUT_SECONDS", 0.08),
    ):
        async with AsyncClient(
            transport=ASGITransport(app=app),
            base_url="http://test",
        ) as client:
            resp = await client.post(
                "/api/v1/chat",
                json={
                    "user_id": "u1",
                    "thread_id": "t_m4b_timeout",
                    "message": "帮我看看周六有没有空",
                },
            )
            assert resp.status_code == 200
            frames = _parse_sse_frames(resp.text)
            action = next(f for f in frames if f["event"] == "action_required")
            run_id = action["data"]["run_id"]
            last_id = action["id"]

            # 模拟手机端超时未回传，等待服务端超时看门狗自动降级
            await asyncio.sleep(0.25)

            fallback = await client.get(
                f"/api/v1/runs/{run_id}/events",
                headers={"Last-Event-ID": str(last_id)},
            )
            assert fallback.status_code == 200
            fb_frames = _parse_sse_frames(fallback.text)
            assert any(f["event"] == "done" for f in fb_frames)
            fb_text = "".join(
                f["data"]["payload"]["text"]
                for f in fb_frames
                if f["event"] == "delta"
            )
            assert "降级" in fb_text or "超时" in fb_text
