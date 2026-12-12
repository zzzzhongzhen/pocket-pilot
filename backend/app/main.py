"""
PocketPilot Backend — FastAPI 入口
结构: api/routes → agent/graph → tools/* → memory/*
"""
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from pathlib import Path

from dotenv import load_dotenv
from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware
from langgraph.checkpoint.sqlite.aio import AsyncSqliteSaver

from app.api.brief import router as brief_router
from app.api.chat import router as chat_router
from app.api.ingest_analyze import router as ingest_router
from app.api.ocr_analyze import router as ocr_router
from app.api.run_store import run_event_store


load_dotenv()


@asynccontextmanager
async def lifespan(app: FastAPI) -> AsyncIterator[None]:
    """初始化并在应用关闭时释放 SQLite Checkpointer 与在途 SSE 生成任务。"""
    data_dir = Path(__file__).resolve().parents[1] / "data"
    data_dir.mkdir(parents=True, exist_ok=True)
    database_path = data_dir / "checkpoints.db"

    async with AsyncSqliteSaver.from_conn_string(str(database_path)) as checkpointer:
        await checkpointer.setup()
        app.state.checkpointer = checkpointer
        try:
            yield
        finally:
            await run_event_store.cancel_all()


app = FastAPI(
    title="PocketPilot Backend",
    description="Hybrid edge-cloud action & schedule agent",
    version="0.1.0",
    lifespan=lifespan,
)

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],  # 开发期放开，生产改具体域名
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)


@app.get("/health")
async def health() -> dict[str, str]:
    return {"status": "ok", "version": "0.1.0"}


app.include_router(chat_router, prefix="/api/v1")
app.include_router(brief_router, prefix="/api/v1")
app.include_router(ocr_router, prefix="/api/v1")
app.include_router(ingest_router, prefix="/api/v1")
