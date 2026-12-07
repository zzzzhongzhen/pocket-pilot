"""M4d+ 截图纯文本语义分析接口测试（禁止图片字段 422 + 结构化 JSON 解析）。"""

import json
from typing import Any
from unittest.mock import patch

import pytest
from httpx import ASGITransport, AsyncClient
from langchain_core.messages import AIMessage

from app.main import app


@pytest.mark.asyncio
async def test_ocr_analyze_rejects_any_image_field_with_422() -> None:
    """硬性隐私红线：/api/v1/ocr/analyze 使用 extra='forbid' 物理拦截任何图片字节或 URL。"""
    async with AsyncClient(
        transport=ASGITransport(app=app),
        base_url="http://test",
    ) as client:
        resp = await client.post(
            "/api/v1/ocr/analyze",
            json={
                "ocr_text": "周五下午3点开会",
                "now_iso": "2026-12-07T11:45:00+08:00",
                "image_base64": "iVBORw0KGgoAAAANSUhEUg==",
            },
        )
    assert resp.status_code == 422


@pytest.mark.asyncio
async def test_ocr_analyze_parses_llm_structured_json() -> None:
    class _FakeOcrLlm:
        async def ainvoke(self, _messages: list[Any], **_kwargs: Any) -> AIMessage:
            payload = {
                "intent": "calendar_event",
                "title": "与老张海岸城咖啡碰方案",
                "start_iso": "2026-12-08T15:30:00",
                "end_iso": "2026-12-08T16:30:00",
                "location": "海岸城星巴克",
                "summary": "群聊约定明天下午 3 点半和老张在海岸城星巴克讨论方案。",
                "advice": "您记得老张爱喝手冲咖啡，建议提前 10 分钟出发避开晚高峰。",
                "memory_candidates": [
                    {
                        "category": "contact",
                        "content": "常与老张在海岸城星巴克讨论方案",
                        "is_private": False,
                    }
                ],
            }
            return AIMessage(content=f"```json\n{json.dumps(payload, ensure_ascii=False)}\n```")

    with patch("app.api.ocr_analyze.get_llm", return_value=_FakeOcrLlm()):
        async with AsyncClient(
            transport=ASGITransport(app=app),
            base_url="http://test",
        ) as client:
            resp = await client.post(
                "/api/v1/ocr/analyze",
                json={
                    "ocr_text": "11:42 5G\n项目群\n明天下午3点半在海岸城星巴克和老张碰方案",
                    "now_iso": "2026-12-07T11:45:00+08:00",
                    "memory_context": ["老张喜欢手冲咖啡"],
                    "busy_slots": [],
                },
            )

    assert resp.status_code == 200
    body = resp.json()
    assert body["title"] == "与老张海岸城咖啡碰方案"
    assert body["start_iso"] == "2026-12-08T15:30:00"
    assert body["location"] == "海岸城星巴克"
    assert "手冲咖啡" in body["advice"]
    assert len(body["memory_candidates"]) == 1
