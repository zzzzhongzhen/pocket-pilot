"""M4e 后端天气简报接口测试（Open-Meteo daily 解析 + 异常 503 降级）。"""

from typing import Any
from unittest.mock import AsyncMock, patch

import httpx
import pytest
from httpx import ASGITransport, AsyncClient

from app.main import app


@pytest.mark.asyncio
async def test_m4e_brief_weather_parses_open_meteo_daily_payload() -> None:
    fake_payload: dict[str, Any] = {
        "current_weather": {"temperature": 21.5, "windspeed": 10.2, "weathercode": 61},
        "daily": {
            "time": ["2026-12-07"],
            "weathercode": [61],
            "temperature_2m_min": [16.5],
            "temperature_2m_max": [24.0],
            "precipitation_probability_max": [65],
            "precipitation_sum": [3.4],
        },
    }

    fake_resp = AsyncMock()
    fake_resp.raise_for_status = lambda: None
    fake_resp.json = lambda: fake_payload

    fake_client = AsyncMock()
    fake_client.__aenter__.return_value = fake_client
    fake_client.get.return_value = fake_resp

    with patch("app.api.brief.httpx.AsyncClient", return_value=fake_client):
        async with AsyncClient(
            transport=ASGITransport(app=app),
            base_url="http://test",
        ) as client:
            resp = await client.get("/api/v1/brief/weather", params={"city": "深圳"})

    assert resp.status_code == 200
    body = resp.json()
    assert body["city"] == "深圳"
    assert body["weather_code"] == 61
    assert body["precipitation_probability_max"] == 65
    assert body["precipitation_sum_mm"] == 3.4
    assert body["temp_min_c"] == 16.5
    assert body["temp_max_c"] == 24.0


@pytest.mark.asyncio
async def test_m4e_brief_weather_returns_503_on_upstream_failure() -> None:
    fake_client = AsyncMock()
    fake_client.__aenter__.return_value = fake_client
    fake_client.get.side_effect = httpx.ConnectTimeout("timeout")

    with patch("app.api.brief.httpx.AsyncClient", return_value=fake_client):
        async with AsyncClient(
            transport=ASGITransport(app=app),
            base_url="http://test",
        ) as client:
            resp = await client.get("/api/v1/brief/weather", params={"city": "深圳"})

    assert resp.status_code == 503
