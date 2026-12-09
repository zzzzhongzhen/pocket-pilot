"""M9c 确定性财务与出行预算校验器（零幻觉数学验算：分项加总、剩余预算红线、应急底线）。"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any

from app.schemas.chat import VerifyReport


@dataclass(frozen=True)
class BudgetItemCheck:
    name: str
    category: str
    cost: float


def verify_budget_action_plan(
    *,
    declared_total_cost: float,
    items: list[dict[str, Any]],
    remaining_budget_cny: float,
    emergency_floor_cny: float = 0.0,
) -> VerifyReport:
    """用纯 Python 确定性逻辑验算消费/出行建议方案，杜绝 LLM 算术幻觉与超支建议。"""
    issues: list[str] = []
    badges: list[str] = []

    if declared_total_cost < 0:
        issues.append(f"方案总花费不能为负数（当前：{declared_total_cost:.2f} 元）。")

    if not items:
        issues.append("方案必须包含至少 1 条明细分项（items）。")

    computed_sum = 0.0
    negative_items = 0
    for idx, raw in enumerate(items):
        if not isinstance(raw, dict):
            issues.append(f"第 {idx + 1} 项明细格式非法。")
            continue
        name = str(raw.get("name") or f"分项{idx + 1}")
        cost = float(raw.get("cost") or 0.0)
        if cost < 0:
            negative_items += 1
            issues.append(f"分项「{name}」金额不能为负（{cost:.2f}）。")
        computed_sum += cost

    sum_diff = abs(round(computed_sum, 2) - round(declared_total_cost, 2))
    if sum_diff > 0.01:
        issues.append(
            f"分项加总（¥{computed_sum:.2f}）与声明总花费（¥{declared_total_cost:.2f}）不一致，请修正算术。"
        )
    else:
        badges.append(f"分项加总一致 (¥{computed_sum:.0f})")

    over_budget = declared_total_cost > remaining_budget_cny + 0.01
    if over_budget:
        over_by = declared_total_cost - remaining_budget_cny
        issues.append(
            f"方案总花费 ¥{declared_total_cost:.2f} 超出本月剩余可用预算 ¥{remaining_budget_cny:.2f}"
            f"（超支 ¥{over_by:.2f}），请替换为平替方案或压缩预算。"
        )
    else:
        left = max(0.0, remaining_budget_cny - declared_total_cost)
        badges.append(f"预算不超支 (余 ¥{left:.0f})")

    after_plan = remaining_budget_cny - declared_total_cost
    floor_violated = emergency_floor_cny > 0 and after_plan < emergency_floor_cny - 0.01
    if floor_violated:
        issues.append(
            f"执行后剩余 ¥{after_plan:.2f} 低于设定的安全预留底线 ¥{emergency_floor_cny:.2f}。"
        )
    elif emergency_floor_cny > 0:
        badges.append("未触碰安全底线")

    passed = len(issues) == 0
    return VerifyReport(
        passed=passed,
        conflict_count=1 if (sum_diff > 0.01 or negative_items > 0) else 0,
        preference_violations=1 if (over_budget or floor_violated) else 0,
        checked_event_count=len(items),
        issues=issues,
        badges=badges,
    )


def format_budget_verification_feedback(report: VerifyReport, attempt: int) -> str:
    """将校验失败原因格式化为给 LLM 的反思重算提示。"""
    lines = [
        f"[确定性财务校验器第 {attempt} 次打回] 当前方案未通过红线校验：",
        *[f"- {issue}" for issue in report.issues],
        "请立刻压低预算或替换平替选项、重新对齐分项加总，并再次调用 propose_budget_action_plan 提交。",
    ]
    return "\n".join(lines)
