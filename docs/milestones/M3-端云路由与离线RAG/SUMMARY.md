# M3 · 端云智能路由、离线 RAG 与弱网续传 — 阶段复盘与架构总结（SUMMARY）

> 对应文档：[PRD.md](./PRD.md) ｜ [SPEC.md](./SPEC.md) ｜ [API.md](./API.md) ｜ [EVAL_REPORT.md](./EVAL_REPORT.md)
> 阶段状态：**已完成、通过独立 Code Review 修复与四层验证**（2026-12-06）

---

## 一、M3 四项核心决策（ADR）与交付物

| 编号 | 决策主题 | 最终落地方案 | 关键文件 |
|---|---|---|---|
| **ADR-M3-1** | 端云智能路由 | L1 零延迟硬规则闸门（隐私/离线/实时）+ L2 复杂度与置信度打分器 + 气泡透明路由理由徽章 | [hybrid_router.dart](../../../app/lib/services/hybrid_router.dart), [hybrid_router_engine.dart](../../../app/lib/services/hybrid_router_engine.dart) |
| **ADR-M3-2** | 离线混合 RAG & 长期记忆 | BM25 词法（停用词过滤）+ 256 维本地向量余弦 + RRF 融合重排；SQLite v2 原子 upsert + 双 Tab 可编辑记忆面板 | [offline_hybrid_rag.dart](../../../app/lib/services/offline_hybrid_rag.dart), [local_memory_store.dart](../../../app/lib/storage/local_memory_store.dart), [notes_page.dart](../../../app/lib/pages/notes_page.dart) |
| **ADR-M3-3** | 弱网/切后台恢复 | 后端 `RunEventStore` 5 分钟缓存 + `GET /api/v1/runs/{id}/events`（`Last-Event-ID`）+ `POST /cancel`；前端断流自动退避续传 + 0ms 立即停止 | [run_store.py](../../../backend/app/api/run_store.py), [api/chat.py](../../../backend/app/api/chat.py), [sse_chat_client.dart](../../../app/lib/services/sse_chat_client.dart) |
| **ADR-M3-4** | 自动化评测体系 | 40 题三维度 JSON 评测集（20 路由 + 10 隐私对抗 + 10 离线 RAG）+ 一键脚本生成 Markdown 量化报告 | [m3_eval_dataset.json](../../../app/test/eval/m3_eval_dataset.json), [run_m3_eval.dart](../../../app/tool/run_m3_eval.dart) |

---

## 二、M3 独立 Code Review 挖出的 3 个 P0 级真实工程隐患（面试高频素材）

1. **隐私红线双源漂移导致隐私逃逸（P0）**
   - **隐患**：路由器与记忆抽取器各维护了一套隐私正则，导致含“别发云端”的住址被路由锁在本地，却被记忆抽取器标成 `isPrivate = false` 落库，下一轮云端请求时发生泄漏。
   - **根治**：统一收敛到单一权威函数 `HybridRouter.isPrivacySensitive()`，路由层透传 `forcePrivate`，并在 SQLite `ON CONFLICT` 中用 `MAX(old, new)` 保证隐私级别单调不降级。
2. **Checkpointer 历史污染与已删记忆残留（P0）**
   - **隐患**：早期把 `[用户长期偏好参考]` 直接拼进了 `HumanMessage` 写入 LangGraph `checkpoints.db`，导致每轮 token 膨胀，且用户删除/修改记忆后旧偏好仍永久残留在历史里。
   - **根治**：`HumanMessage` 保持用户原文纯净，`memory_context` 只临时拼入 `chat_node` 的 `SystemMessage`（不入库），删改记忆即时生效。
3. **Flutter Dialog 退场动画期间 `TextEditingController` 崩溃（P0）**
   - **隐患**：在 `await showDialog()` 后同步调用 `controller.dispose()`，弹窗 ~150ms 淡出动画未结束时 `TextField` 仍挂载，抛 `used after being disposed`。
   - **根治**：将 3 个弹窗封装为独立 `StatefulWidget` 并在各自 `State.dispose()` 释放 Controller，补齐 Widget 回归测试与 `if (!mounted) return;`。

---

## 三、M3 四层验收汇总
- **后端自动化测试**：`cd backend && uv run pytest -v` → **12/12 passed**
- **前端静态分析与单测**：`cd app && flutter analyze && flutter test` → **0 issues，20/20 passed**
- **40 题量化评测结果**：路由 **100.0% (0.108 ms)**（评测驱动迭代修复首跑 `R13` 错题后由 95% 提至 100%）、隐私零泄漏 **100.0%**、离线 RAG Recall@3 **100.0% (MRR@3 = 1.000, 1.913 ms)**
- **真实集成验收**：真实 `uvicorn` 实测 `Last-Event-ID: 2` 从 `id: 3` 无损补发至 `id: 8(done)`；`flutter build ios --no-codesign` **31.6s 构建通过（33.8 MB）**。
