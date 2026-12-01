# M1 · 技术规格说明（SPEC）—— 云端流式通车

> 对应本期 PRD：[PRD.md](./PRD.md) ｜ 对应接口契约：[API.md](./API.md)

---

## 一、数据流架构

```mermaid
sequenceDiagram
    participant UI as Flutter HomePage (Riverpod)
    participant SSE as SseChatClient (Dart)
    participant API as FastAPI /api/v1/chat
    participant Graph as LangGraph + SQLite Checkpointer
    participant LLM as Cloud LLM API (Kimi / DeepSeek)

    UI->>SSE: sendMessage(user_id, thread_id, text)
    SSE->>API: HTTP POST (JSON)
    API-->>SSE: event: status (thinking)
    API->>Graph: astream_events(version="v2", config={thread_id})
    Graph->>LLM: 推理决定是否调工具
    alt 需要调工具
        API-->>SSE: event: tool_start
        Graph->>Graph: ToolNode 执行 get_current_time / get_weather
        API-->>SSE: event: tool_end
        Graph->>LLM: 带工具结果生成最终回答
    end
    loop 逐 token 流式输出
        LLM-->>Graph: token chunk
        API-->>SSE: event: delta
        SSE-->>UI: 追加到当前气泡
    end
    API-->>SSE: event: done (latency_ms, usage)
```

---

## 二、后端模块设计（`backend/`）

| 文件 | 职责 | 关键技术点 |
|---|---|---|
| `app/schemas/chat.py` | 入参 `ChatRequest` 与 6 类 `SseEvent` 模型 | Pydantic v2 校验；预留 `run_id` / `event_id`；`ensure_ascii=False` |
| `app/tools/basic_tools.py` | 云端基础工具：`get_current_time`、`get_weather` | 异步 `httpx.AsyncClient(timeout=8.0)`；工具内捕获异常返回友好文本，不炸断流 |
| `app/agent/graph.py` | LangGraph `StateGraph(MessagesState)` + System Prompt | `chat` ↔ `ToolNode` 条件边回环；`AsyncSqliteSaver` 持久化到 `backend/data/checkpoints.db` |
| `app/api/chat.py` | `POST /api/v1/chat` SSE 生成器 | `sse-starlette` 的 `EventSourceResponse`；监听 `request.is_disconnected()` / `CancelledError` 立即止损 |
| `app/main.py` | FastAPI 入口与生命周期 | `lifespan` 启动/关闭 SQLite Checkpointer；`load_dotenv()`；挂载 `/api/v1` |

### System Prompt 约束原则
1. 身份为 PocketPilot 行动与日程管家，回答简洁、结构清晰。
2. 涉及当前时间、天气等实时事实**必须调工具**，严禁靠训练记忆猜。
3. 来源分治：工具结果用于实时事实，对话历史用于记住用户说过的背景。

---

## 三、Flutter 客户端设计（`app/`）

| 文件 | 职责 | 关键技术点 |
|---|---|---|
| `lib/models/chat_event.dart` | 6 类 `SseEvent` 密封类（`sealed class`） | 与后端 `API.md` 严格 1:1 映射 |
| `lib/models/chat_message.dart` | 消息气泡状态模型（文本、工具卡片列表、来源、耗时、是否已停止） | 不可变对象，配合 Riverpod 局部刷新 |
| `lib/services/sse_chat_client.dart` | HTTP 流式连接 + UTF-8 行缓冲解析器 + 取消句柄 | 处理 TCP 粘包/半包与中文多字节跨 chunk 截断；`cancel()` 立刻关闭底层 `http.Client` |
| `lib/providers/chat_provider.dart` | Riverpod `Notifier` 管理消息列表与连接状态 | 维护 `idle / thinking / toolCalling / streaming / disconnected / stopped` 状态机 |
| `lib/pages/home_chat_page.dart` | 极简主对话页 UI | 顶部状态栏 + 气泡/工具卡流 + 底部输入框 + 发送/停止切换按钮 + 断网重试条 |

---

## 四、异常处理与验收标准

1. **后端异常**：LLM 429 限流 / 超时 / 鉴权失败 → 捕获后推 `event: error` 帧再正常关流，绝不返回裸 500 断开。
2. **前端异常**：断流捕获 `ClientException` / `SocketException` → 保留已收到的半截文字，切为 `disconnected` 状态并弹出重试按钮。
3. **自动化验收**：
   - `cd backend && uv run pytest -v`（覆盖 `/health`、协议校验、工具、Mock LLM SSE 流与取消）
   - `cd app && flutter analyze && flutter test`（覆盖 SSE 跨 chunk 中文切分解析单测）
4. **真机验收**：在 iPhone `Zz` 连接本机 FastAPI，实测“今天几号？深圳天气怎么样？” + 追问“那上海呢？” + 中途点停止。
