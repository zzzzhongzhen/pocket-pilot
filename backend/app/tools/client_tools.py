"""M4b/M4c/M7 客户端侧原生工具声明（由手机端执行，服务端通过 LangGraph interrupt 强制暂停协作）。"""

from typing import Any

from langchain_core.tools import tool


@tool
def get_calendar_free_slots(
    start_date: str,
    end_date: str,
    window_start: str = "09:00",
    window_end: str = "21:00",
    min_duration_minutes: int = 30,
) -> str:
    """查询用户在指定日期区间内手机系统日历的脱敏空闲时间段（只返回空档起止时间，绝不返回日程标题）。

    Args:
        start_date: 开始日期，格式 YYYY-MM-DD
        end_date: 结束日期，格式 YYYY-MM-DD
        window_start: 每日可约窗口开始时间，默认 09:00
        window_end: 每日可约窗口结束时间，默认 21:00
        min_duration_minutes: 最小空闲分钟数，默认 30
    """
    return f"CLIENT_TOOL_DEFERRED:{start_date}..{end_date}"


@tool
def create_calendar_event(
    title: str,
    start_iso: str,
    end_iso: str,
    location: str = "",
    notes: str = "",
    is_all_day: bool = False,
) -> str:
    """在手机系统日历中创建一条新日程（服务端将强制暂停等待手机端用户确认）。"""
    return f"CLIENT_APPROVAL_DEFERRED:create:{title}"


@tool
def update_calendar_event(
    event_id: str,
    title: str,
    start_iso: str,
    end_iso: str,
    before_title: str = "",
    before_start_iso: str = "",
    before_end_iso: str = "",
    location: str = "",
    notes: str = "",
) -> str:
    """修改手机系统日历中已有日程（高危写操作：服务端将通过 LangGraph interrupt 强制暂停等待用户审批）。"""
    return f"CLIENT_APPROVAL_DEFERRED:update:{event_id}"


@tool
def delete_calendar_event(
    event_id: str,
    before_title: str = "",
    before_start_iso: str = "",
    before_end_iso: str = "",
    location: str = "",
) -> str:
    """删除手机系统日历中已有日程（高危写操作：服务端将通过 LangGraph interrupt 强制暂停等待用户审批）。"""
    return f"CLIENT_APPROVAL_DEFERRED:delete:{event_id}"


@tool
def search_calendar_events(
    query: str = "",
    start_date: str = "",
    end_date: str = "",
) -> str:
    """在手机本地按关键词或日期区间检索已有系统日历日程（用于修改/删除日程前精准获取真实 event_id）。

    Args:
        query: 日程标题或地点关键词（可为空，表示列出区间内日程）
        start_date: 开始日期，格式 YYYY-MM-DD（可为空，默认今天）
        end_date: 结束日期，格式 YYYY-MM-DD（可为空，默认 7 天后）
    """
    return f"CLIENT_TOOL_DEFERRED:search:{query}:{start_date}..{end_date}"


@tool
def create_reminder(
    title: str,
    due_iso: str = "",
    notes: str = "",
) -> str:
    """在手机系统「提醒事项」中创建一条待办提醒（服务端将暂停等待手机端用户确认）。"""
    return f"CLIENT_APPROVAL_DEFERRED:reminder:{title}"


@tool
def get_sanitized_financial_and_shots_context(
    topic: str = "消费与出行规划",
    category_hint: str = "",
) -> str:
    """一次性从手机本地采集脱敏后的资金预算区间、消费分类占比与相关「截忆」摘要（真实存款、卡号与流水明细 100% 留本地）。

    Args:
        topic: 当前规划主题，如「周末出行」「本月省钱」「大额消费评估」
        category_hint: 可选截图分类提示，如 guide / voucher / receipt
    """
    return f"CLIENT_TOOL_DEFERRED:financial_shots:{topic}:{category_hint}"


@tool
def propose_budget_action_plan(
    title: str,
    total_cost: float,
    items: list[dict[str, Any]],
    actions: list[dict[str, Any]] | None = None,
    alternative_tip: str = "",
) -> str:
    """提交一套经过预算红线校验的消费/出行/存钱建议方案，经服务端确定性财务校验器验算加总与不超支后，弹出手机端审批落地卡。

    Args:
        title: 方案标题（如「周末杭州低预算轻出行方案」）
        total_cost: 方案声明总花费（人民币元）
        items: 分项费用列表，每项为 {name, category, cost}
        actions: 可选落地动作列表，每项支持 {action_id, kind: create_reminder|create_calendar_event|reserve_budget, title, amount, due_iso, notes}
        alternative_tip: 可选平替/省钱建议说明
    """
    return f"CLIENT_BATCH_APPROVAL_DEFERRED:{len(items)}"


CLIENT_TOOLS = [
    get_calendar_free_slots,
    search_calendar_events,
    get_sanitized_financial_and_shots_context,
    create_calendar_event,
    update_calendar_event,
    delete_calendar_event,
    create_reminder,
    propose_budget_action_plan,
]
CLIENT_TOOL_NAMES = {t.name for t in CLIENT_TOOLS}
APPROVAL_REQUIRED_TOOL_NAMES = {
    "create_calendar_event",
    "update_calendar_event",
    "delete_calendar_event",
    "create_reminder",
    "propose_budget_action_plan",
}
HIGH_RISK_TOOL_NAMES = {
    "update_calendar_event",
    "delete_calendar_event",
    "propose_budget_action_plan",
}
