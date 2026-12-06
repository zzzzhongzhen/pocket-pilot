# M4 · 接口与通信协议设计（API）

> 对应 PRD：[PRD.md](./PRD.md) ｜ 技术规格：[SPEC.md](./SPEC.md)
> 原则：完全向后兼容 M1–M3 现有协议；SSE 仅增量新增 `action_required` 一种事件类型；所有敏感字段在协议 Schema 层硬阻断。

---

## 一、SSE 事件协议增量扩展（兼容 M1/M3）

在现有 6 类事件（`status` / `tool_start` / `tool_end` / `delta` / `error` / `done`）基础上，后端 `SseEventType` 与前端 Dart `sealed class SseEvent` **仅新增第 7 类事件**：`action_required`。

### 新增事件：`action_required`

当服务端 LangGraph 图执行到 `client_action_node` 并触发 `langgraph.types.interrupt(...)` 时发出。收到此事件后，本次 SSE 响应流随即正常关闭（**不发 `done` 帧**），等待客户端调用 `POST /api/v1/runs/{run_id}/resume` 续接后续流。

#### 形态 A：高危/写入审批（`kind = "approval"`，M4c）
```text
id: 5
event: action_required
data: {
  "run_id": "run_9f2a1c0b8e11",
  "payload": {
    "action_id": "act_7b31e09a",
    "kind": "approval",
    "risk_level": "high",
    "tool": "delete_calendar_event",
    "idempotency_key": "idem_run_9f2a1c0b8e11_act_7b31e09a",
    "summary": "删除明天下午 15:00–16:00 的「产品评审」日程",
    "args": {
      "event_id": "EK-EVENT-UUID-001",
      "before": {
        "title": "产品评审",
        "start_iso": "2026-12-07T15:00:00+08:00",
        "end_iso": "2026-12-07T16:00:00+08:00",
        "location": "3楼会议室B"
      },
      "after": null
    }
  }
}
```
> - `risk_level`：`"high"`（`delete_calendar_event` / `update_calendar_event`）｜ `"normal"`（`create_calendar_event`）。
> - `update_calendar_event` 的 `args` 同时携带 `before` 与 `after` 字段，前端审批卡做红/绿前后对比展示。

#### 形态 B：只读脱敏客户端工具（`kind = "client_tool"`，M4d）
```text
id: 3
event: action_required
data: {
  "run_id": "run_4a10bc22d901",
  "payload": {
    "action_id": "act_19cc02ff",
    "kind": "client_tool",
    "risk_level": "read_only",
    "tool": "get_calendar_free_slots",
    "idempotency_key": "idem_run_4a10bc22d901_act_19cc02ff",
    "summary": "在手机本地计算 2026-12-11 至 2026-12-12 的空闲时段（仅传空档，不传标题）",
    "args": {
      "start_date": "2026-12-11",
      "end_date": "2026-12-12",
      "window_start": "09:00",
      "window_end": "21:00",
      "min_duration_minutes": 30
    }
  }
}
```

---

## 二、后端新增 HTTP 接口

### 1. `POST /api/v1/runs/{run_id}/resume`（M4c + M4d）
客户端完成用户审批或本地只读工具计算后，回传执行结果并恢复被 `interrupt()` 挂起的 LangGraph 执行流。响应仍为标准 **`text/event-stream` SSE 流**，沿用相同 `run_id`（`event_id` 接续递增，仍支持 `Last-Event-ID` 断点续传）。

- **请求体（`ResumeRunRequest`）**：
```json
{
  "thread_id": "thread_1765031200",
  "action_id": "act_7b31e09a",
  "idempotency_key": "idem_run_9f2a1c0b8e11_act_7b31e09a",
  "approved": true,
  "status": "ok",
  "result": {
    "deleted": true,
    "event_id": "EK-EVENT-UUID-001"
  }
}
```
- **字段约束与安全校验**：
  - `status`：`Literal["ok", "cancelled", "permission_denied", "unsupported_platform", "error"]`
  - **脱敏硬校验（M4d）**：当对应工具为 `get_calendar_free_slots` 时，`result` 必须通过严格 Pydantic 模型 `FreeSlotsToolResult(extra="forbid")` 校验：
    ```json
    {
      "timezone": "Asia/Shanghai",
      "busy_event_count": 2,
      "free_slots": [
        {
          "start_iso": "2026-12-12T14:00:00+08:00",
          "end_iso": "2026-12-12T18:00:00+08:00",
          "duration_minutes": 240
        }
      ]
    }
    ```
    若客户端误传 `title`、`location`、`notes`、`attendees` 等任何多余字段，服务端直接返回 **`422 Unprocessable Entity`** 拒收。
  - **幂等语义**：服务端记录已消费的 `idempotency_key`；若同一 `idempotency_key` 在该 `run_id` 上已成功恢复，不再重复调用 `Command(resume=...)`，而是直接重放该 `run_id` 自恢复点之后的缓冲 SSE 帧（防止弱网重试导致图二次推进或报错）。
