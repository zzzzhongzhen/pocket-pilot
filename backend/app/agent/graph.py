"""M1/M3/M4/M9 云端 Agent 的 LangGraph 骨架（Plan → Execute → Deterministic Budget Verify → Approval Interrupt）。"""

import json
import os
import time
import uuid
from typing import Any, Literal

from langchain_core.messages import AIMessage, HumanMessage, SystemMessage, ToolMessage
from langchain_openai import ChatOpenAI
from langgraph.checkpoint.base import BaseCheckpointSaver
from langgraph.graph import END, MessagesState, START, StateGraph
from langgraph.graph.state import CompiledStateGraph
from langgraph.prebuilt import ToolNode
from langgraph.types import interrupt
from pydantic import SecretStr

from app.agent.budget_verifier import (
    format_budget_verification_feedback,
    verify_budget_action_plan,
)
from app.schemas.chat import (
    CalendarSearchToolResult,
    FreeSlotsToolResult,
    SanitizedFinancialContextResult,
)
from app.tools.basic_tools import BASIC_TOOLS
from app.tools.client_tools import (
    APPROVAL_REQUIRED_TOOL_NAMES,
    CLIENT_TOOL_NAMES,
    CLIENT_TOOLS,
    HIGH_RISK_TOOL_NAMES,
)

MAX_VERIFY_RETRIES = 2

_PLANNING_KEYWORDS = (
    "预算",
    "消费",
    "省钱",
    "出行",
    "旅游",
    "攻略",
    "划算",
    "规划",
    "花多少",
    "存钱",
    "平替",
    "买不买",
)


class AgentState(MessagesState, total=False):
    """M9 扩展状态：携带规划步骤轨迹、脱敏资金画像上下文与确定性预算校验轮次。"""

    plan_goal: str
    plan_steps: list[dict[str, Any]]
    financial_context: dict[str, Any]
    verify_attempts: int
    last_verify_report: dict[str, Any]


SYSTEM_PROMPT = """你是 PocketPilot，用户的端云协同个人行动与记忆助手。
回答应简洁自然，直接给出可执行结论，严禁暴露内部工具英文名或技术实现细节。
核心行动准则：
1. 涉及当前时间、日期、天气等实时事实时，必须调用相应工具，严禁猜测。
2. 当用户询问“结合资金状况做消费、省钱、买不买或出行规划”，或需要结合「记忆库」截图信息做综合安排时：
   - 第一步：先调用 get_sanitized_financial_and_shots_context 一次性拉取手机本地脱敏后的资金预算区间、分类占比与相关记忆库摘要；
   - 第二步：设计总花费不超过剩余预算的务实方案（如预算紧张则主动给出平替建议）；
   - 第三步：调用 propose_budget_action_plan 提交完整分项与落地动作，服务端确定性财务校验器会自动验算加总一致与预算红线；若被打回指出超支或加总错误，请立刻调整方案并重新提交。
3. 涉及查看日程空闲时段，或落地日历行程、提醒事项、记账与备忘等行动时，按需调用相应工具并清晰交代关键时间、金额与地点。
4. 主动结合系统提供的【用户非敏感长期偏好参考】贴心避坑。
"""


def get_llm() -> ChatOpenAI:
    """按环境变量创建启用流式输出的 OpenAI 兼容聊天模型。"""
    return ChatOpenAI(
        api_key=SecretStr(os.environ["OPENAI_API_KEY"]),
        base_url=os.environ["OPENAI_BASE_URL"],
        model=os.environ["OPENAI_MODEL"],
        streaming=True,
    )


def _is_planning_intent(text: str) -> bool:
    cleaned = (text or "").strip()
    if not cleaned:
        return False
    return any(kw in cleaned for kw in _PLANNING_KEYWORDS)


def _build_initial_plan_steps(goal: str) -> list[dict[str, Any]]:
    return [
        {
            "id": "step_collect",
            "title": "采集本地日程与待办快照",
            "domain": "edge",
            "status": "running",
            "detail": "等待读取当日日程与逾期提醒",
        },
        {
            "id": "step_verify",
            "title": "多约束冲突求解与确定性验算",
            "domain": "verify",
            "status": "pending",
            "detail": "校验 0 时间重叠与偏好时段避让",
        },
        {
            "id": "step_approve",
            "title": "生成 Before/After 方案等待批准",
            "domain": "approval",
            "status": "pending",
            "detail": goal[:28],
        },
    ]


