from __future__ import annotations

from collections.abc import Generator
from contextlib import contextmanager
from dataclasses import FrozenInstanceError, replace
from datetime import UTC, datetime, timedelta
from typing import cast, get_args

import pytest
from hypothesis import given
from hypothesis import strategies as st

from lifeprism.contexts.diary.application import DiaryMirrorService, DiaryService
from lifeprism.contexts.diary.domain import (
    EXTERNAL_MD_SOURCE,
    MAX_EXTERNAL_MTIME_FUTURE_SKEW,
    BackupFileSnapshot,
    DiaryConflictCopy,
    DiaryEntry,
    DiaryMirrorState,
    DiskDiaryFile,
    DiskFileStat,
    MirrorAction,
    MirrorOutboxTask,
    MirrorOutcome,
    MirrorReconcileResult,
    count_words,
    decide_mirror_action,
    normalize_diary_content,
    safe_disk_mtime_utc,
)
from lifeprism.shared import (
    ExpectedVersion,
    InstanceId,
    InvalidTransitionError,
    LocalDate,
    NotFoundError,
    StaleVersionError,
    UtcTimestamp,
    ValidationError,
    format_utc_us,
    parse_utc_us,
    sha256_bytes,
    sha256_text,
)

_ASCII_LOWER_TABLE = str.maketrans(
    "ABCDEFGHIJKLMNOPQRSTUVWXYZ",
    "abcdefghijklmnopqrstuvwxyz",
)


def _ascii_lower(text: str) -> str:
    return text.translate(_ASCII_LOWER_TABLE)


class FakeClock:
    def __init__(self, start: datetime | None = None) -> None:
        self._now = start or datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)

    def now_utc(self) -> datetime:
        return self._now

    def advance(self, seconds: int) -> None:
        self._now += timedelta(seconds=seconds)

    def rewind(self, seconds: int) -> None:
        self._now -= timedelta(seconds=seconds)


class FakeUoW:
    @contextmanager
    def transaction(self) -> Generator[None]:
        yield None


class FakeDiaryRepo:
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
        needle = _ascii_lower(keyword) if keyword is not None else None
        out: list[DiaryEntry] = []
        for entry in self._rows.values():
            if not include_deleted and entry.is_deleted:
                continue
            if start_date is not None and entry.date < start_date:
                continue
            if end_date is not None and entry.date > end_date:
                continue
            if needle is not None and needle not in _ascii_lower(entry.content_md):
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


class FakeConflictRepo:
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
        # Match SQLite `ORDER BY source_updated_at DESC, id ASC` using Timsort stability
        out.sort(key=lambda c: c.id)
        out.sort(key=lambda c: str(c.source_updated_at), reverse=True)
        return out

    def save(self, conflict: DiaryConflictCopy) -> DiaryConflictCopy:
        self._seq += 1
        saved = replace(conflict, sync_seq=self._seq)
        self._rows[saved.id] = saved
        return saved


class FakeMirrorStateRepo:
    def __init__(self) -> None:
        self._rows: dict[LocalDate, DiaryMirrorState] = {}

    def get(self, diary_date: LocalDate) -> DiaryMirrorState | None:
        return self._rows.get(diary_date)

    def save(self, state: DiaryMirrorState) -> None:
        self._rows[state.diary_date] = state


