"""M4e 晨间简报结构化气象指标接口（供手机端固定规则做确定性带伞/温差判定）。"""

from datetime import date
from typing import Any

import httpx
from fastapi import APIRouter, HTTPException, Query

from app.tools.basic_tools import CITY_COORDS


router = APIRouter(tags=["brief"])


@router.get("/brief/weather")
async def get_brief_weather(
    city: str = Query(default="深圳", min_length=1, max_length=20),
) -> dict[str, Any]:
    """查询当日结构化气象指标（最高/最低温、降水概率、降水量、WMO 天气码）。"""
    if city not in CITY_COORDS:
        raise HTTPException(
            status_code=400,
            detail=f"暂不支持城市「{city}」，支持：{', '.join(CITY_COORDS.keys())}",
        )

    lat, lon = CITY_COORDS[city]
    url = (
        "https://api.open-meteo.com/v1/forecast"
        f"?latitude={lat}&longitude={lon}"
        "&current_weather=true"
        "&daily=weathercode,temperature_2m_max,temperature_2m_min,"
        "precipitation_probability_max,precipitation_sum"
        "&timezone=Asia%2FShanghai&forecast_days=1"
    )

    try:
        async with httpx.AsyncClient(timeout=6.0) as client:
            resp = await client.get(url)
            resp.raise_for_status()
            payload = resp.json()
    except (httpx.HTTPError, ValueError) as exc:
        raise HTTPException(
            status_code=503,
            detail="天气服务暂时不可用，客户端可降级展示本地日程与撞车告警。",
        ) from exc

    current = payload.get("current_weather") or {}
    daily = payload.get("daily") or {}

    def _first_num(key: str, default: float) -> float:
        arr = daily.get(key)
        if isinstance(arr, list) and arr and arr[0] is not None:
            return float(arr[0])
        return default

    def _first_int(key: str, default: int) -> int:
        arr = daily.get(key)
        if isinstance(arr, list) and arr and arr[0] is not None:
            return int(arr[0])
        return default

    times = daily.get("time")
    date_str = str(times[0]) if isinstance(times, list) and times else date.today().isoformat()
    current_temp = float(current.get("temperature", _first_num("temperature_2m_max", 20.0)))
    wind_speed = float(current.get("windspeed", 0.0))
    weather_code = _first_int("weathercode", int(current.get("weathercode", 0)))

    return {
        "city": city,
        "date": date_str,
        "current_temp_c": current_temp,
        "temp_min_c": _first_num("temperature_2m_min", current_temp),
        "temp_max_c": _first_num("temperature_2m_max", current_temp),
        "weather_code": weather_code,
        "precipitation_probability_max": _first_int("precipitation_probability_max", 0),
        "precipitation_sum_mm": _first_num("precipitation_sum", 0.0),
        "wind_speed_kmh": wind_speed,
    }
