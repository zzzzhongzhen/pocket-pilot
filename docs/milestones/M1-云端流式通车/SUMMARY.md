# M1 · 云端流式通车 — 阶段复盘与架构总结（SUMMARY）

> 对应文档：[PRD.md](./PRD.md) ｜ [SPEC.md](./SPEC.md) ｜ [API.md](./API.md) ｜ [踩坑与难点记录.md](../../踩坑与难点记录.md)
> 阶段状态：**已完成并验收通车**（2026-12-05）

---

## 一、交付节点与里程碑时间线

| 节点 | Commit | 核心交付物 | 验收状态 |
|---|---|---|---|
| **N0 · 工程初始化** | `941d2e1` | Monorepo 骨架（`app/` + `backend/` + `docs/`）与 `.gitignore` 安全基线 | ✅ |
| **N1 · 设计与协作基线** | `39af633` | 全局 PRD/架构、M1 三文档（PRD/SPEC/API）、`AGENTS.md`、破坏性 Git Hook、Pyright 配置 | ✅ |
| **N2 · 云端后端通车** | `d486490` | FastAPI SSE 路由、LangGraph `StateGraph` + SQLite Checkpointer、时间/天气工具、8 个单测 | ✅ `pytest 8/8` |
| **N3 · 跨端客户端通车** | `c18f6b9` | Flutter 4 层架构、`ChatEngine` 抽象、`SseFrameParser`、Riverpod 状态机、极简 UI、4 个单测 | ✅ `analyze 0 / test 4/4` |
| **N4 · 真实联调与调试闭环** | 本地配置 | 真实 LLM 2 轮多工具 SSE 冒烟、IDE 一键前后端断点调试 `.vscode/launch.json` | ✅ 端到端跑通 |

---

## 二、M1 端到端系统架构

```mermaid
flowchart LR
    subgraph Flutter["Flutter 跨端客户端 (app/)"]
        UI["HomeChatPage\n(纯声明式 UI)"] --> VM["Riverpod ChatNotifier\n(6态连接状态机 + 生命周期释放)"]
        VM --> Engine["ChatEngine 接口\n(M2端侧/M3路由零重构口)"]
        Engine --> Client["SseChatClient\n(http.Client + SseFrameParser)"]
    end

    Client -->|"POST /api/v1/chat\nHTTP SSE 6类结构化帧"| API["FastAPI api/chat.py\n(事件映射 + 取消止损 + 异常降级)"]

    subgraph Backend["云端 Agent 后端 (backend/)"]
        API --> Graph["LangGraph StateGraph\nSTART → chat ↔ tools → END"]
        Graph --> CP["AsyncSqliteSaver\n(data/checkpoints.db 按 thread_id 持久化)"]
        Graph --> Tools["basic_tools.py\n(get_current_time / get_weather)"]
        Graph --> LLM["OpenAI 兼容云端 LLM\n(ChatOpenAI streaming=True)"]
    end
```

---

## 三、核心架构与工程设计亮点

### 1. 后端设计（FastAPI + LangGraph）
1. **用 LangGraph `StateGraph` 而非手写 `while` 循环**
   - `Checkpointer` 按 `thread_id` 在每个节点边界自动存盘，天然支持多轮记忆与崩溃恢复；
   - `graph.astream_events(version="v2")` 自动拼好流式 `tool_calls` JSON 碎片并输出统一事件流；
   - 为 M4 高危操作审批（`interrupt()` 原地冻结状态图、释放 HTTP 连接、确认后原样续跑）打好底座。
2. **`SystemMessage` 临时拼接，不入 Checkpointer**
   - `chat_node` 仅在调用 `ainvoke` 前临时构造 `[SystemMessage(SYSTEM_PROMPT), *state["messages"]]`，只 `return {"messages": [response]}`，避免多轮对话在 SQLite 中堆积重复提示词，且改 Prompt 对老会话即时生效。
3. **协议隔离 + 双重取消止损 + 建流后异常降级**
   - 统一封装 6 类 SSE 事件（`status / tool_start / tool_end / delta / error / done`），附带递增 `event_id` 与 `run_id` 预留 `Last-Event-ID` 断网续传；
   - 循环内检查 `await request.is_disconnected()` + 捕获 `asyncio.CancelledError` 立刻退出，防止手机点【停止】后继续扣上游 token；
   - 流建立后 HTTP 状态码已锁死为 `200`，捕获上游异常经 `_classify_error()` 映射为 `RATE_LIMIT / TIMEOUT / AUTH_ERROR / INTERNAL` 推送 `error` 帧再优雅关流，堆栈仅落服务端日志。
4. **异步非阻塞工具调用**
   - `get_weather` 使用 `async with httpx.AsyncClient(timeout=8.0)`（避免同步 `httpx.get` 阻塞单线程事件循环），并用 `try/except httpx.HTTPError` 兜底防止网络波动炸断整条流。

