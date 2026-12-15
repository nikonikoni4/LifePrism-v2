"""Input-based activity accounting. See backend/formal/activity.qnt."""

from __future__ import annotations

from dataclasses import dataclass


@dataclass(slots=True)
class InputClock:
    """Only keep device activity time and one bit for typematic suppression."""

    last: int | None = None
    _down: bool = False

    def key(self, tick: int, *, released: bool) -> None:
        if released or not self._down:
            self.last = tick
        self._down = not released

    def mouse(self, tick: int, *, device: bool) -> None:
        if device:
            self.last = tick


@dataclass(frozen=True, slots=True)
class Window:
    app: str
    title: str


@dataclass(frozen=True, slots=True)
class Span:
    window: Window
    start_ms: int
    end_ms: int


@dataclass(frozen=True, slots=True)
class ActivityState:
    tick_ms: int
    remaining_ms: int
    owner: Window | None
    seen_input: int | None = None

    def advance(
        self, now: int, last_input: int, window: Window | None, timeout: int
    ) -> tuple[ActivityState, tuple[Span, ...]]:
        """Account [tick, now) in uptime milliseconds. Only a new input renews time."""
        if now < self.tick_ms or last_input > now or timeout <= 0:
            raise ValueError("Invalid activity sample")
        if window is None:
            return ActivityState(now, 0, None, last_input), ()

        deadline = self.tick_ms + self.remaining_ms
        # MSG.time has coarse resolution. An event can arrive just after the poll
        # but carry the same timestamp. Do not replay it on subsequent polls.
        renewed = last_input > self.tick_ms or (
            last_input == self.tick_ms
            and self.seen_input is not None
            and self.seen_input < last_input
        )
        split = renewed and (self.owner is None or last_input > deadline)
        expiry = last_input + timeout if renewed else deadline
        end = min(now, deadline if split else expiry)
        spans: list[Span] = []
        if self.owner is not None and end > self.tick_ms:
            spans.append(Span(self.owner, self.tick_ms, end))
        # A poll can observe both expiration and a later return. Never bridge that gap.
        if split and last_input < now:
            spans.append(Span(window, last_input, min(now, expiry)))
        remaining = max(0, expiry - now)
        return ActivityState(now, remaining, window if remaining else None, last_input), tuple(
            spans
        )
