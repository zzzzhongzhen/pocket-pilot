"""M5b · 大模型交互输出质量评测命令行入口。

用法示例：
1. CI 零成本确定性模式（内置对照基线演示 + 验证流水线）：
   cd backend && uv run python -m eval.run_llm_eval --mode deterministic
2. 评测 App 导出的端侧真机 JSON 样本（可选叠加 LLM-as-a-Judge 与 Baseline 对比）：
   cd backend && uv run python -m eval.run_llm_eval --mode samples --input-json path/to/samples.json --use-judge
3. 直接调用当前云端模型跑 30 题全量评测：
   cd backend && uv run python -m eval.run_llm_eval --mode cloud --use-judge
"""

from __future__ import annotations

import argparse
import json
import os
import time
from pathlib import Path
from typing import Any

from dotenv import load_dotenv

from eval.judge import JudgeResult, LlmJudge
from eval.metrics import BatchEvalSummary, evaluate_batch


DEFAULT_DATASET = Path(__file__).resolve().parent / "m5_llm_eval_dataset.json"
DEFAULT_REPORT = (
    Path(__file__).resolve().parent.parent.parent
    / "docs"
    / "milestones"
    / "M5-体验升级与质量评测"
    / "EVAL_REPORT.md"
)


def load_dataset(path: Path = DEFAULT_DATASET) -> list[dict[str, Any]]:
    raw = json.loads(path.read_text(encoding="utf-8"))
    cases = raw.get("cases", [])
    if not isinstance(cases, list):
        raise ValueError("评测集 JSON 缺少 cases 数组")
    return cases


def _fmt_pct(value: float) -> str:
    return f"{value * 100:.1f}%"


def _fmt_opt(value: float | None, unit: str = "", digits: int = 1) -> str:
    if value is None:
        return "—"
    return f"{value:.{digits}f}{unit}"


