from __future__ import annotations

from collections.abc import Generator, Sequence
from contextlib import contextmanager
from dataclasses import FrozenInstanceError, replace
from datetime import UTC, datetime, timedelta
from typing import cast

import pytest
from hypothesis import given
from hypothesis import strategies as st

from lifeprism.contexts.diary.domain import (
    DiaryEntry,
    count_words,
    deterministic_conflict_id,
)
from lifeprism.contexts.media.application import MediaService
from lifeprism.contexts.media.domain import MediaAttachment, MediaKind, normalize_ext
from lifeprism.contexts.sync.domain import (
    DiaryConflictSyncRecord,
    DiarySyncRecord,
    MediaSyncRecord,
    SyncChangesBatch,
    merge_conflict_copy,
    merge_diary,
    merge_media,
    sync_conflict_id,
)
from lifeprism.shared import (
    ConflictError,
    DataIntegrityError,
    InstanceId,
    InvalidTransitionError,
    LocalDate,
    NotFoundError,
    Sha256Hex,
    ValidationError,
    format_utc_us,
    sha256_bytes,
    sha256_text,
    validate_sha256,
    vv_inc,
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


class FakeMediaRepo:
    def __init__(self) -> None:
        self._rows: dict[str, MediaAttachment] = {}
        self._seq = 0

    def get(self, attachment_id: str) -> MediaAttachment | None:
        return self._rows.get(attachment_id)

    def list_by_owner(
        self,
        owner_type: str,
        owner_id: str,
        *,
        include_deleted: bool = False,
    ) -> list[MediaAttachment]:
        rows = [
            m
            for m in self._rows.values()
            if m.owner_type == owner_type
            and m.owner_id == owner_id
            and (include_deleted or not m.is_deleted)
        ]
        return sorted(rows, key=lambda m: (m.sort_order, str(m.created_at), m.id))

    def active_blob_hashes(self) -> list[Sha256Hex]:
        return sorted({m.sha256 for m in self._rows.values() if not m.is_deleted})

    def save(self, attachment: MediaAttachment) -> MediaAttachment:
        self._seq += 1
        saved = replace(attachment, sync_seq=self._seq)
        self._rows[saved.id] = saved
        return saved


class _FakeBlobStore:
    def __init__(self) -> None:
        self.blobs: dict[Sha256Hex, bytes] = {}

    def has(self, sha256: Sha256Hex) -> bool:
        return validate_sha256(str(sha256)) in self.blobs

    def get(self, sha256: Sha256Hex, *, verify: bool = True) -> bytes | None:
        checked = validate_sha256(str(sha256))
        data = self.blobs.get(checked)
        if data is not None and verify and sha256_bytes(data) != checked:
            raise DataIntegrityError("Corrupted fake blob")
        return data

    def put(self, data: bytes, *, expected_sha256: Sha256Hex | None = None) -> Sha256Hex:
        actual = sha256_bytes(data)
        if expected_sha256 is not None and actual != validate_sha256(str(expected_sha256)):
            raise DataIntegrityError("Fake blob hash mismatch")
        self.blobs.setdefault(actual, data)
        return actual

    def missing_from(self, sha256_list: Sequence[Sha256Hex]) -> list[Sha256Hex]:
        unique = sorted({validate_sha256(str(s)) for s in sha256_list})
        return [s for s in unique if s not in self.blobs]


def _mk_diary_rec(
    *,
    date: str = "2026-12-08",
    text: str = "hello",
    dot_actor: str = "win#1",
    dot_seq: int = 1,
    vv: dict[str, int] | None = None,
    ts_sec: int = 0,
    updated_by: str = "win#1",
    deleted: bool = False,
    created_sec: int = 0,
) -> DiarySyncRecord:
    base = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
    ts = format_utc_us(base + timedelta(seconds=ts_sec))
    created = format_utc_us(base + timedelta(seconds=created_sec))
    actual_vv = vv if vv is not None else {dot_actor: dot_seq}
    if deleted:
        return DiarySyncRecord(
            date=LocalDate(date),
            content_md="",
            content_hash="",
            word_count=0,
            dot_actor="",
            dot_seq=0,
            vv=actual_vv,
            created_at=created,
            updated_at=ts,
            updated_by=InstanceId(updated_by),
            deleted_at=ts,
        )
    return DiarySyncRecord(
        date=LocalDate(date),
        content_md=text,
        content_hash=str(sha256_text(text)),
        word_count=count_words(text),
        dot_actor=dot_actor,
        dot_seq=dot_seq,
        vv=actual_vv,
        created_at=created,
        updated_at=ts,
        updated_by=InstanceId(updated_by),
        deleted_at=None,
    )


def _mk_media_rec(
    *,
    mid: str = "med-1",
    payload: bytes = b"img",
    ts_sec: int = 0,
    updated_by: str = "win#1",
    deleted: bool = False,
    transcript: str | None = None,
    sort_order: int = 0,
    created_sec: int = 0,
) -> MediaSyncRecord:
    base = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
    ts = format_utc_us(base + timedelta(seconds=ts_sec))
    created = format_utc_us(base + timedelta(seconds=created_sec))
    return MediaSyncRecord(
        id=mid,
        owner_type="diary",
        owner_id="2026-12-08",
        sha256=sha256_bytes(payload),
        media_kind="image",
        ext="jpg",
        mime_type="image/jpeg",
        size_bytes=len(payload),
        sort_order=sort_order,
        transcript_text=transcript,
        created_at=created,
        updated_at=ts,
        updated_by=InstanceId(updated_by),
        deleted_at=ts if deleted else None,
    )


def test_media_entity_immutability_validation_and_service_guards() -> None:
    clk = _FakeClock()
    actor = InstanceId("win#1")
    repo = FakeMediaRepo()
    blobs = _FakeBlobStore()
    svc = MediaService(
        media_repo=repo,
        blob_store=blobs,
        uow=_FakeUoW(),
        clock=clk,
        instance_id=actor,
    )

    assert normalize_ext(" .JPG ") == "jpg"
    for bad_ext in ("", "..", "tar.gz", "jpg/../../x", "a" * 17):
        with pytest.raises(ValueError, match="alphanumeric"):
            normalize_ext(bad_ext)

    # Validation failure MUST NOT leak orphan blob bytes onto disk
    with pytest.raises(ValidationError):
        svc.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-08",
            data=b"never-stored",
            media_kind="image",
            ext="../bad",
            mime_type="image/jpeg",
        )
    assert blobs.blobs == {}

    with pytest.raises(ValidationError):
        svc.attach_bytes(
            owner_type=" ",
            owner_id="2026-12-08",
            data=b"never-stored-2",
            media_kind=cast(MediaKind, "image"),
            ext="png",
            mime_type="image/png",
        )
    assert blobs.blobs == {}

    # Valid attach writes blob + metadata
    m1 = svc.attach_bytes(
        owner_type="diary",
        owner_id="2026-12-08",
        data=b"photo-bytes",
        media_kind="image",
        ext=".PNG",
        mime_type="image/png",
        attachment_id="med-fixed-1",
    )
    assert m1.ext == "png"
    assert m1.size_bytes == len(b"photo-bytes")
    assert svc.read_blob(m1.sha256) == b"photo-bytes"

    frozen_attr = "ext"
    with pytest.raises(FrozenInstanceError):
        setattr(m1, frozen_attr, "gif")

    # Duplicate explicit attachment_id raises ConflictError (prevents HLC regression)
    with pytest.raises(ConflictError):
        svc.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-08",
            data=b"other",
            media_kind="image",
            ext="png",
            mime_type="image/png",
            attachment_id="med-fixed-1",
        )

    # update_transcript is monotonic even with rewound clock, and idempotent when unchanged
    clk.rewind(60)
    m2 = svc.update_transcript(m1.id, "hello voice")
    assert m2.updated_at > m1.updated_at
    assert m2.sync_seq > m1.sync_seq
    m2_again = svc.update_transcript(m1.id, "hello voice")
    assert m2_again == m2

    # Soft delete preserves shared content-addressed blob and rejects further transitions
    clk.rewind(120)
    assert svc.delete_attachment(m1.id) is True
    assert svc.delete_attachment(m1.id) is False
    assert svc.get_attachment(m1.id) is None
    assert blobs.has(m1.sha256)  # Shared blob untouched!

    deleted_row = repo.get(m1.id)
    assert deleted_row is not None
    assert deleted_row.updated_at > m2.updated_at
    with pytest.raises(InvalidTransitionError):
        deleted_row.update_transcript(
            transcript_text="nope",
            now_utc=clk.now_utc(),
            actor=actor,
        )
    with pytest.raises(InvalidTransitionError):
        deleted_row.update_sort_order(sort_order=5, now_utc=clk.now_utc(), actor=actor)
    with pytest.raises(NotFoundError):
        svc.update_transcript(m1.id, "nope")


