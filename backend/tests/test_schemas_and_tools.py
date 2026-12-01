"""
M1 第一步验收测试：协议模型 + 基础工具
填完 schemas/chat.py 和 tools/basic_tools.py 里的 TODO 后运行：
    cd backend && uv run pytest tests/test_schemas_and_tools.py -v
"""
import json
import pytest
from pydantic import ValidationError

from app.schemas.chat import ChatRequest, SseEvent
from app.tools.basic_tools import get_current_time, get_weather


def test_chat_request_validation():
    req = ChatRequest(user_id="u1", thread_id="t1", message="今天几号")
    assert req.user_id == "u1"
    assert req.thread_id == "t1"
    assert req.message == "今天几号"

    # 空消息应该被 Pydantic 拦下来
    with pytest.raises(ValidationError):
        ChatRequest(user_id="u1", thread_id="t1", message="")


def test_sse_event_serialization():
    ev = SseEvent(
        event_id=3,
        run_id="run_abc",
        event="delta",
        payload={"text": "你好"},
    )
    d = ev.to_sse_dict()
    assert d["id"] == "3"
    assert d["event"] == "delta"
    # 确保中文没有被转义成 \u4f60\u597d
    assert "你好" in d["data"]
    parsed = json.loads(d["data"])
    assert parsed["run_id"] == "run_abc"
    assert parsed["payload"]["text"] == "你好"


def test_get_current_time():
    result = get_current_time.invoke({})
    assert "星期" in result
    assert "-" in result and ":" in result


@pytest.mark.asyncio
async def test_get_weather_unsupported_city():
    result = await get_weather.ainvoke({"city": "火星"})
    assert "暂不支持" in result
