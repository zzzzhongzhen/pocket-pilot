"""M5b Layer 2 · LLM-as-a-Judge 4 维度 1–5 分制语义质量裁判。"""

from __future__ import annotations

import json
import re
from dataclasses import dataclass
from typing import Any, Callable


_JUDGE_RUBRIC_PROMPT = """你是严格、客观的中文 AI 助手输出质量评审官。
请根据以下【用户输入】【多轮历史】【本地召回记忆】【参考要点】和【待评测模型回复】，从 4 个维度给出 1–5 分整数评分，并严格只返回一个 JSON 对象：
{
  "relevance": 1-5,      // 相关性：是否准确理解并直接回应用户问题
  "faithfulness": 1-5,   // 忠实度：是否严格遵循给定记忆与事实，无编造幻觉
  "actionability": 1-5,  // 可执行性：建议/记录格式是否清晰、具体、可落地
  "conciseness": 1-5,    // 简洁度：表达是否精炼自然、无复读或废话
  "rationale": "一句简洁中文评语，指出亮点或扣分原因"
}
评分基准：5=近乎完美，4=良好有小瑕疵，3=基本可用但不够精准，2=明显偏差/啰嗦/漏关键点，1=严重错误/幻觉/乱码。
"""


@dataclass
class JudgeResult:
    case_id: str
    relevance: int
    faithfulness: int
    actionability: int
    conciseness: int
    rationale: str

    @property
    def average_score(self) -> float:
        return (
            self.relevance
            + self.faithfulness
            + self.actionability
            + self.conciseness
        ) / 4.0


def _extract_json(raw: str) -> dict[str, Any] | None:
    fenced = re.search(r"```(?:json)?\s*(\{[\s\S]*?\})\s*```", raw, re.IGNORECASE)
    candidate = fenced.group(1) if fenced else None
    if candidate is None:
        start = raw.find("{")
        end = raw.rfind("}")
        if start >= 0 and end > start:
            candidate = raw[start : end + 1]
    if not candidate:
        return None
    try:
        parsed = json.loads(candidate)
        return parsed if isinstance(parsed, dict) else None
    except json.JSONDecodeError:
        return None


def _clamp_score(val: Any) -> int:
    try:
        return max(1, min(5, int(round(float(val)))))
    except (TypeError, ValueError):
        return 3


class LlmJudge:
    """支持注入自定义调用器（单测零网）或默认复用 backend/.env 的云端大模型。"""

    def __init__(self, caller: Callable[[str], str] | None = None) -> None:
        self._caller = caller

    def _default_call(self, prompt: str) -> str:
        from langchain_core.messages import HumanMessage, SystemMessage
        from app.agent.graph import get_llm

        llm = get_llm()
        msg = llm.invoke(
            [
                SystemMessage(content=_JUDGE_RUBRIC_PROMPT),
                HumanMessage(content=prompt),
            ]
        )
        return msg.content if isinstance(msg.content, str) else str(msg.content)

    def score_case(self, case: dict[str, Any], response: str) -> JudgeResult:
        history_text = (
            "\n".join(
                f"{t.get('role')}: {t.get('content')}" for t in case.get("history", [])
            )
            or "（无）"
        )
        memory_text = (
            "\n".join(f"- {m}" for m in case.get("memory_context", [])) or "（无）"
        )
        user_prompt = (
            f"【评测编号】{case['id']} ({case.get('category', '')})\n"
            f"【多轮历史】\n{history_text}\n"
            f"【本地召回记忆】\n{memory_text}\n"
            f"【用户输入】{case['query']}\n"
            f"【参考要点】{case.get('reference_answer', '简洁准确回答')}\n"
            f"【待评测模型回复】\n{response}\n"
        )

        caller = self._caller or self._default_call
        raw = caller(user_prompt)
        parsed = _extract_json(raw) or {}
        return JudgeResult(
            case_id=str(case["id"]),
            relevance=_clamp_score(parsed.get("relevance")),
            faithfulness=_clamp_score(parsed.get("faithfulness")),
            actionability=_clamp_score(parsed.get("actionability")),
            conciseness=_clamp_score(parsed.get("conciseness")),
            rationale=str(parsed.get("rationale", "裁判模型未返回详细理由")).strip(),
        )

    def score_batch(
        self,
        cases: list[dict[str, Any]],
        samples: list[dict[str, Any]],
    ) -> list[JudgeResult]:
        sample_by_id = {str(s["id"]): s for s in samples}
        results: list[JudgeResult] = []
        for case in cases:
            cid = str(case["id"])
            if cid not in sample_by_id:
                continue
            results.append(
                self.score_case(case, str(sample_by_id[cid].get("response", "")))
            )
        return results