def test_cross_context_contract_parity_without_src_cross_imports() -> None:
    """Guarantee diary/media entities and sync DTOs share identical IDs & logical tuples."""
    t0 = datetime(2026, 12, 8, 12, 0, 0, tzinfo=UTC)
    actor = InstanceId("win#parity")
    ts = format_utc_us(t0)

    d_entry = DiaryEntry.create(
        diary_date="2026-12-08",
        content_md="你好\nWorld 123",
        now_utc=t0,
        actor=actor,
    )
    d_sync = DiarySyncRecord(
        date=d_entry.date,
        content_md=d_entry.content_md,
        content_hash=d_entry.content_hash,
        word_count=d_entry.word_count,
        dot_actor=d_entry.dot_actor,
        dot_seq=d_entry.dot_seq,
        vv=d_entry.vv,
        created_at=d_entry.created_at,
        updated_at=d_entry.updated_at,
        updated_by=d_entry.updated_by,
        deleted_at=d_entry.deleted_at,
    )
    assert d_entry.logical_tuple() == d_sync.logical_tuple()
    assert deterministic_conflict_id(
        diary_date=d_entry.date,
        content_hash=d_entry.content_hash,
        source_device=str(actor),
        source_updated_at=ts,
    ) == sync_conflict_id(
        diary_date=d_entry.date,
        content_hash=d_entry.content_hash,
        source_device=str(actor),
        source_updated_at=ts,
    )

    m_entity = MediaAttachment.create(
        owner_type="diary",
        owner_id="2026-12-08",
        sha256=sha256_bytes(b"abc"),
        media_kind="audio",
        ext="m4a",
        mime_type="audio/mp4",
        size_bytes=3,
        now_utc=t0,
        actor=actor,
        transcript_text="test",
    )
    m_sync = MediaSyncRecord(
        id=m_entity.id,
        owner_type=m_entity.owner_type,
        owner_id=m_entity.owner_id,
        sha256=m_entity.sha256,
        media_kind=m_entity.media_kind,
        ext=m_entity.ext,
        mime_type=m_entity.mime_type,
        size_bytes=m_entity.size_bytes,
        sort_order=m_entity.sort_order,
        transcript_text=m_entity.transcript_text,
        created_at=m_entity.created_at,
        updated_at=m_entity.updated_at,
        updated_by=m_entity.updated_by,
        deleted_at=m_entity.deleted_at,
    )
    assert m_entity.logical_tuple() == m_sync.logical_tuple()


