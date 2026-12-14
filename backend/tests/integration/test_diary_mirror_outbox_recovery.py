from __future__ import annotations

import asyncio
import contextlib
import os
import subprocess
import sys
import threading
import time
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any, cast, override

import httpx
import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient

from lifeprism.adapters.http import create_http_app
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.diary.application import DiaryMirrorService, DiaryService
from lifeprism.contexts.diary.domain import (
    DiaryEntry,
    DiaryMirrorState,
    DiskDiaryFile,
    DiskFileStat,
    MirrorOutboxTask,
)
from lifeprism.contexts.diary.infra import (
    LocalDiaryFileStore,
    SqliteDiaryConflictRepository,
    SqliteDiaryMirrorOutboxRepository,
    SqliteDiaryMirrorStateRepository,
    SqliteDiaryRepository,
)
from lifeprism.infra.config import Settings
from lifeprism.infra.db import Database
from lifeprism.runtime import BackendRuntime, RuntimeConfig
from lifeprism.shared import (
    ExpectedVersion,
    LocalDate,
    format_utc_us,
    sha256_bytes,
    sha256_text,
)

_SRC_DIR = Path(__file__).resolve().parents[2] / "src"


def _run_crash_subprocess(script: str, *args: str) -> subprocess.CompletedProcess[str]:
    env = dict(os.environ)
    existing = env.get("PYTHONPATH", "")
    env["PYTHONPATH"] = f"{_SRC_DIR}{os.pathsep}{existing}" if existing else str(_SRC_DIR)
    return subprocess.run(
        [sys.executable, "-c", script, *args],
        env=env,
        capture_output=True,
        text=True,
        timeout=20,
        check=False,
    )


class _MutableClock:
    def __init__(self, start: datetime | None = None) -> None:
        self._now = start or datetime(2026, 12, 14, 10, 0, 0, tzinfo=UTC)

    def now_utc(self) -> datetime:
        return self._now

    def advance(self, seconds: int) -> None:
        self._now += timedelta(seconds=seconds)

    def set_now(self, dt: datetime) -> None:
        self._now = dt


def _set_mtime(path: Path, dt: datetime) -> None:
    ts = dt.timestamp()
    os.utime(path, (ts, ts))


def _make_client(app: FastAPI) -> httpx.Client:
    return cast(httpx.Client, TestClient(app, base_url="http://127.0.0.1"))


def _json_obj(resp: httpx.Response) -> dict[str, Any]:
    return cast(dict[str, Any], resp.json())


def test_repro_window1_external_edit_after_read_must_never_be_silently_overwritten(
    tmp_path: Path,
) -> None:
    """Window 1: external editor writes new content after read() and before replacement."""
    clk = _MutableClock()
    d = LocalDate("2026-12-14")

    class _ExternalEditAfterReadFileStore(LocalDiaryFileStore):
        def __init__(self, diary_dir: Path) -> None:
            super().__init__(diary_dir, retry_sleep=lambda _: None)
            self.inject_once = False

        @override
        def read(self, diary_date: LocalDate) -> DiskDiaryFile:
            res = super().read(diary_date)
            if self.inject_once and diary_date == d:
                self.inject_once = False
                p = self.path_for_date(diary_date)
                p.write_text("fresh external edit after read", encoding="utf-8")
                _set_mtime(p, clk.now_utc() + timedelta(seconds=1))
            return res

    with Database(tmp_path / "w1.db", device_prefix="win", clock=clk) as db:
        diary_repo = SqliteDiaryRepository(db)
        conflict_repo = SqliteDiaryConflictRepository(db)
        mirror_state_repo = SqliteDiaryMirrorStateRepository(db)
        outbox_repo = SqliteDiaryMirrorOutboxRepository(db)
        file_store = _ExternalEditAfterReadFileStore(tmp_path / "diary")
        mirror = DiaryMirrorService(
            diary_repo=diary_repo,
            conflict_repo=conflict_repo,
            mirror_state_repo=mirror_state_repo,
            outbox_repo=outbox_repo,
            file_store=file_store,
            uow=db,
            clock=db.clock,
            instance_id=db.instance_id,
        )
        svc = DiaryService(
            diary_repo=diary_repo,
            conflict_repo=conflict_repo,
            uow=db,
            clock=db.clock,
            instance_id=db.instance_id,
            mirror_service=mirror,
        )

        v1 = svc.save_diary(
            str(d), "v1 base", expected=ExpectedVersion.absent(db.instance_id)
        ).entry
        clk.advance(10)
        # DB updates to v2, external editor races right after read()
        diary_repo.save(
            v1.edit(content_md="v2 from db", now_utc=clk.now_utc(), actor=db.instance_id)
        )
        file_store.inject_once = True
        mirror.reconcile_date(str(d))

        # The new external text MUST be recoverable in diary body or conflict copies (never lost!)
        cur = svc.get_diary(str(d))
        conflicts = svc.list_conflicts(diary_date=str(d))
        preserved = {c.content_md for c in conflicts}
        if cur is not None:
            preserved.add(cur.content_md)
        assert "fresh external edit after read" in preserved


def test_repro_window2_crash_after_disk_replace_before_state_save_preserves_external_text(
    tmp_path: Path,
) -> None:
    """Window 2: failure after disk replace and before saving mirror state must not lose conflict copy."""
    clk = _MutableClock()
    d = LocalDate("2026-12-14")

    class _FailNextSaveMirrorStateRepo(SqliteDiaryMirrorStateRepository):
        def __init__(self, db: Database) -> None:
            super().__init__(db)
            self.fail_next_save = False

        @override
        def save(self, state: DiaryMirrorState) -> None:
            if self.fail_next_save:
                self.fail_next_save = False
                raise RuntimeError("simulated crash before mirror_state save")
            super().save(state)

    with Database(tmp_path / "w2.db", device_prefix="win", clock=clk) as db:
        diary_repo = SqliteDiaryRepository(db)
        conflict_repo = SqliteDiaryConflictRepository(db)
        mirror_state_repo = _FailNextSaveMirrorStateRepo(db)
        outbox_repo = SqliteDiaryMirrorOutboxRepository(db)
        file_store = LocalDiaryFileStore(tmp_path / "diary", retry_sleep=lambda _: None)
        mirror = DiaryMirrorService(
            diary_repo=diary_repo,
            conflict_repo=conflict_repo,
            mirror_state_repo=mirror_state_repo,
            outbox_repo=outbox_repo,
            file_store=file_store,
            uow=db,
            clock=db.clock,
            instance_id=db.instance_id,
        )
        svc = DiaryService(
            diary_repo=diary_repo,
            conflict_repo=conflict_repo,
            uow=db,
            clock=db.clock,
            instance_id=db.instance_id,
            mirror_service=mirror,
        )

        v1 = svc.save_diary(
            str(d), "v1 base", expected=ExpectedVersion.absent(db.instance_id)
        ).entry
        p = file_store.path_for_date(d)
        ext_dt = clk.now_utc() + timedelta(seconds=5)
        clk.advance(30)
        diary_repo.save(
            v1.edit(content_md="v2 db wins", now_utc=clk.now_utc(), actor=db.instance_id)
        )
        p.write_text("external text that must survive", encoding="utf-8")
        _set_mtime(p, ext_dt)

        mirror_state_repo.fail_next_save = True
        with contextlib.suppress(RuntimeError):
            mirror.reconcile_date(str(d))

        # Reconcile again (simulating restart) -> external original MUST still exist as conflict copy!
        mirror.reconcile_date(str(d))
        conflicts = svc.list_conflicts(diary_date=str(d))
        assert [c.content_md for c in conflicts] == ["external text that must survive"]


