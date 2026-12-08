"""M7a 确定性日程约束校验器（零幻觉数学验算：区间重叠、偏好禁排窗口、时间合法性与引用完整性）。"""

from __future__ import annotations

import re
from dataclasses import dataclass
from datetime import datetime
from typing import Any

from app.schemas.chat import VerifyReport


@dataclass(frozen=True)
class _ProjectedEvent:
    event_id: str
    title: str
    start: datetime
    end: datetime
    source: str  # "existing" | "moved" | "created"


@dataclass(frozen=True)
class _BlockedWindow:
    start_minutes: int
    end_minutes: int
    label: str


_TIME_RANGE_RE = re.compile(
    r"(?P<sh>\d{1,2})[:：](?P<sm>\d{2})\s*[-~～至到]\s*(?P<eh>\d{1,2})[:：](?P<em>\d{2})"
)
_CN_HOUR_RANGE_RE = re.compile(
    r"(?P<period>上午|中午|下午|晚上|晚间|凌晨)?\s*"
    r"(?P<sh>\d{1,2})点(?P<shalf>半)?\s*[-~～至到]\s*"
    r"(?P<eh>\d{1,2})点(?P<ehalf>半)?"
)


def _parse_iso_naive(value: str) -> datetime | None:
    """将 ISO-8601 字符串解析为去除 tzinfo 的本地 wall-clock datetime，避免 naive/aware 比较异常。"""
    raw = (value or "").strip()
    if not raw:
        return None
    normalized = raw.replace("Z", "+00:00")
    try:
        dt = datetime.fromisoformat(normalized)
    except ValueError:
        return None
    return dt.replace(tzinfo=None)


def _to_24h(hour: int, period: str | None) -> int:
    if period in ("下午", "晚上", "晚间") and 1 <= hour <= 11:
        return hour + 12
    if period == "中午" and 1 <= hour <= 6:
        return hour + 12
    return hour


def extract_blocked_windows(memory_context: list[str]) -> list[_BlockedWindow]:
    """从长期偏好文本中提取显式禁排/固定活动时间窗（如「晚上 19:00-21:00 健身」「午休 12:00-13:30」）。"""
    windows: list[_BlockedWindow] = []
    for raw in memory_context:
        text = raw.strip()
        if not text:
            continue
        matched = False
        for m in _TIME_RANGE_RE.finditer(text):
            sh, sm = int(m.group("sh")), int(m.group("sm"))
            eh, em = int(m.group("eh")), int(m.group("em"))
            if 0 <= sh <= 23 and 0 <= sm <= 59 and 0 <= eh <= 23 and 0 <= em <= 59:
                s_min = sh * 60 + sm
                e_min = eh * 60 + em
                if e_min > s_min:
                    windows.append(_BlockedWindow(s_min, e_min, text[:24]))
                    matched = True
        if matched:
            continue
        for m in _CN_HOUR_RANGE_RE.finditer(text):
            period = m.group("period")
            sh = _to_24h(int(m.group("sh")), period)
            sm = 30 if m.group("shalf") else 0
            eh = _to_24h(int(m.group("eh")), period)
            em = 30 if m.group("ehalf") else 0
            if 0 <= sh <= 23 and 0 <= eh <= 23:
                s_min = sh * 60 + sm
                e_min = eh * 60 + em
                if e_min > s_min:
                    windows.append(_BlockedWindow(s_min, e_min, text[:24]))
    return windows


