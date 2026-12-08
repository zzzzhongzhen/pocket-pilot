"""M7a 自动化测试：确定性日程约束校验器、LangGraph 反思重算循环与批量重排审批流。"""

from __future__ import annotations

import json
from typing import Any

import httpx
import pytest
from langchain_core.messages import AIMessage
from langgraph.checkpoint.memory import MemorySaver

from app.agent.schedule_verifier import extract_blocked_windows, verify_reschedule_plan
from app.main import app


def _parse_sse(raw_text: str) -> list[dict[str, Any]]:
    frames: list[dict[str, Any]] = []
    normalized = raw_text.replace("\r\n", "\n")
    for block in normalized.strip().split("\n\n"):
        if not block.strip():
            continue
        ev_type = ""
        ev_id = ""
        data_raw = ""
        for line in block.splitlines():
            if line.startswith("id:"):
                ev_id = line[3:].strip()
            elif line.startswith("event:"):
                ev_type = line[6:].strip()
            elif line.startswith("data:"):
                data_raw = line[5:].strip()
        if ev_type and data_raw:
            parsed = json.loads(data_raw)
            frames.append(
                {
                    "id": ev_id,
                    "event": ev_type,
                    "run_id": parsed.get("run_id"),
                    "payload": parsed.get("payload", {}),
                }
            )
    return frames


def test_verifier_passes_conflict_free_reschedule():
    snapshot = [
        {
            "event_id": "ek_1",
            "title": "需求评审",
            "start_iso": "2026-12-08T14:00:00+08:00",
            "end_iso": "2026-12-08T15:30:00+08:00",
        },
        {
            "event_id": "ek_2",
            "title": "前端站会",
            "start_iso": "2026-12-08T10:00:00+08:00",
            "end_iso": "2026-12-08T10:30:00+08:00",
        },
    ]
    ops = [
        {
            "op_id": "op_1",
            "op_type": "move_event",
            "event_id": "ek_1",
            "title": "需求评审",
            "before_start_iso": "2026-12-08T14:00:00+08:00",
            "before_end_iso": "2026-12-08T15:30:00+08:00",
            "after_start_iso": "2026-12-08T17:15:00+08:00",
            "after_end_iso": "2026-12-08T18:45:00+08:00",
            "reason": "避开 15:00 架构评审与 19:00 健身",
        },
        {
            "op_id": "op_2",
            "op_type": "create_event",
            "title": "架构评审",
            "after_start_iso": "2026-12-08T15:00:00+08:00",
            "after_end_iso": "2026-12-08T17:00:00+08:00",
            "reason": "临时高优会议",
        },
    ]
    report = verify_reschedule_plan(
        snapshot_events=snapshot,
        operations=ops,
        memory_context=["每周二晚 19:00-21:00 健身"],
    )
    assert report.passed is True
    assert report.conflict_count == 0
    assert report.preference_violations == 0
    assert "0 冲突校验通过" in report.badges
    assert "已避开偏好时段" in report.badges


def test_verifier_catches_overlap_and_preference_violation():
    snapshot = [
        {
            "event_id": "ek_1",
            "title": "需求评审",
            "start_iso": "2026-12-08T14:00:00+08:00",
            "end_iso": "2026-12-08T15:30:00+08:00",
        },
        {
            "event_id": "ek_2",
            "title": "客户电话",
            "start_iso": "2026-12-08T16:30:00+08:00",
            "end_iso": "2026-12-08T17:30:00+08:00",
        },
    ]
    ops = [
        {
            "op_id": "op_1",
            "op_type": "move_event",
            "event_id": "ek_1",
            "title": "需求评审",
            "after_start_iso": "2026-12-08T19:00:00+08:00",
            "after_end_iso": "2026-12-08T20:30:00+08:00",
        },
        {
            "op_id": "op_2",
            "op_type": "create_event",
            "title": "架构评审",
            "after_start_iso": "2026-12-08T15:00:00+08:00",
            "after_end_iso": "2026-12-08T17:00:00+08:00",
        },
    ]
    report = verify_reschedule_plan(
        snapshot_events=snapshot,
        operations=ops,
        memory_context=["晚上7点到9点固定健身"],
    )
    assert report.passed is False
    assert report.conflict_count == 1  # 架构评审 15:00-17:00 与 客户电话 16:30-17:30 重叠 30 分钟
    assert report.preference_violations == 1  # 需求评审 19:00-20:30 撞了健身
    assert len(extract_blocked_windows(["晚上7点到9点固定健身"])) == 1


