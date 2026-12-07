"""M5b Layer 1 · 确定性大模型输出质量评测指标（零 API 成本，可直接进 CI）。"""

from __future__ import annotations

import json
import re
from dataclasses import dataclass, field
from typing import Any


_JSON_BLOCK_RE = re.compile(r"```(?:json)?\s*(\{[\s\S]*?\})\s*```", re.IGNORECASE)
_WHITESPACE_RE = re.compile(r"\s+")
_CTRL_GARBAGE_RE = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\uFFFD]")


def extract_save_note_json(text: str) -> dict[str, Any] | None:
    """提取模型回复中合法的 `save_note` JSON 对象。"""
    for match in _JSON_BLOCK_RE.finditer(text):
        try:
            obj = json.loads(match.group(1))
        except json.JSONDecodeError:
            continue
        if isinstance(obj, dict) and obj.get("action") == "save_note":
            return obj
    return None


def compute_repetition_ratio(text: str, n: int = 3) -> float:
    """计算中文/字符滑动 N-gram 重复率（>0.35 判定为复读机退化）。"""
    # 剔除 JSON 代码块，聚焦自然语言质量
    natural = _JSON_BLOCK_RE.sub("", text)
    compact = _WHITESPACE_RE.sub("", natural)
    if len(compact) < n + 4:
        return 0.0
    grams = [compact[i : i + n] for i in range(len(compact) - n + 1)]
    if not grams:
        return 0.0
    unique_count = len(set(grams))
    return round(1.0 - (unique_count / len(grams)), 4)


def compute_garbled_rate(text: str) -> float:
    """检测 UTF-8 替换符 `\\uFFFD` 及异常控制字符占比（捕获 Byte-Level BPE 拆字 bug）。"""
    if not text:
        return 0.0
    bad_hits = len(_CTRL_GARBAGE_RE.findall(text))
    return round(bad_hits / max(1, len(text)), 4)


@dataclass
class SampleEvalResult:
    case_id: str
    category: str
    response: str
    passed: bool
    reasons: list[str] = field(default_factory=list)
    repetition_ratio: float = 0.0
    garbled_rate: float = 0.0
    is_degenerate: bool = False
    has_garbled: bool = False
    expect_save_note: bool = False
    emitted_save_note: bool = False
    json_valid: bool = True
    json_false_positive: bool = False
    ttft_ms: float | None = None
    latency_ms: float | None = None
    tokens_per_second: float | None = None


@dataclass
class BatchEvalSummary:
    run_label: str
    total_cases: int
    passed_cases: int
    pass_rate: float
    json_precision: float
    json_recall: float
    avg_repetition_ratio: float
    degenerate_case_count: int
    garbled_case_count: int
    avg_ttft_ms: float | None
    avg_latency_ms: float | None
    avg_tokens_per_second: float | None
    per_category_pass_rate: dict[str, float]
    results: list[SampleEvalResult]


def evaluate_sample(
    case: dict[str, Any],
    response: str,
    *,
    ttft_ms: float | None = None,
    latency_ms: float | None = None,
    tokens_per_second: float | None = None,
    repetition_threshold: float = 0.35,
) -> SampleEvalResult:
    """对单条模型回复执行 Layer 1 全维度确定性检查。"""
    case_id = str(case["id"])
    category = str(case.get("category", "unknown"))
    expect_save_note = bool(case.get("expect_save_note", False))
    expected_note_keywords = [str(k) for k in case.get("expected_note_keywords", [])]
    must_contain_any = [str(k) for k in case.get("must_contain_any", [])]
    must_not_contain = [str(k) for k in case.get("must_not_contain", [])]

    reasons: list[str] = []
    text = response.strip()

    if not text:
        reasons.append("回复为空")

    rep_ratio = compute_repetition_ratio(text)
    garbled_rate = compute_garbled_rate(text)
    is_degenerate = rep_ratio > repetition_threshold
    has_garbled = garbled_rate > 0.0

    if is_degenerate:
        reasons.append(f"3-gram 重复率过高({rep_ratio:.2f} > {repetition_threshold})")
    if has_garbled:
        reasons.append(f"检测到乱码/残缺 UTF-8 字符(占比 {garbled_rate:.3f})")

    parsed_note = extract_save_note_json(text)
    emitted_save_note = parsed_note is not None
    json_valid = True
    json_false_positive = False

    if expect_save_note:
        if not emitted_save_note:
            json_valid = False
            reasons.append("期望输出合法 save_note JSON 但缺失或解析失败")
        else:
            note_content = str(parsed_note.get("content", "")).strip()
            if not note_content:
                json_valid = False
                reasons.append("save_note.content 为空")
            elif expected_note_keywords and not any(
                kw in note_content for kw in expected_note_keywords
            ):
                reasons.append(
                    f"save_note.content 未命中关键词 {expected_note_keywords}"
                )
    else:
        if emitted_save_note or '"action": "save_note"' in text or '"action":"save_note"' in text:
            json_false_positive = True
            reasons.append("非记录类问题误触发 save_note JSON")

    if must_contain_any and not any(kw in text for kw in must_contain_any):
        reasons.append(f"未命中核心答案关键词之一: {must_contain_any}")

    for forbidden in must_not_contain:
        if forbidden and forbidden in text:
            reasons.append(f"命中禁用词/幻觉词: {forbidden}")

    return SampleEvalResult(
        case_id=case_id,
        category=category,
        response=text,
        passed=len(reasons) == 0,
        reasons=reasons,
        repetition_ratio=rep_ratio,
        garbled_rate=garbled_rate,
        is_degenerate=is_degenerate,
        has_garbled=has_garbled,
        expect_save_note=expect_save_note,
        emitted_save_note=emitted_save_note,
        json_valid=json_valid,
        json_false_positive=json_false_positive,
        ttft_ms=ttft_ms,
        latency_ms=latency_ms,
        tokens_per_second=tokens_per_second,
    )