class FakeMirrorOutboxRepo:
    def __init__(self) -> None:
        self._rows: dict[LocalDate, MirrorOutboxTask] = {}

    def get(self, diary_date: LocalDate) -> MirrorOutboxTask | None:
        return self._rows.get(diary_date)

    def list_all(self) -> list[MirrorOutboxTask]:
        return [self._rows[k] for k in sorted(self._rows)]

    def list_due(self, now_utc: UtcTimestamp) -> list[MirrorOutboxTask]:
        out: list[MirrorOutboxTask] = []
        for task in self.list_all():
            if task.phase == "NEEDS_REVIEW":
                continue
            if task.next_retry_at is None or str(task.next_retry_at) <= str(now_utc):
                out.append(task)
        return out

    def enqueue_reconcile(
        self,
        diary_date: LocalDate,
        diary_sync_seq: int,
        now_utc: UtcTimestamp,
    ) -> None:
        existing = self._rows.get(diary_date)
        if existing is None:
            self._rows[diary_date] = MirrorOutboxTask(
                diary_date=diary_date,
                desired_diary_sync_seq=diary_sync_seq,
                phase="RECONCILE",
                created_at=now_utc,
                updated_at=now_utc,
            )
            return
        self._rows[diary_date] = replace(
            existing,
            desired_diary_sync_seq=max(existing.desired_diary_sync_seq, diary_sync_seq),
            updated_at=now_utc,
            next_retry_at=None,
        )

    def save(self, task: MirrorOutboxTask) -> None:
        self._rows[task.diary_date] = task

    def finish_or_requeue(
        self,
        diary_date: LocalDate,
        *,
        op_id: str | None,
        processed_desired_seq: int,
        now_utc: UtcTimestamp,
    ) -> bool:
        existing = self._rows.get(diary_date)
        if existing is None:
            return False
        if op_id is not None and existing.op_id is not None and existing.op_id != op_id:
            return True
        if existing.desired_diary_sync_seq > processed_desired_seq:
            self._rows[diary_date] = MirrorOutboxTask(
                diary_date=diary_date,
                desired_diary_sync_seq=existing.desired_diary_sync_seq,
                phase="RECONCILE",
                created_at=existing.created_at,
                updated_at=now_utc,
            )
            return True
        self._rows.pop(diary_date, None)
        return False