def test_sync_record_boundary_validation_rejects_malformed_peer_payloads() -> None:
    ts = format_utc_us(datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC))
    actor = InstanceId("ios#bad")

    # Raw CRLF rejected
    with pytest.raises(ValueError, match="canonical LF"):
        DiarySyncRecord(
            date=LocalDate("2026-12-08"),
            content_md="a\r\nb",
            content_hash=str(sha256_text("a\r\nb")),
            word_count=2,
            dot_actor="ios#bad",
            dot_seq=1,
            vv={"ios#bad": 1},
            created_at=ts,
            updated_at=ts,
            updated_by=actor,
        )

    # Unobserved dot rejected
    with pytest.raises(ValueError, match="observe its own dot"):
        DiarySyncRecord(
            date=LocalDate("2026-12-08"),
            content_md="ok",
            content_hash=str(sha256_text("ok")),
            word_count=2,
            dot_actor="ios#bad",
            dot_seq=2,
            vv={"ios#bad": 1},
            created_at=ts,
            updated_at=ts,
            updated_by=actor,
        )

    # Bool max_seq rejected
    with pytest.raises(ValueError, match="non-negative int"):
        SyncChangesBatch(from_instance_id=actor, max_seq=cast(int, True))


def test_quint_counterexample_regressions_in_pure_merge() -> None:
    peer_ios = InstanceId("ios#1")
    peer_ipad = InstanceId("ipad#1")
    peer_win = InstanceId("win#1")

    # 1. Quint seed=0x99486675a300b6ba: same-tick concurrent LWW media delete vs edit
    # -> DELETE MUST WIN symmetrically in both merge directions!
    active = _mk_media_rec(ts_sec=100, updated_by="zzz#device", deleted=False, transcript="edit")
    deleted = _mk_media_rec(ts_sec=100, updated_by="aaa#device", deleted=True, transcript="old")
    ab, ab_changed = merge_media(active, deleted, peer_ios)
    ba, ba_changed = merge_media(deleted, active, peer_win)
    assert ab.is_deleted
    assert ab_changed
    assert ba.is_deleted
    assert not ba_changed
    assert ab.logical_tuple() == ba.logical_tuple()

    # 2. Quint seed=0xede676efe7221659: 3-node DVV merge MUST NOT create ghost conflict
    # iPad writes C1 dot=(ipad#1, 1); Win pulls C1 & edits to C2 dot=(win#1, 1), vv={win:1, ipad:1}.
    # iOS writes C3 offline dot=(ios#1, 1). iPad merges C1 & C3 -> C1 wins with vv={ipad:1, ios:1}
    # while keeping dot=(ipad#1, 1)! Now Win merges with iPad: C1's dot IS ALREADY SEEN by Win!
    win_c2 = _mk_diary_rec(
        text="C2-supersedes-C1",
        dot_actor="win#1",
        dot_seq=1,
        vv={"win#1": 1, "ipad#1": 1},
        ts_sec=20,
        updated_by="win#1",
    )
    ipad_c1_merged = _mk_diary_rec(
        text="C1-old-draft",
        dot_actor="ipad#1",
        dot_seq=1,
        vv={"ipad#1": 1, "ios#1": 1},
        ts_sec=50,  # Even with newer timestamp, C1's dot is causally superseded by C2!
        updated_by="ipad#1",
    )
    out_win = merge_diary(win_c2, ipad_c1_merged, peer_ipad)
    out_ipad = merge_diary(ipad_c1_merged, win_c2, peer_win)
    assert out_win.conflict_copy is None  # NO ghost conflict copy!
    assert out_ipad.conflict_copy is None
    assert out_win.row.content_md == "C2-supersedes-C1"
    assert out_ipad.row.content_md == "C2-supersedes-C1"
    assert out_win.row.vv == {"win#1": 1, "ipad#1": 1, "ios#1": 1}
    assert out_win.row.logical_tuple() == out_ipad.row.logical_tuple()

    # 3. Quint seed=0xe27d8e48ac115413: 3-node diamond soft-delete with identical VV
    del_a = _mk_diary_rec(vv={"win#1": 1, "ios#1": 1}, ts_sec=10, updated_by="win#1", deleted=True)
    del_b = _mk_diary_rec(vv={"win#1": 1, "ios#1": 1}, ts_sec=15, updated_by="ios#1", deleted=True)
    da = merge_diary(del_a, del_b, peer_ios)
    db = merge_diary(del_b, del_a, peer_win)
    assert da.row.is_deleted
    assert db.row.is_deleted
    assert da.row.dot_actor == ""
    assert da.row.dot_seq == 0
    assert da.row.logical_tuple() == db.row.logical_tuple()

    # 4. Incomparable concurrent edit vs delete: unseen edit survives; seen edit stays deleted
    unseen_edit = _mk_diary_rec(
        text="keep-me", dot_actor="ios#1", dot_seq=1, vv={"ios#1": 1}, ts_sec=5, updated_by="ios#1"
    )
    win_del = _mk_diary_rec(vv={"win#1": 1}, ts_sec=99, updated_by="win#1", deleted=True)
    assert merge_diary(win_del, unseen_edit, peer_ios).row.content_md == "keep-me"
    assert merge_diary(unseen_edit, win_del, peer_win).row.content_md == "keep-me"

    seen_edit = _mk_diary_rec(
        text="already-seen",
        dot_actor="ipad#1",
        dot_seq=1,
        vv={"ipad#1": 1, "ios#1": 1},
        ts_sec=99,
        updated_by="ipad#1",
    )
    win_del_after_ipad = _mk_diary_rec(
        vv={"ipad#1": 1, "win#1": 1}, ts_sec=10, updated_by="win#1", deleted=True
    )
    assert merge_diary(win_del_after_ipad, seen_edit, peer_ios).row.is_deleted
    assert merge_diary(seen_edit, win_del_after_ipad, peer_win).row.is_deleted

    # 5. True concurrent edit produces symmetric winner + identical deterministic conflict ID
    w_edit = _mk_diary_rec(
        text="win-text",
        dot_actor="win#1",
        dot_seq=1,
        vv={"win#1": 1},
        ts_sec=30,
        updated_by="win#1",
    )
    i_edit = _mk_diary_rec(
        text="ios-text",
        dot_actor="ios#1",
        dot_seq=1,
        vv={"ios#1": 1},
        ts_sec=20,
        updated_by="ios#1",
    )
    mw = merge_diary(w_edit, i_edit, peer_ios)
    mi = merge_diary(i_edit, w_edit, peer_win)
    assert mw.row.logical_tuple() == mi.row.logical_tuple()
    assert mw.row.content_md == "win-text"
    assert mw.conflict_copy is not None
    assert mi.conflict_copy is not None
    assert mw.conflict_copy.id == mi.conflict_copy.id
    assert mw.conflict_copy.content_md == "ios-text"


