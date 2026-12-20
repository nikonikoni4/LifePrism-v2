import threading
from dataclasses import replace
from datetime import UTC, datetime, timedelta
from pathlib import Path

import pytest

from lifeprism.bootstrap import AppContainer
from lifeprism.cli import parse_runtime_config
from lifeprism.contexts.activity.application import ActivityRecorder, Sample
from lifeprism.contexts.activity.domain import Window
from lifeprism.contexts.activity.infra import ActivitySyncAdapter
from lifeprism.infra.config import Settings
from lifeprism.runtime import running_backend
from lifeprism.shared import ClockPort, ValidationError, format_utc_us

EPOCH = datetime(2026, 1, 1, tzinfo=UTC)
CODEX = Window("Codex.exe", "task")


def sample(tick: int, last: int, window: Window = CODEX) -> Sample:
    return Sample(tick, last, window, EPOCH + timedelta(milliseconds=tick))


def test_checkpoint_idle_resume_sync_and_replay(tmp_path: Path) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path / "host")) as host,
        AppContainer.build(Settings.for_testing(tmp_path / "peer")) as peer,
    ):
        recorder = ActivityRecorder(host.activity_repository.save)
        for tick in range(0, 30_001, 1000):
            recorder.observe(sample(tick, 0))
        first = host.sync_store.get_changes_since(0, peer.instance_id)
        (initial,) = first.tables["window_activity"]
        adapter = ActivitySyncAdapter()
        adapter.validate_row(initial)
        assert initial.payload["ended_at"] == format_utc_us(EPOCH + timedelta(seconds=30))

        for tick in range(31_000, 185_000, 1000):
            recorder.observe(sample(tick, 0))
        assert not recorder.active
        for tick in range(185_000, 200_000, 1000):
            recorder.observe(sample(tick, 0, Window("Codex.exe", str(tick))))
        recorder.observe(sample(200_000, 199_500))
        recorder.observe(sample(201_000, 199_500, Window("Other.exe", "")))
        recorder.observe(sample(202_000, 199_500, Window("Other.exe", "")))
        recorder.close()
        second = host.sync_store.get_changes_since(first.max_seq, peer.instance_id)
        rows = second.tables["window_activity"]
        assert rows[0].pk == initial.pk
        assert [
            (r.payload["app"], r.payload["started_at"], r.payload["ended_at"]) for r in rows
        ] == [
            (
                name,
                format_utc_us(EPOCH + timedelta(seconds=start)),
                format_utc_us(EPOCH + timedelta(seconds=end)),
            )
            for name, start, end in [
                ("Codex.exe", 0, 180),
                ("Codex.exe", 199.5, 201),
                ("Other.exe", 201, 202),
            ]
        ]
        for row in rows:
            adapter.validate_row(row)
        bad = replace(
            initial, payload={**initial.payload, "ended_at": initial.payload["started_at"]}
        )
        with pytest.raises(ValidationError):
            adapter.validate_row(bad)
        with pytest.raises(ValidationError) as exc_info:
            peer.sync_store.apply_batch(first)
        assert exc_info.value.code == "WINDOWS_ONLY_TABLE"


def test_opt_in_and_final_poll_before_database_close(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    args = ["serve", "--data-dir", str(tmp_path), "--disable-sync-host"]
    defaults, _, _ = parse_runtime_config(args, env={})
    assert not defaults.monitor_activity
    assert defaults.idle_seconds == 180
    enabled, _, _ = parse_runtime_config(args, env={"LIFEPRISM_MONITOR_ACTIVITY": "1"})
    assert enabled.monitor_activity
    with pytest.raises(ValueError, match="idle_seconds"):
        parse_runtime_config([*args, "--idle-seconds", "0"], env={})
    config, _, _ = parse_runtime_config(
        [*args, "--monitor-activity", "--idle-seconds", "3"], env={}
    )
    ready = threading.Event()

    class Source:
        def __init__(self, clock: ClockPort) -> None:
            self.tick = -1000

        def close(self) -> None:
            pass

        def sample(self, *, active: bool, timeout_ms: int) -> Sample:
            assert timeout_ms == 3000
            self.tick += 1000
            ready.set()
            return sample(self.tick, 0)

    monkeypatch.setattr("lifeprism.runtime.WindowsActivitySource", Source)
    with running_backend(config):
        assert ready.wait(3)
    with AppContainer.build(config.settings) as reopened, reopened.db.read() as db:
        row = db.execute("SELECT * FROM window_activity").fetchone()
        assert row["app"] == CODEX.app
        assert row["started_at"] == format_utc_us(EPOCH)
        assert format_utc_us(EPOCH) < row["ended_at"] <= format_utc_us(EPOCH + timedelta(seconds=3))


def test_window_activity_is_windows_only_on_sync_push(tmp_path: Path) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path / "host")) as host,
        AppContainer.build(Settings.for_testing(tmp_path / "peer")) as peer,
    ):
        recorder = ActivityRecorder(host.activity_repository.save)
        for tick in range(0, 30_001, 1000):
            recorder.observe(sample(tick, 0))
        batch = host.sync_store.get_changes_since(0, peer.instance_id)
        assert len(batch.tables["window_activity"]) == 1
        with pytest.raises(ValidationError) as exc_info:
            peer.sync_store.apply_batch(batch)
        assert exc_info.value.code == "WINDOWS_ONLY_TABLE"
