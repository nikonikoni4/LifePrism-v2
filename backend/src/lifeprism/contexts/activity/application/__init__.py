from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass, replace
from datetime import datetime, timedelta

from lifeprism.contexts.activity.domain import ActivityState, Span, Window
from lifeprism.shared import new_uuid7

DEFAULT_IDLE_SECONDS = 180
# At a 1s polling interval this is a discontinuity, e.g. suspend or a stalled worker.
_MAX_POLL_GAP_MS = 10_000
_CHECKPOINT = timedelta(seconds=30)


@dataclass(frozen=True, slots=True)
class Sample:
    tick_ms: int
    last_input_ms: int
    window: Window | None
    utc: datetime


@dataclass(frozen=True, slots=True)
class Segment:
    id: str
    window: Window
    start: datetime
    end: datetime


class ActivityRecorder:
    """One session. Keep contiguous spans together and checkpoint the same row."""

    def __init__(
        self,
        save: Callable[[Segment], None],
        idle_seconds: int = DEFAULT_IDLE_SECONDS,
        *,
        poll_interval: int = 1,
    ):
        self._save = save
        self._state: ActivityState | None = None
        self._origin: datetime | None = None
        self._open: Segment | None = None
        self._saved_end: datetime | None = None
        self._accounted_until: datetime | None = None
        self.configure(idle_seconds, poll_interval)

    def configure(self, idle_seconds: int, poll_interval: int) -> None:
        if idle_seconds <= 0 or poll_interval <= 0:
            raise ValueError("Idle timeout and poll interval must be positive")
        self._timeout = idle_seconds * 1000
        # A scheduled poll also includes sampling, persistence and OS scheduling time.
        self._max_gap_ms = max(_MAX_POLL_GAP_MS, (poll_interval + 2) * 1000)
        state = self._state
        if state and state.owner and state.seen_input is not None:
            remaining = max(0, state.seen_input + self._timeout - state.tick_ms)
            self._state = replace(
                state, remaining_ms=remaining, owner=state.owner if remaining else None
            )

    @property
    def active(self) -> bool:
        return self._state is not None and self._state.owner is not None

    def _checkpoint(self) -> None:
        if self._open and self._open.end != self._saved_end:
            self._save(self._open)
            self._saved_end = self._open.end

    def close(self) -> None:
        self._checkpoint()
        self._open = None
        self._saved_end = None
        self._state = None
        self._origin = None

    def _append(self, span: Span, origin: datetime) -> None:
        start = origin + timedelta(milliseconds=span.start_ms)
        end = origin + timedelta(milliseconds=span.end_ms)
        # A backwards clock correction can revisit already credited UTC time.
        if self._accounted_until is not None:
            start = max(start, self._accounted_until)
            if end <= start:
                return
        if self._open and self._open.window == span.window and self._open.end == start:
            self._open = replace(self._open, end=end)
        else:
            self._checkpoint()
            self._open = Segment(new_uuid7(), span.window, start, end)
            self._saved_end = None
        self._accounted_until = end
        if end - (self._saved_end or self._open.start) >= _CHECKPOINT:
            self._checkpoint()

    def observe(self, sample: Sample) -> None:
        tick, last = sample.tick_ms, sample.last_input_ms
        origin = sample.utc - timedelta(milliseconds=tick)
        state = self._state
        if state is None or self._origin is None:
            remaining = max(0, last + self._timeout - tick) if sample.window else 0
            self._state = ActivityState(tick, remaining, sample.window if remaining else None, last)
            self._origin = origin
            return

        # Map ticks onto one fixed UTC timeline. Never fill a sleep or clock jump.
        if not 0 <= tick - state.tick_ms <= self._max_gap_ms or abs(
            origin - self._origin
        ) > timedelta(seconds=2):
            self.close()
            self._origin = origin
            self._state = ActivityState(tick, 0, None, last)
            return

        updated, spans = state.advance(tick, last, sample.window, self._timeout)
        for span in spans:
            self._append(span, self._origin)
        if self._open and self._open.window != updated.owner:
            self._checkpoint()
            self._open = None
            self._saved_end = None
        self._state = updated
