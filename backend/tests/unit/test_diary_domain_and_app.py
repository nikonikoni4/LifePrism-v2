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
    DiaryConflictCopy,
    DiaryEntry,
    DiaryMirrorState,
    DiskDiaryFile,
    DiskFileStat,
    MirrorAction,
    count_words,
    decide_mirror_action,
    normalize_diary_content,
    safe_disk_mtime_utc,
)
from lifeprism.shared import (
    InstanceId,
    InvalidTransitionError,
    LocalDate,
    NotFoundError,
    ValidationError,
    format_utc_us,
    parse_utc_us,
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


class FakeFileStore:
    def __init__(self, clock: FakeClock) -> None:
        self._clock = clock
        self._files: dict[LocalDate, tuple[bytes, int]] = {}
        self.read_calls = 0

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
                exists=False, content_md="", content_hash="", mtime_ns=0, file_size=0
            )
        raw, mtime_ns = item
        text = normalize_diary_content(raw.decode("utf-8-sig"))
        return DiskDiaryFile(
            exists=True,
            content_md=text,
            content_hash=str(sha256_text(text)),
            mtime_ns=mtime_ns,
            file_size=len(raw),
        )

    def write_atomic(self, diary_date: LocalDate, content_md: str) -> DiskFileStat:
        raw = normalize_diary_content(content_md).encode("utf-8")
        dt = self._clock.now_utc()
        mtime_ns = int((dt - datetime(1970, 1, 1, tzinfo=UTC)) // timedelta(microseconds=1)) * 1_000
        self._files[diary_date] = (raw, mtime_ns)
        return DiskFileStat(mtime_ns=mtime_ns, file_size=len(raw))

    def remove_if_exists(self, diary_date: LocalDate) -> None:
        self._files.pop(diary_date, None)

    def list_dates(self) -> list[LocalDate]:
        return sorted(self._files.keys())


class _StubMirrorPort:
    """Minimal DiaryMirrorPort stub proving DiaryService has zero coupling to DiaryMirrorService."""

    def __init__(self, action: MirrorAction = "noop") -> None:
        self.action: MirrorAction = action
        self.calls: list[tuple[str, bool]] = []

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

    first = svc.save_diary("2026-12-08", "line1\nline2")
    assert first.sync_seq == 1
    assert stub_mirror.calls == [("2026-12-08", False)]

    # Identical content (even with CRLF) MUST be idempotent: zero vv/updated_at/sync_seq bump
    clk.advance(30)
    second = svc.save_diary("2026-12-08", "line1\r\nline2")
    assert second == first
    assert second.vv == first.vv
    assert second.updated_at == first.updated_at
    assert second.sync_seq == first.sync_seq

    # Delete returns False when mirror reports external_edit_beats_delete resurrection
    stub_mirror.action = "external_edit_beats_delete"
    clk.advance(10)
    assert svc.delete_diary("2026-12-08") is False

    # Unpaired UTF-16 surrogate rejected cleanly as ValidationError (not raw UnicodeEncodeError)
    with pytest.raises(ValidationError, match="valid UTF-8"):
        svc.save_diary("2026-12-08", "bad-\ud800-char")


def test_diary_service_pure_in_memory_crud_and_mirror_orchestration() -> None:
    clk = FakeClock()
    actor = InstanceId("win#unit")
    diary_repo = FakeDiaryRepo()
    conflict_repo = FakeConflictRepo()
    mirror_state_repo = FakeMirrorStateRepo()
    file_store = FakeFileStore(clk)
    uow = FakeUoW()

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

    # force=True bypasses fast-path and reads disk bytes
    assert mirror.reconcile_date("2026-12-08", force=True) == "noop"
    assert file_store.read_calls == reads_before + 1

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
    assert svc.delete_diary("2026-12-08") is True
    assert svc.delete_diary("2026-12-08") is False
    assert svc.get_diary("2026-12-08") is None
    assert file_store.stat(LocalDate("2026-12-08")) is None

    # Re-creating a soft-deleted diary works cleanly
    clk.advance(10)
    recreated = svc.save_diary("2026-12-08", "brand new chapter")
    assert not recreated.is_deleted
    assert recreated.content_md == "brand new chapter"
    assert recreated.created_at == saved.created_at
