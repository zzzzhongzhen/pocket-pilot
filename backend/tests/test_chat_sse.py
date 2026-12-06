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


@pytest.mark.asyncio
async def test_chat_sse_resume_with_last_event_id() -> None:
    """M3: 验证断网后携带 Last-Event-ID 调 GET /runs/{run_id}/events 无损补发剩余帧。"""

    class FakeGraph:
        async def astream_events(self, *_args: Any, **_kwargs: Any) -> AsyncIterator[dict[str, Any]]:
            yield {
                "event": "on_chat_model_stream",
                "data": {"chunk": SimpleNamespace(content="第一段，")},
            }
            yield {
                "event": "on_chat_model_stream",
                "data": {"chunk": SimpleNamespace(content="第二段，")},
            }
            yield {
                "event": "on_chat_model_stream",
                "data": {"chunk": SimpleNamespace(content="第三段。")},
            }

    with patch("app.api.chat.build_agent_graph", return_value=FakeGraph()):
        async with AsyncClient(
            transport=ASGITransport(app=app),
            base_url="http://test",
        ) as client:
            initial = await client.post(
                "/api/v1/chat",
                json={
                    "user_id": "u1",
                    "thread_id": "t_resume",
                    "message": "续传测试",
                    "memory_context": ["不吃海鲜"],
                },
            )
            assert initial.status_code == 200
            all_frames = _parse_sse_frames(initial.text)
            assert len(all_frames) == 5  # status + 3 delta + done
            run_id = all_frames[0]["data"]["run_id"]

            # 模拟客户端在第 2 帧后断网，携带 Last-Event-ID: 2 重连续传
            resumed = await client.get(
                f"/api/v1/runs/{run_id}/events",
                headers={"Last-Event-ID": "2"},
            )
            assert resumed.status_code == 200
            resumed_frames = _parse_sse_frames(resumed.text)
            assert [f["id"] for f in resumed_frames] == ["3", "4", "5"]
            assert [f["event"] for f in resumed_frames] == ["delta", "delta", "done"]
            resumed_text = "".join(
                f["data"]["payload"]["text"]
                for f in resumed_frames
                if f["event"] == "delta"
            )
            assert resumed_text == "第二段，第三段。"

            # 不存在的 run_id 应返回 404
            missing = await client.get("/api/v1/runs/run_not_exists/events")
            assert missing.status_code == 404

            # 非法 Last-Event-ID 应返回 422
            bad_header = await client.get(
                f"/api/v1/runs/{run_id}/events",
                headers={"Last-Event-ID": "-5"},
            )
            assert bad_header.status_code == 422


@pytest.mark.asyncio
async def test_chat_cancel_stops_active_upstream_generator() -> None:
    """验证 POST /runs/{run_id}/cancel 能立即中止在途上游流，不再继续扣 token。"""
    import asyncio
    from app.api.run_store import run_event_store

    cancelled_upstream = asyncio.Event()
    started_event = asyncio.Event()

    class SlowGraph:
        async def astream_events(self, *_args: Any, **_kwargs: Any) -> AsyncIterator[dict[str, Any]]:
            yield {
                "event": "on_chat_model_stream",
                "data": {"chunk": SimpleNamespace(content="首字")},
            }
            started_event.set()
            try:
                await asyncio.sleep(30)
            except asyncio.CancelledError:
                cancelled_upstream.set()
                raise

    with patch("app.api.chat.build_agent_graph", return_value=SlowGraph()):
        from app.api.chat import _produce_run_events
        from app.schemas.chat import ChatRequest

        session = run_event_store.create("run_cancel_test")
        session.task = asyncio.create_task(
            _produce_run_events(
                session,
                ChatRequest(user_id="u1", thread_id="t_cancel", message="慢响应"),
                None,
            )
        )
        await asyncio.wait_for(started_event.wait(), timeout=2.0)

        async with AsyncClient(
            transport=ASGITransport(app=app),
            base_url="http://test",
        ) as client:
            resp = await client.post("/api/v1/runs/run_cancel_test/cancel")
            assert resp.status_code == 200
            assert resp.json()["cancelled"] is True
            # 幂等第二次取消应安全返回 False
            resp2 = await client.post("/api/v1/runs/run_cancel_test/cancel")
            assert resp2.json()["cancelled"] is False

        await asyncio.wait_for(cancelled_upstream.wait(), timeout=2.0)
        await asyncio.gather(session.task, return_exceptions=True)
        assert session.is_finished is True


@pytest.mark.asyncio
async def test_memory_context_not_persisted_into_human_message() -> None:
    """验证 memory_context 只临时拼入 SystemMessage，绝不污染 HumanMessage 历史。"""
    captured_inputs: list[Any] = []

    class CapturingGraph:
        async def astream_events(self, inputs: Any, *_args: Any, **_kwargs: Any) -> AsyncIterator[dict[str, Any]]:
            captured_inputs.append(inputs)
            yield {
                "event": "on_chat_model_stream",
                "data": {"chunk": SimpleNamespace(content="收到")},
            }

    with patch("app.api.chat.build_agent_graph", return_value=CapturingGraph()) as mocked_builder:
        async with AsyncClient(
            transport=ASGITransport(app=app),
            base_url="http://test",
        ) as client:
            resp = await client.post(
                "/api/v1/chat",
                json={
                    "user_id": "u1",
                    "thread_id": "t_clean",
                    "message": "推荐餐厅",
                    "memory_context": ["不吃海鲜"],
                },
            )
            assert resp.status_code == 200

    assert mocked_builder.call_args.kwargs.get("memory_context") == ["不吃海鲜"]
    human_msg = captured_inputs[0]["messages"][0]
    assert human_msg.content == "推荐餐厅"
    assert "海鲜" not in human_msg.content


@pytest.mark.asyncio
async def test_run_event_store_eviction_and_finished_at_ttl() -> None:
    """验证 RunEventStore 按 finished_at 淘汰，且活跃会话不会阻塞已完成会话清理。"""
    from app.api.run_store import RunEventStore

    store = RunEventStore(ttl_seconds=60.0, max_sessions=2)
    s_active = store.create("run_active")
    s_done1 = store.create("run_done1")
    await s_done1.finish()
    s_done2 = store.create("run_done2")
    await s_done2.finish()

    # 再新建第 4 个 session，应淘汰最早完成的 run_done1，保留活跃的 run_active
    store.create("run_new")
    assert store.get("run_active") is s_active
    assert store.get("run_done1") is None


