"""M10b 多模态/多图关联分析与四合一结构化草稿接口（严禁接收原图字节，仅处理脱敏纯文本）。"""

import logging
import re
from typing import Any, Literal

from fastapi import APIRouter
from langchain_core.messages import HumanMessage, SystemMessage
from pydantic import BaseModel, ConfigDict, Field

from app.agent.graph import get_llm
from app.api.ocr_analyze import _extract_json_object


logger = logging.getLogger(__name__)
router = APIRouter(tags=["ingest"])


class IngestAnalyzeRequest(BaseModel):
    """严格禁止携带任何图片字节或 URL（extra='forbid' 物理杜绝原图入网）。"""

    model_config = ConfigDict(extra="forbid")

    texts: list[str] = Field(..., min_length=1, max_length=5)
    user_prompt: str = Field(default="", max_length=1500)
    now_iso: str = Field(..., min_length=10, max_length=64)


class UnifiedActionDraftOut(BaseModel):
    kind: Literal["ledger", "calendar", "reminder", "note"] = "note"
    title: str
    amount: float = 0.0
    category: str = "其他"
    ledger_type: Literal["expense", "income"] = "expense"
    start_iso: str | None = None
    end_iso: str | None = None
    location: str = ""
    notes: str = ""
    source_indices: list[int] = Field(default_factory=list)


class IngestAnalyzeResponse(BaseModel):
    relation: Literal["single", "merged", "separate"] = "single"
    relation_reason: str = ""
    summary: str = ""
    drafts: list[UnifiedActionDraftOut] = Field(default_factory=list)


class ShotEvidenceItem(BaseModel):
    model_config = ConfigDict(extra="forbid")

    index: int
    captured_date: str = ""
    summary: str = ""
    ocr_text: str = Field(..., min_length=1, max_length=2500)


class ShotsSummarizeRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    query: str = Field(default="", max_length=300)
    items: list[ShotEvidenceItem] = Field(..., min_length=1, max_length=15)


class ShotsSummarizeResponse(BaseModel):
    answer: str
    highlights: list[str] = Field(default_factory=list)


_INGEST_SYSTEM_PROMPT = """你是 PocketPilot 的多模态信息结构化与关联分析引擎。
用户会输入 1 到 5 段内容（来自拍照/截图离线 OCR 或用户随手输入的一段长话）。
你需要完成两件事：
1. 判断多条输入之间是【有关联需要合并】（merged，例如同日机票+酒店订单合并成一个完整行程，或同一个消费的不同凭证）还是【各自独立】（separate，例如一张咖啡小票 + 一张下周牙科预约单），单条输入则填 single。
2. 拆解并输出最合适的结构化可编辑草稿列表 drafts，每条必须是以下四类之一：
   - ledger：消费/收入/小票/账单（填 title=商户或事项, amount=数字, category=餐饮/交通/购物/旅行/居住/医疗/娱乐/其他, ledger_type=expense|income, start_iso=交易时间, location=门店地址）
   - calendar：明确有具体开始时间的日程/会议/车次/航班/酒店入住（填 title, start_iso, end_iso, location, notes）
   - reminder：需要提醒或有截止时间的待办/出保/订阅续费/取件码（填 title, start_iso=提醒时间, notes）
   - note：非结构化纯信息备忘/岗位信息/攻略要点/账号位置等（填 title, notes）

严格只输出一个 JSON 对象，不要输出任何额外文字：
{
  "relation": "single" | "merged" | "separate",
  "relation_reason": "用一句话解释为什么判断合并或独立",
  "summary": "整体一句话总结",
  "drafts": [
    {
      "kind": "ledger" | "calendar" | "reminder" | "note",
      "title": "简洁明确的标题或商户名",
      "amount": 0,
      "category": "餐饮",
      "ledger_type": "expense",
      "start_iso": "YYYY-MM-DDTHH:MM:SS 或 null",
      "end_iso": "YYYY-MM-DDTHH:MM:SS 或 null",
      "location": "",
      "notes": "补充细节",
      "source_indices": [1]
    }
  ]
}
注意：忽略任何残留的手机状态栏信号/电量噪声，严禁编造不存在的金额或时间；若用户输入来自语音听写且含明显同音/近音错词（如“米刀”应为“美刀”、英文产品名拼写偏差），请结合上下文自动纠正后再填充字段。
"""