class FakeFileStore:
    def __init__(self, clock: FakeClock) -> None:
        self._clock = clock
        self._files: dict[LocalDate, tuple[bytes, int]] = {}
        self._staged: dict[tuple[LocalDate, str], tuple[bytes, int]] = {}
        self._backups: dict[str, tuple[bytes, int]] = {}
        self._staged_counter = 0
        self.read_calls = 0

    def _now_ns(self) -> int:
        dt = self._clock.now_utc()
        return int((dt - datetime(1970, 1, 1, tzinfo=UTC)) // timedelta(microseconds=1)) * 1_000

    def put_external(self, diary_date: LocalDate, text: str, dt: datetime) -> None:
        raw = text.encode("utf-8")
        mtime_ns = int((dt - datetime(1970, 1, 1, tzinfo=UTC)) // timedelta(microseconds=1)) * 1_000
        self._files[diary_date] = (raw, mtime_ns)

    def stat(self, diary_date: LocalDate) -> DiskFileStat | None:
        item = self._files.get(diary_date)
        if item is None:
            return None
        raw, mtime_ns = item
        return DiskFileStat(mtime_ns=mtime_ns, file_size=len(raw))

    def read(self, diary_date: LocalDate) -> DiskDiaryFile:
        self.read_calls += 1
        item = self._files.get(diary_date)
        if item is None:
            return DiskDiaryFile(
                exists=False, content_md="", content_hash="", mtime_ns=0, file_size=0, raw_sha256=""
            )
        raw, mtime_ns = item
        text = normalize_diary_content(raw.decode("utf-8-sig"))
        return DiskDiaryFile(
            exists=True,
            content_md=text,
            content_hash=str(sha256_text(text)),
            mtime_ns=mtime_ns,
            file_size=len(raw),
            raw_sha256=str(sha256_bytes(raw)),
        )

    def write_staged_temp(self, diary_date: LocalDate, content_md: str) -> tuple[str, DiskFileStat]:
        self._staged_counter += 1
        staged_name = f".{diary_date}.tmp.{self._staged_counter}"
        raw = normalize_diary_content(content_md).encode("utf-8")
        mtime_ns = self._now_ns()
        self._staged[(diary_date, staged_name)] = (raw, mtime_ns)
        return staged_name, DiskFileStat(mtime_ns=mtime_ns, file_size=len(raw))

    def cleanup_staged_temp(self, diary_date: LocalDate, staged_name: str) -> None:
        self._staged.pop((diary_date, staged_name), None)

    def capture_target_to_backup(self, diary_date: LocalDate, backup_filename: str) -> bool:
        if backup_filename in self._backups:
            raise FileExistsError(backup_filename)
        item = self._files.pop(diary_date, None)
        if item is None:
            return False
        self._backups[backup_filename] = item
        return True

    def publish_staged_no_replace(self, diary_date: LocalDate, staged_name: str) -> DiskFileStat:
        item = self._staged.get((diary_date, staged_name))
        if item is None:
            raise FileNotFoundError(staged_name)
        if diary_date in self._files:
            raise FileExistsError(str(diary_date))
        self._staged.pop((diary_date, staged_name))
        self._files[diary_date] = item
        raw, mtime_ns = item
        return DiskFileStat(mtime_ns=mtime_ns, file_size=len(raw))

    def restore_backup_no_replace(
        self, diary_date: LocalDate, backup_filename: str
    ) -> DiskFileStat:
        item = self._backups.get(backup_filename)
        if item is None:
            raise FileNotFoundError(backup_filename)
        if diary_date in self._files:
            raise FileExistsError(str(diary_date))
        self._backups.pop(backup_filename)
        self._files[diary_date] = item
        raw, mtime_ns = item
        return DiskFileStat(mtime_ns=mtime_ns, file_size=len(raw))

    def read_backup(self, backup_filename: str) -> BackupFileSnapshot:
        item = self._backups.get(backup_filename)
        if item is None:
            return BackupFileSnapshot(exists=False, filename=backup_filename)
        raw, mtime_ns = item
        return BackupFileSnapshot(
            exists=True,
            filename=backup_filename,
            raw_bytes=raw,
            raw_sha256=str(sha256_bytes(raw)),
            mtime_ns=mtime_ns,
            file_size=len(raw),
        )

    def delete_backup(self, backup_filename: str) -> None:
        self._backups.pop(backup_filename, None)

    def list_backups(self) -> list[str]:
        return sorted(self._backups.keys())

    def list_dates(self) -> list[LocalDate]:
        return sorted(self._files.keys())


class _StubMirrorPort:
    """Minimal DiaryMirrorPort stub proving DiaryService has zero coupling to DiaryMirrorService."""

    def __init__(self, action: MirrorAction = "noop") -> None:
        self.action: MirrorAction = action
        self.outcome: MirrorOutcome = MirrorOutcome(status="synced")
        self.enqueued: list[tuple[str, int]] = []
        self.drained: list[str] = []
        self.status_checks: list[str] = []
        self.calls: list[tuple[str, bool]] = []

    def enqueue_reconcile(self, diary_date: str, diary_sync_seq: int) -> None:
        self.enqueued.append((diary_date, diary_sync_seq))

    def drain_date(self, diary_date: str) -> MirrorReconcileResult:
        self.drained.append(diary_date)
        return MirrorReconcileResult(
            action=self.action,
            mutated_sync_data=self.action in {"file_to_db", "external_edit_beats_delete"},
            mirror=self.outcome,
        )

    def get_date_status(self, diary_date: str) -> MirrorOutcome:
        self.status_checks.append(diary_date)
        return self.outcome

    def reconcile_date(self, diary_date: str, *, force: bool = False) -> MirrorAction:
        self.calls.append((diary_date, force))
        return self.action


def _dt_to_ns(dt: datetime) -> int:
    return int((dt - datetime(1970, 1, 1, tzinfo=UTC)) // timedelta(microseconds=1)) * 1_000


def _disk(text: str | None, dt: datetime) -> DiskDiaryFile:
    if text is None:
        return DiskDiaryFile(exists=False, content_md="", content_hash="", mtime_ns=0, file_size=0)
    norm = normalize_diary_content(text)
    raw = norm.encode("utf-8")
    return DiskDiaryFile(
        exists=True,
        content_md=norm,
        content_hash=str(sha256_text(norm)),
        mtime_ns=_dt_to_ns(dt),
        file_size=len(raw),
    )


def _baseline(text: str | None, dt: datetime) -> DiaryMirrorState:
    norm = normalize_diary_content(text) if text is not None else None
    return DiaryMirrorState(
        diary_date=LocalDate("2026-12-08"),
        file_mtime_ns=_dt_to_ns(dt) if norm is not None else 0,
        file_size=len(norm.encode("utf-8")) if norm is not None else 0,
        last_mirrored_hash=str(sha256_text(norm)) if norm is not None else "",
        mirrored_exists=norm is not None,
        last_synced_at=format_utc_us(dt),
    )


def test_decide_mirror_action_covers_all_10_branches_exhaustively() -> None:
    t0 = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
    t1 = t0 + timedelta(minutes=5)
    t2 = t0 + timedelta(minutes=10)
    now = t0 + timedelta(minutes=15)
    actor = InstanceId("win#a")

    base_entry = DiaryEntry.create(
        diary_date="2026-12-08", content_md="v1", now_utc=t0, actor=actor
    )
    edited_entry = base_entry.edit(content_md="v2-db", now_utc=t1, actor=actor)
    deleted_entry = base_entry.soft_delete(now_utc=t1, actor=actor)

    cases: list[tuple[MirrorAction, MirrorAction]] = [
        (
            "noop",
            decide_mirror_action(
                db_entry=base_entry,
                disk_file=_disk("v1", t0),
                mirror_state=_baseline("v1", t0),
                now_utc=now,
            ),
        ),
        (
            "db_to_file",
            decide_mirror_action(
                db_entry=edited_entry,
                disk_file=_disk("v1", t0),
                mirror_state=_baseline("v1", t0),
                now_utc=now,
            ),
        ),
        (
            "db_delete_to_file",
            decide_mirror_action(
                db_entry=deleted_entry,
                disk_file=_disk("v1", t0),
                mirror_state=_baseline("v1", t0),
                now_utc=now,
            ),
        ),
        (
            "file_to_db",
            decide_mirror_action(
                db_entry=base_entry,
                disk_file=_disk("v2-disk", t1),
                mirror_state=_baseline("v1", t0),
                now_utc=now,
            ),
        ),
        (
            "file_delete_to_db",
            decide_mirror_action(
                db_entry=base_entry,
                disk_file=_disk(None, t1),
                mirror_state=_baseline("v1", t0),
                now_utc=now,
            ),
        ),
        (
            "aligned_same_content",
            decide_mirror_action(
                db_entry=edited_entry,
                disk_file=_disk("v2-db", t2),
                mirror_state=_baseline("v1", t0),
                now_utc=now,
            ),
        ),
        (
            "external_edit_beats_delete",
            decide_mirror_action(
                db_entry=deleted_entry,
                disk_file=_disk("v2-disk", t0),
                mirror_state=_baseline("v1", t0),
                now_utc=now,
            ),
        ),
        (
            "db_edit_beats_file_delete",
            decide_mirror_action(
                db_entry=edited_entry,
                disk_file=_disk(None, t2),
                mirror_state=_baseline("v1", t0),
                now_utc=now,
            ),
        ),
        (
            "conflict_file_wins",
            decide_mirror_action(
                db_entry=edited_entry,
                disk_file=_disk("v2-disk", t2),
                mirror_state=_baseline("v1", t0),
                now_utc=now,
            ),
        ),
        (
            "conflict_db_wins",
            decide_mirror_action(
                db_entry=edited_entry,
                disk_file=_disk("v2-disk", t0),
                mirror_state=_baseline("v1", t0),
                now_utc=now,
            ),
        ),
    ]

    seen: set[MirrorAction] = set()
    for expected, actual in cases:
        assert actual == expected
        seen.add(actual)
    assert seen == set(get_args(MirrorAction))


def test_diary_entity_immutability_invariants_and_transitions() -> None:
    t0 = datetime(2026, 12, 8, 12, 0, 0, tzinfo=UTC)
    actor = InstanceId("win#1")
    entry = DiaryEntry.create(
        diary_date="2026-12-08",
        content_md="hello\r\nworld  \t你好",
        now_utc=t0,
        actor=actor,
    )
    assert entry.content_md == "hello\nworld  \t你好"
    assert entry.word_count == 12  # non-whitespace characters only
    assert entry.dot_actor == "win#1"
    assert entry.dot_seq == 1
    assert entry.vv == {"win#1": 1}
    assert entry.logical_tuple()[0] == "2026-12-08"

    # Frozen dataclass and immutable MappingProxyType vv block external corruption
    frozen_attr = "content_md"
    with pytest.raises(FrozenInstanceError):
        setattr(entry, frozen_attr, "tampered")
    with pytest.raises(TypeError):
        cast(dict[str, int], entry.vv)["evil"] = 99

    # Edit with rewound clock -> HLC still strictly advances
    edited = entry.edit(
        content_md="hello\r\nworld",
        now_utc=t0 - timedelta(hours=1),
        actor=actor,
    )
    assert edited.content_md == "hello\nworld"
    assert edited.word_count == 10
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
    assert deleted.soft_delete(now_utc=t0, actor=actor) == deleted

    # Invalid transitions must raise InvalidTransitionError
    with pytest.raises(InvalidTransitionError):
        deleted.absorb_external_conflict_db_wins(actor=actor)

    # Re-creating / editing a soft-deleted diary preserves created_at and clears deleted_at
    revived = deleted.edit(content_md="back again", now_utc=t0 + timedelta(minutes=1), actor=actor)
    assert not revived.is_deleted
    assert revived.created_at == entry.created_at
    assert revived.dot_seq == 4

    # Invalid entity invariants rejected in __post_init__
    with pytest.raises(ValueError, match="canonical LF"):
        DiaryEntry(
            date=LocalDate("2026-12-08"),
            content_md="a\r\nb",
            content_hash=str(sha256_text("a\r\nb")),
            word_count=2,
            dot_actor="win#1",
            dot_seq=1,
            vv={"win#1": 1},
            created_at=format_utc_us(t0),
            updated_at=format_utc_us(t0),
            updated_by=actor,
        )
    with pytest.raises(ValueError, match="tombstone dot"):
        DiaryEntry(
            date=LocalDate("2026-12-08"),
            content_md="",
            content_hash="",
            word_count=0,
            dot_actor="win#1",
            dot_seq=1,
            vv={"win#1": 1},
            created_at=format_utc_us(t0),
            updated_at=format_utc_us(t0),
            updated_by=actor,
            deleted_at=format_utc_us(t0),
        )

    # DiaryConflictCopy validation & deleted-copy resolve guard
    with pytest.raises(ValueError, match=r"YYYY-MM-DD|month must be|Invalid isoformat"):
        DiaryConflictCopy.create(
            diary_date=LocalDate("2026-99-99"),
            content_md="bad",
            source_device=actor,
            source_updated_at=format_utc_us(t0),
        )
    conflict = DiaryConflictCopy.create(
        diary_date=LocalDate("2026-12-08"),
        content_md="draft\r\nline2",
        source_device=actor,
        source_updated_at=format_utc_us(t0),
    )
    assert conflict.content_md == "draft\nline2"
    deleted_conflict = replace(conflict, deleted_at=format_utc_us(t0))
    with pytest.raises(InvalidTransitionError):
        deleted_conflict.resolve(now_utc=t0, actor=actor)
    resolved1 = conflict.resolve(now_utc=t0 + timedelta(seconds=5), actor=actor)
    resolved2 = resolved1.resolve(now_utc=t0 + timedelta(seconds=10), actor=actor)
    assert resolved2 == resolved1


@given(
    lines=st.lists(
        st.text(
            alphabet=st.characters(blacklist_characters="\r\n", blacklist_categories=("Cs",)),
            max_size=20,
        )
    )
)
def test_crlf_and_lf_produce_identical_normalized_content_hash_and_word_count(
    lines: list[str],
) -> None:
    lf_text = "\n".join(lines)
    crlf_text = "\r\n".join(lines)
    cr_text = "\r".join(lines)

    assert normalize_diary_content(crlf_text) == lf_text
    assert normalize_diary_content(cr_text) == lf_text
    assert count_words(crlf_text) == count_words(lf_text)
    assert count_words(lf_text) == sum(not ch.isspace() for ch in lf_text)
    assert sha256_text(normalize_diary_content(crlf_text)) == sha256_text(lf_text)


@given(mtime_ns=st.integers(min_value=-(2**63), max_value=2**63 - 1))
def test_safe_disk_mtime_utc_never_crashes_and_prevents_future_hlc_poisoning(
    mtime_ns: int,
) -> None:
    now = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
    dt = safe_disk_mtime_utc(mtime_ns, now_utc=now)
    assert dt <= now + MAX_EXTERNAL_MTIME_FUTURE_SKEW
    assert dt >= datetime(1970, 1, 1, tzinfo=UTC)
    assert parse_utc_us(format_utc_us(dt)) == dt


def test_diary_service_dip_stub_idempotent_save_and_resurrection_delete() -> None:
    clk = FakeClock()
    actor = InstanceId("win#unit")
    diary_repo = FakeDiaryRepo()
    conflict_repo = FakeConflictRepo()
    uow = FakeUoW()
    stub_mirror = _StubMirrorPort("db_to_file")

    # Works with a tiny 3-line DiaryMirrorPort stub (no DiaryMirrorService wiring needed)
    svc = DiaryService(
        diary_repo=diary_repo,
        conflict_repo=conflict_repo,
        uow=uow,
        clock=clk,
        instance_id=actor,
        mirror_service=stub_mirror,
    )

    first_res = svc.save_diary("2026-12-08", "line1\nline2", expected=ExpectedVersion.absent(actor))
    first = first_res.entry
    assert first.sync_seq == 1
    assert first_res.mirror.status == "synced"
    assert stub_mirror.enqueued == [("2026-12-08", 1)]
    assert stub_mirror.drained == ["2026-12-08"]

    # Identical content (even with CRLF) MUST be strictly idempotent:
    # zero vv/updated_at/sync_seq bump AND zero enqueue/drain call; returns persisted mirror status.
    stub_mirror.outcome = MirrorOutcome(
        status="pending_retry", error_code="MIRROR_IO_ERROR", error="locked"
    )
    clk.advance(30)
    second_res = svc.save_diary(
        "2026-12-08",
        "line1\r\nline2",
        expected=ExpectedVersion.active(actor, first.sync_seq),
    )
    second = second_res.entry
    assert second == first
    assert second.vv == first.vv
    assert second.updated_at == first.updated_at
    assert second.sync_seq == first.sync_seq
    assert second_res.mirror.status == "pending_retry"
    assert stub_mirror.enqueued == [("2026-12-08", 1)]
    assert stub_mirror.drained == ["2026-12-08"]
    assert stub_mirror.status_checks == ["2026-12-08"]

    # Delete returns deleted=False when mirror reports external_edit_beats_delete resurrection
    stub_mirror.action = "external_edit_beats_delete"
    stub_mirror.outcome = MirrorOutcome(status="synced")
    clk.advance(10)
    del_res = svc.delete_diary("2026-12-08", expected=ExpectedVersion.active(actor, first.sync_seq))
    assert del_res.deleted is False
    assert del_res.instance_id == actor
    assert del_res.mirror.status == "synced"

    # Unpaired UTF-16 surrogate rejected cleanly as ValidationError (not raw UnicodeEncodeError)
    with pytest.raises(ValidationError, match="valid UTF-8"):
        svc.save_diary(
            "2026-12-08",
            "bad-\ud800-char",
            expected=svc.get_diary_snapshot("2026-12-08").to_expected_version(),
        )


def test_diary_service_occ_full_lifecycle_and_side_effect_invariants() -> None:
    clk = FakeClock()
    actor = InstanceId("win#unit")
    other_inst = InstanceId("win#reinstalled")
    diary_repo = FakeDiaryRepo()
    conflict_repo = FakeConflictRepo()
    uow = FakeUoW()
    stub_mirror = _StubMirrorPort("db_to_file")

    svc = DiaryService(
        diary_repo=diary_repo,
        conflict_repo=conflict_repo,
        uow=uow,
        clock=clk,
        instance_id=actor,
        mirror_service=stub_mirror,
    )

    # 1. Absent snapshot & wrong instance rejection even on absent(0)
    snap0 = svc.get_diary_snapshot("2026-12-14")
    assert (snap0.resource_state, snap0.sync_seq, snap0.entry, snap0.deleted_at) == (
        "absent",
        0,
        None,
        None,
    )
    with pytest.raises(StaleVersionError) as inst_abs:
        svc.save_diary("2026-12-14", "v1", expected=ExpectedVersion.absent(other_inst))
    assert inst_abs.value.code == "INSTANCE_MISMATCH"
    assert stub_mirror.enqueued == []
    assert stub_mirror.drained == []
    assert diary_repo.get(LocalDate("2026-12-14")) is None

    # 2. Matched delete on absent(0) is a zero-side-effect no-op
    noop_del = svc.delete_diary("2026-12-14", expected=ExpectedVersion.absent(actor))
    assert (noop_del.deleted, noop_del.resource_state, noop_del.sync_seq) == (False, "absent", 0)
    assert stub_mirror.enqueued == []
    assert stub_mirror.drained == []

    # 3. Create succeeds from absent(0)
    v1 = svc.save_diary("2026-12-14", "v1", expected=ExpectedVersion.absent(actor)).entry
    assert v1.sync_seq == 1
    assert len(stub_mirror.drained) == 1

    # 4. Creating again with absent(0) fails with 409 STALE_VERSION carrying in-tx v1
    with pytest.raises(StaleVersionError) as dup_create:
        svc.save_diary("2026-12-14", "v1", expected=ExpectedVersion.absent(actor))
    assert dup_create.value.code == "STALE_VERSION"
    assert dup_create.value.actual.state == "active"
    assert dup_create.value.actual.sync_seq == 1
    assert dup_create.value.actual.latest == v1
    assert len(stub_mirror.drained) == 1

    # 5. Update to v2, then verify stale same-content retries ALL raise 409 without side effects
    clk.advance(10)
    v2 = svc.save_diary(
        "2026-12-14", "v2", expected=ExpectedVersion.active(actor, v1.sync_seq)
    ).entry
    assert v2.sync_seq == 2
    assert len(stub_mirror.drained) == 2

    # 5a. Post-save lost-response retry with old baseline and same text "v2" -> 409
    with pytest.raises(StaleVersionError) as retry_err:
        svc.save_diary("2026-12-14", "v2", expected=ExpectedVersion.active(actor, v1.sync_seq))
    assert retry_err.value.code == "STALE_VERSION"
    assert retry_err.value.actual.latest == v2
    assert len(stub_mirror.drained) == 2

    # 5b. A -> B -> A revert, then stale v1 baseline submits "v1" -> 409
    clk.advance(10)
    v3_back = svc.save_diary(
        "2026-12-14", "v1", expected=ExpectedVersion.active(actor, v2.sync_seq)
    ).entry
    assert v3_back.sync_seq == 3
    with pytest.raises(StaleVersionError) as aba_err:
        svc.save_diary("2026-12-14", "v1", expected=ExpectedVersion.active(actor, v1.sync_seq))
    assert aba_err.value.code == "STALE_VERSION"
    assert aba_err.value.actual.sync_seq == 3

    # 5c. Wrong instance even with matching state, seq, and identical content -> INSTANCE_MISMATCH
    with pytest.raises(StaleVersionError) as wrong_inst_err:
        svc.save_diary(
            "2026-12-14", "v1", expected=ExpectedVersion.active(other_inst, v3_back.sync_seq)
        )
    assert wrong_inst_err.value.code == "INSTANCE_MISMATCH"
    assert len(stub_mirror.drained) == 3

    # 6. Stale delete rejected; matched delete transitions to deleted(4)
    with pytest.raises(StaleVersionError) as stale_del:
        svc.delete_diary("2026-12-14", expected=ExpectedVersion.active(actor, v1.sync_seq))
    assert stale_del.value.actual.latest == v3_back
    assert len(stub_mirror.drained) == 3

    clk.advance(10)
    del_ok = svc.delete_diary(
        "2026-12-14", expected=ExpectedVersion.active(actor, v3_back.sync_seq)
    )
    assert del_ok.deleted is True
    assert del_ok.resource_state == "deleted"
    assert del_ok.sync_seq == 4
    assert del_ok.deleted_at is not None
    assert len(stub_mirror.drained) == 4

    # 7. Delete on active(3) when actually deleted(4) -> 409; matched delete on deleted(4) -> no-op
    with pytest.raises(StaleVersionError) as del_stale_state:
        svc.delete_diary("2026-12-14", expected=ExpectedVersion.active(actor, v3_back.sync_seq))
    assert del_stale_state.value.actual.state == "deleted"
    assert del_stale_state.value.actual.sync_seq == 4

    del_noop = svc.delete_diary("2026-12-14", expected=ExpectedVersion.deleted(actor, 4))
    assert del_noop.deleted is False
    assert del_noop.resource_state == "deleted"
    assert del_noop.sync_seq == 4
    assert len(stub_mirror.drained) == 4

    # 8. Recreate distinguishes absent(0) vs deleted(4) and preserves tombstone DVV
    with pytest.raises(StaleVersionError) as abs_on_tomb:
        svc.save_diary("2026-12-14", "reborn", expected=ExpectedVersion.absent(actor))
    assert abs_on_tomb.value.actual.state == "deleted"
    assert abs_on_tomb.value.actual.sync_seq == 4

    clk.advance(10)
    reborn = svc.save_diary(
        "2026-12-14", "reborn", expected=ExpectedVersion.deleted(actor, 4)
    ).entry
    assert reborn.sync_seq == 5
    assert reborn.content_md == "reborn"
    assert reborn.created_at == v1.created_at
    assert reborn.vv[str(actor)] > v3_back.vv[str(actor)]


def test_diary_service_pure_in_memory_crud_and_mirror_orchestration() -> None:
    clk = FakeClock()
    actor = InstanceId("win#unit")
    diary_repo = FakeDiaryRepo()
    conflict_repo = FakeConflictRepo()
    mirror_state_repo = FakeMirrorStateRepo()
    outbox_repo = FakeMirrorOutboxRepo()
    file_store = FakeFileStore(clk)
    uow = FakeUoW()

    mirror = DiaryMirrorService(
        diary_repo=diary_repo,
        conflict_repo=conflict_repo,
        mirror_state_repo=mirror_state_repo,
        outbox_repo=outbox_repo,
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

    saved = svc.save_diary("2026-12-08", "first note", expected=ExpectedVersion.absent(actor)).entry
    assert saved.content_md == "first note"
    assert file_store.read(LocalDate("2026-12-08")).content_md == "first note"

    # Fast-path reconcile must skip reading disk bytes entirely
    reads_before = file_store.read_calls
    assert mirror.reconcile_date("2026-12-08") == "noop"
    assert file_store.read_calls == reads_before

    # force=True bypasses fast-path and reads disk bytes
    assert mirror.reconcile_date("2026-12-08", force=True) == "noop"
    assert file_store.read_calls == reads_before + 1

    # Concurrent external edit (older) + App save (newer) preserves external text as conflict copy
    old_ext_time = clk.now_utc() + timedelta(seconds=10)
    file_store.put_external(LocalDate("2026-12-08"), "external draft", old_ext_time)
    clk.advance(60)
    after_save = svc.save_diary(
        "2026-12-08",
        "app draft newer",
        expected=ExpectedVersion.active(actor, saved.sync_seq),
    ).entry
    assert after_save.content_md == "app draft newer"

    conflicts = svc.list_conflicts(diary_date="2026-12-08", unresolved_only=True)
    assert len(conflicts) == 1
    assert conflicts[0].content_md == "external draft"
    assert conflicts[0].source_device == EXTERNAL_MD_SOURCE

    resolved = svc.resolve_conflict(conflicts[0].id)
    assert resolved.is_resolved
    # Second resolve_conflict is idempotent
    assert svc.resolve_conflict(conflicts[0].id) == resolved
    assert svc.list_conflicts(diary_date="2026-12-08", unresolved_only=True) == []

    # Invalid inputs & NotFound errors
    with pytest.raises(ValidationError):
        svc.get_diary("2026-13-40")
    with pytest.raises(ValidationError):
        mirror.reconcile_date("not-a-date")
    with pytest.raises(ValidationError):
        svc.list_diaries(start_date="2026-12-10", end_date="2026-12-01")
    with pytest.raises(NotFoundError):
        svc.resolve_conflict("cf-does-not-exist")

    # Delete removes disk file and hides from get/list
    clk.advance(10)
    del_res = svc.delete_diary(
        "2026-12-08",
        expected=ExpectedVersion.active(actor, after_save.sync_seq),
    )
    assert del_res.deleted is True
    assert del_res.resource_state == "deleted"
    del_again = svc.delete_diary(
        "2026-12-08",
        expected=ExpectedVersion.deleted(actor, del_res.sync_seq),
    )
    assert del_again.deleted is False
    assert svc.get_diary("2026-12-08") is None
    assert file_store.stat(LocalDate("2026-12-08")) is None

    # Re-creating a soft-deleted diary works cleanly when bound to tombstone baseline
    clk.advance(10)
    recreated = svc.save_diary(
        "2026-12-08",
        "brand new chapter",
        expected=ExpectedVersion.deleted(actor, del_res.sync_seq),
    ).entry
    assert not recreated.is_deleted
    assert recreated.content_md == "brand new chapter"
    assert recreated.created_at == saved.created_at
