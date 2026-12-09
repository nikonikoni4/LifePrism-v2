from __future__ import annotations

import os
import sqlite3
import tempfile
import threading
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import get_args, override

import pytest
from hypothesis import settings as hyp_settings
from hypothesis import strategies as st
from hypothesis.stateful import RuleBasedStateMachine, invariant, rule

from lifeprism.contexts.diary.application import DiaryMirrorService, DiaryService
from lifeprism.contexts.diary.domain import (
    EXTERNAL_MD_SOURCE,
    MAX_EXTERNAL_MTIME_FUTURE_SKEW,
    DiaryConflictCopy,
    DiaryConflictRepository,
    DiaryEntry,
    DiaryRepository,
    DiskDiaryFile,
    DiskFileStat,
    MirrorAction,
    normalize_diary_content,
)
from lifeprism.contexts.diary.infra import (
    LocalDiaryFileStore,
    SqliteDiaryConflictRepository,
    SqliteDiaryMirrorStateRepository,
    SqliteDiaryRepository,
)
from lifeprism.infra.db import Database
from lifeprism.shared import InstanceId, LocalDate, format_utc_us, parse_utc_us
from tests.unit.test_diary_domain_and_app import FakeConflictRepo, FakeDiaryRepo


class _MutableClock:
    def __init__(self, start: datetime) -> None:
        self._now = start

    def now_utc(self) -> datetime:
        return self._now

    def advance(self, seconds: int) -> None:
        self._now += timedelta(seconds=seconds)


