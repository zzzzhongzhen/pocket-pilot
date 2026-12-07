"""M6b · 云端本地检索日程（search_calendar_events）与写入系统提醒事项（create_reminder）边界单测。"""

from __future__ import annotations

import json
from typing import Any

import pytest
from httpx import ASGITransport, AsyncClient
from langchain_core.messages import AIMessage, BaseMessage
from langgraph.checkpoint.sqlite.aio import AsyncSqliteSaver

from app.agent.graph import build_agent_graph
from app.api import chat as chat_api
from app.main import app


class _SearchThenDeleteFakeLLM:
    """第一轮调 search_calendar_events 查 event_id；第二轮拿到结果后正常回复。"""

    def __init__(self) -> None:
        self.calls = 0

    def bind_tools(self, _tools: Any) -> "_SearchThenDeleteFakeLLM":
        return self

    async def ainvoke(self, _messages: list[BaseMessage]) -> AIMessage:
        self.calls += 1
        if self.calls == 1:
            return AIMessage(
                content="",
                tool_calls=[
                    {
                        "id": "call_search_1",
                        "name": "search_calendar_events",
                        "args": {
                            "query": "产品评审",
                            "start_date": "2026-12-08",
                            "end_date": "2026-12-10",
                        },
                    }
                ],
            )
        return AIMessage(content="已查到 12 月 8 日 15:00 的「产品评审」(event_id=EK_42)。")


class _CreateReminderFakeLLM:
    def __init__(self) -> None:
        self.calls = 0

    def bind_tools(self, _tools: Any) -> "_CreateReminderFakeLLM":
        return self

    async def ainvoke(self, _messages: list[BaseMessage]) -> AIMessage:
        self.calls += 1
        if self.calls == 1:
            return AIMessage(
                content="",
                tool_calls=[
                    {
                        "id": "call_rem_1",
                        "name": "create_reminder",
                        "args": {
                            "title": "提前半小时带合同",
                            "due_iso": "2026-12-10T18:30:00",
                            "notes": "约老张吃饭前",
                        },
                    }
                ],
            )
        return AIMessage(content="已将「提前半小时带合同」写入系统提醒事项。")


def _parse_sse(raw: str) -> list[dict[str, Any]]:
    frames: list[dict[str, Any]] = []
    cur: dict[str, str] = {}
    for line in raw.splitlines():
        if not line.strip():
            if cur:
                frames.append(
                    {
                        "event": cur.get("event", ""),
                        "data": json.loads(cur["data"]) if "data" in cur else {},
                    }
                )
                cur = {}
            continue
        if ":" in line:
            k, v = line.split(":", 1)
            cur[k.strip()] = v.strip()
    if cur:
        frames.append(
            {
                "event": cur.get("event", ""),
                "data": json.loads(cur["data"]) if "data" in cur else {},
            }
        )
    return frames


@pytest.mark.asyncio
async def test_m6b_search_calendar_events_client_tool_and_resume(
    monkeypatch: pytest.MonkeyPatch, tmp_path
) -> None:
    fake_llm = _SearchThenDeleteFakeLLM()
    monkeypatch.setattr("app.agent.graph.get_llm", lambda: fake_llm)

    db_path = str(tmp_path / "m6b_search.db")
    async with AsyncSqliteSaver.from_conn_string(db_path) as checkpointer:
        old_cp = getattr(app.state, "checkpointer", None)
        app.state.checkpointer = checkpointer
        try:
            async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as client:
                resp = await client.post(
                    "/api/v1/chat",
                    json={"user_id": "u1", "thread_id": "t_m6b_search", "message": "查一下明天产品评审"},
                )
                assert resp.status_code == 200
                frames = _parse_sse(resp.text)
                action = next(f for f in frames if f["event"] == "action_required")
                run_id = action["data"]["run_id"]
                payload = action["data"]["payload"]
                assert payload["kind"] == "client_tool_request"
                assert payload["tool"] == "search_calendar_events"

                resume_resp = await client.post(
                    f"/api/v1/runs/{run_id}/resume",
                    json={
                        "thread_id": "t_m6b_search",
                        "action_id": payload["action_id"],
                        "idempotency_key": payload["idempotency_key"],
                        "approved": True,
                        "status": "ok",
                        "result": {
                            "matches": [
                                {
                                    "event_id": "EK_42",
                                    "title": "产品评审",
                                    "start_iso": "2026-12-08T15:00:00",
                                    "end_iso": "2026-12-08T16:00:00",
                                    "location": "A座302",
                                }
                            ]
                        },
                    },
                )
                assert resume_resp.status_code == 200
                resumed = _parse_sse(resume_resp.text)
                text = "".join(
                    f["data"]["payload"].get("text", "")
                    for f in resumed
                    if f["event"] == "delta"
                )
                assert "EK_42" in text
                assert any(f["event"] == "done" for f in resumed)
        finally:
            app.state.checkpointer = old_cp


@pytest.mark.asyncio
async def test_m6b_create_reminder_requires_approval(
    monkeypatch: pytest.MonkeyPatch, tmp_path
) -> None:
    fake_llm = _CreateReminderFakeLLM()
    monkeypatch.setattr("app.agent.graph.get_llm", lambda: fake_llm)

    db_path = str(tmp_path / "m6b_rem.db")
    async with AsyncSqliteSaver.from_conn_string(db_path) as checkpointer:
        old_cp = getattr(app.state, "checkpointer", None)
        app.state.checkpointer = checkpointer
        try:
            async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as client:
                resp = await client.post(
                    "/api/v1/chat",
                    json={"user_id": "u1", "thread_id": "t_m6b_rem", "message": "提醒我提前半小时带合同"},
                )
                assert resp.status_code == 200
                frames = _parse_sse(resp.text)
                action = next(f for f in frames if f["event"] == "action_required")
                payload = action["data"]["payload"]
                assert payload["kind"] == "approval"
                assert payload["tool"] == "create_reminder"
                assert payload["args"]["title"] == "提前半小时带合同"
        finally:
            app.state.checkpointer = old_cp
