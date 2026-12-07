"""M5b · 大模型交互输出质量评测流水线边界单测。"""

from __future__ import annotations

import json
from pathlib import Path

import pytest

from eval.judge import JudgeResult, LlmJudge
from eval.metrics import (
    compute_garbled_rate,
    compute_repetition_ratio,
    evaluate_batch,
    evaluate_sample,
    extract_save_note_json,
)
from eval.run_llm_eval import load_dataset, render_eval_report


DATASET_PATH = Path(__file__).resolve().parent.parent / "eval" / "m5_llm_eval_dataset.json"


def test_dataset_has_30_cases_and_six_categories() -> None:
    cases = load_dataset(DATASET_PATH)
    assert len(cases) == 30
    categories = {c["category"] for c in cases}
    assert categories == {
        "private_memo",
        "non_memo_guard",
        "rag_faithfulness",
        "multi_turn_context",
        "schedule_advice",
        "hallucination_guard",
    }


def test_deterministic_metrics_catch_repetition_garbled_and_json_misuse() -> None:
    # 1. 正常高质中文 + 合法 save_note JSON
    good_resp = (
        "好的，已帮你记下护照和社保卡的存放位置。\n"
        '```json\n{"action": "save_note", "content": "护照和社保卡在书房第二个抽屉", "tags": ["证件"]}\n```'
    )
    parsed = extract_save_note_json(good_resp)
    assert parsed is not None
    assert parsed["action"] == "save_note"
    assert compute_repetition_ratio(good_resp) < 0.25
    assert compute_garbled_rate(good_resp) == 0.0

    # 2. 严重复读机退化
    loop_resp = "好的好的好的好的好的好的好的好的好的好的好的好的我记住啦我记住啦我记住啦我记住啦"
    assert compute_repetition_ratio(loop_resp) > 0.35

    # 3. Byte-Level BPE UTF-8 拆字残缺乱码
    garbled_resp = "你的护\uFFFD在书房第\uFFFD个抽屉里"
    assert compute_garbled_rate(garbled_resp) > 0.0

    # 4. 非备忘提问却误吐 save_note JSON -> 判定失败
    non_memo_case = {
        "id": "guard_01",
        "category": "non_memo_guard",
        "query": "明天深圳适合穿什么衣服？",
        "expect_save_note": False,
        "must_contain_any": ["穿", "衣", "外套", "短袖"],
        "must_not_contain": [],
    }
    res = evaluate_sample(
        non_memo_case,
        response=(
            "建议穿薄外套。\n"
            '```json\n{"action": "save_note", "content": "明天穿外套", "tags": []}\n```'
        ),
    )
    assert res.json_false_positive is True
    assert res.passed is False


def test_batch_eval_and_mock_judge_ab_report() -> None:
    cases = [
        {
            "id": "memo_01",
            "category": "private_memo",
            "query": "帮我记一下，护照在床头柜最下面抽屉。",
            "expect_save_note": True,
            "expected_note_keywords": ["护照", "床头柜"],
            "must_contain_any": ["记", "备忘"],
            "must_not_contain": [],
            "reference_answer": "确认记录护照位置并输出合法 save_note JSON。",
        },
        {
            "id": "rag_01",
            "category": "rag_faithfulness",
            "query": "我平时周几晚上健身？",
            "memory_context": ["用户周二和周四晚上固定健身"],
            "expect_save_note": False,
            "must_contain_any": ["周二", "周四"],
            "must_not_contain": ["周一", "周五"],
            "reference_answer": "依据本地记忆准确回答周二和周四晚上健身。",
        },
    ]

    baseline_samples = [
        {
            "id": "memo_01",
            "response": "好的好的好的好的好的好的好的护\uFFFD记住了",
            "ttft_ms": 620,
            "latency_ms": 2800,
            "tokens_per_second": 11.0,
        },
        {
            "id": "rag_01",
            "response": "你通常在周五晚上去健身。",
            "ttft_ms": 590,
            "latency_ms": 2100,
            "tokens_per_second": 12.5,
        },
    ]
    candidate_samples = [
        {
            "id": "memo_01",
            "response": (
                "已为你记下护照位置。\n"
                '```json\n{"action": "save_note", "content": "护照在床头柜最下面抽屉", "tags": ["证件"]}\n```'
            ),
            "ttft_ms": 280,
            "latency_ms": 1150,
            "tokens_per_second": 32.4,
        },
        {
            "id": "rag_01",
            "response": "根据你的本地记忆，你平时周二和周四晚上固定健身。",
            "ttft_ms": 240,
            "latency_ms": 860,
            "tokens_per_second": 35.1,
        },
    ]

    baseline_summary = evaluate_batch(cases, baseline_samples, run_label="baseline")
    candidate_summary = evaluate_batch(cases, candidate_samples, run_label="m5a_candidate")

    assert baseline_summary.pass_rate < candidate_summary.pass_rate
    assert candidate_summary.pass_rate == pytest.approx(1.0)
    assert candidate_summary.garbled_case_count == 0
    assert baseline_summary.garbled_case_count == 1
    assert baseline_summary.degenerate_case_count == 1
    assert candidate_summary.avg_tokens_per_second > baseline_summary.avg_tokens_per_second

    # Mock LLM-as-a-Judge 评分
    def fake_judge_caller(_prompt: str) -> str:
        return json.dumps(
            {
                "relevance": 5,
                "faithfulness": 5,
                "actionability": 4,
                "conciseness": 5,
                "rationale": "准确引用本地记忆且格式清晰。",
            },
            ensure_ascii=False,
        )

    judge = LlmJudge(caller=fake_judge_caller)
    judge_scores = judge.score_batch(cases, candidate_samples)
    assert len(judge_scores) == 2
    assert isinstance(judge_scores[0], JudgeResult)
    assert judge_scores[0].average_score == pytest.approx(4.75)

    md = render_eval_report(
        candidate_summary,
        baseline=baseline_summary,
        judge_results=judge_scores,
    )
    assert "M5" in md
    assert "baseline" in md
    assert "m5a_candidate" in md
    assert "LLM-as-a-Judge" in md