def _update_step(
    steps: list[dict[str, Any]],
    step_id: str,
    *,
    status: str,
    detail: str | None = None,
    latency_ms: int | None = None,
) -> list[dict[str, Any]]:
    updated: list[dict[str, Any]] = []
    for item in steps:
        copy = dict(item)
        if copy.get("id") == step_id:
            copy["status"] = status
            if detail is not None:
                copy["detail"] = detail
            if latency_ms is not None:
                copy["latency_ms"] = latency_ms
        updated.append(copy)
    return updated


def _format_client_tool_summary(tool_name: str, args: dict[str, Any]) -> str:
    if tool_name == "get_calendar_free_slots":
        start_d = args.get("start_date", "")
        end_d = args.get("end_date", "")
        return f"在手机本地计算 {start_d} 至 {end_d} 的空闲时段（仅传空档，不传标题）"
    if tool_name == "search_calendar_events":
        q = args.get("query", "")
        return f"在手机本地检索相关日程「{q or '近期日程'}」"
    if tool_name == "get_sanitized_financial_and_shots_context":
        topic = args.get("topic", "消费与出行规划")
        return f"在手机本地采集脱敏预算区间与「{topic}」相关截忆摘要"
    if tool_name == "propose_budget_action_plan":
        title = str(args.get("title") or "消费与出行预算方案")
        return title
    if tool_name == "create_reminder":
        title = args.get("title", "新提醒")
        return f"写入系统提醒事项「{title}」"
    if tool_name == "delete_calendar_event":
        title = args.get("before_title") or args.get("event_id", "")
        return f"删除系统日历日程「{title}」"
    if tool_name == "update_calendar_event":
        before_title = args.get("before_title") or args.get("title", "")
        after_title = args.get("title", before_title)
        return f"修改系统日历日程「{before_title}」→「{after_title}」"
    if tool_name == "create_calendar_event":
        title = args.get("title", "新日程")
        return f"写入新日程「{title}」到系统日历"
    return f"执行客户端原生动作：{tool_name}"


def _normalize_client_action_args(tool_name: str, args: dict[str, Any]) -> dict[str, Any]:
    """为高危改删操作构造结构化 before / after 前后对比，便于手机端审批卡清晰渲染。"""
    if tool_name == "delete_calendar_event":
        return {
            "event_id": args.get("event_id", ""),
            "before": {
                "title": args.get("before_title", ""),
                "start_iso": args.get("before_start_iso", ""),
                "end_iso": args.get("before_end_iso", ""),
                "location": args.get("location", ""),
            },
            "after": None,
        }
    if tool_name == "update_calendar_event":
        return {
            "event_id": args.get("event_id", ""),
            "before": {
                "title": args.get("before_title", ""),
                "start_iso": args.get("before_start_iso", ""),
                "end_iso": args.get("before_end_iso", ""),
            },
            "after": {
                "title": args.get("title", ""),
                "start_iso": args.get("start_iso", ""),
                "end_iso": args.get("end_iso", ""),
                "location": args.get("location", ""),
                "notes": args.get("notes", ""),
            },
        }
    return args


def _build_tool_message_from_resume(
    tool_name: str,
    call_id: str,
    resume_data: Any,
) -> ToolMessage:
    data = resume_data if isinstance(resume_data, dict) else {}
    status = str(data.get("status", "ok"))
    approved = bool(data.get("approved", True))
    raw_result = data.get("result")
    result_dict = raw_result if isinstance(raw_result, dict) else {}

    if status == "timeout":
        return ToolMessage(
            content="手机端反查日历超时（已走降级路径），无法读取手机日历，请明确告知用户并仅结合天气与偏好提供备选建议。",
            tool_call_id=call_id,
            name=tool_name,
        )
    if status == "permission_denied":
        return ToolMessage(
            content="手机尚未授予日历访问权限，无法读取系统日历，请提醒用户授权并给出不依赖日历的备选建议。",
            tool_call_id=call_id,
            name=tool_name,
        )
    if status == "unsupported_platform":
        return ToolMessage(
            content="当前客户端平台暂不支持原生日历（本期仅支持 iOS），请基于已知信息给出建议。",
            tool_call_id=call_id,
            name=tool_name,
        )
    if not approved or status == "cancelled":
        return ToolMessage(
            content="用户已取消该日历/重排操作，原日程保持不变。",
            tool_call_id=call_id,
            name=tool_name,
        )
    if status != "ok":
        err = result_dict.get("message", "手机端执行失败")
        rolled_back = result_dict.get("rolled_back")
        if rolled_back:
            return ToolMessage(
                content=f"批量重排中途失败（{err}），已自动回滚此前已变更的日程，原日程保持一致。",
                tool_call_id=call_id,
                name=tool_name,
            )
        return ToolMessage(
            content=f"手机端原生操作未能完成：{err}",
            tool_call_id=call_id,
            name=tool_name,
        )

    if tool_name == "get_calendar_free_slots":
        validated = FreeSlotsToolResult.model_validate(result_dict)
        return ToolMessage(
            content=json.dumps(validated.model_dump(), ensure_ascii=False),
            tool_call_id=call_id,
            name=tool_name,
        )

    if tool_name == "search_calendar_events":
        validated = CalendarSearchToolResult.model_validate(result_dict)
        return ToolMessage(
            content=json.dumps(validated.model_dump(), ensure_ascii=False),
            tool_call_id=call_id,
            name=tool_name,
        )

    if tool_name == "get_sanitized_financial_and_shots_context":
        validated_ctx = SanitizedFinancialContextResult.model_validate(result_dict)
        return ToolMessage(
            content=json.dumps(validated_ctx.model_dump(), ensure_ascii=False),
            tool_call_id=call_id,
            name=tool_name,
        )

    return ToolMessage(
        content=json.dumps(result_dict, ensure_ascii=False),
        tool_call_id=call_id,
        name=tool_name,
    )


