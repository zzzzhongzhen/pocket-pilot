"""M4b/M4c 客户端侧原生工具声明（由手机端执行，服务端通过 LangGraph interrupt 强制暂停协作）。"""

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


CLIENT_TOOLS = [
    get_calendar_free_slots,
    create_calendar_event,
    update_calendar_event,
    delete_calendar_event,
]
CLIENT_TOOL_NAMES = {t.name for t in CLIENT_TOOLS}
APPROVAL_REQUIRED_TOOL_NAMES = {
    "create_calendar_event",
    "update_calendar_event",
    "delete_calendar_event",
}
HIGH_RISK_TOOL_NAMES = {
    "update_calendar_event",
    "delete_calendar_event",
}
