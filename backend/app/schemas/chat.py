"""
M1 · 协议层：请求体 + 结构化 SSE 事件模型
================================================
设计意图：
1. Pydantic BaseModel ≈ Swift 的 Codable，自动做入参校验与 JSON 序列化。
2. 前后端的 SSE 通信不能只传裸字符串，必须统一事件类型（Literal 枚举），
   并预留 run_id 和 event_id，方便以后无缝升级「断网后按 Last-Event-ID 断点续传」。
"""
from typing import Any, Literal
from pydantic import BaseModel, ConfigDict, Field, field_validator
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

# 允许推送给 Flutter 的 8 种结构化 SSE 事件类型（M4 新增 action_required，M7 新增 plan_update）
SseEventType = Literal[
    "status",           # 当前阶段提示，如 thinking / tool_calling / waiting_action
    "plan_update",      # M7: Agent 多步规划与执行轨迹实时更新
    "tool_start",       # 开始调用某个工具（UI 展示工具卡片）
    "tool_end",         # 工具执行完毕（附简短结果摘要）
    "delta",            # 正文增量 token chunk
    "action_required",  # M4/M7: LangGraph interrupt 挂起，等待客户端执行脱敏工具或人工审批
    "error",            # 错误信息（限流/超时/异常）
    "done",             # 本轮结束（附 latency_ms、token 用量、source="cloud"）
]


class FreeSlotItem(BaseModel):
    """M4b 脱敏空闲时段单条结构：严禁携带日程标题、地点、备注等额外字段。"""

    model_config = ConfigDict(extra="forbid")

    start_iso: str
    end_iso: str
    duration_minutes: int = Field(..., ge=1)


class FreeSlotsToolResult(BaseModel):
    """M4b 云端反查手机空闲时段的严格白名单回传载荷（extra='forbid' 物理拦截标题泄漏）。"""

    model_config = ConfigDict(extra="forbid")

    timezone: str = "Asia/Shanghai"
    busy_event_count: int = Field(default=0, ge=0)
    free_slots: list[FreeSlotItem] = Field(default_factory=list)


class CalendarEventMatchItem(BaseModel):
    """M6b 本地按关键词/日期匹配到的候选日程摘要（供改删前精准定位 event_id）。"""

    model_config = ConfigDict(extra="forbid")

    event_id: str = Field(..., min_length=1)
    title: str
    start_iso: str
    end_iso: str
    location: str = ""


class CalendarSearchToolResult(BaseModel):
    """M6b 本地检索日程回传载荷。"""

    model_config = ConfigDict(extra="forbid")

    matches: list[CalendarEventMatchItem] = Field(default_factory=list)


class ReminderSnapshotItem(BaseModel):
    """M7 本地提醒事项快照单条结构。"""

    model_config = ConfigDict(extra="forbid")

    id: str = Field(..., min_length=1)
    title: str
    due_iso: str = ""
    is_overdue: bool = False


class DayScheduleSnapshotResult(BaseModel):
    """M7 端侧合并采集的日程与提醒事项只读快照。"""

    model_config = ConfigDict(extra="forbid")

    timezone: str = "Asia/Shanghai"
    events: list[CalendarEventMatchItem] = Field(default_factory=list)
    reminders: list[ReminderSnapshotItem] = Field(default_factory=list)


class RescheduleOperation(BaseModel):
    """M7 批量重排方案中的单条变更操作。"""

    op_id: str = Field(..., min_length=1)
    op_type: Literal["move_event", "create_event", "reschedule_reminder"]
    event_id: str = ""
    reminder_id: str = ""
    title: str = Field(..., min_length=1)
    before_start_iso: str = ""
    before_end_iso: str = ""
    after_start_iso: str = ""
    after_end_iso: str = ""
    location: str = ""
    notes: str = ""
    reason: str = ""


class SanitizedShotSummaryItem(BaseModel):
    """M9c 端侧脱敏后的单条截忆摘要（严禁包含真实卡号、手机号、住址等 PII）。"""

    title: str = Field(..., min_length=1)
    category: str = "guide"
    estimated_cost: float = Field(default=0.0, ge=0.0)
    tags: list[str] = Field(default_factory=list)


class SanitizedFinancialContextResult(BaseModel):
    """M9c 端侧脱敏资金画像与截忆摘要（真实存款与明细流水 100% 留本地）。"""

    budget_tier: str = "healthy"
    remaining_budget_cny: float = Field(..., ge=0.0)
    monthly_budget_cny: float = Field(default=6000.0, ge=0.0)
    emergency_floor_cny: float = Field(default=0.0, ge=0.0)
    savings_goal_cny: float = Field(default=0.0, ge=0.0)
    top_expense_ratios: dict[str, float] = Field(default_factory=dict)
    sanitized_shots: list[SanitizedShotSummaryItem] = Field(default_factory=list)


class VerifyReport(BaseModel):
    """确定性规则校验器输出报告。"""

    passed: bool
    conflict_count: int = Field(default=0, ge=0)
    preference_violations: int = Field(default=0, ge=0)
    checked_event_count: int = Field(default=0, ge=0)
    issues: list[str] = Field(default_factory=list)
    badges: list[str] = Field(default_factory=list)


class ResumeRunRequest(BaseModel):
    """M4b/M4c 客户端完成本地只读计算或人工审批后的恢复请求体。"""

    thread_id: str = Field(..., min_length=1)
    action_id: str = Field(..., min_length=1)
    idempotency_key: str = Field(..., min_length=1)
    approved: bool = True
    status: Literal[
        "ok",
        "cancelled",
        "permission_denied",
        "unsupported_platform",
        "timeout",
        "error",
    ] = "ok"
    result: dict[str, Any] = Field(default_factory=dict)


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
