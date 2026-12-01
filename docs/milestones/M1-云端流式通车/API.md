# M1 · 接口与 SSE 协议设计（API）

> 对应本期 PRD：[PRD.md](./PRD.md) ｜ 对应技术规格：[SPEC.md](./SPEC.md)

---

## 一、本期接口清单

| 方法与路径 | 说明 | 响应类型 |
|---|---|---|
| `GET /health` | 服务健康检查（冒烟验证） | `application/json` |
| `POST /api/v1/chat` | 发起一轮云端 Agent 流式对话 | `text/event-stream` (HTTP SSE) |

*(预留接口：`GET /api/v1/runs/{run_id}/events` 用于后续按 `Last-Event-ID` 断点续传，本期协议已预留 `id` 与 `run_id` 字段。)*

---

## 二、`GET /health`

### 响应示例（`200 OK`）
```json
{
  "status": "ok",
  "version": "0.1.0"
}
```

---

## 三、`POST /api/v1/chat`

### 1. 请求头与请求体
- `Content-Type: application/json`
- `Accept: text/event-stream`

```json
{
  "user_id": "u_default",
  "thread_id": "thread_20261129_001",
  "message": "今天几号？深圳天气怎么样？"
}
```

| 字段 | 类型 | 必填 | 校验与说明 |
|---|---|---|---|
| `user_id` | `string` | 是 | 用户标识（单用户阶段可固定默认值） |
| `thread_id` | `string` | 是 | 会话唯一 ID，LangGraph Checkpointer 靠它读取/保存多轮上下文 |
| `message` | `string` | 是 | 用户输入文本，`min_length=1`；空消息返回 `422 Unprocessable Entity` |

---

### 2. 响应协议（HTTP SSE）
- 响应头：
  - `Content-Type: text/event-stream; charset=utf-8`
  - `Cache-Control: no-cache`
- 帧格式（每帧以空行 `\n\n` 结束）：
```text
id: 1
event: status
data: {"run_id": "run_01J...", "payload": {"stage": "thinking"}}

id: 2
event: tool_start
data: {"run_id": "run_01J...", "payload": {"tool": "get_weather", "args": {"city": "深圳"}}}

id: 3
event: tool_end
data: {"run_id": "run_01J...", "payload": {"tool": "get_weather", "result": "深圳当前气温 24°C，风速 12 km/h"}}

id: 4
event: delta
data: {"run_id": "run_01J...", "payload": {"text": "深圳当前气温 24°C"}}

id: 5
event: done
data: {"run_id": "run_01J...", "payload": {"source": "cloud", "latency_ms": 1420, "usage": {"prompt_tokens": 210, "completion_tokens": 45}}}

```

### 3. 六种标准事件定义

| `event` | 触发时机 | `payload` 结构 |
|---|---|---|
| `status` | 阶段切换 | `{"stage": "thinking" \| "tool_calling" \| "summarizing"}` |
| `tool_start` | 模型触发工具调用 | `{"tool": "<名称>", "args": {...}}` |
| `tool_end` | 工具执行完毕 | `{"tool": "<名称>", "result": "<结果摘要>"}` |
| `delta` | 上游 LLM 吐出正文 token chunk | `{"text": "<增量文本>"}` |
| `error` | 发生限流/超时/鉴权/内部异常 | `{"code": "RATE_LIMIT\|TIMEOUT\|AUTH_ERROR\|INTERNAL", "message": "<友好提示>"}` |
| `done` | 本轮正常结束（最后一帧） | `{"source": "cloud", "latency_ms": int, "usage": {"prompt_tokens": int, "completion_tokens": int}}` |

---

### 4. 客户端取消与错误码约定
- **主动停止生成**：客户端直接关闭 HTTP 连接；服务端检测到 `is_disconnected()` / `CancelledError` 立即终止上游 LLM 请求，不再继续扣 token。
- **参数校验失败**：HTTP `422`（FastAPI 默认 Pydantic 校验响应）。
- **流建立后异常**：一律通过 `event: error` 推送错误码和提示语后再关闭连接，不直接中途硬断。
