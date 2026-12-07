"""M4d+ 截图纯文本语义理解接口（严禁接收任何图片字节/URL，仅接收脱敏后 OCR 纯文本）。"""

import json
import logging
import re
from typing import Any, Literal

from fastapi import APIRouter, HTTPException
from langchain_core.messages import HumanMessage, SystemMessage
from pydantic import BaseModel, ConfigDict, Field

from app.agent.graph import get_llm


logger = logging.getLogger(__name__)
router = APIRouter(tags=["ocr"])


class BusySlotSummary(BaseModel):
    """脱敏忙碌时间段（严禁含日程标题）。"""

    model_config = ConfigDict(extra="forbid")

    start_iso: str
    end_iso: str


class OcrAnalyzeRequest(BaseModel):
    """严格禁止携带任何图片字段（extra='forbid' 物理杜绝原图入网）。"""

    model_config = ConfigDict(extra="forbid")

    ocr_text: str = Field(..., min_length=1, max_length=4000)
    now_iso: str = Field(..., min_length=10, max_length=64)
    memory_context: list[str] = Field(default_factory=list, max_length=10)
    busy_slots: list[BusySlotSummary] = Field(default_factory=list, max_length=30)


class MemoryCandidateOut(BaseModel):
    category: Literal["residence", "preference", "habit", "contact", "fact"] = "fact"
    content: str
    is_private: bool = False


class OcrAnalyzeResponse(BaseModel):
    intent: Literal["calendar_event", "private_note", "both"] = "calendar_event"
    title: str
    start_iso: str | None = None
    end_iso: str | None = None
    location: str = ""
    summary: str = ""
    advice: str = ""
    memory_candidates: list[MemoryCandidateOut] = Field(default_factory=list)


_OCR_SYSTEM_PROMPT = """你是 PocketPilot 的截图语义理解引擎。
用户提供了一段从手机截图离线 OCR 提取出的纯文本（可能夹杂顶部状态栏时间、信号、微信群名或无关聊天）。
请你深度理解这张截图真正的核心意图，严格只输出一个 JSON 对象，不要输出任何额外解释或 Markdown 之外的文字：
{
  "intent": "calendar_event" | "private_note" | "both",
  "title": "精准简洁的事件/备忘标题（绝不能用状态栏时间、5G、运营商或纯群名充数）",
  "start_iso": "YYYY-MM-DDTHH:MM:SS（基于给定的当前时间推算绝对时间；若确实无任何时间则为 null）",
  "end_iso": "YYYY-MM-DDTHH:MM:SS（未明确结束时间默认开始时间后 1 小时；无时间则为 null）",
  "location": "具体地点，无则为空字符串",
  "summary": "用一句简洁的中文概括这张截图的核心意思",
  "advice": "结合用户已有忙碌时段与长期偏好，给出 1-2 句实用的行前准备或时间协调建议",
  "memory_candidates": [
    {"category": "preference|habit|residence|contact|fact", "content": "值得长期记住的稳定个人事实或偏好（没有就返回空数组）", "is_private": false}
  ]
}
注意：
1. 忽略截图顶部的系统时钟（如 11:42）、电量、5G、微信导航栏。
2. 严禁编造截图中不存在的事项；memory_candidates 只抽取真正值得长期记住的偏好/习惯/关系，不要把一次性普通会议塞进长期记忆。
"""


def _extract_json_object(raw: str) -> dict[str, Any] | None:
    text = raw.strip()
    fenced = re.search(r"```(?:json)?\s*(\{[\s\S]*?\})\s*```", text, re.IGNORECASE)
    candidate = fenced.group(1) if fenced else None
    if candidate is None:
        start = text.find("{")
        end = text.rfind("}")
        if start >= 0 and end > start:
            candidate = text[start : end + 1]
    if not candidate:
        return None
    try:
        parsed = json.loads(candidate)
        return parsed if isinstance(parsed, dict) else None
    except json.JSONDecodeError:
        return None


@router.post("/ocr/analyze", response_model=OcrAnalyzeResponse)
async def analyze_ocr_text(req: OcrAnalyzeRequest) -> OcrAnalyzeResponse:
    """对手机端离线 OCR 后的脱敏纯文本进行大模型语义理解与写前建议生成。"""
    memory_block = (
        "\n".join(f"- {m}" for m in req.memory_context if m.strip())
        if req.memory_context
        else "无"
    )
    busy_block = (
        "\n".join(f"- {s.start_iso} ~ {s.end_iso}" for s in req.busy_slots)
        if req.busy_slots
        else "无"
    )
    user_prompt = (
        f"[当前手机本地时间] {req.now_iso}\n"
        f"[用户非敏感长期记忆]\n{memory_block}\n"
        f"[近期已占用忙碌时段（已脱敏）]\n{busy_block}\n\n"
        f"[离线 OCR 提取文本]\n{req.ocr_text}"
    )

    try:
        llm = get_llm()
        response = await llm.ainvoke(
            [
                SystemMessage(content=_OCR_SYSTEM_PROMPT),
                HumanMessage(content=user_prompt),
            ]
        )
        content = getattr(response, "content", "")
        text = content if isinstance(content, str) else str(content)
    except Exception as exc:
        logger.exception("OCR semantic analysis failed")
        raise HTTPException(
            status_code=503,
            detail="云端语义分析暂时不可用，已降级为本地规则解析。",
        ) from exc

    parsed = _extract_json_object(text)
    if parsed is None:
        raise HTTPException(
            status_code=502,
            detail="模型未能返回有效结构化 JSON。",
        )

    raw_memories = parsed.get("memory_candidates")
    candidates: list[MemoryCandidateOut] = []
    if isinstance(raw_memories, list):
        for item in raw_memories[:3]:
            if isinstance(item, dict) and str(item.get("content", "")).strip():
                cat = str(item.get("category", "fact"))
                if cat not in ("residence", "preference", "habit", "contact", "fact"):
                    cat = "fact"
                candidates.append(
                    MemoryCandidateOut(
                        category=cat,  # type: ignore[arg-type]
                        content=str(item["content"]).strip()[:120],
                        is_private=bool(item.get("is_private", False)),
                    )
                )

    intent = str(parsed.get("intent", "calendar_event"))
    if intent not in ("calendar_event", "private_note", "both"):
        intent = "calendar_event"

    title = str(parsed.get("title") or "").strip() or "截图待确认日程"
    start_iso = parsed.get("start_iso")
    end_iso = parsed.get("end_iso")

    return OcrAnalyzeResponse(
        intent=intent,  # type: ignore[arg-type]
        title=title[:40],
        start_iso=str(start_iso).strip() if start_iso else None,
        end_iso=str(end_iso).strip() if end_iso else None,
        location=str(parsed.get("location") or "").strip(),
        summary=str(parsed.get("summary") or "").strip(),
        advice=str(parsed.get("advice") or "").strip(),
        memory_candidates=candidates,
    )