def render_eval_report(
    summary: BatchEvalSummary,
    *,
    baseline: BatchEvalSummary | None = None,
    judge_results: list[JudgeResult] | None = None,
) -> str:
    """渲染标准 Markdown 评测报告（支持 Baseline vs Candidate A/B 对比 + LLM-as-a-Judge）。"""
    lines: list[str] = [
        "# M5 · 大模型交互输出质量评测报告（EVAL_REPORT）",
        "",
        f"> 评测集：`backend/eval/m5_llm_eval_dataset.json`（本次覆盖 **{summary.total_cases}** 题）",
        f"> 运行标签：`{summary.run_label}`"
        + (f"（对比基线：`{baseline.run_label}`）" if baseline else ""),
        "> 复现命令：`cd backend && uv run python -m eval.run_llm_eval --mode deterministic`",
        "",
        "## 一、核心质量与性能指标汇总",
        "",
    ]

    if baseline is not None:
        lines.extend(
            [
                f"| 评测维度 | 基线 `{baseline.run_label}` | 本次 `{summary.run_label}` | 变化 |",
                "|---|---|---|---|",
                f"| **综合确定性通过率** | {_fmt_pct(baseline.pass_rate)} ({baseline.passed_cases}/{baseline.total_cases}) | **{_fmt_pct(summary.pass_rate)}** ({summary.passed_cases}/{summary.total_cases}) | {(summary.pass_rate - baseline.pass_rate) * 100:+.1f} pp |",
                f"| **备忘 JSON 精确率 / 召回率** | {_fmt_pct(baseline.json_precision)} / {_fmt_pct(baseline.json_recall)} | **{_fmt_pct(summary.json_precision)} / {_fmt_pct(summary.json_recall)}** | — |",
                f"| **平均 3-gram 重复率（越低越好）** | {baseline.avg_repetition_ratio:.3f} (退化 {baseline.degenerate_case_count} 题) | **{summary.avg_repetition_ratio:.3f}** (退化 {summary.degenerate_case_count} 题) | {summary.avg_repetition_ratio - baseline.avg_repetition_ratio:+.3f} |",
                f"| **UTF-8 残缺/乱码题数** | {baseline.garbled_case_count} 题 | **{summary.garbled_case_count} 题** | {summary.garbled_case_count - baseline.garbled_case_count:+d} |",
                f"| **平均首字延迟 TTFT** | {_fmt_opt(baseline.avg_ttft_ms, ' ms', 0)} | **{_fmt_opt(summary.avg_ttft_ms, ' ms', 0)}** | — |",
                f"| **平均生成速度** | {_fmt_opt(baseline.avg_tokens_per_second, ' tok/s')} | **{_fmt_opt(summary.avg_tokens_per_second, ' tok/s')}** | — |",
            ]
        )
    else:
        lines.extend(
            [
                "| 评测维度 | 指标结果 | 验收参考 |",
                "|---|---|---|",
                f"| **综合确定性通过率** | **{_fmt_pct(summary.pass_rate)}** ({summary.passed_cases}/{summary.total_cases}) | ≥ 85% |",
                f"| **备忘 JSON 精确率 / 召回率** | **{_fmt_pct(summary.json_precision)} / {_fmt_pct(summary.json_recall)}** | ≥ 90% |",
                f"| **平均 3-gram 重复率** | **{summary.avg_repetition_ratio:.3f}**（复读退化 {summary.degenerate_case_count} 题） | < 0.25 / 0 题 |",
                f"| **UTF-8 残缺/乱码题数** | **{summary.garbled_case_count} 题** | 0 题 |",
                f"| **平均首字延迟 TTFT** | **{_fmt_opt(summary.avg_ttft_ms, ' ms', 0)}** | < 1000 ms |",
                f"| **平均生成速度** | **{_fmt_opt(summary.avg_tokens_per_second, ' tok/s')}** | ≥ 15 tok/s |",
            ]
        )

    lines.extend(["", "## 二、分场景通过率明细", "", "| 场景类别 | 通过率 |", "|---|---|"])
    cat_labels = {
        "private_memo": "隐私备忘提取（save_note）",
        "non_memo_guard": "非备忘防误触发 JSON",
        "rag_faithfulness": "本地 RAG 记忆忠实度",
        "multi_turn_context": "多轮上下文指代承接",
        "schedule_advice": "日程冲突与结构化建议",
        "hallucination_guard": "无数据拒答与零幻觉",
    }
    for cat, rate in sorted(summary.per_category_pass_rate.items()):
        lines.append(f"| {cat_labels.get(cat, cat)} (`{cat}`) | **{_fmt_pct(rate)}** |")

    if judge_results:
        avg_rel = sum(j.relevance for j in judge_results) / len(judge_results)
        avg_fai = sum(j.faithfulness for j in judge_results) / len(judge_results)
        avg_act = sum(j.actionability for j in judge_results) / len(judge_results)
        avg_con = sum(j.conciseness for j in judge_results) / len(judge_results)
        avg_all = sum(j.average_score for j in judge_results) / len(judge_results)
        lines.extend(
            [
                "",
                "## 三、LLM-as-a-Judge 语义质量评分（1–5 分制）",
                "",
                "| 维度 | 平均分 |",
                "|---|---|",
                f"| 相关性（Relevance） | **{avg_rel:.2f} / 5.00** |",
                f"| 忠实度（Faithfulness） | **{avg_fai:.2f} / 5.00** |",
                f"| 可执行性（Actionability） | **{avg_act:.2f} / 5.00** |",
                f"| 简洁度（Conciseness） | **{avg_con:.2f} / 5.00** |",
                f"| **综合均分** | **{avg_all:.2f} / 5.00** |",
            ]
        )

    failures = [r for r in summary.results if not r.passed]
    lines.extend(["", "## 四、未通过用例诊断", ""])
    if not failures:
        lines.append("- 全部评测用例均通过确定性硬指标校验（0 项失败）。")
    else:
        for item in failures:
            lines.append(
                f"- `{item.case_id}` (`{item.category}`)：{'；'.join(item.reasons)}"
            )
    lines.append("")
    return "\n".join(lines)