def test_repro_window3_locked_file_on_local_put_returns_200_pending_and_surfaces_in_health(
    tmp_path: Path,
    monkeypatch: Any,
) -> None:
    """Window 3: PermissionError on mirror during local PUT must return 200 pending_retry + health error."""
    clk = _MutableClock()
    local_key = "mirror-w3-key"
    settings = Settings.for_testing(tmp_path / "w3", device_prefix="win")

    with AppContainer.build(settings, clock=clk, retry_sleep=lambda _: None) as container:
        app = create_http_app(container, local_api_token=local_key)
        headers = {"X-LifePrism-Token": local_key}
        win_id = str(container.instance_id)

        def _always_locked(*_args: Any, **_kwargs: Any) -> None:
            raise PermissionError("Locked by external app")

        monkeypatch.setattr(os, "replace", _always_locked)
        monkeypatch.setattr(os, "rename", _always_locked)

        with _make_client(app) as client:
            r_put = client.put(
                "/api/v1/diaries/2026-12-14",
                json={
                    "content_md": "saved in db while file locked",
                    "expected_state": "absent",
                    "expected_sync_seq": 0,
                    "expected_instance_id": win_id,
                },
                headers=headers,
            )
            assert r_put.status_code == 200
            body = _json_obj(r_put)
            assert body["content_md"] == "saved in db while file locked"
            assert body["mirror_status"] == "pending_retry"
            assert body["mirror_error"] is not None

            r_health = client.get("/api/v1/health", headers=headers)
            assert r_health.status_code == 200
            health = _json_obj(r_health)
            assert "2026-12-14" in health["mirror_errors"]
            assert health["mirror_pending_count"] >= 1


def test_b01_subprocess_crash_after_save_commit_before_drain_recovers_on_restart(
    tmp_path: Path,
) -> None:
    """B01: Hard os._exit(1) after save_diary DB commit and before drain_date recovers cleanly."""
    data_dir = tmp_path / "b01"
    script = """
import os, sys
from pathlib import Path
from lifeprism.bootstrap import AppContainer
from lifeprism.infra.config import Settings
from lifeprism.shared import ExpectedVersion

settings = Settings.for_testing(Path(sys.argv[1]), device_prefix="win")
app = AppContainer.build(settings, retry_sleep=lambda _: None)
assert app.diary_mirror is not None
app.diary_mirror.drain_date = lambda _date: os._exit(42)
app.diary_service.save_diary(
    "2026-12-14",
    "committed before crash",
    expected=ExpectedVersion.absent(app.instance_id),
)
"""
    proc = _run_crash_subprocess(script, str(data_dir))
    assert proc.returncode == 42, f"stderr={proc.stderr}"

    settings = Settings.for_testing(data_dir, device_prefix="win")
    md_path = settings.paths.diary_dir / "2026" / "12" / "2026-12-14.md"
    assert not md_path.exists()

    with AppContainer.build(settings, retry_sleep=lambda _: None) as restarted:
        assert restarted.diary_mirror is not None
        assert restarted.diary_mirror.health_snapshot().pending_count == 1
        report = restarted.diary_mirror.recover_pending()
        assert not report.has_errors
        assert md_path.read_text(encoding="utf-8") == "committed before crash"
        snap = restarted.diary_mirror.health_snapshot()
        assert snap.pending_count == 0
        assert snap.review_count == 0
        assert snap.errors == {}