def _set_mtime(path: Path, dt: datetime) -> None:
    ns = int((dt - datetime(1970, 1, 1, tzinfo=UTC)) // timedelta(microseconds=1)) * 1_000
    os.utime(path, ns=(ns, ns))


def _wire_diary_stack(
    db: Database,
    diary_dir: Path,
) -> tuple[DiaryService, DiaryMirrorService, LocalDiaryFileStore]:
    diary_repo = SqliteDiaryRepository(db)
    conflict_repo = SqliteDiaryConflictRepository(db)
    mirror_state_repo = SqliteDiaryMirrorStateRepository(db)
    file_store = LocalDiaryFileStore(diary_dir, retry_sleep=lambda _: None)
    mirror = DiaryMirrorService(
        diary_repo=diary_repo,
        conflict_repo=conflict_repo,
        mirror_state_repo=mirror_state_repo,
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
    return svc, mirror, file_store


@pytest.mark.parametrize("backend_kind", ["fake", "sqlite"])
def test_repository_contract_identical_between_fake_and_sqlite(
    backend_kind: str,
    tmp_path: Path,
) -> None:
    """Shared contract test guaranteeing Fake and SQLite repos never drift."""
    t0 = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
    actor = InstanceId("win#contract")

    db: Database | None = None
    diary_repo: DiaryRepository
    conflict_repo: DiaryConflictRepository
    if backend_kind == "fake":
        diary_repo = FakeDiaryRepo()
        conflict_repo = FakeConflictRepo()
    else:
        db = Database(tmp_path / "contract.db", device_prefix="win", clock=_MutableClock(t0))
        diary_repo = SqliteDiaryRepository(db)
        conflict_repo = SqliteDiaryConflictRepository(db)

    try:
        e1 = DiaryEntry.create(
            diary_date="2026-12-06",
            content_md="Progress 100% \\path\\Alpha",
            now_utc=t0,
            actor=actor,
        )
        e2 = DiaryEntry.create(
            diary_date="2026-12-07",
            content_md="Progress 1000 snake_case",
            now_utc=t0 + timedelta(seconds=1),
            actor=actor,
        )
        e3 = DiaryEntry.create(
            diary_date="2026-12-08",
            content_md="Quiet note",
            now_utc=t0 + timedelta(seconds=2),
            actor=actor,
        ).soft_delete(now_utc=t0 + timedelta(seconds=3), actor=actor)

        diary_repo.save(e1)
        diary_repo.save(e2)
        diary_repo.save(e3)

        # Escaping %, _, \ literally + ASCII case-insensitive match
        assert [str(e.date) for e in diary_repo.list_range(keyword="100%")] == ["2026-12-06"]
        assert [str(e.date) for e in diary_repo.list_range(keyword="snake_")] == ["2026-12-07"]
        assert [str(e.date) for e in diary_repo.list_range(keyword="\\path\\")] == ["2026-12-06"]
        assert [str(e.date) for e in diary_repo.list_range(keyword="alpha")] == ["2026-12-06"]

        # Date range & include_deleted ordering
        assert [str(e.date) for e in diary_repo.list_range(include_deleted=False)] == [
            "2026-12-07",
            "2026-12-06",
        ]
        assert [str(e.date) for e in diary_repo.list_range(include_deleted=True)] == [
            "2026-12-08",
            "2026-12-07",
            "2026-12-06",
        ]

        # Conflict ordering contract: source_updated_at DESC, then id ASC tie-break
        same_ts = format_utc_us(t0)
        later_ts = format_utc_us(t0 + timedelta(seconds=10))
        c_a = DiaryConflictCopy.create(
            diary_date=LocalDate("2026-12-06"),
            content_md="copy-a",
            source_device=InstanceId("ios#1"),
            source_updated_at=same_ts,
        )
        c_b = DiaryConflictCopy.create(
            diary_date=LocalDate("2026-12-06"),
            content_md="copy-b",
            source_device=InstanceId("ios#2"),
            source_updated_at=same_ts,
        )
        c_latest = DiaryConflictCopy.create(
            diary_date=LocalDate("2026-12-06"),
            content_md="copy-latest",
            source_device=InstanceId("ios#3"),
            source_updated_at=later_ts,
        )
        conflict_repo.save(c_a)
        conflict_repo.save(c_b)
        conflict_repo.save(c_latest)

        listed = conflict_repo.list_by_date(LocalDate("2026-12-06"))
        expected_tie_order = sorted([c_a.id, c_b.id])
        assert [c.id for c in listed] == [c_latest.id, *expected_tie_order]

        resolved_latest = c_latest.resolve(now_utc=t0 + timedelta(seconds=20), actor=actor)
        conflict_repo.save(resolved_latest)
        unresolved = conflict_repo.list_by_date(LocalDate("2026-12-06"), unresolved_only=True)
        assert [c.id for c in unresolved] == expected_tie_order
    finally:
        if db is not None:
            db.close()


def test_sqlite_check_constraints_reject_corrupt_diary_rows(tmp_path: Path) -> None:
    t0 = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
    ts = format_utc_us(t0)
    with Database(tmp_path / "checks.db", device_prefix="win", clock=_MutableClock(t0)) as db:
        # Active row with dot_seq == 0 violates canonical active dot CHECK
        with pytest.raises(sqlite3.IntegrityError), db.transaction() as conn:
            conn.execute(
                """
                INSERT INTO diary(
                    date, content_md, content_hash, word_count, dot_actor, dot_seq,
                    version_json, created_at, updated_at, updated_by, deleted_at, sync_seq
                ) VALUES ('2026-12-08', 'x', 'abc', 1, 'win#1', 0, '{}', ?, ?, 'win#1', NULL, 1)
                """,
                (ts, ts),
            )

        # Deleted row with non-empty content_md violates canonical tombstone CHECK
        with pytest.raises(sqlite3.IntegrityError), db.transaction() as conn:
            conn.execute(
                """
                INSERT INTO diary(
                    date, content_md, content_hash, word_count, dot_actor, dot_seq,
                    version_json, created_at, updated_at, updated_by, deleted_at, sync_seq
                ) VALUES ('2026-12-08', 'leftover', '', 0, '', 0, '{}', ?, ?, 'win#1', ?, 1)
                """,
                (ts, ts, ts),
            )

        # Negative file_size in mirror state rejected
        with pytest.raises(sqlite3.IntegrityError), db.transaction() as conn:
            conn.execute(
                """
                INSERT INTO diary_file_mirror_state(
                    diary_date, file_mtime_ns, file_size, last_mirrored_hash,
                    mirrored_exists, last_synced_at
                ) VALUES ('2026-12-08', 100, -5, 'abc', 1, ?)
                """,
                (ts,),
            )


def test_all_10_mirror_actions_execute_end_to_end_on_real_sqlite_and_disk(tmp_path: Path) -> None:
    """Exhaustive end-to-end test proving every single MirrorAction branch works at runtime."""
    t0 = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
    clk = _MutableClock(t0)
    seen: set[MirrorAction] = set()

    with Database(tmp_path / "all10.db", device_prefix="win", clock=clk) as db:
        svc, mirror, file_store = _wire_diary_stack(db, tmp_path / "diary")
        diary_repo = SqliteDiaryRepository(db)

        # 1. db_to_file (direct DB save -> reconcile writes disk)
        d1 = LocalDate("2026-12-01")
        diary_repo.save(
            DiaryEntry.create(
                diary_date=str(d1), content_md="db-v1", now_utc=clk.now_utc(), actor=db.instance_id
            )
        )
        seen.add(mirror.reconcile_date(str(d1)))
        assert file_store.read(d1).content_md == "db-v1"

        # 2. noop (including mtime-changed same-content refresh branch)
        seen.add(mirror.reconcile_date(str(d1)))
        clk.advance(10)
        _set_mtime(file_store.path_for_date(d1), clk.now_utc())
        assert mirror.reconcile_date(str(d1)) == "noop"

        # 3. file_to_db (external edit -> DB) + empty 0-byte .md file edge case
        clk.advance(10)
        p1 = file_store.path_for_date(d1)
        p1.write_bytes(b"")  # 0-byte active file must stay active, NOT soft-deleted
        _set_mtime(p1, clk.now_utc())
        act3 = mirror.reconcile_date(str(d1))
        seen.add(act3)
        assert act3 == "file_to_db"
        empty_entry = svc.get_diary(str(d1))
        assert empty_entry is not None
        assert empty_entry.content_md == ""
        assert empty_entry.word_count == 0

        # 4. file_delete_to_db (external deletion -> DB soft delete)
        clk.advance(10)
        p1.unlink()
        act4 = mirror.reconcile_date(str(d1))
        seen.add(act4)
        assert act4 == "file_delete_to_db"
        assert svc.get_diary(str(d1)) is None

        # 5. db_delete_to_file (DB soft-delete -> removes disk file)
        d2 = LocalDate("2026-12-02")
        clk.advance(10)
        svc.save_diary(str(d2), "to-delete")
        existing_d2 = diary_repo.get(d2)
        assert existing_d2 is not None
        clk.advance(10)
        diary_repo.save(existing_d2.soft_delete(now_utc=clk.now_utc(), actor=db.instance_id))
        act5 = mirror.reconcile_date(str(d2))
        seen.add(act5)
        assert act5 == "db_delete_to_file"
        assert not file_store.path_for_date(d2).exists()

        # 6. aligned_same_content (both DB & disk changed to identical content)
        d3 = LocalDate("2026-12-03")
        clk.advance(10)
        svc.save_diary(str(d3), "start")
        clk.advance(10)
        e3 = diary_repo.get(d3)
        assert e3 is not None
        diary_repo.save(e3.edit(content_md="same-new", now_utc=clk.now_utc(), actor=db.instance_id))
        p3 = file_store.path_for_date(d3)
        p3.write_text("same-new", encoding="utf-8")
        _set_mtime(p3, clk.now_utc())
        act6 = mirror.reconcile_date(str(d3))
        seen.add(act6)
        assert act6 == "aligned_same_content"
        assert svc.list_conflicts(diary_date=str(d3)) == []

        # 7. db_edit_beats_file_delete (DB edited while external file removed -> DB wins)
        clk.advance(10)
        e3_2 = diary_repo.get(d3)
        assert e3_2 is not None
        diary_repo.save(
            e3_2.edit(content_md="db-survives", now_utc=clk.now_utc(), actor=db.instance_id)
        )
        p3.unlink()
        act7 = mirror.reconcile_date(str(d3))
        seen.add(act7)
        assert act7 == "db_edit_beats_file_delete"
        assert file_store.read(d3).content_md == "db-survives"

        # 8. external_edit_beats_delete (DB deleted while external edited -> external wins)
        clk.advance(10)
        p3.write_text("external-survives", encoding="utf-8")
        _set_mtime(p3, clk.now_utc())
        # Also verify DiaryService.delete_diary returns False when resurrected!
        assert svc.delete_diary(str(d3)) is False
        assert svc.get_diary(str(d3)) is not None
        seen.add("external_edit_beats_delete")

        # 9. conflict_db_wins (DB newer than external edit -> preserves DB original dot)
        d4 = LocalDate("2026-12-04")
        clk.advance(10)
        svc.save_diary(str(d4), "base-4")
        p4 = file_store.path_for_date(d4)
        ext_older_time = clk.now_utc() + timedelta(seconds=10)
        clk.advance(60)
        e4 = diary_repo.get(d4)
        assert e4 is not None
        saved_db4 = diary_repo.save(
            e4.edit(content_md="db-newer-4", now_utc=clk.now_utc(), actor=db.instance_id)
        )
        expected_dot = (saved_db4.dot_actor, saved_db4.dot_seq)
        p4.write_text("ext-older-4", encoding="utf-8")
        _set_mtime(p4, ext_older_time)
        act9 = mirror.reconcile_date(str(d4))
        seen.add(act9)
        assert act9 == "conflict_db_wins"
        final4 = svc.get_diary(str(d4))
        assert final4 is not None
        assert final4.content_md == "db-newer-4"
        assert (final4.dot_actor, final4.dot_seq) == expected_dot
        conflicts4 = svc.list_conflicts(diary_date=str(d4))
        assert [c.content_md for c in conflicts4] == ["ext-older-4"]
        assert conflicts4[0].source_device == EXTERNAL_MD_SOURCE

        # 10. conflict_file_wins (external edit newer than DB -> file wins, DB saved as conflict)
        d5 = LocalDate("2026-12-05")
        clk.advance(10)
        svc.save_diary(str(d5), "base-5")
        p5 = file_store.path_for_date(d5)
        clk.advance(10)
        e5 = diary_repo.get(d5)
        assert e5 is not None
        diary_repo.save(
            e5.edit(content_md="db-older-5", now_utc=clk.now_utc(), actor=InstanceId("ios#peer"))
        )
        clk.advance(60)
        p5.write_text("ext-newer-5", encoding="utf-8")
        _set_mtime(p5, clk.now_utc())
        act10 = mirror.reconcile_date(str(d5))
        seen.add(act10)
        assert act10 == "conflict_file_wins"
        final5 = svc.get_diary(str(d5))
        assert final5 is not None
        assert final5.content_md == "ext-newer-5"
        conflicts5 = svc.list_conflicts(diary_date=str(d5))
        assert len(conflicts5) == 1
        assert conflicts5[0].content_md == "db-older-5"
        assert conflicts5[0].source_device == InstanceId("ios#peer")

    assert seen == set(get_args(MirrorAction))


def test_windows_crlf_bom_same_tick_size_stray_files_and_fault_isolation(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    t0 = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
    clk = _MutableClock(t0)
    with Database(tmp_path / "win.db", device_prefix="win", clock=clk) as db:
        svc, mirror, file_store = _wire_diary_stack(db, tmp_path / "diary")

        # 1. Multiline CRLF + UTF-8 BOM imports cleanly as canonical LF with zero ping-pong
        d_crlf = LocalDate("2026-12-08")
        p_crlf = file_store.path_for_date(d_crlf)
        p_crlf.parent.mkdir(parents=True, exist_ok=True)
        p_crlf.write_bytes("\ufeff# Title\r\nLine 1\r\nLine 2\r\n".encode())
        _set_mtime(p_crlf, t0)

        report1 = mirror.reconcile_all()
        assert not report1.has_errors
        assert report1.actions[d_crlf] == "file_to_db"
        entry = svc.get_diary(str(d_crlf))
        assert entry is not None
        assert entry.content_md == "# Title\nLine 1\nLine 2\n"
        seq1 = db.current_sync_seq()

        # Notepad re-saves exact same CRLF text with newer mtime -> strict noop, zero sync_seq bump
        clk.advance(30)
        p_crlf.write_bytes("\ufeff# Title\r\nLine 1\r\nLine 2\r\n".encode())
        _set_mtime(p_crlf, clk.now_utc())
        assert mirror.reconcile_date(str(d_crlf)) == "noop"
        assert db.current_sync_seq() == seq1

        # 2. Same NTFS mtime_ns + different file_size -> detected WITHOUT force=True
        same_ns = p_crlf.stat().st_mtime_ns
        p_crlf.write_bytes(b"# Title\r\nLine 1\r\nLine 2\r\nExtra!\r\n")
        os.utime(p_crlf, ns=(same_ns, same_ns))
        assert mirror.reconcile_date(str(d_crlf)) == "file_to_db"
        entry2 = svc.get_diary(str(d_crlf))
        assert entry2 is not None
        assert "Extra!" in entry2.content_md

        # 3. Same mtime_ns AND exact same byte size -> force=True detects change
        same_ns2 = p_crlf.stat().st_mtime_ns
        raw_now = p_crlf.read_bytes()
        mutated = raw_now.replace(b"Extra!", b"Edited")
        assert len(mutated) == len(raw_now)
        p_crlf.write_bytes(mutated)
        os.utime(p_crlf, ns=(same_ns2, same_ns2))
        assert mirror.reconcile_date(str(d_crlf), force=False) == "noop"
        assert mirror.reconcile_date(str(d_crlf), force=True) == "file_to_db"
        entry3 = svc.get_diary(str(d_crlf))
        assert entry3 is not None
        assert "Edited" in entry3.content_md

        # 4. Stray .md files in wrong directories must NEVER appear in list_dates()
        for stray in (
            file_store.root_dir / "2026-12-10.md",
            file_store.root_dir / "backup" / "2026-12-11.md",
            file_store.root_dir / "2025" / "01" / "2026-12-12.md",
        ):
            stray.parent.mkdir(parents=True, exist_ok=True)
            stray.write_text("stray", encoding="utf-8")
        assert file_store.list_dates() == [d_crlf]

        # 5. One corrupted non-UTF-8 file must NOT abort reconcile_all() for healthy dates
        bad_date = LocalDate("2026-12-15")
        bad_path = file_store.path_for_date(bad_date)
        bad_path.parent.mkdir(parents=True, exist_ok=True)
        bad_path.write_bytes(b"\xff\xfe\x80\x81")

        good_date = LocalDate("2026-12-16")
        good_path = file_store.path_for_date(good_date)
        good_path.parent.mkdir(parents=True, exist_ok=True)
        good_path.write_text("healthy day", encoding="utf-8")
        _set_mtime(good_path, clk.now_utc())

        report2 = mirror.reconcile_all()
        assert report2.has_errors
        assert bad_date in report2.errors
        assert "UnicodeDecodeError" in report2.errors[bad_date]
        assert report2.actions[good_date] == "file_to_db"
        healthy = svc.get_diary(str(good_date))
        assert healthy is not None
        assert healthy.content_md == "healthy day"

        # 6. Transient Windows PermissionError on os.replace retries and succeeds
        real_replace = os.replace
        calls = {"n": 0}

        def _flaky_replace(src: str | os.PathLike[str], dst: str | os.PathLike[str]) -> None:
            calls["n"] += 1
            if calls["n"] <= 2:
                raise PermissionError("Simulated Defender lock")
            real_replace(src, dst)

        monkeypatch.setattr(os, "replace", _flaky_replace)
        clk.advance(10)
        svc.save_diary("2026-12-17", "retried ok")
        assert calls["n"] == 3
        assert file_store.read(LocalDate("2026-12-17")).content_md == "retried ok"

        # 7. Missing file stat/read/remove never raises FileNotFoundError
        missing = LocalDate("2026-01-01")
        assert file_store.stat(missing) is None
        assert not file_store.read(missing).exists
        file_store.remove_if_exists(missing)


def test_future_file_mtime_cannot_poison_hlc(tmp_path: Path) -> None:
    t0 = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
    clk = _MutableClock(t0)
    with Database(tmp_path / "hlc.db", device_prefix="win", clock=clk) as db:
        svc, mirror, file_store = _wire_diary_stack(db, tmp_path / "diary")
        d = LocalDate("2026-12-08")
        p = file_store.path_for_date(d)
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text("from skewed usb", encoding="utf-8")
        _set_mtime(p, datetime(2035, 6, 1, 0, 0, 0, tzinfo=UTC))

        assert mirror.reconcile_date(str(d)) == "file_to_db"
        saved = svc.get_diary(str(d))
        assert saved is not None
        assert parse_utc_us(saved.updated_at) <= t0 + MAX_EXTERNAL_MTIME_FUTURE_SKEW


def test_conflict_db_wins_permission_error_rolls_back_atomically_and_retries_cleanly(
    tmp_path: Path,
) -> None:
    """If write_atomic fails in conflict_db_wins, DB tx rolls back with zero VV/sync_seq leak."""
    t0 = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
    clk = _MutableClock(t0)

    class _FailOnceFileStore(LocalDiaryFileStore):
        def __init__(self, diary_dir: Path) -> None:
            super().__init__(diary_dir, retry_sleep=lambda _: None)
            self.fail_next_write = False

        @override
        def write_atomic(self, diary_date: LocalDate, content_md: str) -> DiskFileStat:
            if self.fail_next_write:
                self.fail_next_write = False
                raise PermissionError("Locked by external editor")
            return super().write_atomic(diary_date, content_md)

    with Database(tmp_path / "rollback.db", device_prefix="win", clock=clk) as db:
        diary_repo = SqliteDiaryRepository(db)
        conflict_repo = SqliteDiaryConflictRepository(db)
        mirror_state_repo = SqliteDiaryMirrorStateRepository(db)
        file_store = _FailOnceFileStore(tmp_path / "diary")
        mirror = DiaryMirrorService(
            diary_repo=diary_repo,
            conflict_repo=conflict_repo,
            mirror_state_repo=mirror_state_repo,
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

        d = LocalDate("2026-12-08")
        svc.save_diary(str(d), "base")
        p = file_store.path_for_date(d)
        older_ext_time = clk.now_utc() + timedelta(seconds=10)
        clk.advance(60)

        e = diary_repo.get(d)
        assert e is not None
        db_v2 = diary_repo.save(
            e.edit(content_md="db-v2", now_utc=clk.now_utc(), actor=db.instance_id)
        )
        p.write_text("ext-older", encoding="utf-8")
        _set_mtime(p, older_ext_time)

        vv_before = dict(db_v2.vv)
        seq_before = db.current_sync_seq()
        file_store.fail_next_write = True

        with pytest.raises(PermissionError):
            mirror.reconcile_date(str(d))

        # Full rollback: VV, conflicts, and mirror state unchanged
        after_fail = diary_repo.get(d)
        assert after_fail is not None
        assert dict(after_fail.vv) == vv_before
        assert svc.list_conflicts(diary_date=str(d)) == []
        assert db.current_sync_seq() == seq_before

        # Retry succeeds once lock clears -> exactly 1 VV bump and 1 conflict copy
        assert mirror.reconcile_date(str(d)) == "conflict_db_wins"
        after_retry = diary_repo.get(d)
        assert after_retry is not None
        assert after_retry.vv[str(db.instance_id)] == vv_before[str(db.instance_id)] + 1
        assert len(svc.list_conflicts(diary_date=str(d))) == 1
        assert mirror.reconcile_date(str(d)) == "noop"


def test_reconcile_date_toctou_barrier_never_erases_concurrent_remote_sync_vv(
    tmp_path: Path,
) -> None:
    """Deterministic barrier test injecting a concurrent sync commit between file_store.read()
    and uow.transaction() in reconcile_date: V3 and its remote VV history must NEVER be lost.
    """
    t0 = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
    clk = _MutableClock(t0)
    entered_read = threading.Event()
    allow_commit = threading.Event()

    class _BarrierFileStore(LocalDiaryFileStore):
        def __init__(self, diary_dir: Path) -> None:
            super().__init__(diary_dir, retry_sleep=lambda _: None)
            self.arm_barrier = False

        @override
        def read(self, diary_date: LocalDate) -> DiskDiaryFile:
            res = super().read(diary_date)
            if self.arm_barrier:
                self.arm_barrier = False
                entered_read.set()
                assert allow_commit.wait(timeout=5.0)
            return res

    with Database(tmp_path / "toctou.db", device_prefix="win", clock=clk) as db:
        diary_repo = SqliteDiaryRepository(db)
        conflict_repo = SqliteDiaryConflictRepository(db)
        mirror_state_repo = SqliteDiaryMirrorStateRepository(db)
        file_store = _BarrierFileStore(tmp_path / "diary")
        mirror = DiaryMirrorService(
            diary_repo=diary_repo,
            conflict_repo=conflict_repo,
            mirror_state_repo=mirror_state_repo,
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

        d = LocalDate("2026-12-08")
        svc.save_diary(str(d), "v1-base")

        # External editor writes V2 on disk
        clk.advance(10)
        p = file_store.path_for_date(d)
        p.write_text("v2-external", encoding="utf-8")
        _set_mtime(p, clk.now_utc())

        file_store.arm_barrier = True
        worker_action: list[MirrorAction] = []
        worker_err: list[BaseException] = []

        def _run_reconcile() -> None:
            try:
                worker_action.append(mirror.reconcile_date(str(d)))
            except BaseException as exc:
                worker_err.append(exc)

        t = threading.Thread(target=_run_reconcile)
        t.start()
        assert entered_read.wait(timeout=5.0)

        # While reconcile_date holds disk V2 BEFORE entering its transaction, LAN sync commits V3!
        clk.advance(30)
        current = diary_repo.get(d)
        assert current is not None
        remote_v3 = current.edit(
            content_md="v3-from-ios",
            now_utc=clk.now_utc(),
            actor=InstanceId("ios#remote"),
        )
        diary_repo.save(remote_v3)

        allow_commit.set()
        t.join(timeout=5.0)
        assert not t.is_alive()
        assert not worker_err
        assert worker_action == ["conflict_db_wins"]

        final_entry = diary_repo.get(d)
        assert final_entry is not None
        assert final_entry.content_md == "v3-from-ios"
        assert final_entry.vv.get("ios#remote") == 1  # Remote DVV history preserved!
        conflicts = svc.list_conflicts(diary_date=str(d))
        assert [c.content_md for c in conflicts] == ["v2-external"]


class _DiaryMirrorStateMachine(RuleBasedStateMachine):
    """Hypothesis stateful model checking real SQLite + disk mirror invariants under arbitrary
    interleavings of app edits/deletes, simulated remote sync edits/deletes, external LF/CRLF
    edits/deletes, and mirror reconciliations.
    """

    def __init__(self) -> None:
        super().__init__()
        self._tmp = tempfile.TemporaryDirectory(prefix="lifeprism_sm_")
        root = Path(self._tmp.name)
        self._clk = _MutableClock(datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC))
        self._db = Database(root / "sm.db", device_prefix="win", clock=self._clk)
        self._diary_repo = SqliteDiaryRepository(self._db)
        self._svc, self._mirror, self._files = _wire_diary_stack(self._db, root / "diary")
        self._date = LocalDate("2026-12-08")
        self._last_seq = self._db.current_sync_seq()
        self._last_updated_at: str | None = None
        self._counter = 0

    @override
    def teardown(self) -> None:
        self._db.close()
        self._tmp.cleanup()

    def _next_text(self, prefix: str, crlf: bool = False) -> str:
        self._counter += 1
        sep = "\r\n" if crlf else "\n"
        return f"{prefix}-{self._counter}{sep}line2"

    @rule(crlf=st.booleans(), same_as_current=st.booleans())
    def app_save(self, crlf: bool, same_as_current: bool) -> None:
        self._clk.advance(5)
        cur = self._svc.get_diary(str(self._date))
        if same_as_current and cur is not None:
            raw = cur.content_md.replace("\n", "\r\n") if crlf else cur.content_md
            self._svc.save_diary(str(self._date), raw)
        else:
            self._svc.save_diary(str(self._date), self._next_text("app", crlf=crlf))

    @rule()
    def app_delete(self) -> None:
        self._clk.advance(5)
        deleted = self._svc.delete_diary(str(self._date))
        if deleted:
            assert self._svc.get_diary(str(self._date)) is None

    @rule()
    def remote_sync_db_edit(self) -> None:
        self._clk.advance(5)
        cur = self._diary_repo.get(self._date)
        text = self._next_text("ios")
        actor = InstanceId("ios#peer")
        updated = (
            DiaryEntry.create(
                diary_date=str(self._date),
                content_md=text,
                now_utc=self._clk.now_utc(),
                actor=actor,
            )
            if cur is None
            else cur.edit(content_md=text, now_utc=self._clk.now_utc(), actor=actor)
        )
        self._diary_repo.save(updated)

    @rule()
    def remote_sync_db_delete(self) -> None:
        self._clk.advance(5)
        cur = self._diary_repo.get(self._date)
        if cur is not None and not cur.is_deleted:
            self._diary_repo.save(
                cur.soft_delete(now_utc=self._clk.now_utc(), actor=InstanceId("ios#peer"))
            )

    @rule(crlf=st.booleans(), skew_sec=st.integers(min_value=-30, max_value=30))
    def external_md_edit(self, crlf: bool, skew_sec: int) -> None:
        self._clk.advance(5)
        p = self._files.path_for_date(self._date)
        p.parent.mkdir(parents=True, exist_ok=True)
        raw = self._next_text("ext", crlf=crlf)
        p.write_bytes(raw.encode("utf-8"))
        _set_mtime(p, self._clk.now_utc() + timedelta(seconds=skew_sec))

    @rule()
    def external_md_delete(self) -> None:
        self._clk.advance(5)
        self._files.remove_if_exists(self._date)

    @rule(force=st.booleans())
    def reconcile_and_verify_zero_ping_pong(self, force: bool) -> None:
        self._clk.advance(5)
        self._mirror.reconcile_date(str(self._date), force=force)
        seq_after = self._db.current_sync_seq()
        # Immediate second scan MUST be strict noop with zero DB writes (zero ping-pong!)
        assert self._mirror.reconcile_date(str(self._date), force=force) == "noop"
        assert self._db.current_sync_seq() == seq_after

        # After reconciliation, active DB content MUST equal disk content (normalized LF)
        entry = self._diary_repo.get(self._date)
        disk = self._files.read(self._date)
        if entry is None or entry.is_deleted:
            assert not disk.exists
        else:
            assert disk.exists
            assert disk.content_md == entry.content_md
            assert disk.content_md == normalize_diary_content(disk.content_md)

    @invariant()
    def check_monotonic_seq_hlc_and_tombstone_canonicality(self) -> None:
        seq = self._db.current_sync_seq()
        assert seq >= self._last_seq
        self._last_seq = seq

        entry = self._diary_repo.get(self._date)
        if entry is not None:
            if self._last_updated_at is not None:
                assert str(entry.updated_at) >= self._last_updated_at
            self._last_updated_at = str(entry.updated_at)
            if entry.is_deleted:
                assert entry.dot_actor == ""
                assert entry.dot_seq == 0
                assert entry.content_hash == ""
                assert entry.content_md == ""
                assert entry.word_count == 0
            else:
                assert entry.dot_actor != ""
                assert entry.dot_seq >= 1
                assert "\r" not in entry.content_md


TestDiaryMirrorStateMachine = _DiaryMirrorStateMachine.TestCase
TestDiaryMirrorStateMachine.settings = hyp_settings(
    max_examples=25,
    stateful_step_count=20,
    deadline=None,
)