_ACTORS = st.sampled_from(["win#1", "ios#1", "ipad#1"])


@st.composite
def _media_rec_strategy(draw: st.DrawFn) -> MediaSyncRecord:
    return _mk_media_rec(
        mid="med-shared",
        payload=draw(st.sampled_from([b"a", b"b", b"c"])),
        ts_sec=draw(st.integers(min_value=0, max_value=5)),
        updated_by=draw(_ACTORS),
        deleted=draw(st.booleans()),
        transcript=draw(st.one_of(st.none(), st.sampled_from(["t1", "t2"]))),
        sort_order=draw(st.integers(min_value=0, max_value=3)),
        created_sec=draw(st.integers(min_value=0, max_value=2)),
    )


@st.composite
def _conflict_rec_strategy(draw: st.DrawFn) -> DiaryConflictSyncRecord:
    base = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
    src_ts = format_utc_us(base)
    upd_ts = format_utc_us(base + timedelta(seconds=draw(st.integers(min_value=0, max_value=5))))
    resolved = (
        format_utc_us(base + timedelta(seconds=draw(st.integers(min_value=0, max_value=5))))
        if draw(st.booleans())
        else None
    )
    deleted = (
        format_utc_us(base + timedelta(seconds=draw(st.integers(min_value=0, max_value=5))))
        if draw(st.booleans())
        else None
    )
    return DiaryConflictSyncRecord(
        id="cf-fixed123456789012345678",
        diary_date=LocalDate("2026-12-08"),
        content_md="loser text",
        content_hash=str(sha256_text("loser text")),
        source_device=InstanceId("ios#1"),
        source_updated_at=src_ts,
        resolved_at=resolved,
        created_at=src_ts,
        updated_at=upd_ts,
        updated_by=InstanceId(draw(_ACTORS)),
        deleted_at=deleted,
    )


