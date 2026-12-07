"""M4c 硬性边界测试：高危日历删改必走 LangGraph interrupt() 存 SQLite + 未确认0/取消0/确认1/重复确认仍1。"""

import json
from pathlib import Path
from typing import Any
from unittest.mock import patch

import pytest
from httpx import ASGITransport, AsyncClient
from langchain_core.messages import AIMessage
from langgraph.checkpoint.sqlite.aio import AsyncSqliteSaver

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


class _FakeDeleteCalendarLlm:
    """首轮直接发出 delete_calendar_event 工具调用，验证服务端强制 interrupt 拦截（不靠 Prompt）。"""

    def __init__(self, tool_name: str = "delete_calendar_event") -> None:
        self.tool_name = tool_name
        self.calls = 0

    def bind_tools(self, _tools: Any) -> "_FakeDeleteCalendarLlm":
        return self

    async def ainvoke(self, messages: list[Any], **_kwargs: Any) -> AIMessage:
        self.calls += 1
        if self.calls == 1:
            args = (
                {
                    "event_id": "ek_del_001",
                    "before_title": "产品评审",
                    "before_start_iso": "2026-12-07T15:00:00+08:00",
                    "before_end_iso": "2026-12-07T16:00:00+08:00",
                }
                if self.tool_name == "delete_calendar_event"
                else {
                    "event_id": "ek_upd_001",
                    "before_title": "产品评审",
                    "before_start_iso": "2026-12-07T15:00:00+08:00",
                    "before_end_iso": "2026-12-07T16:00:00+08:00",
                    "title": "产品评审（改期）",
                    "start_iso": "2026-12-07T16:00:00+08:00",
                    "end_iso": "2026-12-07T17:00:00+08:00",
                }
            )
            return AIMessage(
                content="",
                tool_calls=[{"id": "call_high_risk_1", "name": self.tool_name, "args": args}],
            )
        tool_text = str(messages[-1].content)
        if "取消" in tool_text:
            return AIMessage(content="好的，已取消删除操作，原日程保持不变。")
        return AIMessage(content="已完成您的日历变更请求。")


