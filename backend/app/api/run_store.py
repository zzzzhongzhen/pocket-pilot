"""M3 · SSE 弱网/后台断点续传事件缓存（按 run_id + event_id 缓存 5 分钟，带安全淘汰与取消守卫）。"""

import asyncio
import time
from collections.abc import AsyncIterator

from app.schemas.chat import SseEvent


class RunSession:
    """单次对话 run 的事件缓冲区与多订阅者广播通道。"""

    def __init__(self, run_id: str) -> None:
        self.run_id = run_id
        self.created_at = time.monotonic()
        self.finished_at: float | None = None
        self.events: list[SseEvent] = []
        self.is_finished = False
        self.is_cancelled = False
        self.task: asyncio.Task[None] | None = None
        self._condition = asyncio.Condition()

    async def publish(self, event: SseEvent) -> None:
        async with self._condition:
            self.events.append(event)
            self._condition.notify_all()

    async def finish(self) -> None:
        async with self._condition:
            if not self.is_finished:
                self.is_finished = True
                self.finished_at = time.monotonic()
            self._condition.notify_all()

    async def cancel(self) -> bool:
        """幂等取消：防止二次 cancel 打断 finally 中的 finish() 导致订阅者永久挂起。"""
        if self.is_cancelled or self.is_finished:
            return False
        self.is_cancelled = True
        task = self.task
        if task is not None and not task.done():
            task.cancel()
            return True
        return False

    async def subscribe(self, last_event_id: int = 0) -> AsyncIterator[SseEvent]:
        """先重放 event_id > last_event_id 的历史帧，再实时等待新帧直到结束。"""
        cursor = 0
        while True:
            async with self._condition:
                while cursor >= len(self.events) and not self.is_finished:
                    await self._condition.wait()

                batch = self.events[cursor:]
                cursor = len(self.events)
                finished = self.is_finished

            for ev in batch:
                if ev.event_id > last_event_id:
                    yield ev

            if finished and cursor >= len(self.events):
                break


class RunEventStore:
    """管理活跃及近期完成的 RunSession，支持基于 finished_at 的 TTL 与硬超时清理。"""

    def __init__(
        self,
        ttl_seconds: float = 300.0,
        max_sessions: int = 200,
        hard_active_ttl_seconds: float = 600.0,
    ) -> None:
        self._ttl_seconds = ttl_seconds
        self._max_sessions = max_sessions
        self._hard_active_ttl_seconds = hard_active_ttl_seconds
        self._sessions: dict[str, RunSession] = {}

    def _prune(self) -> None:
        now = time.monotonic()
        to_remove: list[str] = []

        for rid, sess in self._sessions.items():
            if sess.is_finished and sess.finished_at is not None:
                if (now - sess.finished_at) > self._ttl_seconds:
                    to_remove.append(rid)
            elif (now - sess.created_at) > self._hard_active_ttl_seconds:
                # 防止极少数异常僵死任务永久占内存
                if sess.task is not None and not sess.task.done():
                    sess.task.cancel()
                to_remove.append(rid)

        for rid in to_remove:
            self._sessions.pop(rid, None)

        if len(self._sessions) > self._max_sessions:
            # 仅先筛选已完成会话按 finished_at 淘汰，避免被活跃会话堵住淘汰逻辑
            finished_sessions = sorted(
                (s for s in self._sessions.values() if s.is_finished),
                key=lambda s: s.finished_at or s.created_at,
            )
            excess = len(self._sessions) - self._max_sessions
            for sess in finished_sessions[:excess]:
                self._sessions.pop(sess.run_id, None)

    def create(self, run_id: str) -> RunSession:
        self._prune()
        session = RunSession(run_id)
        self._sessions[run_id] = session
        return session

    def get(self, run_id: str) -> RunSession | None:
        self._prune()
        return self._sessions.get(run_id)

    async def cancel(self, run_id: str) -> bool:
        session = self._sessions.get(run_id)
        if session is None:
            return False
        return await session.cancel()

    async def cancel_all(self) -> None:
        """应用关闭（lifespan shutdown）时清理所有仍在运行的后台生成任务。"""
        tasks: list[asyncio.Task[None]] = []
        for sess in list(self._sessions.values()):
            await sess.cancel()
            if sess.task is not None and not sess.task.done():
                tasks.append(sess.task)
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)


run_event_store = RunEventStore()
