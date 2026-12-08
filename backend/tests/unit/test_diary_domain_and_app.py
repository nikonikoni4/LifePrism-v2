from __future__ import annotations

from collections.abc import Generator
from contextlib import contextmanager
from dataclasses import replace
from datetime import UTC, datetime, timedelta

import pytest

from lifeprism.contexts.diary.application import DiaryMirrorService, DiaryService
from lifeprism.contexts.diary.domain import (
    EXTERNAL_MD_SOURCE,
    DiaryConflictCopy,
    DiaryEntry,
    DiaryMirrorState,
    DiskDiaryFile,
    decide_mirror_action,
)
from lifeprism.shared import (
    InstanceId,
    LocalDate,
    NotFoundError,
    ValidationError,
    format_utc_us,
    sha256_text,
)


class _FakeClock:
    def __init__(self, start: datetime | None = None) -> None:
        self._now = start or datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)

    def now_utc(self) -> datetime:
        return self._now

    def advance(self, seconds: int) -> None:
        self._now += timedelta(seconds=seconds)

    def rewind(self, seconds: int) -> None:
        self._now -= timedelta(seconds=seconds)


class _FakeUoW:
    @contextmanager
    def transaction(self) -> Generator[None]:
        yield None


class _FakeDiaryRepo:
    def __init__(self) -> None:
        self._rows: dict[LocalDate, DiaryEntry] = {}
        self._seq = 0

    def get(self, diary_date: LocalDate) -> DiaryEntry | None:
        return self._rows.get(diary_date)

    def list_range(
        self,
        *,
        start_date: LocalDate | None = None,
        end_date: LocalDate | None = None,
        keyword: str | None = None,
        include_deleted: bool = False,
    ) -> list[DiaryEntry]:
        out: list[DiaryEntry] = []
        for entry in self._rows.values():
            if not include_deleted and entry.is_deleted:
                continue
            if start_date is not None and entry.date < start_date:
                continue
            if end_date is not None and entry.date > end_date:
                continue
            if keyword is not None and keyword not in entry.content_md:
                continue
            out.append(entry)
        return sorted(out, key=lambda e: str(e.date), reverse=True)

    def list_all_dates(self) -> list[LocalDate]:
        return sorted(self._rows.keys())

    def save(self, entry: DiaryEntry) -> DiaryEntry:
        self._seq += 1
        saved = replace(entry, sync_seq=self._seq)
        self._rows[saved.date] = saved
        return saved


class _FakeConflictRepo:
    def __init__(self) -> None:
        self._rows: dict[str, DiaryConflictCopy] = {}
        self._seq = 0

    def get(self, conflict_id: str) -> DiaryConflictCopy | None:
        return self._rows.get(conflict_id)

    def list_by_date(
        self,
        diary_date: LocalDate | None = None,
        *,
        unresolved_only: bool = False,
    ) -> list[DiaryConflictCopy]:
        out = [c for c in self._rows.values() if c.deleted_at is None]
        if diary_date is not None:
            out = [c for c in out if c.diary_date == diary_date]
        if unresolved_only:
            out = [c for c in out if not c.is_resolved]
        return sorted(out, key=lambda c: (str(c.source_updated_at), c.id), reverse=True)

    def save(self, conflict: DiaryConflictCopy) -> DiaryConflictCopy:
        self._seq += 1
        saved = replace(conflict, sync_seq=self._seq)
        self._rows[saved.id] = saved
        return saved


class _FakeMirrorStateRepo:
    def __init__(self) -> None:
        self._rows: dict[LocalDate, DiaryMirrorState] = {}

    def get(self, diary_date: LocalDate) -> DiaryMirrorState | None:
        return self._rows.get(diary_date)

    def save(self, state: DiaryMirrorState) -> None:
        self._rows[state.diary_date] = state


class _FakeFileStore:
    def __init__(self, clock: _FakeClock) -> None:
        self._clock = clock
        self._files: dict[LocalDate, tuple[str, int]] = {}
        self.read_calls = 0

    def put_external(self, diary_date: LocalDate, text: str, dt: datetime) -> None:
        self._files[diary_date] = (text, int(dt.timestamp() * 1_000_000_000))

    def stat_mtime_ns(self, diary_date: LocalDate) -> int | None:
        item = self._files.get(diary_date)
        return item[1] if item is not None else None

    def read(self, diary_date: LocalDate) -> DiskDiaryFile:
        self.read_calls += 1
        item = self._files.get(diary_date)
        if item is None:
            return DiskDiaryFile(exists=False, content_md="", content_hash="", mtime_ns=0)
        text, mtime_ns = item
        return DiskDiaryFile(
            exists=True,
            content_md=text,
            content_hash=str(sha256_text(text)),
            mtime_ns=mtime_ns,
        )

    def write_atomic(self, diary_date: LocalDate, content_md: str) -> int:
        mtime_ns = int(self._clock.now_utc().timestamp() * 1_000_000_000)
        self._files[diary_date] = (content_md, mtime_ns)
        return mtime_ns

    def remove_if_exists(self, diary_date: LocalDate) -> None:
        self._files.pop(diary_date, None)

    def list_dates(self) -> list[LocalDate]:
        return sorted(self._files.keys())


