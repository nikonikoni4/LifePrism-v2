"""Local execution diagnostics, independent of the model runtime and of evaluation."""

from dataclasses import dataclass
from datetime import datetime
from typing import Literal, Protocol

from lifeprism.contexts.chat.application import State

ToolOutcome = Literal["success", "failed", "denied", "interrupted", "cancelled", "running"]


@dataclass(frozen=True)
class MonitoredCall:
    name: str
    outcome: ToolOutcome
    duration_ms: int | None
    failure: str | None


@dataclass(frozen=True)
class MonitoredRun:
    number: int
    attempt: int
    started_at: datetime
    model: str
    state: State
    duration_ms: int | None
    failure: str | None
    input_tokens: int | None
    output_tokens: int | None
    requests: int
    reported: int
    calls: list[MonitoredCall]
    trace_id: str | None = None
    trace_turn: int | None = None


@dataclass(frozen=True)
class RunTotals:
    total: int
    completed: int
    failed: int
    cancelled: int
    interrupted: int
    running: int
    average_ms: float | None
    input_tokens: int | None
    output_tokens: int | None
    requests: int
    reported: int


@dataclass(frozen=True)
class ToolTotals:
    name: str
    success: int
    failed: int
    denied: int
    interrupted: int
    cancelled: int
    running: int
    average_ms: float | None


@dataclass(frozen=True)
class MonitorPage:
    models: list[str]
    tools: list[str]
    totals: RunTotals
    by_tool: list[ToolTotals]
    runs: list[MonitoredRun]


class ChatMonitor(Protocol):
    def start(self, run_id: str, model: str) -> None: ...

    def called(self, run_id: str, ordinal: int, name: str) -> None: ...

    def result(
        self,
        run_id: str,
        ordinal: int,
        outcome: ToolOutcome,
        duration_ms: int | None,
        failure: str | None,
    ) -> None: ...

    def finish(
        self, run_id: str, duration_ms: int, failure: str | None, requests: int, reported: int
    ) -> None: ...

    def page(
        self, start: str, end: str, model: str | None, tool: str | None, offset: int, limit: int
    ) -> MonitorPage: ...