@st.composite
def _diary_rec_strategy(draw: st.DrawFn) -> DiarySyncRecord:
    deleted = draw(st.booleans())
    raw_vv = draw(st.dictionaries(_ACTORS, st.integers(min_value=1, max_value=4), min_size=1))
    actor = draw(_ACTORS)
    ts_sec = draw(st.integers(min_value=0, max_value=5))
    if deleted:
        return _mk_diary_rec(vv=raw_vv, ts_sec=ts_sec, updated_by=actor, deleted=True)
    dot_actor = draw(st.sampled_from(sorted(raw_vv.keys())))
    dot_seq = draw(st.integers(min_value=1, max_value=raw_vv[dot_actor]))
    vv_norm = dict(raw_vv)
    if dot_actor not in vv_norm:
        vv_norm = vv_inc(vv_norm, dot_actor)
    return _mk_diary_rec(
        text=draw(st.sampled_from(["", "alpha", "beta", "gamma"])),
        dot_actor=dot_actor,
        dot_seq=dot_seq,
        vv=vv_norm,
        ts_sec=ts_sec,
        updated_by=actor,
        deleted=False,
    )


@given(a=_media_rec_strategy(), b=_media_rec_strategy(), c=_media_rec_strategy())
def test_merge_media_is_commutative_associative_and_idempotent(
    a: MediaSyncRecord,
    b: MediaSyncRecord,
    c: MediaSyncRecord,
) -> None:
    p = InstanceId("peer#x")
    # Idempotency
    aa, changed = merge_media(a, a, p)
    assert not changed
    assert aa.logical_tuple() == a.logical_tuple()
    # Commutativity
    ab, _ = merge_media(a, b, p)
    ba, _ = merge_media(b, a, p)
    assert ab.logical_tuple() == ba.logical_tuple()
    # Associativity
    ab_c, _ = merge_media(ab, c, p)
    bc, _ = merge_media(b, c, p)
    a_bc, _ = merge_media(a, bc, p)
    assert ab_c.logical_tuple() == a_bc.logical_tuple()