def _disk(text: str | None, dt: datetime) -> DiskDiaryFile:
    if text is None:
        return DiskDiaryFile(exists=False, content_md="", content_hash="", mtime_ns=0)
    return DiskDiaryFile(
        exists=True,
        content_md=text,
        content_hash=str(sha256_text(text)),
        mtime_ns=int(dt.timestamp() * 1_000_000_000),
    )


def _baseline(text: str | None, dt: datetime) -> DiaryMirrorState:
    return DiaryMirrorState(
        diary_date=LocalDate("2026-12-08"),
        file_mtime_ns=int(dt.timestamp() * 1_000_000_000) if text is not None else 0,
        last_mirrored_hash=str(sha256_text(text)) if text is not None else "",
        mirrored_exists=text is not None,
        last_synced_at=format_utc_us(dt),
    )


def test_decide_mirror_action_covers_all_10_branches() -> None:
    t0 = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
    t1 = t0 + timedelta(minutes=5)
    t2 = t0 + timedelta(minutes=10)
    actor = InstanceId("win#a")

    base_entry = DiaryEntry.create(
        diary_date="2026-12-08", content_md="v1", now_utc=t0, actor=actor
    )
    edited_entry = base_entry.edit(content_md="v2-db", now_utc=t1, actor=actor)
    deleted_entry = base_entry.soft_delete(now_utc=t1, actor=actor)

    # 1. noop (both unchanged)
    assert (
        decide_mirror_action(
            db_entry=base_entry, disk_file=_disk("v1", t0), mirror_state=_baseline("v1", t0)
        )
        == "noop"
    )
    # 2. db_to_file (DB created/edited, disk unchanged)
    assert (
        decide_mirror_action(
            db_entry=edited_entry, disk_file=_disk("v1", t0), mirror_state=_baseline("v1", t0)
        )
        == "db_to_file"
    )
    # 3. db_delete_to_file (DB soft-deleted, disk unchanged)
    assert (
        decide_mirror_action(
            db_entry=deleted_entry, disk_file=_disk("v1", t0), mirror_state=_baseline("v1", t0)
        )
        == "db_delete_to_file"
    )
    # 4. file_to_db (disk edited, DB unchanged)
    assert (
        decide_mirror_action(
            db_entry=base_entry, disk_file=_disk("v2-disk", t1), mirror_state=_baseline("v1", t0)
        )
        == "file_to_db"
    )
    # 5. file_delete_to_db (disk deleted, DB unchanged)
    assert (
        decide_mirror_action(
            db_entry=base_entry, disk_file=_disk(None, t1), mirror_state=_baseline("v1", t0)
        )
        == "file_delete_to_db"
    )
    # 6. aligned_same_content (both changed to identical content)
    assert (
        decide_mirror_action(
            db_entry=edited_entry, disk_file=_disk("v2-db", t2), mirror_state=_baseline("v1", t0)
        )
        == "aligned_same_content"
    )
    # 7. external_edit_beats_delete (DB soft-deleted vs external disk edit -> zero loss)
    assert (
        decide_mirror_action(
            db_entry=deleted_entry,
            disk_file=_disk("v2-disk", t0),
            mirror_state=_baseline("v1", t0),
        )
        == "external_edit_beats_delete"
    )
    # 8. db_edit_beats_file_delete (DB edited vs disk deleted -> zero loss)
    assert (
        decide_mirror_action(
            db_entry=edited_entry, disk_file=_disk(None, t2), mirror_state=_baseline("v1", t0)
        )
        == "db_edit_beats_file_delete"
    )
    # 9. conflict_file_wins (disk newer than DB)
    assert (
        decide_mirror_action(
            db_entry=edited_entry, disk_file=_disk("v2-disk", t2), mirror_state=_baseline("v1", t0)
        )
        == "conflict_file_wins"
    )
    # 10. conflict_db_wins (DB newer than disk)
    assert (
        decide_mirror_action(
            db_entry=edited_entry, disk_file=_disk("v2-disk", t0), mirror_state=_baseline("v1", t0)
        )
        == "conflict_db_wins"
    )


