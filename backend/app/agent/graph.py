"""M1 云端 Agent 的 LangGraph 骨架。"""

import os
from typing import Any

from langchain_core.messages import SystemMessage
from langchain_openai import ChatOpenAI
from langgraph.checkpoint.base import BaseCheckpointSaver
from langgraph.graph import MessagesState, START, StateGraph
from langgraph.graph.state import CompiledStateGraph
from langgraph.prebuilt import ToolNode, tools_condition
from pydantic import SecretStr

from app.tools.basic_tools import BASIC_TOOLS


SYSTEM_PROMPT = """你是 PocketPilot，一名行动与日程管家。
回答应简洁、清晰，并优先给出可执行的下一步。
涉及当前时间、日期、天气等实时事实时，必须调用相应工具，严禁依赖训练记忆猜测。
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


def build_agent_graph(
    checkpointer: BaseCheckpointSaver[Any] | None = None,
    memory_context: list[str] | None = None,
) -> CompiledStateGraph:
    """构建带工具回环和持久化检查点的 M1/M3 Agent 图。"""
    llm_with_tools = get_llm().bind_tools(BASIC_TOOLS)
    cleaned_memories = [m.strip() for m in (memory_context or []) if m.strip()][:5]
    effective_system_prompt = SYSTEM_PROMPT
    if cleaned_memories:
        memory_block = "\n".join(f"- {m}" for m in cleaned_memories)
        effective_system_prompt = (
            f"{SYSTEM_PROMPT}\n\n[用户非敏感长期偏好参考（仅作个性化建议参考，勿写入持久化历史）]\n"
            f"{memory_block}\n"
        )

    async def chat_node(state: MessagesState) -> dict[str, list[Any]]:
        # SystemMessage（含临时注入的 memory_context）只在推理时拼在最前，
        # 不写入 Checkpointer，确保删改记忆后不会在历史中残留旧偏好。
        messages = [SystemMessage(content=effective_system_prompt), *state["messages"]]
        response = await llm_with_tools.ainvoke(messages)
        return {"messages": [response]}

    builder = StateGraph(MessagesState)
    builder.add_node("chat", chat_node)
    builder.add_node("tools", ToolNode(BASIC_TOOLS))

    builder.add_edge(START, "chat")
    # tools_condition 检查最后一条 AIMessage 是否包含 tool_calls：
    # 有 -> 跳到 "tools" 节点；无 -> 自动跳到 END 结束本轮
    builder.add_conditional_edges("chat", tools_condition)
    # 工具执行完毕后回到 "chat"，由模型结合工具结果生成最终回答
    builder.add_edge("tools", "chat")

    return builder.compile(checkpointer=checkpointer)
