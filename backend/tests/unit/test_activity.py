from datetime import UTC, datetime, timedelta

from hypothesis import settings
from hypothesis import strategies as st
from hypothesis.stateful import RuleBasedStateMachine, invariant, rule

from lifeprism.adapters.windows_activity import input_tick
from lifeprism.contexts.activity.application import ActivityRecorder, Sample, Segment
from lifeprism.contexts.activity.domain import ActivityState, InputClock, Span, Window

CODEX = Window("Codex.exe", "running")


def test_repeated_make_and_device_less_mouse_cannot_keep_session_alive() -> None:
    clock = InputClock()
    clock.key(0, released=False)
    for t in range(33, 240_000, 33):
        clock.key(t, released=False)
        clock.mouse(t, device=False)
    assert clock.last == 0
    clock.key(240_000, released=True)
    assert clock.last == 240_000
    clock.key(240_050, released=False)
    clock.mouse(240_100, device=True)
    assert clock.last == 240_100


def test_codex_output_never_extends_idle_deadline() -> None:
    state = ActivityState(0, 180_000, CODEX)
    changed = Window("Codex.exe", "updated title")
    state, spans = state.advance(179_000, 0, changed, 180_000)
    assert spans == (Span(CODEX, 0, 179_000),)
    state, spans = state.advance(181_000, 0, CODEX, 180_000)
    assert spans == (Span(changed, 179_000, 180_000),)
    assert state.owner is None
    state, spans = state.advance(240_000, 0, changed, 180_000)
    assert state.owner is None
    assert spans == ()


def test_exact_threshold_and_missed_idle_transition() -> None:
    state = ActivityState(179_999, 1, CODEX)
    idle, spans = state.advance(180_000, 0, CODEX, 180_000)
    assert idle.owner is None
    assert spans == (Span(CODEX, 179_999, 180_000),)
    resumed, spans = state.advance(180_500, 180_400, CODEX, 180_000)
    assert resumed.owner == CODEX
    assert spans == (Span(CODEX, 179_999, 180_000), Span(CODEX, 180_400, 180_500))


def test_new_input_delivered_on_previous_poll_tick() -> None:
    saved: list[Segment] = []
    recorder = ActivityRecorder(saved.append, idle_seconds=3)
    epoch = datetime(2026, 1, 1, tzinfo=UTC)
    recorder.observe(Sample(4000, 0, None, epoch))
    recorder.observe(Sample(5000, 4000, CODEX, epoch + timedelta(seconds=1)))
    assert recorder.active
    recorder.observe(Sample(7000, 4000, CODEX, epoch + timedelta(seconds=3)))
    assert not recorder.active
    assert [(s.start, s.end) for s in saved] == [(epoch, epoch + timedelta(seconds=3))]


def test_slow_poll_keeps_jitter_but_excludes_sleep_and_idle() -> None:
    saved: list[Segment] = []
    recorder = ActivityRecorder(saved.append, idle_seconds=15, poll_interval=10)
    epoch = datetime(2026, 1, 1, tzinfo=UTC)
    for tick in (0, 10020, 20050, 90000):
        recorder.observe(Sample(tick, 0, CODEX, epoch + timedelta(milliseconds=tick)))
    recorder.close()
    assert [(s.start, s.end) for s in saved] == [(epoch, epoch + timedelta(seconds=15))]


def test_live_timeout_change_keeps_original_input_and_never_revives_idle() -> None:
    saved: list[Segment] = []
    recorder = ActivityRecorder(saved.append, idle_seconds=30)
    epoch = datetime(2026, 1, 1, tzinfo=UTC)
    recorder.observe(Sample(0, 0, CODEX, epoch))
    recorder.observe(Sample(5000, 0, CODEX, epoch + timedelta(seconds=5)))
    recorder.configure(idle_seconds=8, poll_interval=10)
    recorder.observe(Sample(15020, 0, CODEX, epoch + timedelta(milliseconds=15020)))
    assert not recorder.active
    recorder.configure(idle_seconds=60, poll_interval=1)
    recorder.observe(Sample(16000, 0, CODEX, epoch + timedelta(seconds=16)))
    assert not recorder.active
    recorder.close()
    assert [(s.start, s.end) for s in saved] == [(epoch, epoch + timedelta(seconds=8))]


