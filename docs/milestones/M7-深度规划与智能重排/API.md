# M7 · 深度多步规划与智能重排 Agent（API 与通信协议）

## 1. 新增 SSE 事件类型

在原有 7 种事件（`status / tool_start / tool_end / delta / action_required / error / done`）基础上新增：

### 1.1 `plan_update`
实时同步 Agent 的多步规划执行轨迹：
```json
{
  "run_id": "run_xxx",
  "payload": {
    "goal": "智能重排今日日程与逾期待办",
    "steps": [
      {
        "id": "step_1",
        "title": "采集本地日程与逾期待办快照",
        "domain": "edge",
        "status": "done",
        "detail": "读取 3 条日程、2 条待办",
        "latency_ms": 48
      },
      {
        "id": "step_2",
        "title": "多约束冲突求解与确定性验算",
        "domain": "verify",
        "status": "done",
        "detail": "0 冲突校验通过 · 已避开健身时段",
        "latency_ms": 6
      },
      {
        "id": "step_3",
        "title": "等待确认批量重排方案",
        "domain": "approval",
        "status": "running",
        "detail": "共 3 项变更待批准"
      }
    ]
  }
}
```
- `domain` 枚举：`"cloud" | "edge" | "verify" | "approval"`
- `status` 枚举：`"pending" | "running" | "done" | "failed"`

## 2. 新增客户端工具与 `/resume` 载荷

### 2.1 `get_schedule_and_tasks_snapshot`（只读采集）
- **`action_required` 下发**：
  - `kind`: `"client_tool_request"`
  - `risk_level`: `"read_only"`
  - `args`: `{"start_date": "YYYY-MM-DD", "end_date": "YYYY-MM-DD", "include_overdue_reminders": true}`
- **`/resume` 回传 `result`**（严格 Pydantic 校验）：
```json
{
  "timezone": "Asia/Shanghai",
  "events": [
    {
      "event_id": "ek_1",
      "title": "需求评审",
      "start_iso": "2026-12-08T14:00:00+08:00",
      "end_iso": "2026-12-08T15:30:00+08:00",
      "location": "3号会议室"
    }
  ],
  "reminders": [
    {
      "id": "rem_1",
      "title": "提交报销单",
      "due_iso": "2026-12-07T18:00:00+08:00",
      "is_overdue": true
    }
  ]
}
```

### 2.2 `propose_reschedule_plan`（批量重排高危审批）
- **`action_required` 下发**：
  - `kind`: `"batch_reschedule_approval"`
  - `risk_level`: `"high"`
  - `args`:
```json
{
  "summary": "已为下午 3 点架构评审腾出时段并排入 1 项逾期待办",
  "operations": [
    {
      "op_id": "op_1",
      "op_type": "move_event",
      "event_id": "ek_1",
      "title": "需求评审",
      "before_start_iso": "2026-12-08T14:00:00+08:00",
      "before_end_iso": "2026-12-08T15:30:00+08:00",
      "after_start_iso": "2026-12-08T17:15:00+08:00",
      "after_end_iso": "2026-12-08T18:45:00+08:00",
      "reason": "避开 15:00-17:00 架构评审且不占用晚间健身"
    },
    {
      "op_id": "op_2",
      "op_type": "create_event",
      "title": "架构评审",
      "after_start_iso": "2026-12-08T15:00:00+08:00",
      "after_end_iso": "2026-12-08T17:00:00+08:00",
      "location": "",
      "reason": "新增临时重要会议"
    }
  ],
  "verify_report": {
    "passed": true,
    "conflict_count": 0,
    "preference_violations": 0,
    "checked_event_count": 4,
    "issues": [],
    "badges": ["0 冲突校验通过", "已避开偏好时段", "共 2 项变更"]
  }
}
```
- **`/resume` 回传 `result`**：
```json
{
  "approved_op_ids": ["op_1", "op_2"],
  "succeeded_count": 2,
  "failed_count": 0,
  "rolled_back": false,
  "items": [
    {"op_id": "op_1", "status": "ok", "title": "需求评审"},
    {"op_id": "op_2", "status": "ok", "title": "架构评审", "created_event_id": "ek_new_1"}
  ]
}
```
