from __future__ import annotations

import os
from datetime import UTC, datetime, timedelta
from pathlib import Path

from lifeprism.contexts.diary.application import DiaryMirrorService, DiaryService
from lifeprism.contexts.diary.domain import EXTERNAL_MD_SOURCE
from lifeprism.contexts.diary.infra import (
    LocalDiaryFileStore,
    SqliteDiaryConflictRepository,
    SqliteDiaryMirrorStateRepository,
    SqliteDiaryRepository,
)
from lifeprism.infra.db import Database
from lifeprism.shared import LocalDate


class _MutableClock:
    def __init__(self, start: datetime) -> None:
        self._now = start

    def now_utc(self) -> datetime:
        return self._now

    def advance(self, seconds: int) -> None:
        self._now += timedelta(seconds=seconds)


def _set_mtime(path: Path, dt: datetime) -> None:
    ts = dt.timestamp()
    os.utime(path, (ts, ts))


def _wire_diary_stack(
    db: Database,
    diary_dir: Path,
) -> tuple[DiaryService, DiaryMirrorService, LocalDiaryFileStore]:
    diary_repo = SqliteDiaryRepository(db)
    conflict_repo = SqliteDiaryConflictRepository(db)
    mirror_state_repo = SqliteDiaryMirrorStateRepository(db)
    file_store = LocalDiaryFileStore(diary_dir)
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


def test_sqlite_diary_crud_range_and_like_wildcard_escaping(tmp_path: Path) -> None:
    clk = _MutableClock(datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC))
    with Database(tmp_path / "lifeprism.db", device_prefix="win", clock=clk) as db:
        svc, _, file_store = _wire_diary_stack(db, tmp_path / "diary")

        assert [m.version for m in db.applied_migrations()] == [1, 2]
        assert svc.get_diary("2026-12-08") is None

        svc.save_diary("2026-12-06", "Progress 100% today")
        clk.advance(5)
        svc.save_diary("2026-12-07", "Progress 1000 today")
        clk.advance(5)
        svc.save_diary("2026-12-08", "snake_case note")

        # Keyword search must escape '%' and '_' literally
        pct_hits = svc.list_diaries(keyword="100%")
        assert [str(e.date) for e in pct_hits] == ["2026-12-06"]
        under_hits = svc.list_diaries(keyword="snake_")
        assert [str(e.date) for e in under_hits] == ["2026-12-08"]

        # Date range filtering (inclusive, newest first)
        ranged = svc.list_diaries(start_date="2026-12-06", end_date="2026-12-07")
        assert [str(e.date) for e in ranged] == ["2026-12-07", "2026-12-06"]

        # Soft-delete hides entry and removes mirrored .md file
        md_path = file_store.path_for_date(LocalDate("2026-12-07"))
        assert md_path.is_file()
        assert svc.delete_diary("2026-12-07") is True
        assert not md_path.exists()
        assert [str(e.date) for e in svc.list_diaries()] == ["2026-12-08", "2026-12-06"]


def test_windows_md_mirror_zero_ping_pong_and_external_bom_import(tmp_path: Path) -> None:
    t0 = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
    clk = _MutableClock(t0)
    with Database(tmp_path / "lifeprism.db", device_prefix="win", clock=clk) as db:
        svc, mirror, file_store = _wire_diary_stack(db, tmp_path / "diary")

        svc.save_diary("2026-12-08", "# Morning\nQuiet coffee.")
        seq_after_save = db.current_sync_seq()

        # Repeated scans must be strict NO-OPs with zero sync_seq increments
        assert mirror.reconcile_date("2026-12-08") == "noop"
        assert mirror.reconcile_all() == {LocalDate("2026-12-08"): "noop"}
        assert db.current_sync_seq() == seq_after_save

        # External Notepad edit with UTF-8 BOM imports cleanly into DB
        new_md = file_store.path_for_date(LocalDate("2026-12-09"))
        new_md.parent.mkdir(parents=True, exist_ok=True)
        new_md.write_bytes("\ufeff# Imported from Notepad".encode())
        _set_mtime(new_md, t0 + timedelta(minutes=2))

        assert mirror.reconcile_all()[LocalDate("2026-12-09")] == "file_to_db"
        imported = svc.get_diary("2026-12-09")
        assert imported is not None
        assert imported.content_md == "# Imported from Notepad"

        seq_after_import = db.current_sync_seq()
        assert mirror.reconcile_date("2026-12-09") == "noop"
        assert db.current_sync_seq() == seq_after_import


def test_mirror_conflict_db_wins_preserves_original_dot_and_file_wins_preserves_db(
    tmp_path: Path,
) -> None:
    t0 = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
    clk = _MutableClock(t0)
    with Database(tmp_path / "lifeprism.db", device_prefix="win", clock=clk) as db:
        svc, mirror, file_store = _wire_diary_stack(db, tmp_path / "diary")
        diary_repo = SqliteDiaryRepository(db)

        # Case 1: DB wins conflict -> original dot (dot_actor, dot_seq) preserved!
        svc.save_diary("2026-12-08", "base")
        md_path = file_store.path_for_date(LocalDate("2026-12-08"))

        # Write DB directly (simulating remote sync updating DB without touching disk yet)
        clk.advance(600)  # 10:10
        existing = diary_repo.get(LocalDate("2026-12-08"))
        assert existing is not None
        remote_like = existing.edit(
            content_md="newer db text",
            now_utc=clk.now_utc(),
            actor=db.instance_id,
        )
        saved_db = diary_repo.save(remote_like)
        expected_dot = (saved_db.dot_actor, saved_db.dot_seq)

        # External editor concurrently writes older text (10:05)
        md_path.write_text("older external text", encoding="utf-8")
        _set_mtime(md_path, t0 + timedelta(minutes=5))

        assert mirror.reconcile_date("2026-12-08") == "conflict_db_wins"
        final_entry = svc.get_diary("2026-12-08")
        assert final_entry is not None
        assert final_entry.content_md == "newer db text"
        assert (final_entry.dot_actor, final_entry.dot_seq) == expected_dot
        assert md_path.read_text(encoding="utf-8") == "newer db text"

        conflicts = svc.list_conflicts(diary_date="2026-12-08")
        assert len(conflicts) == 1
        assert conflicts[0].content_md == "older external text"
        assert conflicts[0].source_device == EXTERNAL_MD_SOURCE

        # Case 2: External .md edit beats remote soft-delete (zero data loss)
        existing2 = diary_repo.get(LocalDate("2026-12-08"))
        assert existing2 is not None
        clk.advance(60)
        diary_repo.save(existing2.soft_delete(now_utc=clk.now_utc(), actor=db.instance_id))
        md_path.write_text("precious offline edit", encoding="utf-8")
        _set_mtime(md_path, t0 + timedelta(minutes=1))

        assert mirror.reconcile_date("2026-12-08") == "external_edit_beats_delete"
        restored = svc.get_diary("2026-12-08")
        assert restored is not None
        assert restored.content_md == "precious offline edit"
        assert mirror.reconcile_date("2026-12-08") == "noop"
