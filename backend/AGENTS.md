# PocketPilot Backend · Python / FastAPI / LangGraph 编码规范

> 本文件仅对 `backend/` 目录生效，与根目录 `AGENTS.md` 叠加。

## 1. 环境与依赖管理
- 统一使用 `uv` 管理虚拟环境与依赖（`uv sync` / `uv add` / `uv run`），禁止混用全局 `pip`。
- 目标 Python 版本 `>= 3.12`，所有函数签名必须带完整类型注解（Type Hints）。

## 2. 目录分层（严格关注点分离）
- `app/api/`：仅负责 HTTP/SSE 路由、入参校验、断连检测，**不写业务推理逻辑**。
- `app/agent/`：仅负责 LangGraph 状态图、System Prompt、Checkpointer 与 `interrupt` 编排，**不直接依赖 FastAPI Request/Response**。
- `app/tools/`：纯工具函数，带清晰 docstring 供模型理解；**禁止抛出未捕获异常炸断整条流**，外部 IO 异常需兜底返回可读文本。
- `app/schemas/`：所有入参、出参、SSE 事件统一用 Pydantic v2 `BaseModel` 定义。
- `app/memory/`：记忆抽取、持久化与检索逻辑。

## 3. 异步与流式铁律
- FastAPI 路由与外部 IO 工具（HTTP、数据库、LLM 调用）一律使用 `async def` + 异步客户端（`httpx.AsyncClient`、`aiosqlite`），禁止在事件循环中调用阻塞同步 IO（如 `time.sleep`、`requests.get`）。
- SSE 序列化中文必须设置 `ensure_ascii=False`。
- 所有 SSE 生成器必须监听客户端断连（`await request.is_disconnected()` / `asyncio.CancelledError`），客户端停止时立即释放资源、中止上游模型请求止损。

## 4. 生产防护与测试
- 外部 API 调用必须设置明确 `timeout`，区分瞬时错误（429/503/超时）与永久错误（400/401）。
- 有副作用的动作必须携带 `idempotency_key` 防重复执行。
- 每个新接口、工具、状态流转都必须配 `pytest` 用例（`tests/`），修改后执行 `uv run pytest -v` 全绿才算完成。
