"""
M1 · 云端基础工具（LangGraph ToolNode 调用）
================================================
设计意图：
1. 模型只看函数名、参数类型和 docstring（description），看不到函数体代码。
2. 工具必须是确定性的普通代码，精确事实（当前时间、实时天气）绝不让模型瞎猜。
3. @tool 装饰器 ≈ SwiftUI 的属性包装器，会把普通函数包装成 LangChain 认识的工具 schema。
"""
from datetime import datetime
import httpx
from langchain_core.tools import tool

# 常用城市经纬度（Open-Meteo 免费天气 API 需要经纬度，无需 API Key）
CITY_COORDS: dict[str, tuple[float, float]] = {
    "北京": (39.9042, 116.4074),
    "上海": (31.2304, 121.4737),
    "深圳": (22.5431, 114.0579),
    "广州": (23.1291, 113.2644),
    "杭州": (30.2741, 120.1551),
}

WEEKDAY_CN = ["星期一", "星期二", "星期三", "星期四", "星期五", "星期六", "星期日"]


@tool
def get_current_time() -> str:
    """获取当前系统的准确日期、时间和星期。当用户提到今天、明天、下周五等相对时间时必须调用。"""
    #   "2026-11-29 19:30 星期日"
    # 提示：星期索引可以用 now.weekday()（0=周一 ... 6=周日）查 WEEKDAY_CN
    now = datetime.now()
    weekday = WEEKDAY_CN[now.weekday()]
    return f"{now.strftime('%Y-%m-%d %H:%M')} {weekday}"

@tool
async def get_weather(city: str) -> str:
    """查询指定城市的实时天气（温度与风速）。当用户问天气或规划户外/室内行程时调用。"""
    if city not in CITY_COORDS:
        return f"暂不支持查询城市「{city}」，目前支持：{', '.join(CITY_COORDS.keys())}"

    lat, lon = CITY_COORDS[city]
    url = (
        "https://api.open-meteo.com/v1/forecast"
        f"?latitude={lat}&longitude={lon}&current_weather=true"
    )

    try:
        async with httpx.AsyncClient(timeout=8.0) as client:
            resp = await client.get(url)
            resp.raise_for_status()
            data = resp.json().get("current_weather", {})
            temp = data.get("temperature")
            wind = data.get("windspeed")
            if temp is None or wind is None:
                return f"未能解析「{city}」的实时天气数据，请稍后重试。"
            return f"{city}当前气温 {temp}°C，风速 {wind} km/h"
    except httpx.HTTPError:
        return f"查询「{city}」天气失败（网络或天气服务暂时不可用），请稍后重试。"


BASIC_TOOLS = [get_current_time, get_weather]