@pytest.mark.asyncio
async def test_m7a_planner_self_correction_and_batch_reschedule_flow(monkeypatch):
    """端到端验证：快照采集 → 首轮方案冲突被校验器自动打回反思 → 二轮通过进入批量审批 → 恢复输出总结。"""
    call_count = {"n": 0}

    class _FakeLLM:
        def bind_tools(self, _tools: Any) -> "_FakeLLM":
            return self

        async def ainvoke(self, messages: list[Any]) -> AIMessage:
            call_count["n"] += 1
            step = call_count["n"]
            if step == 1:
                return AIMessage(
                    content="",
                    tool_calls=[
                        {
                            "id": "call_snap_1",
                            "name": "get_schedule_and_tasks_snapshot",
                            "args": {
                                "start_date": "2026-12-08",
                                "end_date": "2026-12-08",
                                "include_overdue_reminders": True,
                            },
                        }
                    ],
                )
            if step == 2:
                # 故意提出一个与 19:00-21:00 健身冲突的重排方案，触发确定性校验器打回反思
                return AIMessage(
                    content="",
                    tool_calls=[
                        {
                            "id": "call_plan_bad",
                            "name": "propose_reschedule_plan",
                            "args": {
                                "summary": "初版方案（误占健身时段）",
                                "operations": [
                                    {
                                        "op_id": "op_1",
                                        "op_type": "move_event",
                                        "event_id": "ek_1",
                                        "title": "需求评审",
                                        "before_start_iso": "2026-12-08T15:00:00+08:00",
                                        "before_end_iso": "2026-12-08T16:00:00+08:00",
                                        "after_start_iso": "2026-12-08T19:30:00+08:00",
                                        "after_end_iso": "2026-12-08T20:30:00+08:00",
                                        "reason": "挪到晚上",
                                    },
                                    {
                                        "op_id": "op_2",
                                        "op_type": "create_event",
                                        "title": "架构评审",
                                        "after_start_iso": "2026-12-08T15:00:00+08:00",
                                        "after_end_iso": "2026-12-08T17:00:00+08:00",
                                        "reason": "临时重要会议",
                                    },
                                ],
                            },
                        }
                    ],
                )
            if step == 3:
                # 验证上一条 ToolMessage 确实包含确定性校验器拦截反馈
                assert any("确定性日程校验器" in str(getattr(m, "content", "")) for m in messages)
                # 反思修正后给出 0 冲突且避开健身的方案
                return AIMessage(
                    content="",
                    tool_calls=[
                        {
                            "id": "call_plan_good",
                            "name": "propose_reschedule_plan",
                            "args": {
                                "summary": "已避开健身时段并化解下午冲突",
                                "operations": [
                                    {
                                        "op_id": "op_1",
                                        "op_type": "move_event",
                                        "event_id": "ek_1",
                                        "title": "需求评审",
                                        "before_start_iso": "2026-12-08T15:00:00+08:00",
                                        "before_end_iso": "2026-12-08T16:00:00+08:00",
                                        "after_start_iso": "2026-12-08T17:15:00+08:00",
                                        "after_end_iso": "2026-12-08T18:15:00+08:00",
                                        "reason": "顺延至架构评审后，避开 19:00 健身",
                                    },
                                    {
                                        "op_id": "op_2",
                                        "op_type": "create_event",
                                        "title": "架构评审",
                                        "after_start_iso": "2026-12-08T15:00:00+08:00",
                                        "after_end_iso": "2026-12-08T17:00:00+08:00",
                                        "reason": "临时重要会议",
                                    },
                                ],
                            },
                        }
                    ],
                )
            return AIMessage(content="已为你完成 2 项日程批量重排，全程零冲突并保留了晚间健身时间。")

    monkeypatch.setattr("app.agent.graph.get_llm", lambda: _FakeLLM())
    app.state.checkpointer = MemorySaver()

    transport = httpx.ASGITransport(app=app)
    async with httpx.AsyncClient(transport=transport, base_url="http://test") as client:
        # 1. 发起重排请求 → 收到 plan_update 与 get_schedule_and_tasks_snapshot 挂起
        r1 = await client.post(
            "/api/v1/chat",
            json={
                "user_id": "u_m7",
                "thread_id": "t_m7_1",
                "message": "今天下午 3 点临时加了个 2 小时架构评审，帮我把冲突日程重排好",
                "memory_context": ["每周二晚 19:00-21:00 健身"],
            },
        )
        assert r1.status_code == 200
        frames1 = _parse_sse(r1.text)
        assert any(f["event"] == "plan_update" for f in frames1)
        action1 = next(f for f in frames1 if f["event"] == "action_required")
        run_id = action1["run_id"]
        assert action1["payload"]["tool"] == "get_schedule_and_tasks_snapshot"
        assert action1["payload"]["kind"] == "client_tool_request"

        # 2. 回传端侧快照 → 自动经历「第1轮冲突拦截反思 → 第2轮验算通过 → 挂起 batch_reschedule_approval」
        r2 = await client.post(
            f"/api/v1/runs/{run_id}/resume",
            json={
                "thread_id": "t_m7_1",
                "action_id": action1["payload"]["action_id"],
                "idempotency_key": action1["payload"]["idempotency_key"],
                "approved": True,
                "status": "ok",
                "result": {
                    "timezone": "Asia/Shanghai",
                    "events": [
                        {
                            "event_id": "ek_1",
                            "title": "需求评审",
                            "start_iso": "2026-12-08T15:00:00+08:00",
                            "end_iso": "2026-12-08T16:00:00+08:00",
                            "location": "会议室A",
                        }
                    ],
                    "reminders": [
                        {
                            "id": "rem_1",
                            "title": "提交周报",
                            "due_iso": "2026-12-07T18:00:00+08:00",
                            "is_overdue": True,
                        }
                    ],
                },
            },
        )
        assert r2.status_code == 200
        frames2 = _parse_sse(r2.text)
        action2 = next(f for f in frames2 if f["event"] == "action_required")
        assert action2["payload"]["kind"] == "batch_reschedule_approval"
        assert action2["payload"]["tool"] == "propose_reschedule_plan"
        verify_report = action2["payload"]["args"]["verify_report"]
        assert verify_report["passed"] is True
        assert verify_report["conflict_count"] == 0
        assert verify_report["preference_violations"] == 0
        assert call_count["n"] == 3  # 确认经历了反思重算

        # 3. 批准批量重排 → 恢复输出最终总结并 done
        r3 = await client.post(
            f"/api/v1/runs/{run_id}/resume",
            json={
                "thread_id": "t_m7_1",
                "action_id": action2["payload"]["action_id"],
                "idempotency_key": action2["payload"]["idempotency_key"],
                "approved": True,
                "status": "ok",
                "result": {
                    "succeeded_count": 2,
                    "failed_count": 0,
                    "rolled_back": False,
                },
            },
        )
        assert r3.status_code == 200
        frames3 = _parse_sse(r3.text)
        text = "".join(f["payload"].get("text", "") for f in frames3 if f["event"] == "delta")
        assert "批量重排" in text
        assert any(f["event"] == "done" for f in frames3)