def test_last_input_wraps_every_49_days() -> None:
    assert input_tick(2**32 + 500, 2**32 - 100) == 2**32 - 100
    assert input_tick(2**33 + 500, 450) == 2**33 + 450


def test_locked_sleep_restart_and_clock_changes_do_not_bridge_time() -> None:
    saved: list[Segment] = []
    recorder = ActivityRecorder(saved.append)
    epoch = datetime(2026, 1, 1, tzinfo=UTC)

    def poll(t: int, last: int, window: Window | None = CODEX, jump: int = 0) -> None:
        recorder.observe(Sample(t * 1000, last * 1000, window, epoch + timedelta(seconds=t + jump)))

    poll(0, 0)
    poll(1, 0)
    poll(2, 0, None)
    poll(3, 0)
    assert not recorder.active
    poll(4, 4)
    poll(5, 4)
    poll(70, 4)
    assert not recorder.active
    poll(71, 71)
    poll(72, 71)
    poll(73, 71, jump=3600)
    assert not recorder.active
    recorder.close()
    poll(500, 71)
    assert not recorder.active
    recorder.close()
    assert [(s.start - epoch, s.end - epoch) for s in saved] == [
        (timedelta(seconds=start), timedelta(seconds=start + 1)) for start in (0, 4, 71)
    ]


def test_backward_wall_clock_jump_cannot_duplicate_usage() -> None:
    saved: list[Segment] = []
    recorder = ActivityRecorder(saved.append)
    epoch = datetime(2026, 1, 1, tzinfo=UTC)
    for tick, wall in [(0, 0), (5, 5), (6, 1), (7, 2), (8, 3), (11, 6)]:
        recorder.observe(Sample(tick * 1000, tick * 1000, CODEX, epoch + timedelta(seconds=wall)))
    recorder.close()
    assert [(s.start - epoch, s.end - epoch) for s in saved] == [
        (timedelta(), timedelta(seconds=5)),
        (timedelta(seconds=5), timedelta(seconds=6)),
    ]


class ActivityMachine(RuleBasedStateMachine):
    """Compare each poll against a discrete per-millisecond reference clock."""

    def __init__(self) -> None:
        super().__init__()
        self.state = ActivityState(0, 3, CODEX, 0)
        self.now = 0
        self.last = 0
        self.deadline = 3
        self.input = InputClock(last=0)
        self.down = False

    @rule(
        delay=st.integers(1, 12),
        age=st.one_of(st.none(), st.integers(0, 11)),
        kind=st.sampled_from(["mouse", "down", "up", "injected"]),
        window=st.sampled_from(
            [CODEX, Window("Codex.exe", "new output"), Window("Other", ""), None]
        ),
    )
    def poll(self, delay: int, age: int | None, kind: str, window: Window | None) -> None:
        end = self.now + delay
        previous_input = self.last
        if age is not None:
            at = end - min(age, delay)
            if kind in {"down", "up"}:
                self.input.key(at, released=kind == "up")
            else:
                self.input.mouse(at, device=kind == "mouse")
            if kind == "mouse" or kind == "up" or (kind == "down" and not self.down):
                self.last = at
            if kind in {"down", "up"}:
                self.down = kind == "down"
        assert self.input.last is not None
        assert self.input.last == self.last
        updated, spans = self.state.advance(end, self.input.last, window, 3)
        expected: list[int] = []
        if window is None:
            self.deadline = end
        else:
            if previous_input < self.last == self.now:
                self.deadline = self.now + 3
            for tick in range(self.now, end):
                if tick < self.deadline:
                    expected.append(tick)
                if tick + 1 == self.last:
                    self.deadline = tick + 1 + 3
        assert all(self.now <= s.start_ms < s.end_ms <= end for s in spans)
        assert [tick for s in spans for tick in range(s.start_ms, s.end_ms)] == expected
        assert updated.owner == (window if self.deadline > end else None)
        self.state, self.now = updated, end

    @invariant()
    def matches_quint(self) -> None:
        assert self.state.remaining_ms == max(0, self.deadline - self.now)
        assert (self.state.owner is None) == (self.state.remaining_ms == 0)


TestActivityMachine = ActivityMachine.TestCase
TestActivityMachine.settings = settings(max_examples=120, stateful_step_count=60, deadline=None)
