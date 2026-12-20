"""Reduce session events to a whitelist of local diagnostic facts."""

import json
import logging
import time
from collections import defaultdict, deque
from typing import cast

from myagent.agent.core.session import SessionRecordData, ToolCallData, ToolResultData
from myagent.agent.core.tool.tool import ToolErrorType
from myagent.agent.execption import MaxStepsExceededError
from myagent.infra.events.payload import SessionEventPayload

from lifeprism.adapters.agent.sessions import SessionError
from lifeprism.adapters.agent.tools import FileFailure
from lifeprism.contexts.chat.application.monitor import ChatMonitor, ToolOutcome
from lifeprism.infra.llm.stream import StreamError, TokenUsage

_LOG = logging.getLogger(__name__)


class RunMonitor:
    def __init__(self, store: ChatMonitor | None, run_id: str, model: str):
        self.store = store
        self.run_id = run_id
        self.started = time.monotonic()
        self.names: set[str] = set()
        self.pending: dict[str, deque[int]] = defaultdict(deque)
        self.ordinal = 0
        self.failure: str | None = None
        if store is not None:
            try:
                store.start(run_id, model)
            except Exception:
                self.store = None
                _LOG.warning("Unable to start local agent diagnostics")

    def observe(self, event: SessionEventPayload[SessionRecordData]) -> None:
        store = self.store
        data = event.session_record.data
        if isinstance(data, ToolCallData):
            self.ordinal += 1
        if store is None:
            return
        try:
            if isinstance(data, ToolCallData):
                self.pending[data.call_id].append(self.ordinal)
                # Unregistered names are arbitrary model output. Never persist them verbatim.
                name = data.tool_name if data.tool_name in self.names else "unknown"
                if name in ("write_diary", "write_mood", "write_custom_record"):
                    args: object = getattr(data, "arguments", None)
                    if isinstance(args, str):
                        try:
                            args = json.loads(args)
                        except ValueError:
                            args = None
                    action = (
                        cast(dict[str, object], args).get("action")
                        if isinstance(args, dict)
                        else None
                    )
                    if action in ("create", "update", "append", "edit"):
                        name = f"{name}.{action}"
                store.called(self.run_id, self.ordinal, name)
            elif isinstance(data, ToolResultData) and self.pending.get(data.call_id):
                ordinal = self.pending[data.call_id].popleft()
                outcome: ToolOutcome = "success"
                code = None
                if data.is_error:
                    code = data.error_type
                    if code is None and data.duration_ms is None:
                        # The kernel closes abandoned calls with a synthetic error result.
                        # Let the containing run distinguish cancellation from interruption.
                        return
                    outcome = "denied" if code == ToolErrorType.Permission_Denied else "failed"
                    if code not in {kind.value for kind in ToolErrorType}:
                        code = "tool_execution"
                    if code == "tool_execution" and (
                        data.diagnostic_code in FileFailure
                        or data.diagnostic_code == "record_conflict"
                    ):
                        code = data.diagnostic_code
                store.result(self.run_id, ordinal, outcome, data.duration_ms, code)
        except Exception:
            _LOG.warning("Unable to record local tool diagnostics")

    def describe_failure(self, exc: Exception) -> str:
        """Unwrap kernel errors without storing provider payloads or raw exception text."""
        cause: BaseException | None = exc
        for _ in range(8):
            if cause is None:
                break
            if isinstance(cause, SessionError):
                self.failure = "agent.session"
                return "无法读写会话文件。请检查数据目录下的 session/chat 文件、权限和磁盘空间"
            if isinstance(cause, StreamError):
                phase = "followup" if self.ordinal else "request"
                self.failure = f"{phase}.{cause.code}"
                return ("工具调用后未能继续回复。" if self.ordinal else "") + str(cause)
            if isinstance(cause, MaxStepsExceededError):
                self.failure = "agent.step_limit"
                return "已达到本轮执行步数上限。请拆分任务后再试"
            if isinstance(cause, TimeoutError):
                self.failure = "agent.timeout"
                return "本轮执行超时。请缩小任务范围后重试"
            cause = cause.__cause__
        self.failure = "agent.internal"
        return "助手执行中断。请稍后重试"

    def finish(self, usage: TokenUsage) -> None:
        store, self.store = self.store, None
        if store is not None:
            try:
                store.finish(
                    self.run_id,
                    int((time.monotonic() - self.started) * 1000),
                    self.failure,
                    usage.requests,
                    usage.reported,
                )
            except Exception:
                _LOG.warning("Unable to finish local agent diagnostics")
