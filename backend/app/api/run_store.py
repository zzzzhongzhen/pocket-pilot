"""M3/M4 · SSE 弱网/后台断点续传与 interrupt 挂起恢复事件缓存。"""

import asyncio
import time
from collections.abc import AsyncIterator
from typing import Any

from app.schemas.chat import SseEvent


class RunSession:
    """单次对话 run 的事件缓冲区、interrupt 挂起态与多订阅者广播通道。"""

    def __init__(
        self,
        run_id: str,
        *,
        thread_id: str = "",
        memory_context: list[str] | None = None,
    ) -> None:
        self.run_id = run_id
        self.thread_id = thread_id
        self.memory_context = list(memory_context or [])
        self.created_at = time.monotonic()
        self.finished_at: float | None = None
        self.events: list[SseEvent] = []
        self.next_event_id: int = 0
        self.is_finished = False
        self.is_cancelled = False
        self.waiting_action: dict[str, Any] | None = None
        self.consumed_idempotency_keys: dict[str, int] = {}
        self.task: asyncio.Task[None] | None = None
        self.timeout_task: asyncio.Task[None] | None = None
        self._condition = asyncio.Condition()

    def allocate_event_id(self) -> int:
        self.next_event_id += 1
        return self.next_event_id

    async def publish(self, event: SseEvent) -> None:
        async with self._condition:
            if event.event_id > self.next_event_id:
                self.next_event_id = event.event_id
            self.events.append(event)
            self._condition.notify_all()

    async def pause_for_action(self, action_payload: dict[str, Any]) -> None:
        """进入 LangGraph interrupt 挂起态，通知当前 SSE 订阅波次优雅结束但不终结整个 run。"""
        async with self._condition:
            self.waiting_action = dict(action_payload)
            self._condition.notify_all()

    async def resume_from_action(self, idempotency_key: str) -> int:
        """清除挂起态准备续跑，并返回本次恢复波次的起始 event_id 游标。"""
        async with self._condition:
            self.waiting_action = None
            start_cursor = self.next_event_id
            self.consumed_idempotency_keys[idempotency_key] = start_cursor
            if self.timeout_task is not None and not self.timeout_task.done():
                self.timeout_task.cancel()
                self.timeout_task = None
            self._condition.notify_all()
            return start_cursor

    async def finish(self) -> None:
        async with self._condition:
            self.waiting_action = None
            if not self.is_finished:
                self.is_finished = True
                self.finished_at = time.monotonic()
            if self.timeout_task is not None and not self.timeout_task.done():
                self.timeout_task.cancel()
                self.timeout_task = None
            self._condition.notify_all()

    async def cancel(self) -> bool:
        """幂等取消：防止二次 cancel 打断 finally 中的 finish() 导致订阅者永久挂起。"""
        if self.is_cancelled or self.is_finished:
            return False
        self.is_cancelled = True
        if self.timeout_task is not None and not self.timeout_task.done():
            self.timeout_task.cancel()
            self.timeout_task = None
        task = self.task
        if task is not None and not task.done():
            task.cancel()
            return True
        await self.finish()
        return True

    async def subscribe(self, last_event_id: int = 0) -> AsyncIterator[SseEvent]:
        """先重放 event_id > last_event_id 的历史帧，再实时等待新帧直到本波挂起或会话结束。"""
        cursor = 0
        while True:
            async with self._condition:
                while (
                    cursor >= len(self.events)
                    and not self.is_finished
                    and self.waiting_action is None
                ):
                    await self._condition.wait()

                batch = self.events[cursor:]
                cursor = len(self.events)
                finished = self.is_finished
                paused = self.waiting_action is not None

            for ev in batch:
                if ev.event_id > last_event_id:
                    yield ev

            if (finished or paused) and cursor >= len(self.events):
                break


class RunEventStore:
    """管理活跃、挂起及近期完成的 RunSession，支持基于 finished_at 的 TTL 与硬超时清理。"""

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
                if sess.task is not None and not sess.task.done():
                    sess.task.cancel()
                if sess.timeout_task is not None and not sess.timeout_task.done():
                    sess.timeout_task.cancel()
                to_remove.append(rid)

        for rid in to_remove:
            self._sessions.pop(rid, None)

        if len(self._sessions) > self._max_sessions:
            finished_sessions = sorted(
                (s for s in self._sessions.values() if s.is_finished),
                key=lambda s: s.finished_at or s.created_at,
            )
            excess = len(self._sessions) - self._max_sessions
            for sess in finished_sessions[:excess]:
                self._sessions.pop(sess.run_id, None)

    def create(
        self,
        run_id: str,
        *,
        thread_id: str = "",
        memory_context: list[str] | None = None,
    ) -> RunSession:
        self._prune()
        session = RunSession(
            run_id,
            thread_id=thread_id,
            memory_context=memory_context,
        )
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
