# M3 · 端云智能路由、离线 RAG 与弱网续传 — 技术规格设计（SPEC）

> 对应 PRD：[PRD.md](./PRD.md) ｜ 接口契约：[API.md](./API.md)

---

## 一、M3 整体演进架构

```mermaid
flowchart TD
    UI["HomeChatPage + NotesAndMemoryPage + SettingsPage"] --> Notifier["Riverpod ChatNotifier"]
    Notifier --> Router["HybridRouterEngine implements ChatEngine"]

    Router --> L1["L1 硬规则闸门 (<1ms)\n离线 / 隐私词 → 强锁端侧\n实时/天气/外部工具 → 强走云端"]
    L1 --> L2["L2 复杂度与置信度打分器\n字数 / 子意图数 / 多步规划词"]

    Router --> RAG["OfflineHybridRagService\n(BM25 词法 + 本地向量余弦 + RRF 融合)"]
    RAG --> NotesDB["SQLite private_notes"]
    RAG --> MemDB["SQLite user_memories\n(长期记忆自动抽取/去重/可编辑)"]

    L2 -->|"Local"| LocalEngine["LocalLlmChatEngine (M2)"]
    L2 -->|"Cloud"| CloudEngine["SseChatClient (M1 + Last-Event-ID 自动续传)"]

    CloudEngine -->|"POST /api/v1/chat\nGET /api/v1/runs/{id}/events"| FastAPI["FastAPI + RunEventStore (环形缓存)"]
```

---

## 二、4 项核心技术设计（ADR-M3-1 ~ 4）

### 1. 两级混合端云路由器（ADR-M3-1：`HybridRouter`）
- **为什么不用小模型先做一次分类？** 每次云端提问多等 0.5–1s 分类延迟，且 1.5B 小模型分类稳定性不如显式隐私闸门。
- **L1 硬规则闸门（零延迟、确定性）**：
  1. 命中隐私敏感模式（`身份证|护照|密码|银行卡|社保卡|医保卡|住址|病历|体检报告|私密|记下.*抽屉|不要上传`等）→ **强制 `local`**，`privacyLocked = true`（即使无模型也不降级云端）；
  2. 命中实时外部信息/工具词（`天气|气温|下雨|带伞|几号|星期几|几点|明天.*天气|新闻|汇率`）→ **强制 `cloud`**；
  3. 当前网络离线（或用户强制 `localOnly`）→ **`local`**。
- **L2 复杂度与置信度打分器**：
  - 综合考量：多步规划连接词（`对比|规划|方案|行程|清单|分析|步骤|周[一二三四五六日].*还是`）、输入长度（>60 字加权）、子句数量（`？/，/顺便/并且`）；
  - 总分 `>= 0.55` → 路由 `cloud`；否则路由 `local`（若非隐私题且本地模型未下载，允许透明降级 `cloud` 并注明理由 `本地模型未就绪，已自动转云端`）。
- **透明可解释**：每次决策产出 `RouteDecision(target, reason, confidence, latencyUs, privacyLocked)`，透传给 UI 气泡底部徽章。

### 2. 端侧离线混合 RAG（ADR-M3-2：`OfflineHybridRagService`）
- **核心架构**：**BM25 词法检索 + 轻量本地向量余弦相似度 + RRF（Reciprocal Rank Fusion）重排**，全程 0 联网、零额外内存压力，且预留 `TextEmbedder` 抽象接口（默认使用 `CharNgramHashEmbedder` —— 256 维归一化中文字符 1-gram/2-gram + 语义同义词簇扩展向量，后续 M4 可零改动切换为 `llama.cpp` Embedding 向量）。
- **为什么混合检索比单纯 `LIKE` 更强？**
  - 纯关键词：搜“看病要带的卡在哪”匹配不到“社保卡在书房第二个抽屉”；
  - 混合检索：BM25 精准命中专有名词（“老张”、“手冲咖啡”），本地语义向量 + 同义词簇召回近义表达（“看病/就医/医保/社保”），再通过 RRF 公式：
    $$\text{RRF}(d) = \frac{1}{k + \text{rank}_{\text{bm25}}(d)} + \frac{1}{k + \text{rank}_{\text{vec}}(d)} \quad (k=60)$$
    融合排序，返回 Top-K 最相关记忆与备忘。
- **长期记忆自动抽取与冲突去重（`MemoryExtractor`）**：
  - 从用户消息中按规则提取常见偏好/事实三元组（如 `category=residence` “我住南山”、`category=diet` “不吃海鲜”、`category=habit` “周二四晚上健身”、`category=contact` “老张喜欢喝手冲咖啡”）；
  - 同 `(category, fact_key)` 写入时自动更新为最新值（去重不堆积），同时在 UI 面板完全透明、可手动编辑/删除。

### 3. SSE `Last-Event-ID` 弱网/后台断点续传（ADR-M3-3）
- **后端（`backend/app/api/run_store.py`）**：
  - 每次 `POST /api/v1/chat` 启动一个后台 `asyncio.Task` 驱动 LangGraph 并把每帧 `SseEvent` 写入内存 `RunEventStore`（含 `events: list[SseEvent]`、完成标志 `done`、`asyncio.Condition` 广播通知、过期 TTL 5 分钟自动清理）；
  - 既支持初始流实时消费，也支持客户端断网后请求 `GET /api/v1/runs/{run_id}/events`（携带 `Last-Event-ID: <N>`）立即重放 `event_id > N` 的缓存帧，并无缝衔接仍在生成中的后续实时帧直到 `done`！
  - 用户主动点【停止】时仍可显式调 `POST /api/v1/runs/{run_id}/cancel` 或在非续传场景终止任务，避免既支持弱网续传又不会白烧 token。
- **前端（`SseChatClient`）**：
  - 记录当前流收到的最新 `runId` 与 `lastEventId`；
  - 若在收到 `DoneEvent` / `ErrorEvent` 前发生网络断流（且非用户主动 `cancel()`），自动退避重连（最多 2 次）请求 `GET /api/v1/runs/{runId}/events` 带上 `Last-Event-ID: <lastEventId>`，无缝续写气泡且不重复拼接旧字。

### 4. 40 题三维度自动化评测集（ADR-M3-4）
- 评测数据集位于 `app/test/eval/m3_eval_dataset.json`（40 题：20 路由 + 10 隐私对抗 + 10 离线 RAG）；
- 配套 Dart 评测运行器（`app/tool/run_m3_eval.dart` + 自动化断言单测 `app/test/m3_eval_test.dart`），一键输出 `docs/milestones/M3-端云路由与离线RAG/EVAL_REPORT.md` 真实指标报告。
