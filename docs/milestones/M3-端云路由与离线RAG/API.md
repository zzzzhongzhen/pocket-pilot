# M3 · 接口与存储协议设计（API）

> 对应 PRD：[PRD.md](./PRD.md) ｜ 技术规格：[SPEC.md](./SPEC.md)

---

## 一、后端新增接口（弱网 / 后台 SSE 断点续传）

### 1. `GET /api/v1/runs/{run_id}/events`
用于客户端断网、切后台或 TCP 重置后，按 `Last-Event-ID` 补发缺失的 SSE 帧并无缝续接正在生成的实时流。

- **请求头**：
  - `Accept: text/event-stream`
  - `Last-Event-ID: <int>`（可选，默认 `0`；也支持 query 参数 `?last_event_id=<int>` 方便调试）
- **正常响应（`200 OK`, `text/event-stream`）**：
  - 先按序补发缓存中所有 `event_id > last_event_id` 的历史帧；
  - 若该 `run_id` 仍在生成中，继续实时推送新产生的帧直到 `done` 或 `error`。
- **异常响应**：
  - `404 Not Found`：`{"detail": "run_id not found or expired"}`（超过 5 分钟 TTL 或不存在）。

### 2. `POST /api/v1/runs/{run_id}/cancel`
客户端用户主动点击【停止】按钮时调用，立即取消对应后台 LangGraph 生成任务止损。

- **响应（`200 OK`）**：`{"run_id": "...", "cancelled": true}`

### 3. `POST /api/v1/chat`（兼容增强）
- 请求体与 6 类 SSE 帧格式与 M1 完全向后兼容；
- 新增可选字段 `memory_context: list[str] = []`（仅允许携带非敏感的长期偏好摘要，如“不吃海鲜”“周二四晚上健身”，隐私备忘严禁传入）。

---

## 二、本地长期记忆 SQLite Schema（`pocket_pilot_local.db` v2）

在 M2 的 `private_notes` 表基础上，升级数据库至 `version = 2`，新增 `user_memories` 表：

```sql
CREATE TABLE IF NOT EXISTS user_memories (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  category TEXT NOT NULL,           -- preference | habit | residence | contact | fact
  fact_key TEXT NOT NULL,           -- 用于冲突去重与更新（如 diet / fitness_schedule）
  content TEXT NOT NULL,            -- 完整自然语言记忆（如「不吃海鲜」）
  is_private INTEGER NOT NULL DEFAULT 0, -- 1 表示敏感记忆，绝不注入云端请求
  updated_at INTEGER NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_user_memories_key
  ON user_memories(category, fact_key);
```