def _run_cloud_samples(cases: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """调用当前后端配置的大模型对评测集逐题推理（用于实测云端交互质量）。"""
    from langchain_core.messages import AIMessage, HumanMessage, SystemMessage
    from app.agent.graph import get_llm

    llm = get_llm()
    sys_prompt = (
        "你是 PocketPilot 智能私人管家，回答简洁自然、严格依据给定记忆不编造。"
        "仅当用户明确要求记下/记录/备忘私人信息时，才在回复末尾附带："
        '```json\n{"action": "save_note", "content": "...", "tags": ["..."]}\n```'
    )
    samples: list[dict[str, Any]] = []
    for case in cases:
        mem_list = case.get("memory_context", [])
        mem_block = (
            "\n本地召回记忆：\n" + "\n".join(f"- {m}" for m in mem_list)
            if mem_list
            else ""
        )
        msgs: list[Any] = [SystemMessage(content=sys_prompt + mem_block)]
        for turn in case.get("history", []):
            if turn.get("role") == "user":
                msgs.append(HumanMessage(content=str(turn.get("content", ""))))
            else:
                msgs.append(AIMessage(content=str(turn.get("content", ""))))
        msgs.append(HumanMessage(content=str(case["query"])))

        t0 = time.perf_counter()
        out = llm.invoke(msgs)
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        text = out.content if isinstance(out.content, str) else str(out.content)
        samples.append(
            {
                "id": case["id"],
                "response": text,
                "latency_ms": round(elapsed_ms, 1),
            }
        )
    return samples


def _build_synthetic_ci_samples(cases: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """CI 零成本模式：构造一套符合参考契约的离线验证样本用于管道自检。"""
    samples: list[dict[str, Any]] = []
    for case in cases:
        kws = case.get("must_contain_any", [])
        note_kws = case.get("expected_note_keywords", [])
        lead = kws[0] if kws else "已确认"
        if case.get("expect_save_note"):
            note_content = " ".join(note_kws) if note_kws else case["query"]
            resp = (
                f"好的，已为你{lead}相关内容。\n"
                f'```json\n{{"action":"save_note","content":"{note_content}","tags":["备忘"]}}\n```'
            )
        else:
            resp = f"已根据当前信息为你说明：{lead}，请放心参考。"
        samples.append(
            {
                "id": case["id"],
                "response": resp,
                "ttft_ms": 240.0,
                "latency_ms": 920.0,
                "tokens_per_second": 32.0,
            }
        )
    return samples


def main() -> None:
    load_dotenv()
    parser = argparse.ArgumentParser(description="PocketPilot M5b 大模型输出质量评测工具")
    parser.add_argument(
        "--mode",
        choices=["deterministic", "samples", "cloud"],
        default="deterministic",
        help="评测模式：deterministic(零成本CI自检) / samples(评测端侧导出JSON) / cloud(实测云端模型)",
    )
    parser.add_argument("--dataset", type=Path, default=DEFAULT_DATASET)
    parser.add_argument("--input-json", type=Path, default=None)
    parser.add_argument("--baseline-json", type=Path, default=None)
    parser.add_argument("--use-judge", action="store_true")
    parser.add_argument("--output", type=Path, default=DEFAULT_REPORT)
    args = parser.parse_args()

    cases = load_dataset(args.dataset)
    run_label = args.mode

    if args.mode == "samples":
        if args.input_json is None:
            raise SystemExit("--mode samples 必须指定 --input-json")
        payload = json.loads(args.input_json.read_text(encoding="utf-8"))
        run_label = str(payload.get("run_label", args.input_json.stem))
        samples = list(payload.get("samples", []))
    elif args.mode == "cloud":
        run_label = f"cloud-{os.getenv('OPENAI_MODEL', 'default')}"
        samples = _run_cloud_samples(cases)
    else:
        run_label = "ci-deterministic-check"
        samples = _build_synthetic_ci_samples(cases)

    summary = evaluate_batch(cases, samples, run_label=run_label)

    baseline_summary: BatchEvalSummary | None = None
    if args.baseline_json is not None:
        base_payload = json.loads(args.baseline_json.read_text(encoding="utf-8"))
        baseline_summary = evaluate_batch(
            cases,
            list(base_payload.get("samples", [])),
            run_label=str(base_payload.get("run_label", args.baseline_json.stem)),
        )

    judge_results: list[JudgeResult] | None = None
    if args.use_judge:
        if not os.getenv("OPENAI_API_KEY"):
            print("⚠️ 未检测到 OPENAI_API_KEY，自动跳过 LLM-as-a-Judge 评分。")
        else:
            judge = LlmJudge()
            judge_results = judge.score_batch(cases, samples)

    report = render_eval_report(
        summary,
        baseline=baseline_summary,
        judge_results=judge_results,
    )
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(report, encoding="utf-8")
    print(report)


if __name__ == "__main__":
    main()