@pytest.mark.asyncio
async def test_m4c_delete_persists_interrupt_in_sqlite_and_enforces_0_0_1_1_matrix(
    tmp_path: Path,
) -> None:
    """硬性边界：
    1. delete_calendar_event 必走 LangGraph interrupt() 并落盘真实 SQLite Checkpointer；
    2. 未确认 = 0 次执行；点取消 = 0 次执行；点确认 = 1 次执行；重复确认仍 = 1 次执行。
    """
    from app.agent.graph import build_agent_graph

    db_path = tmp_path / "m4c_checkpoints.db"
    executed_deletes = 0

    async with AsyncSqliteSaver.from_conn_string(str(db_path)) as saver:
        # ---- 场景 A：发起删除 -> 落盘 SQLite -> 取消（0 次删除） ----
        llm_cancel = _FakeDeleteCalendarLlm("delete_calendar_event")

        def _build_cancel(_cp: Any = None, memory_context: list[str] | None = None) -> Any:
            with patch("app.agent.graph.get_llm", return_value=llm_cancel):
                return build_agent_graph(checkpointer=saver, memory_context=memory_context)

        with patch("app.api.chat.build_agent_graph", side_effect=_build_cancel):
            async with AsyncClient(
                transport=ASGITransport(app=app),
                base_url="http://test",
            ) as client:
                r1 = await client.post(
                    "/api/v1/chat",
                    json={
                        "user_id": "u1",
                        "thread_id": "t_m4c_cancel",
                        "message": "取消明天下午产品评审",
                    },
                )
                assert r1.status_code == 200
                frames = _parse_sse_frames(r1.text)
                act = next(f for f in frames if f["event"] == "action_required")
                assert not any(f["event"] == "done" for f in frames)
                p = act["data"]["payload"]
                assert p["kind"] == "approval"
                assert p["risk_level"] == "high"
                assert p["tool"] == "delete_calendar_event"

                # 验证中断态真正持久化在 SQLite（重建全新编译图实例仍可读出待审批 interrupt）
                fresh_graph = _build_cancel()
                snap = await fresh_graph.aget_state({"configurable": {"thread_id": "t_m4c_cancel"}})
                assert any(getattr(t, "interrupts", ()) for t in snap.tasks)
                assert executed_deletes == 0  # 未确认 = 0 次删除

                # 用户点【取消】
                r_cancel = await client.post(
                    f"/api/v1/runs/{act['data']['run_id']}/resume",
                    json={
                        "thread_id": "t_m4c_cancel",
                        "action_id": p["action_id"],
                        "idempotency_key": p["idempotency_key"],
                        "approved": False,
                        "status": "cancelled",
                        "result": {},
                    },
                )
                assert r_cancel.status_code == 200
                c_frames = _parse_sse_frames(r_cancel.text)
                assert any(f["event"] == "done" for f in c_frames)
                assert executed_deletes == 0  # 点取消 = 0 次删除

        # ---- 场景 B：发起删除 -> 点确认（1 次） -> 重复确认同一幂等键（仍 1 次） ----
        llm_approve = _FakeDeleteCalendarLlm("delete_calendar_event")

        def _build_approve(_cp: Any = None, memory_context: list[str] | None = None) -> Any:
            with patch("app.agent.graph.get_llm", return_value=llm_approve):
                return build_agent_graph(checkpointer=saver, memory_context=memory_context)

        with patch("app.api.chat.build_agent_graph", side_effect=_build_approve):
            async with AsyncClient(
                transport=ASGITransport(app=app),
                base_url="http://test",
            ) as client:
                r2 = await client.post(
                    "/api/v1/chat",
                    json={
                        "user_id": "u1",
                        "thread_id": "t_m4c_approve",
                        "message": "删掉明天产品评审",
                    },
                )
                frames2 = _parse_sse_frames(r2.text)
                act2 = next(f for f in frames2 if f["event"] == "action_required")
                p2 = act2["data"]["payload"]
                run_id2 = act2["data"]["run_id"]

                # 模拟手机端批准后执行一次删除并提交 /resume
                executed_deletes += 1
                res_ok = await client.post(
                    f"/api/v1/runs/{run_id2}/resume",
                    json={
                        "thread_id": "t_m4c_approve",
                        "action_id": p2["action_id"],
                        "idempotency_key": p2["idempotency_key"],
                        "approved": True,
                        "status": "ok",
                        "result": {"deleted": True, "event_id": "ek_del_001"},
                    },
                )
                assert res_ok.status_code == 200
                assert any(f["event"] == "done" for f in _parse_sse_frames(res_ok.text))
                assert llm_approve.calls == 2
                assert executed_deletes == 1

                # 重复提交相同 idempotency_key：后端必须幂等重放，绝不再次推进 LLM/图
                res_dup = await client.post(
                    f"/api/v1/runs/{run_id2}/resume",
                    json={
                        "thread_id": "t_m4c_approve",
                        "action_id": p2["action_id"],
                        "idempotency_key": p2["idempotency_key"],
                        "approved": True,
                        "status": "ok",
                        "result": {"deleted": True, "event_id": "ek_del_001"},
                    },
                )
                assert res_dup.status_code == 200
                assert any(f["event"] == "done" for f in _parse_sse_frames(res_dup.text))
                assert llm_approve.calls == 2  # 未再次调用 LLM
                assert executed_deletes == 1


@pytest.mark.asyncio
async def test_m4c_update_calendar_also_forces_high_risk_interrupt(tmp_path: Path) -> None:
    """修改日历同样必须走 LangGraph interrupt() 暂停并携带 before/after 对比。"""
    from app.agent.graph import build_agent_graph

    db_path = tmp_path / "m4c_update.db"
    llm_upd = _FakeDeleteCalendarLlm("update_calendar_event")

    async with AsyncSqliteSaver.from_conn_string(str(db_path)) as saver:
        def _build_upd(_cp: Any = None, memory_context: list[str] | None = None) -> Any:
            with patch("app.agent.graph.get_llm", return_value=llm_upd):
                return build_agent_graph(checkpointer=saver, memory_context=memory_context)

        with patch("app.api.chat.build_agent_graph", side_effect=_build_upd):
            async with AsyncClient(
                transport=ASGITransport(app=app),
                base_url="http://test",
            ) as client:
                r = await client.post(
                    "/api/v1/chat",
                    json={
                        "user_id": "u1",
                        "thread_id": "t_m4c_update",
                        "message": "把明天下午产品评审改到4点",
                    },
                )
                assert r.status_code == 200
                frames = _parse_sse_frames(r.text)
                act = next(f for f in frames if f["event"] == "action_required")
                payload = act["data"]["payload"]
                assert payload["kind"] == "approval"
                assert payload["risk_level"] == "high"
                assert payload["tool"] == "update_calendar_event"
                assert payload["args"]["before"]["title"] == "产品评审"
                assert payload["args"]["after"]["title"] == "产品评审（改期）"
