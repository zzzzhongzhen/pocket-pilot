# PocketPilot

> **离线能秒达、在线能深想、敏感事不出端** — 跨平台个人行动与日程管家

[![Flutter](https://img.shields.io/badge/Flutter-3.50-blue)](https://flutter.dev)
[![FastAPI](https://img.shields.io/badge/FastAPI-0.115-green)](https://fastapi.tiangolo.com)
[![LangGraph](https://img.shields.io/badge/LangGraph-0.2-orange)](https://langchain-ai.github.io/langgraph)

## 技术栈关键词

`Flutter 跨端` × `端侧 AI（llama.cpp）` × `云端 LangGraph Agent` × `结构化 SSE 流` × `Human-in-the-loop` × `原生日历写入`

## 项目结构

```
pocket-pilot/
├── app/        # Flutter 跨端 (iOS / Android)
├── backend/    # FastAPI + LangGraph 云端 Agent
└── docs/       # 产品设计 · 踩坑记录
```

## 核心场景

| 场景 | 技术亮点 |
|---|---|
| 随口记 & 端侧直达（离线） | 端侧小模型 · 结构化输出约束 · 零网络写原生日历 |
| 模糊规划 & 跨步行动 | 云端 LangGraph · 云端反调手机本地工具 · SSE 流式 |
| 高危操作审批闸门 | Human-in-the-loop · Checkpointer 断点恢复 · 幂等键 |
| 行动记忆检索 | 移动端 RAG · 端云路由评估集 |

## 如何运行（开发模式）

```bash
# 后端
cd backend && uv sync && uv run uvicorn app.main:app --reload

# Flutter App
cd app && flutter run
```

## 文档

- [产品与架构设计](docs/01-产品与架构设计.md)
- [踩坑与难点记录](docs/踩坑与难点记录.md)