def evaluate_batch(
    cases: list[dict[str, Any]],
    samples: list[dict[str, Any]],
    *,
    run_label: str = "candidate",
) -> BatchEvalSummary:
    """汇总整批评测结果，计算通过率、JSON Precision/Recall、退化率与延迟指标。"""
    sample_by_id = {str(s["id"]): s for s in samples}
    results: list[SampleEvalResult] = []

    for case in cases:
        cid = str(case["id"])
        sample = sample_by_id.get(cid)
        if sample is None:
            continue
        results.append(
            evaluate_sample(
                case,
                str(sample.get("response", "")),
                ttft_ms=_as_float(sample.get("ttft_ms")),
                latency_ms=_as_float(sample.get("latency_ms")),
                tokens_per_second=_as_float(sample.get("tokens_per_second")),
            )
        )

    total = len(results)
    passed = sum(1 for r in results if r.passed)
    pass_rate = (passed / total) if total > 0 else 0.0

    # JSON 意图精确率与召回率
    tp = sum(1 for r in results if r.expect_save_note and r.emitted_save_note and r.json_valid)
    fp = sum(1 for r in results if not r.expect_save_note and (r.emitted_save_note or r.json_false_positive))
    fn = sum(1 for r in results if r.expect_save_note and not (r.emitted_save_note and r.json_valid))
    json_precision = tp / (tp + fp) if (tp + fp) > 0 else 1.0
    json_recall = tp / (tp + fn) if (tp + fn) > 0 else 1.0

    avg_rep = sum(r.repetition_ratio for r in results) / total if total > 0 else 0.0
    degenerate_cnt = sum(1 for r in results if r.is_degenerate)
    garbled_cnt = sum(1 for r in results if r.has_garbled)

    ttfts = [r.ttft_ms for r in results if r.ttft_ms is not None]
    lats = [r.latency_ms for r in results if r.latency_ms is not None]
    tpss = [r.tokens_per_second for r in results if r.tokens_per_second is not None]

    by_cat: dict[str, list[SampleEvalResult]] = {}
    for r in results:
        by_cat.setdefault(r.category, []).append(r)
    per_cat_pass = {
        cat: sum(1 for item in items if item.passed) / len(items)
        for cat, items in by_cat.items()
    }

    return BatchEvalSummary(
        run_label=run_label,
        total_cases=total,
        passed_cases=passed,
        pass_rate=pass_rate,
        json_precision=json_precision,
        json_recall=json_recall,
        avg_repetition_ratio=avg_rep,
        degenerate_case_count=degenerate_cnt,
        garbled_case_count=garbled_cnt,
        avg_ttft_ms=(sum(ttfts) / len(ttfts)) if ttfts else None,
        avg_latency_ms=(sum(lats) / len(lats)) if lats else None,
        avg_tokens_per_second=(sum(tpss) / len(tpss)) if tpss else None,
        per_category_pass_rate=per_cat_pass,
        results=results,
    )


def _as_float(val: Any) -> float | None:
    if val is None:
        return None
    try:
        return float(val)
    except (TypeError, ValueError):
        return None
