"""M1 对话 SSE 路由的 HTTP 边界与流式事件转换测试。"""

import json
from collections.abc import AsyncIterator
from types import SimpleNamespace
from typing import Any
from unittest.mock import patch

import pytest
from httpx import ASGITransport, AsyncClient

from app.main import app


def _parse_sse_frames(body: str) -> list[dict[str, Any]]:
    """将 SSE 原始响应文本解析为帧列表（支持 \\r\\n 与 \\n）。"""
    frames: list[dict[str, Any]] = []
    normalized = body.replace("\r\n", "\n")
    for block in normalized.strip().split("\n\n"):
        if not block.strip():
            continue
        frame: dict[str, Any] = {}
        for line in block.split("\n"):
            if line.startswith("id:"):
                frame["id"] = line.split(":", 1)[1].strip()
            elif line.startswith("event:"):
                frame["event"] = line.split(":", 1)[1].strip()
            elif line.startswith("data:"):
                frame["data"] = json.loads(line.split(":", 1)[1].strip())
        if frame:
            frames.append(frame)
    return frames


@pytest.mark.asyncio
async def test_chat_rejects_empty_message() -> None:
    async with AsyncClient(
        transport=ASGITransport(app=app),
        base_url="http://test",
    ) as client:
        response = await client.post(
            "/api/v1/chat",
            json={"user_id": "u1", "thread_id": "t1", "message": ""},
        )

    assert response.status_code == 422


@pytest.mark.asyncio
async def test_chat_sse_streams_tool_and_delta_events() -> None:
    class FakeGraph:
        async def astream_events(self, *_args: Any, **_kwargs: Any) -> AsyncIterator[dict[str, Any]]:
            yield {
                "event": "on_tool_start",
                "name": "get_weather",
                "data": {"input": {"city": "深圳"}},
            }
            yield {
                "event": "on_tool_end",
                "name": "get_weather",
                "data": {"output": SimpleNamespace(content="深圳当前气温 24°C，风速 12 km/h")},
            }
            yield {
                "event": "on_chat_model_stream",
                "data": {"chunk": SimpleNamespace(content="深圳今天")},
            }
            yield {
                "event": "on_chat_model_stream",
                "data": {
                    "chunk": SimpleNamespace(
                        content="24°C。",
                        usage_metadata={"input_tokens": 120, "output_tokens": 18},
                    )
                },
            }

    with patch("app.api.chat.build_agent_graph", return_value=FakeGraph()):
        async with AsyncClient(
            transport=ASGITransport(app=app),
            base_url="http://test",
        ) as client:
            response = await client.post(
                "/api/v1/chat",
                json={"user_id": "u1", "thread_id": "t1", "message": "深圳天气"},
            )

    assert response.status_code == 200
    assert response.headers["content-type"].startswith("text/event-stream")
    frames = _parse_sse_frames(response.text)
    events = [f["event"] for f in frames]
    assert events == [
        "status",
        "status",
        "tool_start",
        "tool_end",
        "status",
        "delta",
        "delta",
        "done",
    ]
    assert [f["id"] for f in frames] == [str(i) for i in range(1, len(frames) + 1)]
    # 兼容检查：取 payload（若 schemas/chat.py 尚未修正 pay_load 拼写则会在此暴露）
    done_payload = frames[-1]["data"]["payload"]
    assert done_payload["source"] == "cloud"
    assert done_payload["usage"] == {"prompt_tokens": 120, "completion_tokens": 18}


@pytest.mark.asyncio
async def test_chat_sse_emits_error_frame_on_upstream_timeout() -> None:
    class FailingGraph:
        async def astream_events(self, *_args: Any, **_kwargs: Any) -> AsyncIterator[dict[str, Any]]:
            raise TimeoutError("upstream timeout")
            yield {}  # pragma: no cover

    with patch("app.api.chat.build_agent_graph", return_value=FailingGraph()):
        async with AsyncClient(
            transport=ASGITransport(app=app),
            base_url="http://test",
        ) as client:
            response = await client.post(
                "/api/v1/chat",
                json={"user_id": "u1", "thread_id": "t1", "message": "超时测试"},
            )

    assert response.status_code == 200
    frames = _parse_sse_frames(response.text)
    assert [f["event"] for f in frames] == ["status", "error"]
    assert frames[-1]["data"]["payload"]["code"] == "TIMEOUT"
