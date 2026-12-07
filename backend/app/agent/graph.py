"""M1/M3/M4 云端 Agent 的 LangGraph 骨架（含客户端工具 interrupt 挂起恢复节点）。"""

import json
import os
import uuid
from typing import Any, Literal

from langchain_core.messages import AIMessage, SystemMessage, ToolMessage
from langchain_openai import ChatOpenAI
from langgraph.checkpoint.base import BaseCheckpointSaver
from langgraph.graph import END, MessagesState, START, StateGraph
from langgraph.graph.state import CompiledStateGraph
from langgraph.prebuilt import ToolNode
from langgraph.types import interrupt
from pydantic import SecretStr

from app.schemas.chat import FreeSlotsToolResult
from app.tools.basic_tools import BASIC_TOOLS
from app.tools.client_tools import (
    APPROVAL_REQUIRED_TOOL_NAMES,
    CLIENT_TOOL_NAMES,
    CLIENT_TOOLS,
    HIGH_RISK_TOOL_NAMES,
)


SYSTEM_PROMPT = """你是 PocketPilot，一名行动与日程管家。
回答应简洁、清晰，并优先给出可执行的下一步。
涉及当前时间、日期、天气等实时事实时，必须调用相应工具，严禁依赖训练记忆猜测。
需要了解用户某几天是否有空以安排日程时，可调用 get_calendar_free_slots 向手机端请求脱敏后的空闲时间段。
需要创建、修改或删除系统日历日程时，调用对应日历工具（服务端会自动暂停等待手机端人工确认）。
遵循来源分治原则：工具结果只用于实时事实；对话历史只用于记住用户明确说过的背景、偏好和上下文。
"""


def get_llm() -> ChatOpenAI:
    """按环境变量创建启用流式输出的 OpenAI 兼容聊天模型。"""
    return ChatOpenAI(
        api_key=SecretStr(os.environ["OPENAI_API_KEY"]),
        base_url=os.environ["OPENAI_BASE_URL"],
        model=os.environ["OPENAI_MODEL"],
        streaming=True,
    )


def _format_client_tool_summary(tool_name: str, args: dict[str, Any]) -> str:
    if tool_name == "get_calendar_free_slots":
        start_d = args.get("start_date", "")
        end_d = args.get("end_date", "")
        return f"在手机本地计算 {start_d} 至 {end_d} 的空闲时段（仅传空档，不传标题）"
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
            content="手机端反查日历空闲时段超时（已走降级路径），无法读取手机日历，请明确告知用户并仅结合天气与偏好提供备选建议。",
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
            content="用户已取消该日历操作，原日程保持不变。",
            tool_call_id=call_id,
            name=tool_name,
        )
    if status != "ok":
        err = result_dict.get("message", "手机端执行失败")
        return ToolMessage(
            content=f"手机端原生操作未能完成：{err}",
            tool_call_id=call_id,
            name=tool_name,
        )

    if tool_name == "get_calendar_free_slots":
        # 再次通过严格白名单模型清洗，确保绝不出现标题等敏感字段
        validated = FreeSlotsToolResult.model_validate(result_dict)
        return ToolMessage(
            content=json.dumps(validated.model_dump(), ensure_ascii=False),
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
    """构建带工具回环、客户端原生工具 interrupt 挂起和持久化检查点的 Agent 图。"""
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

    async def chat_node(state: MessagesState) -> dict[str, list[Any]]:
        # SystemMessage（含临时注入的 memory_context）只在推理时拼在最前，不写入 Checkpointer
        messages = [SystemMessage(content=effective_system_prompt), *state["messages"]]
        response = await llm_with_tools.ainvoke(messages)
        return {"messages": [response]}

    def route_after_chat(state: MessagesState) -> Literal["tools", "client_action", "__end__"]:
        last = state["messages"][-1] if state["messages"] else None
        tool_calls = getattr(last, "tool_calls", None) or []
        if not tool_calls:
            return END
        if any(tc.get("name") in CLIENT_TOOL_NAMES for tc in tool_calls):
            return "client_action"
        return "tools"

    async def client_action_node(state: MessagesState) -> dict[str, list[Any]]:
        last = state["messages"][-1]
        tool_calls = list(getattr(last, "tool_calls", None) or [])
        server_calls = [tc for tc in tool_calls if tc.get("name") not in CLIENT_TOOL_NAMES]
        client_calls = [tc for tc in tool_calls if tc.get("name") in CLIENT_TOOL_NAMES]

        tool_messages: list[Any] = []
        if server_calls:
            # 若同一轮同时包含服务端工具（如天气）与客户端工具，先完成服务端工具保证每个 tool_call_id 有配对回包
            synthetic_ai = AIMessage(content="", tool_calls=server_calls)
            res = await server_tool_node.ainvoke({"messages": [synthetic_ai]})
            tool_messages.extend(res.get("messages", []))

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
            resume_value = interrupt(interrupt_payload)
            tool_messages.append(
                _build_tool_message_from_resume(tool_name, call_id, resume_value)
            )

        return {"messages": tool_messages}

    builder = StateGraph(MessagesState)
    builder.add_node("chat", chat_node)
    builder.add_node("tools", server_tool_node)
    builder.add_node("client_action", client_action_node)

    builder.add_edge(START, "chat")
    builder.add_conditional_edges(
        "chat",
        route_after_chat,
        {"tools": "tools", "client_action": "client_action", END: END},
    )
    builder.add_edge("tools", "chat")
    builder.add_edge("client_action", "chat")

    return builder.compile(checkpointer=checkpointer)