- **异常响应**：
  - `404 Not Found`：`run_id` 不存在或已过期；
  - `409 Conflict`：`action_id` 与当前挂起动作不匹配，或该 run 未处于 `waiting_action` 状态；
  - `422 Unprocessable Entity`：参数校验失败或脱敏白名单违规。

### 2. `GET /api/v1/brief/weather`（M4e）
供晨间简报获取当日结构化气象指标，支撑前端固定规则 `WeatherAdvisoryRule` 做确定性带伞与温差判定。

- **查询参数**：`city`（可选，默认 `"深圳"`，支持 `CITY_COORDS` 已有城市列表）
- **正常响应（`200 OK`, `application/json`）**：
```json
{
  "city": "深圳",
  "date": "2026-12-07",
  "current_temp_c": 19.5,
  "temp_min_c": 16.0,
  "temp_max_c": 23.0,
  "weather_code": 61,
  "precipitation_probability_max": 65,
  "precipitation_sum_mm": 3.2,
  "wind_speed_kmh": 11.4
}
```
- **异常响应**：上游 Open-Meteo 超时或不可用时返回 `503 Service Unavailable`，客户端晨间简报卡将天气区优雅降级为「天气暂不可用」，不影响本地日程与撞车告警展示。

### 3. `POST /api/v1/chat`（隐私红线声明）
- 保持 M1/M3 现有 JSON Schema 不变（`user_id`, `thread_id`, `message`, `memory_context`）；
- **严禁新增任何图片二进制、Base64 或图片 URL 字段**，从接口定义层锁死“截图原图不出端”。

---

## 三、Flutter ↔ iOS 原生通道协议（`NativeActionPlugin`）

- **MethodChannel 名称**：`com.pocketpilot/native_actions`
- **统一错误码**：`PERMISSION_DENIED` / `NOT_FOUND` / `INVALID_ARGUMENT` / `OCR_FAILED` / `USER_CANCELLED` / `UNSUPPORTED_PLATFORM` / `INTERNAL_ERROR`

| 方法名 | 所属子期 | 入参（Arguments） | 返回值（Result） |
|---|---|---|---|
| `getCalendarPermissionStatus` | M4a | `{}` | `"granted" \| "denied" \| "notDetermined" \| "restricted"` |
| `requestCalendarPermission` | M4a | `{}` | `"granted" \| "denied" \| "restricted"` |
| `openAppSettings` | M4a | `{}` | `bool` |
| `listCalendarEvents` | M4a | `{"startMs": int, "endMs": int}` | `List<Map>`：`[{eventId, title, startMs, endMs, isAllDay, location, notes, calendarName}]` |
| `createCalendarEvent` | M4a | `{"title": String, "startMs": int, "endMs": int, "isAllDay": bool, "location": String?, "notes": String?}` | 单个事件 `Map`（含原生 `eventId`） |
| `updateCalendarEvent` | M4a | `{"eventId": String, "title": String, "startMs": int, "endMs": int, "isAllDay": bool, "location": String?, "notes": String?}` | 更新后的事件 `Map` |
| `deleteCalendarEvent` | M4a | `{"eventId": String}` | `{"deleted": true, "eventId": String}` |
| `pickAndRecognizeText` | M4b | `{"languages": ["zh-Hans", "zh-Hant", "en-US"]}` | `{"cancelled": bool, "text": String, "lineCount": int, "confidence": double}`（**绝不返回原图字节**） |

---

## 四、本地 SQLite 增量表结构（`pocket_pilot_local.db` v4，M4c）

在 M3.5 的 v3 数据库基础上，M4c 幂等升级至 `version = 4`，新增客户端审批动作幂等表（防重复点击与弱网重放二次操作原生日历）：

```sql
CREATE TABLE IF NOT EXISTS executed_client_actions (
  idempotency_key TEXT PRIMARY KEY,
  action_id TEXT NOT NULL,
  tool TEXT NOT NULL,
  status TEXT NOT NULL,         -- ok | cancelled | error
  result_json TEXT NOT NULL,    -- 脱敏结果 JSON，供重放直接返回
  created_at INTEGER NOT NULL
);
```