def normalize_operations(raw_ops: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """补齐缺省 op_id 等字段，确保传给校验器与前端审批卡的结构一致。"""
    normalized: list[dict[str, Any]] = []
    for idx, item in enumerate(raw_ops, start=1):
        if not isinstance(item, dict):
            continue
        op = dict(item)
        op.setdefault("op_id", f"op_{idx}")
        op.setdefault("op_type", "move_event")
        op.setdefault("event_id", "")
        op.setdefault("reminder_id", "")
        op.setdefault("title", "未命名日程")
        op.setdefault("before_start_iso", "")
        op.setdefault("before_end_iso", "")
        op.setdefault("after_start_iso", "")
        op.setdefault("after_end_iso", "")
        op.setdefault("location", "")
        op.setdefault("notes", "")
        op.setdefault("reason", "")
        normalized.append(op)
    return normalized


def verify_reschedule_plan(
    snapshot_events: list[dict[str, Any]],
    operations: list[dict[str, Any]],
    memory_context: list[str] | None = None,
) -> VerifyReport:
    """对 LLM 提议的重排方案执行确定性约束校验。"""
    issues: list[str] = []
    conflict_count = 0
    preference_violations = 0

    ops = normalize_operations(operations)
    if not ops:
        return VerifyReport(
            passed=False,
            conflict_count=0,
            preference_violations=0,
            checked_event_count=len(snapshot_events),
            issues=["重排方案中不包含任何有效变更操作。"],
            badges=["方案为空"],
        )

    existing_by_id: dict[str, dict[str, Any]] = {}
    for ev in snapshot_events:
        if isinstance(ev, dict) and ev.get("event_id"):
            existing_by_id[str(ev["event_id"])] = ev

    moved_ids: set[str] = set()
    projected: list[_ProjectedEvent] = []
    newly_scheduled: list[_ProjectedEvent] = []

    for op in ops:
        op_type = str(op.get("op_type", ""))
        title = str(op.get("title", "未命名日程"))
        if op_type == "reschedule_reminder":
            due = _parse_iso_naive(str(op.get("after_start_iso", "")))
            if due is None:
                issues.append(f"提醒「{title}」的新截止时间格式无效。")
            continue

        if op_type not in ("move_event", "create_event"):
            issues.append(f"不支持的操作类型「{op_type}」（{title}）。")
            continue

        start = _parse_iso_naive(str(op.get("after_start_iso", "")))
        end = _parse_iso_naive(str(op.get("after_end_iso", "")))
        if start is None or end is None:
            issues.append(f"日程「{title}」缺少合法的新开始/结束 ISO 时间。")
            continue
        duration_min = int((end - start).total_seconds() // 60)
        if duration_min < 5:
            issues.append(f"日程「{title}」的新结束时间必须晚于开始时间至少 5 分钟。")
            continue

        if op_type == "move_event":
            event_id = str(op.get("event_id", "")).strip()
            if not event_id:
                issues.append(f"移动日程「{title}」缺少原 event_id。")
                continue
            if existing_by_id and event_id not in existing_by_id:
                issues.append(f"移动日程「{title}」引用的 event_id={event_id} 不在当日快照中。")
                continue
            moved_ids.add(event_id)
            item = _ProjectedEvent(event_id, title, start, end, "moved")
            projected.append(item)
            newly_scheduled.append(item)
        else:
            item = _ProjectedEvent(str(op.get("op_id", "")), title, start, end, "created")
            projected.append(item)
            newly_scheduled.append(item)

    # 合并未移动的原日程到投影时间轴
    for ev_id, ev in existing_by_id.items():
        if ev_id in moved_ids:
            continue
        start = _parse_iso_naive(str(ev.get("start_iso", "")))
        end = _parse_iso_naive(str(ev.get("end_iso", "")))
        if start is not None and end is not None and end > start:
            projected.append(
                _ProjectedEvent(ev_id, str(ev.get("title", "已有日程")), start, end, "existing")
            )

    # 1. 确定性时间轴区间重叠检测
    projected.sort(key=lambda item: (item.start, item.end))
    for i in range(len(projected)):
        curr = projected[i]
        for j in range(i + 1, len(projected)):
            nxt = projected[j]
            if nxt.start >= curr.end:
                break
            overlap_min = int((min(curr.end, nxt.end) - nxt.start).total_seconds() // 60)
            if overlap_min > 0:
                conflict_count += 1
                issues.append(
                    f"时间重叠：「{curr.title}」({curr.start.strftime('%H:%M')}-{curr.end.strftime('%H:%M')})"
                    f" 与 「{nxt.title}」({nxt.start.strftime('%H:%M')}-{nxt.end.strftime('%H:%M')})"
                    f" 重叠 {overlap_min} 分钟。"
                )

    # 2. 用户长期偏好禁排窗口检测（仅针对本次新排/移动的日程）
    blocked_windows = extract_blocked_windows(memory_context or [])
    for item in newly_scheduled:
        item_s = item.start.hour * 60 + item.start.minute
        item_e = item.end.hour * 60 + item.end.minute
        if item.end.date() != item.start.date():
            item_e = 24 * 60
        for win in blocked_windows:
            if item_s < win.end_minutes and item_e > win.start_minutes:
                preference_violations += 1
                issues.append(
                    f"偏好冲突：「{item.title}」({item.start.strftime('%H:%M')}-{item.end.strftime('%H:%M')})"
                    f" 占用了你的固定时段（{win.label}）。"
                )

    passed = len(issues) == 0
    badges: list[str] = []
    if conflict_count == 0:
        badges.append("0 冲突校验通过")
    else:
        badges.append(f"仍有 {conflict_count} 处时间重叠")
    if blocked_windows:
        if preference_violations == 0:
            badges.append("已避开偏好时段")
        else:
            badges.append(f"触发 {preference_violations} 处偏好冲突")
    badges.append(f"共 {len(ops)} 项变更")

    return VerifyReport(
        passed=passed,
        conflict_count=conflict_count,
        preference_violations=preference_violations,
        checked_event_count=len(projected),
        issues=issues,
        badges=badges,
    )


def format_verification_feedback(report: VerifyReport, attempt: int) -> str:
    """将校验失败明细格式化为结构化反思反馈，驱动 LLM 在下一轮自动修正重排方案。"""
    issue_lines = "\n".join(f"- {item}" for item in report.issues)
    return (
        f"[确定性日程校验器第 {attempt} 轮拦截：方案未通过]\n"
        f"检测到以下必须修正的问题：\n{issue_lines}\n"
        "请立刻调整冲突日程或新日程的时间段，确保 0 重叠且避开用户固定偏好时段，"
        "然后重新调用 propose_reschedule_plan 提交修正后的完整方案。"
    )