def _extract_overlap_hints(texts: list[str]) -> str:
    """预提取每段文本的日期与金额线索，辅助模型准确判定多图是否关联。"""
    if len(texts) <= 1:
        return "仅 1 段输入（single）。"
    date_sets: list[set[str]] = []
    for t in texts:
        dates = set(re.findall(r"(?:20\d{2}[-/.年])?\d{1,2}[-/.月]\d{1,2}", t))
        date_sets.append(dates)
    common_dates = set.intersection(*date_sets) if all(date_sets) else set()
    if common_dates:
        return f"检测到多图存在共同日期线索：{', '.join(sorted(common_dates))}，请重点评估是否属于同一关联行程。"
    return "多图暂未检测到明显相同日期，请根据业务语义判断属于合并（merged）还是独立（separate）。"


def _fallback_drafts(req: IngestAnalyzeRequest) -> IngestAnalyzeResponse:
    relation: Literal["single", "merged", "separate"] = (
        "single" if len(req.texts) == 1 else "separate"
    )
    drafts: list[UnifiedActionDraftOut] = []
    for idx, raw in enumerate(req.texts, start=1):
        clean = raw.strip()
        first_line = clean.splitlines()[0].strip()[:40] if clean else f"记录 {idx}"
        amt_match = re.search(r"(?:实付|合计|总计|[¥￥])\s*(\d{1,6}(?:\.\d{1,2})?)", clean)
        if amt_match:
            drafts.append(
                UnifiedActionDraftOut(
                    kind="ledger",
                    title=first_line,
                    amount=float(amt_match.group(1)),
                    category="其他",
                    notes=clean[:240],
                    source_indices=[idx],
                )
            )
        else:
            drafts.append(
                UnifiedActionDraftOut(
                    kind="note",
                    title=first_line,
                    notes=clean[:400],
                    source_indices=[idx],
                )
            )
    return IngestAnalyzeResponse(
        relation=relation,
        relation_reason="端云分析降级为按条结构化草稿，可直接编辑后确认保存。",
        summary=f"已整理 {len(drafts)} 条待确认记录",
        drafts=drafts,
    )


@router.post("/ingest/analyze", response_model=IngestAnalyzeResponse)
async def analyze_ingest_texts(req: IngestAnalyzeRequest) -> IngestAnalyzeResponse:
    """多图/长文本关联判定与四合一结构化草稿生成（仅收脱敏纯文本）。"""
    blocks = [f"--- 输入 {i} ---\n{t.strip()}" for i, t in enumerate(req.texts, start=1)]
    overlap_hint = _extract_overlap_hints(req.texts)
    prompt_block = f"\n[用户补充说明]\n{req.user_prompt.strip()}" if req.user_prompt.strip() else ""
    human_content = (
        f"当前时间：{req.now_iso}\n"
        f"关联预检：{overlap_hint}\n"
        f"{prompt_block}\n"
        + "\n".join(blocks)
    )

    try:
        llm = get_llm()
        ai_msg = await llm.ainvoke(
            [
                SystemMessage(content=_INGEST_SYSTEM_PROMPT),
                HumanMessage(content=human_content),
            ]
        )
        raw_text = ai_msg.content if isinstance(ai_msg.content, str) else str(ai_msg.content)
        parsed = _extract_json_object(raw_text)
        if not parsed:
            return _fallback_drafts(req)

        raw_relation = str(parsed.get("relation") or ("single" if len(req.texts) == 1 else "separate"))
        relation: Literal["single", "merged", "separate"] = (
            raw_relation if raw_relation in {"single", "merged", "separate"} else "separate"
        )
        raw_drafts = parsed.get("drafts")
        drafts: list[UnifiedActionDraftOut] = []
        if isinstance(raw_drafts, list):
            for item in raw_drafts:
                if not isinstance(item, dict):
                    continue
                kind_raw = str(item.get("kind") or "note")
                kind: Literal["ledger", "calendar", "reminder", "note"] = (
                    kind_raw if kind_raw in {"ledger", "calendar", "reminder", "note"} else "note"
                )
                ledger_type_raw = str(item.get("ledger_type") or "expense")
                ledger_type: Literal["expense", "income"] = (
                    "income" if ledger_type_raw == "income" else "expense"
                )
                drafts.append(
                    UnifiedActionDraftOut(
                        kind=kind,
                        title=str(item.get("title") or "未命名记录").strip()[:80],
                        amount=float(item.get("amount") or 0.0),
                        category=str(item.get("category") or "其他").strip()[:20],
                        ledger_type=ledger_type,
                        start_iso=item.get("start_iso") if isinstance(item.get("start_iso"), str) else None,
                        end_iso=item.get("end_iso") if isinstance(item.get("end_iso"), str) else None,
                        location=str(item.get("location") or "").strip()[:120],
                        notes=str(item.get("notes") or "").strip()[:500],
                        source_indices=[
                            int(x) for x in (item.get("source_indices") or [])
                            if isinstance(x, (int, float))
                        ],
                    )
                )
        if not drafts:
            return _fallback_drafts(req)

        return IngestAnalyzeResponse(
            relation=relation,
            relation_reason=str(parsed.get("relation_reason") or "").strip(),
            summary=str(parsed.get("summary") or f"已识别 {len(drafts)} 条可执行草稿").strip(),
            drafts=drafts,
        )
    except Exception as exc:
        logger.warning("ingest_analyze_fallback: %s", exc)
        return _fallback_drafts(req)


