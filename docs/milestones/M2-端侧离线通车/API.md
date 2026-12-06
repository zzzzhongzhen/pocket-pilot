# M2 · 端侧离线通车 — 原生通道与本地存储协议（API）

> 对应 PRD：[PRD.md](./PRD.md) ｜ 对应技术规格：[SPEC.md](./SPEC.md)
> *(注：M2 为纯端侧里程碑，不新增云端 HTTP 接口，本文件定义 Flutter ↔ 原生桥接协议与本地 SQLite Schema。)*

---

## 一、控制通道：`MethodChannel`

- **Channel 名称**：`com.pocketpilot/local_llm`

| 方法名 | 入参（Map） | 返回值 | 说明 |
|---|---|---|---|
| `loadModel` | `{"modelPath": String, "nCtx": int (默认 2048), "nThreads": int (默认 4)}` | `{"loaded": bool, "modelName": String}` | 在后台线程加载 GGUF 权重（若已加载同路径则幂等返回） |
| `unloadModel` | `{}` | `{"unloaded": bool}` | 释放模型与 KV Cache 内存 |
| `startGeneration` | `{"runId": String, "prompt": String, "maxTokens": int (默认 512), "temperature": double (默认 0.7)}` | `{"started": bool}` | 启动一次后台异步推理，token 通过下方 `EventChannel` 推送 |
| `stopGeneration` | `{"runId": String}` | `{"stopped": bool}` | 立即置位取消标志中断推理循环 |
| `getStatus` | `{}` | `{"loaded": bool, "modelPath": String?, "isGenerating": bool}` | 查询当前原生引擎状态 |

---

## 二、流式通道：`EventChannel`

- **Channel 名称**：`com.pocketpilot/local_llm_stream`
- 原生层在后台线程执行推理，每次调用 `eventSink` **必须切回主线程**（iOS `DispatchQueue.main.async` / Android `Handler(Looper.getMainLooper()).post`）。

### 事件帧结构（Map，由 `LocalLlmChatEngine` 映射为统一的 `SseEvent`）

| `type` | 字段 | 映射为 `SseEvent` |
|---|---|---|
| `status` | `{"type": "status", "runId": String, "stage": "loading" \| "generating"}` | `StatusEvent` |
| `token` | `{"type": "token", "runId": String, "text": String}` | `DeltaEvent` |
| `done` | `{"type": "done", "runId": String, "latencyMs": int, "completionTokens": int}` | `DoneEvent(source: "local", ...)` |
| `error` | `{"type": "error", "runId": String, "code": "MODEL_NOT_LOADED" \| "OOM" \| "CANCELLED" \| "INTERNAL", "message": String}` | `ErrorEvent` |
| `memory_warning` | `{"type": "memory_warning", "message": String}` | 触发模型卸载并提示用户 |

---

## 三、本地隐私备忘 Schema（SQLite `pocket_pilot_local.db`）

```sql
CREATE TABLE IF NOT EXISTS private_notes (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  content TEXT NOT NULL,
  tags TEXT NOT NULL DEFAULT '',
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_private_notes_updated_at ON private_notes(updated_at DESC);
```

- **隐私红线**：该数据库仅存放在 App 本地沙盒（`getDatabasesPath()`），M2 全程不与后端发生任何网络同步。