@given(a=_conflict_rec_strategy(), b=_conflict_rec_strategy(), c=_conflict_rec_strategy())
def test_merge_conflict_copy_is_commutative_associative_and_idempotent(
    a: DiaryConflictSyncRecord,
    b: DiaryConflictSyncRecord,
    c: DiaryConflictSyncRecord,
) -> None:
    p = InstanceId("peer#x")
    aa, changed = merge_conflict_copy(a, a, p)
    assert not changed
    assert aa.logical_tuple() == a.logical_tuple()
    ab, _ = merge_conflict_copy(a, b, p)
    ba, _ = merge_conflict_copy(b, a, p)
    assert ab.logical_tuple() == ba.logical_tuple()
    ab_c, _ = merge_conflict_copy(ab, c, p)
    bc, _ = merge_conflict_copy(b, c, p)
    a_bc, _ = merge_conflict_copy(a, bc, p)
    assert ab_c.logical_tuple() == a_bc.logical_tuple()


@given(a=_diary_rec_strategy(), b=_diary_rec_strategy())
def test_merge_diary_is_commutative_and_idempotent(
    a: DiarySyncRecord,
    b: DiarySyncRecord,
) -> None:
    p = InstanceId("peer#x")
    aa = merge_diary(a, a, p)
    assert not aa.changed
    assert aa.conflict_copy is None
    assert aa.row.logical_tuple() == a.logical_tuple()

    ab = merge_diary(a, b, p)
    ba = merge_diary(b, a, p)
    assert ab.row.logical_tuple() == ba.row.logical_tuple()
    assert (ab.conflict_copy.id if ab.conflict_copy else None) == (
        ba.conflict_copy.id if ba.conflict_copy else None
    )
