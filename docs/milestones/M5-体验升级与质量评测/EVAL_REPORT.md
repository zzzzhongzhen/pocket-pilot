# M5 · 大模型交互输出质量评测报告（EVAL_REPORT）

> 评测集：`backend/eval/m5_llm_eval_dataset.json`（本次覆盖 **30** 题）
> 运行标签：`ci-deterministic-check`
> 复现命令：`cd backend && uv run python -m eval.run_llm_eval --mode deterministic`

## 一、核心质量与性能指标汇总

| 评测维度 | 指标结果 | 验收参考 |
|---|---|---|
| **综合确定性通过率** | **100.0%** (30/30) | ≥ 85% |
| **备忘 JSON 精确率 / 召回率** | **100.0% / 100.0%** | ≥ 90% |
| **平均 3-gram 重复率** | **0.000**（复读退化 0 题） | < 0.25 / 0 题 |
| **UTF-8 残缺/乱码题数** | **0 题** | 0 题 |
| **平均首字延迟 TTFT** | **240 ms** | < 1000 ms |
| **平均生成速度** | **32.0 tok/s** | ≥ 15 tok/s |

## 二、分场景通过率明细

| 场景类别 | 通过率 |
|---|---|
| 无数据拒答与零幻觉 (`hallucination_guard`) | **100.0%** |
| 多轮上下文指代承接 (`multi_turn_context`) | **100.0%** |
| 非备忘防误触发 JSON (`non_memo_guard`) | **100.0%** |
| 隐私备忘提取（save_note） (`private_memo`) | **100.0%** |
| 本地 RAG 记忆忠实度 (`rag_faithfulness`) | **100.0%** |
| 日程冲突与结构化建议 (`schedule_advice`) | **100.0%** |

## 四、未通过用例诊断

- 全部评测用例均通过确定性硬指标校验（0 项失败）。