def test_diary_entity_monotonic_hlc_and_canonical_soft_delete() -> None:
    t0 = datetime(2026, 12, 8, 12, 0, 0, tzinfo=UTC)
    actor = InstanceId("win#1")
    entry = DiaryEntry.create(diary_date="2026-12-08", content_md="hello", now_utc=t0, actor=actor)
    assert entry.word_count == 5
    assert entry.dot_actor == "win#1"
    assert entry.dot_seq == 1
    assert entry.vv == {"win#1": 1}

    # Edit with rewound clock -> HLC still strictly advances
    edited = entry.edit(
        content_md="hello world",
        now_utc=t0 - timedelta(hours=1),
        actor=actor,
    )
    assert edited.updated_at > entry.updated_at
    assert edited.dot_seq == 2
    assert edited.vv == {"win#1": 2}

    deleted = edited.soft_delete(now_utc=t0 - timedelta(hours=2), actor=actor)
    assert deleted.is_deleted
    assert deleted.updated_at > edited.updated_at
    assert deleted.content_md == ""
    assert deleted.dot_actor == ""
    assert deleted.dot_seq == 0
    assert deleted.vv == {"win#1": 3}
    # Second soft_delete is idempotent
    assert deleted.soft_delete(now_utc=t0, actor=actor) == deleted


def test_diary_service_pure_in_memory_crud_and_mirror_orchestration() -> None:
    clk = _FakeClock()
    actor = InstanceId("win#unit")
    diary_repo = _FakeDiaryRepo()
    conflict_repo = _FakeConflictRepo()
    mirror_state_repo = _FakeMirrorStateRepo()
    file_store = _FakeFileStore(clk)
    uow = _FakeUoW()

    mirror = DiaryMirrorService(
        diary_repo=diary_repo,
        conflict_repo=conflict_repo,
        mirror_state_repo=mirror_state_repo,
        file_store=file_store,
        uow=uow,
        clock=clk,
        instance_id=actor,
    )
    svc = DiaryService(
        diary_repo=diary_repo,
        conflict_repo=conflict_repo,
        uow=uow,
        clock=clk,
        instance_id=actor,
        mirror_service=mirror,
    )

    # Pure read of missing date MUST return None with zero implicit write side effects
    assert svc.get_diary("2026-12-08") is None
    assert diary_repo.list_all_dates() == []

    saved = svc.save_diary("2026-12-08", "first note")
    assert saved.content_md == "first note"
    assert file_store.read(LocalDate("2026-12-08")).content_md == "first note"

    # Fast-path reconcile must skip reading disk bytes entirely
    reads_before = file_store.read_calls
    assert mirror.reconcile_date("2026-12-08") == "noop"
    assert file_store.read_calls == reads_before

    # Concurrent external edit (older) + App save (newer) preserves external text as conflict copy
    old_ext_time = clk.now_utc() + timedelta(seconds=10)
    file_store.put_external(LocalDate("2026-12-08"), "external draft", old_ext_time)
    clk.advance(60)
    after_save = svc.save_diary("2026-12-08", "app draft newer")
    assert after_save.content_md == "app draft newer"

    conflicts = svc.list_conflicts(diary_date="2026-12-08", unresolved_only=True)
    assert len(conflicts) == 1
    assert conflicts[0].content_md == "external draft"
    assert conflicts[0].source_device == EXTERNAL_MD_SOURCE

    resolved = svc.resolve_conflict(conflicts[0].id)
    assert resolved.is_resolved
    assert svc.list_conflicts(diary_date="2026-12-08", unresolved_only=True) == []

    # Invalid inputs & NotFound errors
    with pytest.raises(ValidationError):
        svc.get_diary("2026-13-40")
    with pytest.raises(ValidationError):
        svc.list_diaries(start_date="2026-12-10", end_date="2026-12-01")
    with pytest.raises(NotFoundError):
        svc.resolve_conflict("cf-does-not-exist")

    # Delete removes disk file and hides from get/list
    clk.advance(10)
    assert svc.delete_diary("2026-12-08") is True
    assert svc.delete_diary("2026-12-08") is False
    assert svc.get_diary("2026-12-08") is None
    assert file_store.stat_mtime_ns(LocalDate("2026-12-08")) is None