### 2. 前端设计（Flutter 跨端 + Riverpod）
1. **依赖倒置：`ChatEngine` 统一接口抽象**
   - 定义 `ChatEngine` + `ChatStreamHandle(stream, cancel)`：M1 实现 `SseChatClient`，M2 端侧模型（`EventChannel`）与 M3 端云路由器直接实现同一接口，**`ChatNotifier` 与 UI 层零重构**，且单测可零成本注入 Mock 引擎。
2. **`SseFrameParser` 流式解码管线（解决粘包与中文截断）**
   - 使用 `byteStream.transform(utf8.decoder).transform(const LineSplitter())`：`utf8.decoder` 自动缓存被 TCP 从中间劈开的 3 字节中文 UTF-8 残片，`LineSplitter` 处理半行与 `\r\n`；按空行 `flushFrame()` 切帧，忽略 `: ping` 心跳行，流结束时补刷尾帧。
3. **编译期安全 + 不可变状态 + 严格生命周期释放**
   - Dart 3 `sealed class SseEvent` 强制 `switch` 穷尽 6 类事件；不可变 `ChatMessage` + `copyWith` 配合 Riverpod 触发局部刷新；
   - `ref.onDispose` 显式释放 `StreamSubscription` 与 `http.Client`，UI `dispose` 释放 `TextEditingController` 与 `ScrollController`。
4. **跨平台配置与原生联调边界隔离**
   - `AppConfig` 自动区分 Android 模拟器（`10.0.2.2`）、iOS 模拟器（`127.0.0.1`）与真机（`--dart-define=API_BASE_URL=...`）；
   - iOS `Info.plist` 仅放开局域网明文 `NSAllowsLocalNetworking`，Android `AndroidManifest.xml` 声明 `INTERNET` 权限。

---

## 四、M1 踩坑与问题清单

| # | 阶段/组件 | 现象 | 根因 | 解决方式 |
|---|---|---|---|---|
| 1 | IDE / Python | `graph.py` 无高亮、无自动补全 | Monorepo 根目录打开，语言服务器未指向 `backend/.venv` | 新增 `.vscode/settings.json` 与根目录 `pyrightconfig.json` |
| 2 | `uv` / 测试 | 根目录跑 `uv run pytest` 报找不到 `pytest` | `pyproject.toml` 与 `.venv` 位于 `backend/` 子目录 | 切到 `backend/` 或使用 `uv run --directory backend pytest` |
| 3 | Pyright 类型检查 | `ChatOpenAI(api_key=...)` 和 `build_agent_graph(None)` 报类型不匹配 | `langchain-openai` 要求 `SecretStr`；`getattr` 返回 `Any \| None` | 用 `pydantic.SecretStr(...)` 包装（同时日志脱敏）；放宽 `checkpointer: BaseCheckpointSaver[Any] \| None = None` |
| 4 | 协议校验单测 | `test_chat_sse` 报 `KeyError: 'payload'`、空消息未拦截 | `schemas/chat.py` 笔误写成 `pay_load`，`message` 缺 `Field(..., min_length=1)` | 修正字段名与长度约束，自动化单测 8/8 全绿 |
| 5 | Git 安全基线 | 冒烟后 `backend/data/checkpoints.db` 出现在未跟踪列表 | `backend/.gitignore` 未忽略运行时 SQLite 数据目录 | 补充 `data/`、`*.db*` 到 `backend/.gitignore` |
| 6 | 云端 LLM 联调 | ① `402 Insufficient Balance`；② `400 Model does not exist`；③ 7B 小模型偶发漏出 `</tool_call>` 残片 | ① DeepSeek 官方及硅基流动 V3 为付费模型；② 硅基流动缺组织前缀 `deepseek-ai/`；③ 7B 模型工具格式稳定性较弱 | 先切免费模型 `Qwen/Qwen2.5-7B-Instruct` 跑通联调，补齐正确模型 ID 前缀并重启 `uvicorn` |
| 7 | iOS 模拟器调试 | ① `simctl launch` `exit code -2`；② `--profile` 不支持；③ 模拟器软键盘输入发卡 | ① 同时 Boot 两台模拟器导致进程挂起；② Flutter 模拟器仅支持 Debug(JIT)；③ 模拟器软键盘桥接开销 | `xcrun simctl shutdown all` 重启留单台；模拟器按 `Cmd+K` 关软键盘；配 `.vscode/launch.json` 支持 IDE 一键断点调试 |

---

## 五、M1 验收汇总
- **后端自动化测试**：`cd backend && uv run pytest -v` → **8 passed**（覆盖 `/health`、空消息 422、协议序列化、工具调用、Mock SSE 完整事件流与超时转 `error` 帧）。
- **前端自动化测试**：`cd app && flutter analyze && flutter test` → **0 issues，4 passed**（覆盖 6 类事件粘包、**每 2 字节劈开中文 UTF-8 跨 chunk**、心跳与尾帧、Mock `ChatEngine` 驱动 UI 渲染）。
- **真实端到端冒烟**：实测 2 轮同 `thread_id` 对话，成功并发调用 `get_current_time`、`get_weather("深圳")`、`get_weather("上海")`，流式输出 `delta`、`: ping` 心跳与 `done`。