def build_agent_graph(
    checkpointer: BaseCheckpointSaver[Any] | None = None,
    memory_context: list[str] | None = None,
) -> CompiledStateGraph:
    """构建带 Plan → Execute → Verify → Batch Approval Interrupt 的多步规划 Agent 图。"""
    all_tools = [*BASIC_TOOLS, *CLIENT_TOOLS]
    llm_with_tools = get_llm().bind_tools(all_tools)
    server_tool_node = ToolNode(BASIC_TOOLS)

    cleaned_memories = [m.strip() for m in (memory_context or []) if m.strip()][:5]
    effective_system_prompt = SYSTEM_PROMPT
    if cleaned_memories:
        memory_block = "\n".join(f"- {m}" for m in cleaned_memories)
        effective_system_prompt = (
            f"{SYSTEM_PROMPT}\n\n[用户非敏感长期偏好参考（仅作个性化建议参考，勿写入持久化历史）]\n"
            f"{memory_block}\n"
        )

    async def planner_node(state: AgentState) -> dict[str, Any]:
        """确定性零延迟规划节点：识别复杂重排/规划意图并初始化可视化步骤轨迹。"""
        messages = state.get("messages") or []
        latest_user_text = ""
        for msg in reversed(messages):
            if isinstance(msg, HumanMessage):
                latest_user_text = str(msg.content)
                break

        if _is_planning_intent(latest_user_text):
            goal = latest_user_text.strip()[:48]
            return {
                "plan_goal": goal,
                "plan_steps": _build_initial_plan_steps(goal),
                "verify_attempts": 0,
                "last_verify_report": {},
            }
        return {
            "plan_goal": "",
            "plan_steps": [],
            "verify_attempts": 0,
            "last_verify_report": {},
        }

    async def chat_node(state: AgentState) -> dict[str, list[Any]]:
        messages = [SystemMessage(content=effective_system_prompt), *state["messages"]]
        response = await llm_with_tools.ainvoke(messages)
        return {"messages": [response]}

    def route_after_chat(
        state: AgentState,
    ) -> Literal["tools", "client_action", "verify_budget", "__end__"]:
        last = state["messages"][-1] if state["messages"] else None
        tool_calls = getattr(last, "tool_calls", None) or []
        if not tool_calls:
            return END
        if any(tc.get("name") == "propose_budget_action_plan" for tc in tool_calls):
            return "verify_budget"
        if any(tc.get("name") in CLIENT_TOOL_NAMES for tc in tool_calls):
            return "client_action"
        return "tools"

    async def client_action_node(state: AgentState) -> dict[str, Any]:
        last = state["messages"][-1]
        tool_calls = list(getattr(last, "tool_calls", None) or [])
        server_calls = [tc for tc in tool_calls if tc.get("name") not in CLIENT_TOOL_NAMES]
        client_calls = [tc for tc in tool_calls if tc.get("name") in CLIENT_TOOL_NAMES]

        tool_messages: list[Any] = []
        if server_calls:
            synthetic_ai = AIMessage(content="", tool_calls=server_calls)
            res = await server_tool_node.ainvoke({"messages": [synthetic_ai]})
            tool_messages.extend(res.get("messages", []))

        financial_context = dict(state.get("financial_context") or {})
        plan_steps = list(state.get("plan_steps") or [])

        for tc in client_calls:
            tool_name = str(tc.get("name", ""))
            call_id = str(tc.get("id", f"call_{uuid.uuid4().hex[:8]}"))
            raw_args = tc.get("args") or {}
            args = raw_args if isinstance(raw_args, dict) else {"input": raw_args}

            is_approval = tool_name in APPROVAL_REQUIRED_TOOL_NAMES
            is_high_risk = tool_name in HIGH_RISK_TOOL_NAMES
            action_id = f"act_{call_id}"
            normalized_args = _normalize_client_action_args(tool_name, args)
            interrupt_payload: dict[str, Any] = {
                "action_id": action_id,
                "kind": "approval" if is_approval else "client_tool_request",
                "risk_level": "high" if is_high_risk else ("normal" if is_approval else "read_only"),
                "tool": tool_name,
                "tool_call_id": call_id,
                "args": normalized_args,
                "summary": _format_client_tool_summary(tool_name, args),
            }
            t0 = time.perf_counter()
            resume_value = interrupt(interrupt_payload)
            elapsed_ms = int((time.perf_counter() - t0) * 1000)

            tool_messages.append(
                _build_tool_message_from_resume(tool_name, call_id, resume_value)
            )

            # M9c: 采集到脱敏资金画像与截忆摘要后持久化到图状态，供确定性财务校验器验算
            if tool_name == "get_sanitized_financial_and_shots_context" and isinstance(resume_value, dict):
                if resume_value.get("status", "ok") == "ok":
                    raw_res = resume_value.get("result") or {}
                    if isinstance(raw_res, dict):
                        validated_ctx = SanitizedFinancialContextResult.model_validate(raw_res)
                        financial_context = validated_ctx.model_dump()
                        if plan_steps:
                            plan_steps = _update_step(
                                plan_steps,
                                "step_collect",
                                status="done",
                                detail=f"已脱敏读取预算区间与 {len(validated_ctx.sanitized_shots)} 条截忆",
                                latency_ms=max(elapsed_ms, 1),
                            )
                            plan_steps = _update_step(
                                plan_steps,
                                "step_verify",
                                status="running",
                                detail="正在规划方案并验算预算红线与分项加总",
                            )

        out: dict[str, Any] = {"messages": tool_messages}
        if financial_context != (state.get("financial_context") or {}):
            out["financial_context"] = financial_context
        if plan_steps:
            out["plan_steps"] = plan_steps
        return out

    async def verify_budget_node(state: AgentState) -> dict[str, Any]:
        """M9c 确定性财务与出行预算校验节点：先数学验算，超支/算错则打回重算（上限 2 轮），通过则挂起审批。"""
        last = state["messages"][-1]
        tool_calls = list(getattr(last, "tool_calls", None) or [])
        server_calls = [tc for tc in tool_calls if tc.get("name") not in CLIENT_TOOL_NAMES]
        plan_calls = [tc for tc in tool_calls if tc.get("name") == "propose_budget_action_plan"]
        other_client_calls = [
            tc
            for tc in tool_calls
            if tc.get("name") in CLIENT_TOOL_NAMES and tc.get("name") != "propose_budget_action_plan"
        ]

        tool_messages: list[Any] = []
        if server_calls:
            synthetic_ai = AIMessage(content="", tool_calls=server_calls)
            res = await server_tool_node.ainvoke({"messages": [synthetic_ai]})
            tool_messages.extend(res.get("messages", []))

        fin_ctx = dict(state.get("financial_context") or {})
        remaining_budget = float(fin_ctx.get("remaining_budget_cny") or 6000.0)
        emergency_floor = float(fin_ctx.get("emergency_floor_cny") or 0.0)
        attempts = int(state.get("verify_attempts") or 0)
        plan_steps = list(state.get("plan_steps") or [])
        if not plan_steps:
            plan_steps = _build_initial_plan_steps("消费与出行预算规划")
            plan_steps = _update_step(
                plan_steps, "step_collect", status="done", detail="已准备脱敏预算上下文"
            )

        last_report_dict: dict[str, Any] = {}

        for tc in plan_calls:
            call_id = str(tc.get("id", f"call_{uuid.uuid4().hex[:8]}"))
            raw_args = tc.get("args") or {}
            args = raw_args if isinstance(raw_args, dict) else {}
            title = str(args.get("title") or "消费与出行预算方案")
            total_cost = float(args.get("total_cost") or 0.0)
            raw_items = args.get("items") if isinstance(args.get("items"), list) else []
            raw_actions = args.get("actions") if isinstance(args.get("actions"), list) else []
            alternative_tip = str(args.get("alternative_tip") or "")

            t0 = time.perf_counter()
            report = verify_budget_action_plan(
                declared_total_cost=total_cost,
                items=raw_items,
                remaining_budget_cny=remaining_budget,
                emergency_floor_cny=emergency_floor,
            )
            verify_ms = max(int((time.perf_counter() - t0) * 1000), 1)
            last_report_dict = report.model_dump()

            if not report.passed and attempts < MAX_VERIFY_RETRIES:
                next_attempt = attempts + 1
                feedback = format_budget_verification_feedback(report, attempt=next_attempt)
                tool_messages.append(
                    ToolMessage(
                        content=feedback,
                        tool_call_id=call_id,
                        name="propose_budget_action_plan",
                    )
                )
                for extra_tc in other_client_calls:
                    extra_id = str(extra_tc.get("id", f"call_{uuid.uuid4().hex[:8]}"))
                    tool_messages.append(
                        ToolMessage(
                            content="等待预算方案调整后再继续执行。",
                            tool_call_id=extra_id,
                            name=str(extra_tc.get("name", "")),
                        )
                    )
                plan_steps = _update_step(
                    plan_steps,
                    "step_verify",
                    status="running",
                    detail=f"第 {next_attempt} 轮验算拦截 {len(report.issues)} 处超支/算术问题，自动重算中",
                    latency_ms=verify_ms,
                )
                return {
                    "messages": tool_messages,
                    "verify_attempts": next_attempt,
                    "last_verify_report": last_report_dict,
                    "plan_steps": plan_steps,
                }

            action_id = f"act_{call_id}"
            verify_detail = " · ".join(report.badges[:2]) if report.badges else "预算校验完成"
            plan_steps = _update_step(
                plan_steps,
                "step_verify",
                status="done" if report.passed else "failed",
                detail=verify_detail,
                latency_ms=verify_ms,
            )
            plan_steps = _update_step(
                plan_steps,
                "step_approve",
                status="running",
                detail=f"共 {len(raw_items)} 项预算明细待你确认",
            )

            interrupt_payload: dict[str, Any] = {
                "action_id": action_id,
                "kind": "budget_action_approval",
                "risk_level": "high",
                "tool": "propose_budget_action_plan",
                "tool_call_id": call_id,
                "summary": title,
                "args": {
                    "title": title,
                    "total_cost": total_cost,
                    "remaining_after": max(0.0, remaining_budget - total_cost),
                    "items": raw_items,
                    "actions": raw_actions,
                    "alternative_tip": alternative_tip,
                    "verify_report": last_report_dict,
                },
                "plan_steps": plan_steps,
            }
            resume_value = interrupt(interrupt_payload)
            tool_messages.append(
                _build_tool_message_from_resume("propose_budget_action_plan", call_id, resume_value)
            )
            approved = isinstance(resume_value, dict) and bool(resume_value.get("approved", True))
            res_status = str(resume_value.get("status", "ok")) if isinstance(resume_value, dict) else "ok"
            plan_steps = _update_step(
                plan_steps,
                "step_approve",
                status="done" if (approved and res_status == "ok") else "failed",
                detail="方案已落地执行" if (approved and res_status == "ok") else "已取消或未完成",
            )

        for extra_tc in other_client_calls:
            extra_id = str(extra_tc.get("id", f"call_{uuid.uuid4().hex[:8]}"))
            tool_messages.append(
                ToolMessage(
                    content="预算建议方案已处理完成。",
                    tool_call_id=extra_id,
                    name=str(extra_tc.get("name", "")),
                )
            )

        return {
            "messages": tool_messages,
            "verify_attempts": attempts,
            "last_verify_report": last_report_dict,
            "plan_steps": plan_steps,
        }

    builder = StateGraph(AgentState)
    builder.add_node("planner", planner_node)
    builder.add_node("chat", chat_node)
    builder.add_node("tools", server_tool_node)
    builder.add_node("client_action", client_action_node)
    builder.add_node("verify_budget", verify_budget_node)

    builder.add_edge(START, "planner")
    builder.add_edge("planner", "chat")
    builder.add_conditional_edges(
        "chat",
        route_after_chat,
        {
            "tools": "tools",
            "client_action": "client_action",
            "verify_budget": "verify_budget",
            END: END,
        },
    )
    builder.add_edge("tools", "chat")
    builder.add_edge("client_action", "chat")
    builder.add_edge("verify_budget", "chat")

    return builder.compile(checkpointer=checkpointer)