def test_b02_locked_file_returns_200_pending_and_retry_due_recovers_cleanly(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """B02: First write locked -> HTTP 200 pending_retry + health error; unlock + retry_due heals."""
    clk = _MutableClock()
    local_key = "b02-key"
    settings = Settings.for_testing(tmp_path / "b02", device_prefix="win")

    with AppContainer.build(settings, clock=clk, retry_sleep=lambda _: None) as container:
        assert container.diary_mirror is not None
        app = create_http_app(container, local_api_token=local_key)
        headers = {"X-LifePrism-Token": local_key}
        win_id = str(container.instance_id)

        real_rename = os.rename
        locked = True

        def _maybe_locked(src: Any, dst: Any) -> None:
            if locked:
                raise PermissionError("Locked by external editor")
            real_rename(src, dst)

        monkeypatch.setattr(os, "rename", _maybe_locked)

        with _make_client(app) as client:
            r_put = client.put(
                "/api/v1/diaries/2026-12-14",
                json={
                    "content_md": "saved despite lock",
                    "expected_state": "absent",
                    "expected_sync_seq": 0,
                    "expected_instance_id": win_id,
                },
                headers=headers,
            )
            assert r_put.status_code == 200
            put_body = _json_obj(r_put)
            assert put_body["mirror_status"] == "pending_retry"
            assert put_body["mirror_error_code"] == "MIRROR_FILE_LOCKED"
            assert str(tmp_path) not in str(put_body["mirror_error"])

            h1 = _json_obj(client.get("/api/v1/health", headers=headers))
            assert h1["mirror_pending_count"] == 1
            assert h1["mirror_review_count"] == 0
            assert "2026-12-14" in h1["mirror_errors"]

            # Unlock, advance past backoff window, and trigger retry_due()
            locked = False
            clk.advance(5)
            report = container.diary_mirror.retry_due()
            assert not report.has_errors

            md_path = settings.paths.diary_dir / "2026" / "12" / "2026-12-14.md"
            assert md_path.read_text(encoding="utf-8") == "saved despite lock"
            h2 = _json_obj(client.get("/api/v1/health", headers=headers))
            assert h2["mirror_pending_count"] == 0
            assert h2["mirror_review_count"] == 0
            assert h2["mirror_errors"] == {}


def test_b05_subprocess_crash_after_phase1_conflict_db_wins_recovers_without_duplicates(
    tmp_path: Path,
) -> None:
    """B05: Hard os._exit after Phase 1 conflict_db_wins commit recovers with 1 conflict & 1 VV."""
    data_dir = tmp_path / "b05"
    script = """
import os, sys
from datetime import UTC, datetime, timedelta
from pathlib import Path
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.diary.infra import SqliteDiaryRepository
from lifeprism.infra.config import Settings
from lifeprism.shared import ExpectedVersion, LocalDate

class Clk:
    def __init__(self) -> None:
        self._now = datetime(2026, 12, 14, 10, 0, 0, tzinfo=UTC)
    def now_utc(self) -> datetime:
        return self._now
    def advance(self, s: int) -> None:
        self._now += timedelta(seconds=s)

clk = Clk()
settings = Settings.for_testing(Path(sys.argv[1]), device_prefix="win")
app = AppContainer.build(settings, clock=clk, retry_sleep=lambda _: None)
assert app.diary_mirror is not None
diary_repo = SqliteDiaryRepository(app.db)
d = LocalDate("2026-12-14")
v1 = app.diary_service.save_diary(
    str(d), "base", expected=ExpectedVersion.absent(app.instance_id)
).entry
md_path = settings.paths.diary_dir / "2026" / "12" / "2026-12-14.md"
ext_dt = clk.now_utc() + timedelta(seconds=5)
md_path.write_text("older external text", encoding="utf-8")
os.utime(md_path, (ext_dt.timestamp(), ext_dt.timestamp()))
clk.advance(60)
diary_repo.save(v1.edit(content_md="newer db text", now_utc=clk.now_utc(), actor=app.instance_id))

# Crash immediately when Phase 2 (_step_prepared) starts, right after Phase 1 committed!
app.diary_mirror._step_prepared = lambda *_a, **_k: os._exit(43)
app.diary_mirror.reconcile_date(str(d))
"""
    proc = _run_crash_subprocess(script, str(data_dir))
    assert proc.returncode == 43, f"stderr={proc.stderr}"

    settings = Settings.for_testing(data_dir, device_prefix="win")
    with AppContainer.build(settings, retry_sleep=lambda _: None) as restarted:
        assert restarted.diary_mirror is not None
        d = LocalDate("2026-12-14")
        before_entry = restarted.diary_service.get_diary(str(d))
        assert before_entry is not None
        vv_after_phase1 = dict(before_entry.vv)
        seq_after_phase1 = before_entry.sync_seq

        report = restarted.diary_mirror.recover_pending()
        assert not report.has_errors
        after_entry = restarted.diary_service.get_diary(str(d))
        assert after_entry is not None
        assert after_entry.content_md == "newer db text"
        assert dict(after_entry.vv) == vv_after_phase1
        assert after_entry.sync_seq == seq_after_phase1
        conflicts = restarted.diary_service.list_conflicts(diary_date=str(d))
        assert [c.content_md for c in conflicts] == ["older external text"]
        md_path = settings.paths.diary_dir / "2026" / "12" / "2026-12-14.md"
        assert md_path.read_text(encoding="utf-8") == "newer db text"
        assert list(settings.paths.mirror_recovery_dir.glob("*.bak")) == []


def test_b06_subprocess_crash_after_capture_recovers_without_false_external_delete(
    tmp_path: Path,
) -> None:
    """B06: Hard os._exit after capture moves target -> .bak (target absent!) must NOT delete DB."""
    data_dir = tmp_path / "b06"
    script = """
import os, sys
from datetime import UTC, datetime, timedelta
from pathlib import Path
from lifeprism.bootstrap import AppContainer
from lifeprism.infra.config import Settings
from lifeprism.shared import ExpectedVersion, LocalDate

class Clk:
    def __init__(self) -> None:
        self._now = datetime(2026, 12, 14, 10, 0, 0, tzinfo=UTC)
    def now_utc(self) -> datetime:
        return self._now
    def advance(self, s: int) -> None:
        self._now += timedelta(seconds=s)

clk = Clk()
settings = Settings.for_testing(Path(sys.argv[1]), device_prefix="win")
app = AppContainer.build(settings, clock=clk, retry_sleep=lambda _: None)
assert app.diary_mirror is not None
d = LocalDate("2026-12-14")
v1 = app.diary_service.save_diary(
    str(d), "v1 text", expected=ExpectedVersion.absent(app.instance_id)
).entry
clk.advance(10)

orig_capture = app.diary_mirror._files.capture_target_to_backup
def crash_after_capture(diary_date, backup_filename):
    ok = orig_capture(diary_date, backup_filename)
    assert ok is True
    os._exit(44)
app.diary_mirror._files.capture_target_to_backup = crash_after_capture
app.diary_service.save_diary(
    str(d), "v2 text", expected=ExpectedVersion.active(app.instance_id, v1.sync_seq)
)
"""
    proc = _run_crash_subprocess(script, str(data_dir))
    assert proc.returncode == 44, f"stderr={proc.stderr}"

    settings = Settings.for_testing(data_dir, device_prefix="win")
    md_path = settings.paths.diary_dir / "2026" / "12" / "2026-12-14.md"
    assert not md_path.exists()
    assert len(list(settings.paths.mirror_recovery_dir.glob("*.bak"))) == 1

    with AppContainer.build(settings, retry_sleep=lambda _: None) as restarted:
        assert restarted.diary_mirror is not None
        report = restarted.diary_mirror.recover_pending()
        assert not report.has_errors
        entry = restarted.diary_service.get_diary("2026-12-14")
        assert entry is not None
        assert not entry.is_deleted
        assert entry.content_md == "v2 text"
        assert md_path.read_text(encoding="utf-8") == "v2 text"
        assert list(settings.paths.mirror_recovery_dir.glob("*.bak")) == []


def test_b07_external_creates_new_file_in_capture_gap_never_overwritten(
    tmp_path: Path,
) -> None:
    """B07: External editor creates brand-new target in gap after capture; publish never overwrites."""
    clk = _MutableClock()
    d = LocalDate("2026-12-14")

    class _GapCreatorFileStore(LocalDiaryFileStore):
        def __init__(self, diary_dir: Path, backup_dir: Path) -> None:
            super().__init__(diary_dir, backup_dir=backup_dir, retry_sleep=lambda _: None)
            self.inject_gap_file = False

        @override
        def publish_staged_no_replace(
            self, diary_date: LocalDate, staged_name: str
        ) -> DiskFileStat:
            if self.inject_gap_file and diary_date == d:
                self.inject_gap_file = False
                p = self.path_for_date(diary_date)
                p.write_text("brand new external text created in gap", encoding="utf-8")
                _set_mtime(p, clk.now_utc() + timedelta(seconds=5))
            return super().publish_staged_no_replace(diary_date, staged_name)

    with Database(tmp_path / "b07.db", device_prefix="win", clock=clk) as db:
        diary_repo = SqliteDiaryRepository(db)
        conflict_repo = SqliteDiaryConflictRepository(db)
        mirror_state_repo = SqliteDiaryMirrorStateRepository(db)
        outbox_repo = SqliteDiaryMirrorOutboxRepository(db)
        file_store = _GapCreatorFileStore(tmp_path / "diary", tmp_path / "mirror_recovery")
        mirror = DiaryMirrorService(
            diary_repo=diary_repo,
            conflict_repo=conflict_repo,
            mirror_state_repo=mirror_state_repo,
            outbox_repo=outbox_repo,
            file_store=file_store,
            uow=db,
            clock=db.clock,
            instance_id=db.instance_id,
        )
        svc = DiaryService(
            diary_repo=diary_repo,
            conflict_repo=conflict_repo,
            uow=db,
            clock=db.clock,
            instance_id=db.instance_id,
            mirror_service=mirror,
        )

        v1 = svc.save_diary(
            str(d), "v1 base", expected=ExpectedVersion.absent(db.instance_id)
        ).entry
        clk.advance(10)
        file_store.inject_gap_file = True
        res = svc.save_diary(
            str(d), "v2 db edit", expected=ExpectedVersion.active(db.instance_id, v1.sync_seq)
        )
        assert res.mirror.status == "synced"

        # Both "v2 db edit" and "brand new external text created in gap" must be preserved!
        cur = svc.get_diary(str(d))
        assert cur is not None
        preserved = {cur.content_md} | {c.content_md for c in svc.list_conflicts(diary_date=str(d))}
        assert "brand new external text created in gap" in preserved
        assert "v2 db edit" in preserved
        assert file_store.list_backups() == []


def test_b08_external_edit_right_before_delete_captured_and_resurrected(
    tmp_path: Path,
) -> None:
    """B08: External edit lands right before capture during delete_diary -> restored & resurrected."""
    clk = _MutableClock()
    d = LocalDate("2026-12-14")

    class _RaceBeforeDeleteCaptureStore(LocalDiaryFileStore):
        def __init__(self, diary_dir: Path, backup_dir: Path) -> None:
            super().__init__(diary_dir, backup_dir=backup_dir, retry_sleep=lambda _: None)
            self.inject_edit_before_capture = False

        @override
        def capture_target_to_backup(self, diary_date: LocalDate, backup_filename: str) -> bool:
            if self.inject_edit_before_capture and diary_date == d:
                self.inject_edit_before_capture = False
                p = self.path_for_date(diary_date)
                p.write_text("last-instant external edit beats delete", encoding="utf-8")
                _set_mtime(p, clk.now_utc() + timedelta(seconds=2))
            return super().capture_target_to_backup(diary_date, backup_filename)

    with Database(tmp_path / "b08.db", device_prefix="win", clock=clk) as db:
        diary_repo = SqliteDiaryRepository(db)
        conflict_repo = SqliteDiaryConflictRepository(db)
        mirror_state_repo = SqliteDiaryMirrorStateRepository(db)
        outbox_repo = SqliteDiaryMirrorOutboxRepository(db)
        file_store = _RaceBeforeDeleteCaptureStore(tmp_path / "diary", tmp_path / "mirror_recovery")
        mirror = DiaryMirrorService(
            diary_repo=diary_repo,
            conflict_repo=conflict_repo,
            mirror_state_repo=mirror_state_repo,
            outbox_repo=outbox_repo,
            file_store=file_store,
            uow=db,
            clock=db.clock,
            instance_id=db.instance_id,
        )
        svc = DiaryService(
            diary_repo=diary_repo,
            conflict_repo=conflict_repo,
            uow=db,
            clock=db.clock,
            instance_id=db.instance_id,
            mirror_service=mirror,
        )

        v1 = svc.save_diary(
            str(d), "v1 to delete", expected=ExpectedVersion.absent(db.instance_id)
        ).entry
        clk.advance(10)
        file_store.inject_edit_before_capture = True
        del_res = svc.delete_diary(
            str(d), expected=ExpectedVersion.active(db.instance_id, v1.sync_seq)
        )

        assert del_res.deleted is False
        assert del_res.resource_state == "active"
        assert del_res.mirror.status == "synced"
        cur = svc.get_diary(str(d))
        assert cur is not None
        assert cur.content_md == "last-instant external edit beats delete"
        assert file_store.path_for_date(d).read_text(encoding="utf-8") == (
            "last-instant external edit beats delete"
        )
        assert file_store.list_backups() == []


def test_b09_subprocess_crash_after_publish_before_applied_recovers_cleanly(
    tmp_path: Path,
) -> None:
    """B09: Hard os._exit after publish_staged_no_replace and before APPLIED commit recovers."""
    data_dir = tmp_path / "b09"
    script = """
import os, sys
from datetime import UTC, datetime, timedelta
from pathlib import Path
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.diary.infra import SqliteDiaryRepository
from lifeprism.infra.config import Settings
from lifeprism.shared import ExpectedVersion, LocalDate

class Clk:
    def __init__(self) -> None:
        self._now = datetime(2026, 12, 14, 10, 0, 0, tzinfo=UTC)
    def now_utc(self) -> datetime:
        return self._now
    def advance(self, s: int) -> None:
        self._now += timedelta(seconds=s)

clk = Clk()
settings = Settings.for_testing(Path(sys.argv[1]), device_prefix="win")
app = AppContainer.build(settings, clock=clk, retry_sleep=lambda _: None)
assert app.diary_mirror is not None
diary_repo = SqliteDiaryRepository(app.db)
d = LocalDate("2026-12-14")
v1 = app.diary_service.save_diary(
    str(d), "base", expected=ExpectedVersion.absent(app.instance_id)
).entry
md_path = settings.paths.diary_dir / "2026" / "12" / "2026-12-14.md"
ext_dt = clk.now_utc() + timedelta(seconds=5)
md_path.write_text("ext losing text", encoding="utf-8")
os.utime(md_path, (ext_dt.timestamp(), ext_dt.timestamp()))
clk.advance(60)
diary_repo.save(v1.edit(content_md="db winning text", now_utc=clk.now_utc(), actor=app.instance_id))

orig_pub = app.diary_mirror._files.publish_staged_no_replace
def crash_after_publish(diary_date, staged_name):
    res = orig_pub(diary_date, staged_name)
    os._exit(45)
    return res
app.diary_mirror._files.publish_staged_no_replace = crash_after_publish
app.diary_mirror.reconcile_date(str(d))
"""
    proc = _run_crash_subprocess(script, str(data_dir))
    assert proc.returncode == 45, f"stderr={proc.stderr}"

    settings = Settings.for_testing(data_dir, device_prefix="win")
    md_path = settings.paths.diary_dir / "2026" / "12" / "2026-12-14.md"
    assert md_path.read_text(encoding="utf-8") == "db winning text"

    with AppContainer.build(settings, retry_sleep=lambda _: None) as restarted:
        assert restarted.diary_mirror is not None
        before = restarted.diary_service.get_diary("2026-12-14")
        assert before is not None
        vv_before = dict(before.vv)

        report = restarted.diary_mirror.recover_pending()
        assert not report.has_errors
        after = restarted.diary_service.get_diary("2026-12-14")
        assert after is not None
        assert dict(after.vv) == vv_before
        conflicts = restarted.diary_service.list_conflicts(diary_date="2026-12-14")
        assert [c.content_md for c in conflicts] == ["ext losing text"]
        assert list(settings.paths.mirror_recovery_dir.glob("*.bak")) == []
        assert restarted.diary_mirror.health_snapshot().pending_count == 0


@pytest.mark.parametrize("crash_phase", ["PREPARED", "CAPTURED"])
def test_b11_newer_business_write_during_inflight_task_preserves_backup_and_converges(
    tmp_path: Path,
    crash_phase: str,
) -> None:
    """B11: Newer DB write (v3) while v2 outbox is PREPARED or CAPTURED preserves plan/backup & converges."""
    clk = _MutableClock()
    d = LocalDate("2026-12-14")

    class _PauseAtPhaseStore(LocalDiaryFileStore):
        def __init__(self, diary_dir: Path, backup_dir: Path) -> None:
            super().__init__(diary_dir, backup_dir=backup_dir, retry_sleep=lambda _: None)
            self.pause_capture = False
            self.pause_publish = False

        @override
        def capture_target_to_backup(self, diary_date: LocalDate, backup_filename: str) -> bool:
            if self.pause_capture and diary_date == d:
                self.pause_capture = False
                raise PermissionError("Simulated pause right at PREPARED")
            return super().capture_target_to_backup(diary_date, backup_filename)

        @override
        def write_staged_temp(
            self, diary_date: LocalDate, content_md: str
        ) -> tuple[str, DiskFileStat]:
            if self.pause_publish and diary_date == d:
                self.pause_publish = False
                raise PermissionError("Simulated pause right at CAPTURED")
            return super().write_staged_temp(diary_date, content_md)

    with Database(tmp_path / f"b11_{crash_phase}.db", device_prefix="win", clock=clk) as db:
        diary_repo = SqliteDiaryRepository(db)
        conflict_repo = SqliteDiaryConflictRepository(db)
        mirror_state_repo = SqliteDiaryMirrorStateRepository(db)
        outbox_repo = SqliteDiaryMirrorOutboxRepository(db)
        file_store = _PauseAtPhaseStore(tmp_path / "diary", tmp_path / "mirror_recovery")
        mirror = DiaryMirrorService(
            diary_repo=diary_repo,
            conflict_repo=conflict_repo,
            mirror_state_repo=mirror_state_repo,
            outbox_repo=outbox_repo,
            file_store=file_store,
            uow=db,
            clock=db.clock,
            instance_id=db.instance_id,
        )
        svc = DiaryService(
            diary_repo=diary_repo,
            conflict_repo=conflict_repo,
            uow=db,
            clock=db.clock,
            instance_id=db.instance_id,
            mirror_service=mirror,
        )

        v1 = svc.save_diary(
            str(d), "v1 base", expected=ExpectedVersion.absent(db.instance_id)
        ).entry
        p = file_store.path_for_date(d)
        ext_dt = clk.now_utc() + timedelta(seconds=5)
        p.write_text("ext-older-v1", encoding="utf-8")
        _set_mtime(p, ext_dt)

        clk.advance(30)
        diary_repo.save(
            v1.edit(content_md="v2 db wins", now_utc=clk.now_utc(), actor=db.instance_id)
        )

        # Drive public reconcile_date_detailed until target crash_phase (PREPARED or CAPTURED)
        if crash_phase == "PREPARED":
            file_store.pause_capture = True
        else:
            file_store.pause_publish = True
        paused = mirror.reconcile_date_detailed(str(d))
        assert paused.mirror.status == "pending_retry"
        task_paused = outbox_repo.get(d)
        assert task_paused is not None
        assert task_paused.phase == crash_phase
        orig_op_id = task_paused.op_id
        orig_backup = task_paused.backup_filename
        orig_cid = task_paused.absorbed_conflict_id
        assert orig_backup is not None
        assert orig_cid is not None
        if crash_phase == "CAPTURED":
            assert not p.exists()
            assert file_store.read_backup(orig_backup).exists

        # Newer business write v3 arrives BEFORE in-flight task finishes!
        clk.advance(10)
        cur_after_phase1 = diary_repo.get(d)
        assert cur_after_phase1 is not None
        v3 = diary_repo.save(
            cur_after_phase1.edit(
                content_md="v3 newest", now_utc=clk.now_utc(), actor=db.instance_id
            )
        )
        mirror.enqueue_reconcile(str(d), v3.sync_seq)

        # In-flight plan fields MUST NOT be overwritten by enqueue_reconcile!
        task_after_enq = outbox_repo.get(d)
        assert task_after_enq is not None
        assert task_after_enq.phase == crash_phase
        assert task_after_enq.op_id == orig_op_id
        assert task_after_enq.backup_filename == orig_backup
        assert task_after_enq.absorbed_conflict_id == orig_cid
        assert task_after_enq.desired_diary_sync_seq == v3.sync_seq

        vv_v3 = dict(v3.vv)
        # Drain / recover -> must converge cleanly to v3 with exact 1 conflict copy and no extra VV bump!
        report = mirror.recover_pending()
        assert not report.has_errors
        final_entry = svc.get_diary(str(d))
        assert final_entry is not None
        assert final_entry.content_md == "v3 newest"
        assert dict(final_entry.vv) == vv_v3
        assert p.read_text(encoding="utf-8") == "v3 newest"
        conflicts = svc.list_conflicts(diary_date=str(d))
        assert [c.content_md for c in conflicts] == ["ext-older-v1"]
        assert file_store.list_backups() == []
        assert outbox_repo.get(d) is None


@pytest.mark.parametrize("had_existing_file", [True, False])
def test_b12_stale_task_already_published_b_while_db_moved_to_c_creates_zero_fake_conflict(
    tmp_path: Path,
    had_existing_file: bool,
) -> None:
    """B12: Old task already published B, DB moved B->C before Phase 3 -> mirrors C with 0 conflicts."""
    clk = _MutableClock()
    d = LocalDate("2026-12-14")

    class _CrashAfterPublishStore(LocalDiaryFileStore):
        def __init__(self, diary_dir: Path, backup_dir: Path) -> None:
            super().__init__(diary_dir, backup_dir=backup_dir, retry_sleep=lambda _: None)
            self.abort_after_publish = False

        @override
        def publish_staged_no_replace(
            self, diary_date: LocalDate, staged_name: str
        ) -> DiskFileStat:
            stat = super().publish_staged_no_replace(diary_date, staged_name)
            if self.abort_after_publish and diary_date == d:
                self.abort_after_publish = False
                raise RuntimeError("Simulated crash immediately after publish before APPLIED")
            return stat

    with Database(tmp_path / f"b12_{had_existing_file}.db", device_prefix="win", clock=clk) as db:
        diary_repo = SqliteDiaryRepository(db)
        conflict_repo = SqliteDiaryConflictRepository(db)
        mirror_state_repo = SqliteDiaryMirrorStateRepository(db)
        outbox_repo = SqliteDiaryMirrorOutboxRepository(db)
        file_store = _CrashAfterPublishStore(tmp_path / "diary", tmp_path / "mirror_recovery")
        mirror = DiaryMirrorService(
            diary_repo=diary_repo,
            conflict_repo=conflict_repo,
            mirror_state_repo=mirror_state_repo,
            outbox_repo=outbox_repo,
            file_store=file_store,
            uow=db,
            clock=db.clock,
            instance_id=db.instance_id,
        )
        svc = DiaryService(
            diary_repo=diary_repo,
            conflict_repo=conflict_repo,
            uow=db,
            clock=db.clock,
            instance_id=db.instance_id,
            mirror_service=mirror,
        )

        if had_existing_file:
            v1 = svc.save_diary(
                str(d), "A initial", expected=ExpectedVersion.absent(db.instance_id)
            ).entry
            clk.advance(10)
            entry_b = diary_repo.save(
                v1.edit(content_md="B published", now_utc=clk.now_utc(), actor=db.instance_id)
            )
        else:
            entry_b = diary_repo.save(
                DiaryEntry.create(
                    diary_date=str(d),
                    content_md="B published",
                    now_utc=clk.now_utc(),
                    actor=db.instance_id,
                )
            )

        # Publish B to disk and abort immediately before DB records APPLIED!
        file_store.abort_after_publish = True
        with contextlib.suppress(RuntimeError):
            mirror.reconcile_date_detailed(str(d))
        assert file_store.path_for_date(d).read_text(encoding="utf-8") == "B published"
        task_mid = outbox_repo.get(d)
        assert task_mid is not None
        assert task_mid.phase == ("CAPTURED" if had_existing_file else "PREPARED")

        # Now DB moves ahead B -> C BEFORE recovery runs!
        clk.advance(10)
        entry_c = diary_repo.save(
            entry_b.edit(content_md="C newer", now_utc=clk.now_utc(), actor=db.instance_id)
        )
        mirror.enqueue_reconcile(str(d), entry_c.sync_seq)

        report = mirror.recover_pending()
        assert not report.has_errors
        assert file_store.path_for_date(d).read_text(encoding="utf-8") == "C newer"
        assert svc.list_conflicts(diary_date=str(d)) == []
        assert file_store.list_backups() == []
        assert outbox_repo.get(d) is None


def test_b13_future_mtime_external_file_retried_across_clock_advance_freezes_conflict_id(
    tmp_path: Path,
) -> None:
    """B13: Future-mtime external file retried after clock advances freezes conflict_id (no dupe)."""
    clk = _MutableClock()
    d = LocalDate("2026-12-14")

    class _FailOnceCaptureStore(LocalDiaryFileStore):
        def __init__(self, diary_dir: Path, backup_dir: Path) -> None:
            super().__init__(diary_dir, backup_dir=backup_dir, retry_sleep=lambda _: None)
            self.fail_capture = False

        @override
        def capture_target_to_backup(self, diary_date: LocalDate, backup_filename: str) -> bool:
            if self.fail_capture:
                self.fail_capture = False
                raise PermissionError("Temporarily locked")
            return super().capture_target_to_backup(diary_date, backup_filename)

    with Database(tmp_path / "b13.db", device_prefix="win", clock=clk) as db:
        diary_repo = SqliteDiaryRepository(db)
        conflict_repo = SqliteDiaryConflictRepository(db)
        mirror_state_repo = SqliteDiaryMirrorStateRepository(db)
        outbox_repo = SqliteDiaryMirrorOutboxRepository(db)
        file_store = _FailOnceCaptureStore(tmp_path / "diary", tmp_path / "mirror_recovery")
        mirror = DiaryMirrorService(
            diary_repo=diary_repo,
            conflict_repo=conflict_repo,
            mirror_state_repo=mirror_state_repo,
            outbox_repo=outbox_repo,
            file_store=file_store,
            uow=db,
            clock=db.clock,
            instance_id=db.instance_id,
        )
        svc = DiaryService(
            diary_repo=diary_repo,
            conflict_repo=conflict_repo,
            uow=db,
            clock=db.clock,
            instance_id=db.instance_id,
            mirror_service=mirror,
        )

        v1 = svc.save_diary(str(d), "base", expected=ExpectedVersion.absent(db.instance_id)).entry
        # Write external file with far-future mtime (2035 -> clamped to now + 5m), DB slightly newer
        p = file_store.path_for_date(d)
        p.write_text("future-skewed external", encoding="utf-8")
        _set_mtime(p, datetime(2035, 1, 1, 0, 0, 0, tzinfo=UTC))

        # DB updated_at is now + 10m so DB wins over clamped now + 5m
        clk.advance(600)
        v2 = diary_repo.save(
            v1.edit(content_md="db wins over skewed", now_utc=clk.now_utc(), actor=db.instance_id)
        )
        # Rewind slightly so disk's clamped mtime (now+5m) < db.updated_at (t0+10m)
        clk.set_now(datetime(2026, 12, 14, 10, 1, 0, tzinfo=UTC))
        file_store.fail_capture = True
        res1 = mirror.reconcile_date_detailed(str(d))
        assert res1.mirror.status == "pending_retry"
        conflicts1 = svc.list_conflicts(diary_date=str(d))
        assert len(conflicts1) == 1
        vv1 = dict((svc.get_diary(str(d)) or v2).vv)

        # Advance clock +120s AND also push another DB edit so RECONCILE re-runs with new clock!
        clk.advance(120)
        cur = diary_repo.get(d)
        assert cur is not None
        v3 = diary_repo.save(
            cur.edit(content_md="db v3 after lock", now_utc=clk.now_utc(), actor=db.instance_id)
        )
        mirror.enqueue_reconcile(str(d), v3.sync_seq)
        vv_v3 = dict(v3.vv)

        rep = mirror.retry_due()
        assert not rep.has_errors
        conflicts2 = svc.list_conflicts(diary_date=str(d))
        assert [c.id for c in conflicts2] == [conflicts1[0].id]
        final = svc.get_diary(str(d))
        assert final is not None
        assert dict(final.vv) == vv_v3
        assert dict(final.vv)[str(db.instance_id)] == vv1[str(db.instance_id)] + 1
        assert p.read_text(encoding="utf-8") == "db v3 after lock"


def test_b14_corrupt_missing_invalid_target_and_orphan_backup_quarantined_needs_review(
    tmp_path: Path,
) -> None:
    """B14: Corrupt UTF-8 backup, missing backup, non-regular dir target, orphan .bak -> NEEDS_REVIEW."""
    clk = _MutableClock()
    now_ts = format_utc_us(clk.now_utc())

    with Database(tmp_path / "b14.db", device_prefix="win", clock=clk) as db:
        diary_repo = SqliteDiaryRepository(db)
        conflict_repo = SqliteDiaryConflictRepository(db)
        mirror_state_repo = SqliteDiaryMirrorStateRepository(db)
        outbox_repo = SqliteDiaryMirrorOutboxRepository(db)
        backup_dir = tmp_path / "mirror_recovery"
        file_store = LocalDiaryFileStore(
            tmp_path / "diary", backup_dir=backup_dir, retry_sleep=lambda _: None
        )
        mirror = DiaryMirrorService(
            diary_repo=diary_repo,
            conflict_repo=conflict_repo,
            mirror_state_repo=mirror_state_repo,
            outbox_repo=outbox_repo,
            file_store=file_store,
            uow=db,
            clock=db.clock,
            instance_id=db.instance_id,
        )

        # (a) Corrupt UTF-8 backup in CAPTURED phase -> preserved untouched & NEEDS_REVIEW
        d_corrupt = LocalDate("2026-12-10")
        backup_dir.mkdir(parents=True, exist_ok=True)
        bad_bak = "2026-12-10.op-corrupt.bak"
        (backup_dir / bad_bak).write_bytes(b"\xff\xfe\x80invalid-utf8")
        outbox_repo.save(
            MirrorOutboxTask(
                diary_date=d_corrupt,
                desired_diary_sync_seq=1,
                phase="CAPTURED",
                op_id="op-corrupt",
                op_type="write",
                target_diary_sync_seq=1,
                target_content_md="target",
                target_content_hash=str(sha256_text("target")),
                expected_disk_exists=True,
                expected_disk_content_hash=str(sha256_text("old")),
                expected_disk_raw_sha256=str(sha256_bytes(b"old")),
                backup_filename=bad_bak,
                created_at=now_ts,
                updated_at=now_ts,
            )
        )
        r_corrupt = mirror.reconcile_date_detailed(str(d_corrupt))
        assert r_corrupt.mirror.status == "needs_review"
        assert r_corrupt.mirror.error_code == "MIRROR_BACKUP_CORRUPT"
        assert (backup_dir / bad_bak).read_bytes() == b"\xff\xfe\x80invalid-utf8"

        # (b) Missing backup in CAPTURED phase -> NEEDS_REVIEW
        d_missing = LocalDate("2026-12-11")
        outbox_repo.save(
            MirrorOutboxTask(
                diary_date=d_missing,
                desired_diary_sync_seq=1,
                phase="CAPTURED",
                op_id="op-missing",
                op_type="write",
                target_diary_sync_seq=1,
                target_content_md="target",
                target_content_hash=str(sha256_text("target")),
                expected_disk_exists=True,
                expected_disk_content_hash=str(sha256_text("old")),
                backup_filename="2026-12-11.op-missing.bak",
                created_at=now_ts,
                updated_at=now_ts,
            )
        )
        r_missing = mirror.reconcile_date_detailed(str(d_missing))
        assert r_missing.mirror.status == "needs_review"
        assert r_missing.mirror.error_code == "MIRROR_BACKUP_MISSING"

        # (c) Non-regular directory at target .md path -> MIRROR_INVALID_TARGET + NEEDS_REVIEW
        d_dir = LocalDate("2026-12-12")
        bad_dir = file_store.path_for_date(d_dir)
        bad_dir.mkdir(parents=True, exist_ok=True)
        r_dir = mirror.reconcile_date_detailed(str(d_dir))
        assert r_dir.mirror.status == "needs_review"
        assert r_dir.mirror.error_code == "MIRROR_INVALID_TARGET"
        assert bad_dir.is_dir()

        # (d) Unattributable orphan .bak in mirror_recovery/ -> quarantined, NEVER deleted!
        d_orphan = LocalDate("2026-12-13")
        orphan_bak = "2026-12-13.orphan-op.bak"
        (backup_dir / orphan_bak).write_text("orphan backup content", encoding="utf-8")
        rep = mirror.recover_pending()
        assert d_orphan in rep.errors
        assert (backup_dir / orphan_bak).read_text(encoding="utf-8") == "orphan backup content"
        t_orphan = outbox_repo.get(d_orphan)
        assert t_orphan is not None
        assert t_orphan.phase == "NEEDS_REVIEW"
        assert t_orphan.last_error_code == "MIRROR_ORPHAN_BACKUP"

        snap = mirror.health_snapshot()
        assert snap.review_count == 4
        assert len(snap.errors) == 4

        # force=True while orphan backup still exists MUST stay in NEEDS_REVIEW!
        still_review = mirror.reconcile_date_detailed(str(d_orphan), force=True)
        assert still_review.mirror.status == "needs_review"
        # Once operator removes the orphan backup manually, force=True clears NEEDS_REVIEW cleanly
        (backup_dir / orphan_bak).unlink()
        cleared = mirror.reconcile_date_detailed(str(d_orphan), force=True)
        assert cleared.mirror.status == "synced"


def test_b15_subprocess_crash_after_sync_apply_before_post_sync_hook_recovers_on_restart(
    tmp_path: Path,
) -> None:
    """B15: Hard os._exit after DiarySyncAdapter.apply_row commits before PostSyncHook recovers."""
    data_dir = tmp_path / "b15"
    script = """
import os, sys
from datetime import UTC, datetime
from pathlib import Path
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.diary.domain import DiaryEntry
from lifeprism.contexts.sync.domain import SyncChangesBatch
from lifeprism.infra.config import Settings
from lifeprism.shared import InstanceId, SyncRow, dumps_vv

settings = Settings.for_testing(Path(sys.argv[1]), device_prefix="win")
app = AppContainer.build(settings, retry_sleep=lambda _: None)
assert app.diary_mirror is not None
app.diary_mirror.reconcile_date_detailed = lambda *_a, **_k: os._exit(46)

ios_id = InstanceId("ios#phone1")
now = datetime(2026, 12, 14, 10, 0, 0, tzinfo=UTC)
entry = DiaryEntry.create(
    diary_date="2026-12-14",
    content_md="synced from iphone before crash",
    now_utc=now,
    actor=ios_id,
)
row = SyncRow(
    table="diary",
    pk="2026-12-14",
    sync_seq=1,
    created_at=entry.created_at,
    updated_at=entry.updated_at,
    updated_by=entry.updated_by,
    deleted_at=None,
    payload={
        "content_md": entry.content_md,
        "content_hash": entry.content_hash,
        "word_count": entry.word_count,
        "dot_actor": entry.dot_actor,
        "dot_seq": entry.dot_seq,
        "version_json": dumps_vv(entry.vv),
    },
)
batch = SyncChangesBatch(
    from_instance_id=ios_id,
    max_seq=1,
    tables={"diary": (row,)},
)
app.sync_engine.handle_push(batch)
"""
    proc = _run_crash_subprocess(script, str(data_dir))
    assert proc.returncode == 46, f"stderr={proc.stderr}"

    settings = Settings.for_testing(data_dir, device_prefix="win")
    md_path = settings.paths.diary_dir / "2026" / "12" / "2026-12-14.md"
    assert not md_path.exists()

    with AppContainer.build(settings, retry_sleep=lambda _: None) as restarted:
        assert restarted.diary_mirror is not None
        report = restarted.diary_mirror.recover_pending()
        assert not report.has_errors
        assert md_path.read_text(encoding="utf-8") == "synced from iphone before crash"
        assert restarted.diary_mirror.health_snapshot().pending_count == 0


def test_b16_repeated_restarts_and_forced_reconciles_are_strictly_idempotent(
    tmp_path: Path,
) -> None:
    """B16: Repeated recover_pending() & reconcile_all(force=True) across restarts are idempotent."""
    clk = _MutableClock()
    settings = Settings.for_testing(tmp_path / "b16", device_prefix="win")

    with AppContainer.build(settings, clock=clk, retry_sleep=lambda _: None) as app1:
        assert app1.diary_mirror is not None
        v1 = app1.diary_service.save_diary(
            "2026-12-14", "stable content", expected=ExpectedVersion.absent(app1.instance_id)
        ).entry
        seq0 = app1.db.current_sync_seq()
        assert v1.sync_seq == seq0

    for _ in range(3):
        clk.advance(15)
        with AppContainer.build(settings, clock=clk, retry_sleep=lambda _: None) as app_n:
            assert app_n.diary_mirror is not None
            rep1 = app_n.diary_mirror.recover_pending()
            rep2 = app_n.diary_mirror.reconcile_all(force=True)
            assert not rep1.has_errors
            assert not rep2.has_errors
            assert app_n.db.current_sync_seq() == seq0
            assert app_n.diary_service.list_conflicts(diary_date="2026-12-14") == []
            assert list(settings.paths.mirror_recovery_dir.glob("*.bak")) == []


def test_b17_occ_409_and_idempotent_save_produce_zero_mirror_side_effects_and_report_status(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """B17: OCC 409 leaves zero outbox; idempotent save reports real pending_retry (not synced)."""
    clk = _MutableClock()
    local_key = "b17-key"
    settings = Settings.for_testing(tmp_path / "b17", device_prefix="win")

    with AppContainer.build(settings, clock=clk, retry_sleep=lambda _: None) as container:
        assert container.diary_mirror is not None
        app = create_http_app(container, local_api_token=local_key)
        headers = {"X-LifePrism-Token": local_key}
        win_id = str(container.instance_id)

        with _make_client(app) as client:
            # 1. OCC 409 creates zero outbox row and zero disk file
            r_409 = client.put(
                "/api/v1/diaries/2026-12-14",
                json={
                    "content_md": "bad baseline",
                    "expected_state": "active",
                    "expected_sync_seq": 99,
                    "expected_instance_id": win_id,
                },
                headers=headers,
            )
            assert r_409.status_code == 409
            assert container.diary_mirror.health_snapshot().pending_count == 0

            # 2. Save while file is locked -> 200 pending_retry
            real_rename = os.rename
            locked = True

            def _lock_rename(src: Any, dst: Any) -> None:
                if locked:
                    raise PermissionError("Locked")
                real_rename(src, dst)

            monkeypatch.setattr(os, "rename", _lock_rename)
            r_put1 = client.put(
                "/api/v1/diaries/2026-12-14",
                json={
                    "content_md": "locked text",
                    "expected_state": "absent",
                    "expected_sync_seq": 0,
                    "expected_instance_id": win_id,
                },
                headers=headers,
            )
            assert r_put1.status_code == 200
            b1 = _json_obj(r_put1)
            assert b1["mirror_status"] == "pending_retry"
            seq1 = int(b1["sync_seq"])

            # 3. Idempotent same-content save while still locked -> MUST report pending_retry,
            #    zero sync_seq bump, and zero extra retry attempts!
            r_put2 = client.put(
                "/api/v1/diaries/2026-12-14",
                json={
                    "content_md": "locked text\r\n".rstrip("\r\n"),
                    "expected_state": "active",
                    "expected_sync_seq": seq1,
                    "expected_instance_id": win_id,
                },
                headers=headers,
            )
            assert r_put2.status_code == 200
            b2 = _json_obj(r_put2)
            assert int(b2["sync_seq"]) == seq1
            assert b2["mirror_status"] == "pending_retry"
            assert b2["mirror_error_code"] == "MIRROR_FILE_LOCKED"
            locked = False


def test_b18_concurrent_threads_and_runtime_startup_recovery_and_retry_loop(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """B18: Same/cross-date thread concurrency serializes cleanly; BackendRuntime heals & stops."""
    settings_thr = Settings.for_testing(tmp_path / "b18_thr", device_prefix="win")
    with AppContainer.build(settings_thr, retry_sleep=lambda _: None) as container:
        mirror = container.diary_mirror
        assert mirror is not None
        dates = ["2026-12-10", "2026-12-11", "2026-12-12"]
        for d_str in dates:
            container.diary_service.save_diary(
                d_str, f"init-{d_str}", expected=ExpectedVersion.absent(container.instance_id)
            )

        thread_errors: list[BaseException] = []

        def _worker(idx: int) -> None:
            try:
                for step in range(5):
                    target = dates[(idx + step) % len(dates)]
                    snap = container.diary_service.get_diary_snapshot(target)
                    with contextlib.suppress(Exception):
                        container.diary_service.save_diary(
                            target,
                            f"w{idx}-s{step}-{target}",
                            expected=snap.to_expected_version(),
                        )
                    mirror.reconcile_date_detailed(target)
            except BaseException as exc:
                thread_errors.append(exc)

        threads = [threading.Thread(target=_worker, args=(i,)) for i in range(4)]
        for t in threads:
            t.start()
        for t in threads:
            t.join(timeout=15)
            assert not t.is_alive()
        assert thread_errors == []

        for d_str in dates:
            entry = container.diary_service.get_diary(d_str)
            assert entry is not None
            md_path = settings_thr.paths.diary_dir / "2026" / "12" / f"{d_str}.md"
            assert md_path.read_text(encoding="utf-8") == entry.content_md
        assert mirror.health_snapshot().pending_count == 0
        assert mirror.health_snapshot().review_count == 0

    # Part 2: BackendRuntime startup recover_pending() + background retry_due() loop
    settings_rt = Settings.for_testing(tmp_path / "b18_rt", device_prefix="win")
    # Seed a pending outbox row before BackendRuntime starts (simulating crash recovery at boot)
    with AppContainer.build(settings_rt, retry_sleep=lambda _: None) as seed:
        assert seed.diary_mirror is not None
        seed_repo = SqliteDiaryRepository(seed.db)
        with seed.db.transaction():
            e_boot = seed_repo.save(
                DiaryEntry.create(
                    diary_date="2026-12-14",
                    content_md="healed on runtime startup",
                    now_utc=seed.db.clock.now_utc(),
                    actor=seed.instance_id,
                )
            )
            seed.diary_mirror.enqueue_reconcile("2026-12-14", e_boot.sync_seq)

    md_boot = settings_rt.paths.diary_dir / "2026" / "12" / "2026-12-14.md"
    assert not md_boot.exists()

    real_rename = os.rename
    lock_d15 = False

    def _lock_15(src: Any, dst: Any) -> None:
        if lock_d15 and "2026-12-15" in str(dst):
            raise PermissionError("Locked 15")
        real_rename(src, dst)

    monkeypatch.setattr(os, "rename", _lock_15)

    async def _run_runtime_lifecycle() -> None:
        nonlocal lock_d15
        cfg = RuntimeConfig(
            settings=settings_rt,
            local_port=0,
            sync_enabled=False,
            mdns_enabled=False,
            mirror_retry_interval_s=0.05,
        )
        runtime = BackendRuntime(cfg)
        try:
            endpoints = await runtime.start()
            # Startup recovery must have already written 2026-12-14.md!
            assert md_boot.read_text(encoding="utf-8") == "healed on runtime startup"

            # Now write 2026-12-15 while locked, then unlock and let background retry loop heal it!
            lock_d15 = True
            headers = {"X-LifePrism-Token": endpoints.local_api_token}
            async with httpx.AsyncClient(base_url=endpoints.local_url, timeout=5.0) as client:
                r = await client.put(
                    "/api/v1/diaries/2026-12-15",
                    json={
                        "content_md": "healed by background retry loop",
                        "expected_state": "absent",
                        "expected_sync_seq": 0,
                        "expected_instance_id": endpoints.instance_id,
                    },
                    headers=headers,
                )
                assert r.status_code == 200
                assert r.json()["mirror_status"] == "pending_retry"

            # Unlock and reset next_retry_at to past so background loop executes immediately
            lock_d15 = False
            assert runtime.container is not None
            with runtime.container.db.transaction() as conn:
                conn.execute(
                    "UPDATE diary_mirror_outbox SET next_retry_at = '2000-01-01T00:00:00.000000Z' "
                    "WHERE diary_date = '2026-12-15'"
                )

            md_15 = settings_rt.paths.diary_dir / "2026" / "12" / "2026-12-15.md"
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline and not md_15.exists():
                await asyncio.sleep(0.05)
            assert md_15.exists()
            assert md_15.read_text(encoding="utf-8") == "healed by background retry loop"
        finally:
            await runtime.stop()

    asyncio.run(_run_runtime_lifecycle())
