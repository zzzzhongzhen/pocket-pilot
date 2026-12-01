---
name: log-pitfall
description: >-
  Use this skill whenever a non-trivial bug, environment issue, streaming/SSE edge case,
  mobile memory issue, or architecture tradeoff is resolved in PocketPilot and should be
  documented in docs/踩坑与难点记录.md (and optionally synced to agent-learning interview notes).
---

# Log Pitfall & Technical Difficulty

Follow this procedure to preserve real engineering lessons cleanly.

## Steps

1. Read the end of `docs/踩坑与难点记录.md` to check existing entries and avoid duplication.
2. Append a new structured entry using the mandatory 4-part format:
   ```markdown
   ## [组件名] 简明坑标题

   **现象**：用户或日志看到的直接表现（附关键报错行）。
   **定位过程**：如何一步步缩小范围、验证假设。
   **根因**：底层机制为什么会导致这个现象。
   **解决与权衡**：最终修复方式，以及为什么选这个方案而非替代方案。
   **日期**：YYYY-MM-DD
   ```
3. Evaluate if the pitfall is a **general Agent / LLM engineering lesson** (e.g., SSE framing, client-side tool interrupt, hybrid routing, small-model structured output, mobile quantization memory).
   - If yes, ask the user whether to also append a concise 2-line summary to `/Users/zhongzhen/Desktop/agent-learning/面试速记-Agent工程.md` (Part F1).
4. Keep entries factual and concise; never paste API keys, tokens, or raw personal data.
