"""
M1 · 协议层：请求体 + 结构化 SSE 事件模型
================================================
设计意图：
1. Pydantic BaseModel ≈ Swift 的 Codable，自动做入参校验与 JSON 序列化。
2. 前后端的 SSE 通信不能只传裸字符串，必须统一事件类型（Literal 枚举），
   并预留 run_id 和 event_id，方便以后无缝升级「断网后按 Last-Event-ID 断点续传」。
"""
from typing import Any, Literal
from pydantic import BaseModel, Field, field_validator
import json

class ChatRequest(BaseModel):
    """App 发起对话时的 HTTP POST 请求体"""
    user_id: str
    thread_id: str
    message: str = Field(..., min_length=1)
    memory_context: list[str] = Field(
        default_factory=list,
        max_length=10,
        description="非敏感长期偏好摘要（仅允许传非隐私记忆，严禁传本地私密备忘）",
    )

    @field_validator("memory_context")
    @classmethod
    def _validate_memory_items(cls, items: list[str]) -> list[str]:
        cleaned: list[str] = []
        for item in items:
            text = item.strip()
            if not text:
                continue
            if len(text) > 200:
                raise ValueError("单条 memory_context 长度不能超过 200 字符")
            cleaned.append(text)
        return cleaned

# 允许推送给 Flutter 的 6 种结构化 SSE 事件类型
SseEventType = Literal[
    "status",      # 当前阶段提示，如 thinking / tool_calling
    "tool_start",  # 开始调用某个工具（UI 展示工具卡片）
    "tool_end",    # 工具执行完毕（附简短结果摘要）
    "delta",       # 正文增量 token chunk
    "error",       # 错误信息（限流/超时/异常）
    "done",        # 本轮结束（附 latency_ms、token 用量、source="cloud"）
]


class SseEvent(BaseModel):
    """
    后端通过 SSE 推送的单帧数据结构。
    实际在线路上传输时会被 sse-starlette 包装成：
        id: <event_id>
        event: <event>
        data: {"run_id": "...", "payload": {...}}
    """

    event_id: int = Field(..., ge=1, description="本次 run 内单调递增的事件序号")
    run_id: str = Field(..., description="单次对话生成的唯一 ID，预留给断点续传")
    event: SseEventType
    payload: dict[str, Any] = Field(default_factory=dict)

    def to_sse_dict(self) -> dict[str, str]:
        """
        把当前对象转成 sse-starlette 的 EventSourceResponse 需要的字典格式。
        """
        return {'id': str(self.event_id), 
                'event': self.event, 
                'data': json.dumps({'run_id': self.run_id, 'payload': self.payload}, ensure_ascii=False)
                }
