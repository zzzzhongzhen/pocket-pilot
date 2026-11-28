"""
PocketPilot Backend — FastAPI 入口
结构: api/routes → agent/graph → tools/* → memory/*
"""
from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware

app = FastAPI(
    title="PocketPilot Backend",
    description="Hybrid edge-cloud action & schedule agent",
    version="0.1.0",
)

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],  # 开发期放开，生产改具体域名
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

@app.get("/health")
async def health():
    return {"status": "ok", "version": "0.1.0"}

# TODO Milestone 1: 在这里挂载 SSE 对话路由
# from app.api.chat import router as chat_router
# app.include_router(chat_router, prefix="/api/v1")
