"""M4b/M4c 客户端侧原生工具声明（由手机端执行，服务端通过 LangGraph interrupt 暂停协作）。"""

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
    # 实际执行由 LangGraph client_action_node 拦截并通过 interrupt 交给手机端完成
    return f"CLIENT_TOOL_DEFERRED:{start_date}..{end_date}"


CLIENT_TOOLS = [get_calendar_free_slots]
CLIENT_TOOL_NAMES = {t.name for t in CLIENT_TOOLS}
APPROVAL_REQUIRED_TOOL_NAMES: set[str] = set()
