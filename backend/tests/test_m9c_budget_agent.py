"""M9c 后端验收测试：确定性财务与预算校验器 + LangGraph 自动反思重算与审批中断闭环。"""

from __future__ import annotations

import json
from typing import Any

import pytest
from fastapi.testclient import TestClient
from langchain_core.messages import AIMessage

from app.agent.budget_verifier import verify_budget_action_plan
from app.main import app


def test_verify_budget_action_plan_rejects_sum_mismatch_and_over_budget():
    bad_sum = verify_budget_action_plan(
        declared_total_cost=900.0,
        items=[
            {"name": "高铁", "category": "交通", "cost": 300.0},
            {"name": "住宿", "category": "旅行", "cost": 700.0},
        ],
        remaining_budget_cny=1500.0,
    )
    assert bad_sum.passed is False
    assert any("加总" in issue for issue in bad_sum.issues)

    over = verify_budget_action_plan(
        declared_total_cost=1600.0,
        items=[
            {"name": "高铁", "category": "交通", "cost": 400.0},
            {"name": "民宿", "category": "旅行", "cost": 1200.0},
        ],
        remaining_budget_cny=1200.0,
    )
    assert over.passed is False
    assert any("超出本月剩余可用预算" in issue for issue in over.issues)


def test_verify_budget_action_plan_passes_when_valid():
    ok = verify_budget_action_plan(
        declared_total_cost=980.0,
        items=[
            {"name": "高铁往返", "category": "交通", "cost": 146.0},
            {"name": "民宿1晚", "category": "旅行", "cost": 480.0},
            {"name": "餐饮咖啡", "category": "餐饮", "cost": 354.0},
        ],
        remaining_budget_cny=1520.0,
        emergency_floor_cny=300.0,
    )
    assert ok.passed is True
    assert any("分项加总一致" in b for b in ok.badges)
    assert any("预算不超支" in b for b in ok.badges)


class _FakeBudgetPlannerLLM:
    """模拟云端 LLM：先采集脱敏资金画像，第1次提交超支方案被打回，第2次自动压低预算通过校验。"""

    def __init__(self) -> None:
        self.step = 0

    def bind_tools(self, _tools: Any) -> "_FakeBudgetPlannerLLM":
        return self

    async def ainvoke(self, messages: Any, config: Any = None) -> AIMessage:
        self.step += 1
        if self.step == 1:
            return AIMessage(
                content="",
                tool_calls=[
                    {
                        "id": "call_fin_ctx",
                        "name": "get_sanitized_financial_and_shots_context",
                        "args": {"topic": "周末杭州出行"},
                    }
                ],
            )
        if self.step == 2:
            return AIMessage(
                content="",
                tool_calls=[
                    {
                        "id": "call_plan_over",
                        "name": "propose_budget_action_plan",
                        "args": {
                            "title": "豪华杭州两日游",
                            "total_cost": 2100.0,
                            "items": [
                                {"name": "高铁", "category": "交通", "cost": 300.0},
                                {"name": "五星酒店", "category": "旅行", "cost": 1800.0},
                            ],
                        },
                    }
                ],
            )
        if self.step == 3:
            # 确认上一轮收到了确定性财务校验器的打回反馈
            last_text = str(messages[-1].content)
            assert "超出本月剩余可用预算" in last_text
            return AIMessage(
                content="",
                tool_calls=[
                    {
                        "id": "call_plan_ok",
                        "name": "propose_budget_action_plan",
                        "args": {
                            "title": "杭州轻预算两日游",
                            "total_cost": 980.0,
                            "items": [
                                {"name": "高铁往返", "category": "交通", "cost": 146.0},
                                {"name": "西湖青旅/民宿", "category": "旅行", "cost": 480.0},
                                {"name": "咖啡简餐", "category": "餐饮", "cost": 354.0},
                            ],
                            "actions": [
                                {
                                    "action_id": "a1",
                                    "kind": "create_reminder",
                                    "title": "周六出发前核对车票",
                                    "due_iso": "2026-12-12T08:00:00",
                                }
                            ],
                            "alternative_tip": "将五星酒店替换为西湖民宿，省下 ¥1,120",
                        },
                    }
                ],
            )
        return AIMessage(content="已为你生成杭州轻预算两日游方案并完成落地确认。")


def _parse_sse_frames(raw_text: str) -> list[tuple[str, dict[str, Any]]]:
    normalized = raw_text.replace("\r\n", "\n")
    frames: list[tuple[str, dict[str, Any]]] = []
    for block in normalized.split("\n\n"):
        if not block.strip():
            continue
        ev_name = ""
        data_raw = ""
        for line in block.splitlines():
            if line.startswith("event:"):
                ev_name = line[6:].strip()
            elif line.startswith("data:"):
                data_raw = line[5:].strip()
        if ev_name and data_raw:
            frames.append((ev_name, json.loads(data_raw)))
    return frames


def test_budget_agent_e2e_retry_and_approval(monkeypatch):
    fake_llm = _FakeBudgetPlannerLLM()
    monkeypatch.setattr("app.agent.graph.get_llm", lambda: fake_llm)

    with TestClient(app) as client:
        resp1 = client.post(
            "/api/v1/chat",
            json={
                "user_id": "u_m9c",
                "thread_id": "t_m9c_e2e",
                "message": "结合我现在的资金状况和我截的杭州攻略，规划周末出行预算",
            },
        )
        assert resp1.status_code == 200
        frames1 = _parse_sse_frames(resp1.text)
        action_req1 = next(p for e, p in frames1 if e == "action_required")
        run_id = action_req1["run_id"]
        assert action_req1["payload"]["tool"] == "get_sanitized_financial_and_shots_context"

        resp2 = client.post(
            f"/api/v1/runs/{run_id}/resume",
            json={
                "thread_id": "t_m9c_e2e",
                "action_id": action_req1["payload"]["action_id"],
                "idempotency_key": "idem_fin_ctx_1",
                "approved": True,
                "status": "ok",
                "result": {
                    "budget_tier": "remaining_1000_to_2000",
                    "remaining_budget_cny": 1500.0,
                    "monthly_budget_cny": 6000.0,
                    "emergency_floor_cny": 300.0,
                    "savings_goal_cny": 2000.0,
                    "top_expense_ratios": {"餐饮": 0.45, "交通": 0.15},
                    "sanitized_shots": [
                        {"title": "小红书杭州两日游攻略", "category": "guide", "estimated_cost": 1000.0}
                    ],
                },
            },
        )
        assert resp2.status_code == 200
        frames2 = _parse_sse_frames(resp2.text)
        # 第一轮超支方案应已被自动打回重算，最终到达人工审批卡的是通过校验的 980 元方案
        action_req2 = next(
            p
            for e, p in frames2
            if e == "action_required"
            and p["payload"].get("kind") == "budget_action_approval"
        )
        assert action_req2["payload"]["args"]["total_cost"] == 980.0
        assert action_req2["payload"]["args"]["verify_report"]["passed"] is True

        resp3 = client.post(
            f"/api/v1/runs/{run_id}/resume",
            json={
                "thread_id": "t_m9c_e2e",
                "action_id": action_req2["payload"]["action_id"],
                "idempotency_key": "idem_plan_ok_1",
                "approved": True,
                "status": "ok",
                "result": {"executed_count": 1},
            },
        )
        assert resp3.status_code == 200
        frames3 = _parse_sse_frames(resp3.text)
        assert any(e == "done" for e, _ in frames3)