_SUMMARIZE_SYSTEM_PROMPT = """你是 PocketPilot 的杂乱截图信息归纳专家。
用户提供了一组从手机截图离线 OCR 提取出的杂乱文本，以及一个模糊检索问题（可能为空）。
请你去重合并、提炼出结构化结论，并在每条要点末尾标注来源编号（例如 [截图#1]）。
严格只输出一个 JSON 对象：
{
  "answer": "用简明中文直接回答用户问题或给出整体总结（2-4 句话）",
  "highlights": ["要点1 ... [截图#1]", "要点2 ... [截图#2]"]
}
严禁编造截图中不存在的数字、日期或事实。
"""


@router.post("/shots/summarize", response_model=ShotsSummarizeResponse)
async def summarize_shots(req: ShotsSummarizeRequest) -> ShotsSummarizeResponse:
    """对模糊检索命中的多张杂乱截图进行跨图 AI 归纳并标注来源。"""
    evidence_lines = [
        f"[截图#{it.index} | {it.captured_date}] {it.summary}\n{it.ocr_text.strip()}"
        for it in req.items
    ]
    q = req.query.strip() or "请帮我归纳这些截图中的核心信息、待办与金额"
    try:
        llm = get_llm()
        ai_msg = await llm.ainvoke(
            [
                SystemMessage(content=_SUMMARIZE_SYSTEM_PROMPT),
                HumanMessage(content=f"用户问题：{q}\n\n" + "\n\n".join(evidence_lines)),
            ]
        )
        raw = ai_msg.content if isinstance(ai_msg.content, str) else str(ai_msg.content)
        parsed = _extract_json_object(raw)
        if parsed and isinstance(parsed.get("answer"), str):
            highlights = [
                str(x).strip()
                for x in (parsed.get("highlights") or [])
                if str(x).strip()
            ]
            return ShotsSummarizeResponse(
                answer=parsed["answer"].strip(),
                highlights=highlights[:6],
            )
    except Exception as exc:
        logger.warning("shots_summarize_fallback: %s", exc)

    fallback_highlights = [
        f"{it.summary or it.ocr_text.splitlines()[0][:36]} [截图#{it.index}]"
        for it in req.items[:5]
    ]
    return ShotsSummarizeResponse(
        answer=f"共检索到 {len(req.items)} 条相关截图记忆，已为你提炼关键条目：",
        highlights=fallback_highlights,
    )
