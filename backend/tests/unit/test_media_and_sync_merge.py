from __future__ import annotations

import math
from collections.abc import Generator, Iterable, Iterator, Sequence
from contextlib import contextmanager
from dataclasses import FrozenInstanceError, replace
from datetime import UTC, datetime, timedelta
from typing import cast

import pytest
from hypothesis import given
from hypothesis import strategies as st

from lifeprism.contexts.diary.domain import (
    DiaryConflictCopy,
    DiaryEntry,
    count_words,
    deterministic_conflict_id,
    diary_conflict_extra_rank,
    diary_rank,
    merge_diary,
)
from lifeprism.contexts.diary.infra import DiaryConflictSyncAdapter, DiarySyncAdapter
from lifeprism.contexts.media.application import MediaService
from lifeprism.contexts.media.domain import (
    MediaAttachment,
    MediaKind,
    normalize_ext,
    normalize_mime_type,
)
from lifeprism.contexts.media.infra import MediaSyncAdapter
from lifeprism.contexts.sync.domain import BlobChunk, SyncChangesBatch, SyncHello
from lifeprism.shared import (
    SQLITE_INT64_MAX,
    ConflictError,
    DataIntegrityError,
    InstanceId,
    InvalidTransitionError,
    LocalDate,
    NotFoundError,
    Sha256Hex,
    SyncRow,
    SyncScalar,
    UtcTimestamp,
    ValidationError,
    format_utc_us,
    lww_rank,
    merge_lww_row,
    sha256_bytes,
    sha256_text,
    validate_sha256,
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
        self._staged: dict[str, MediaAttachment] = {}
        self._seq = 0

    def stage(self, attachment: MediaAttachment) -> None:
        self._staged[attachment.id] = attachment

    def get_staged(self, attachment_id: str) -> MediaAttachment | None:
        return self._staged.get(attachment_id)

    def discard_staged(self, attachment_id: str) -> bool:
        return self._staged.pop(attachment_id, None) is not None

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

    def list_by_owner_type(
        self,
        owner_type: str,
        *,
        include_deleted: bool = False,
    ) -> list[MediaAttachment]:
        rows = [
            m
            for m in self._rows.values()
            if m.owner_type == owner_type and (include_deleted or not m.is_deleted)
        ]
        return sorted(rows, key=lambda m: (m.owner_id, m.sort_order, str(m.created_at), m.id))

    def active_blob_hashes(self) -> list[Sha256Hex]:
        return sorted({m.sha256 for m in self._rows.values() if not m.is_deleted})

    def save(self, attachment: MediaAttachment) -> MediaAttachment:
        self._seq += 1
        saved = replace(attachment, sync_seq=self._seq)
        self._rows[saved.id] = saved
        return saved


class _FakeReadStream:
    def __init__(self, data: bytes) -> None:
        self._data = data
        self.closed = False

    @property
    def size(self) -> int:
        return len(self._data)

    def iter_range(
        self,
        start: int,
        end_inclusive: int,
        *,
        chunk_size: int = 256 * 1024,
    ) -> Iterator[bytes]:
        pos = start
        end_excl = end_inclusive + 1
        while pos < end_excl:
            yield self._data[pos : min(pos + chunk_size, end_excl)]
            pos += chunk_size

    def close(self) -> None:
        self.closed = True


class _FakeIngestWriter:
    def __init__(
        self,
        store: _FakeBlobStore,
        *,
        max_bytes: int | None,
        expected_sha256: Sha256Hex | None,
    ) -> None:
        self._store = store
        self._max_bytes = max_bytes
        self._expected = expected_sha256
        self._buf = bytearray()
        self._done = False

    def write(self, chunk: bytes) -> None:
        if not chunk:
            return
        self._buf.extend(chunk)
        if self._max_bytes is not None and len(self._buf) > self._max_bytes:
            self.abort()
            raise ValidationError(
                f"Streamed blob size exceeds limit {self._max_bytes} bytes",
                code="BLOB_TOO_LARGE",
            )

    def commit(self) -> tuple[Sha256Hex, int]:
        self._done = True
        raw = bytes(self._buf)
        return self._store.put(raw, expected_sha256=self._expected), len(raw)

    def abort(self) -> None:
        self._done = True
        self._buf.clear()


class _FakeBlobStore:
    def __init__(self) -> None:
        self.blobs: dict[Sha256Hex, bytes] = {}

    def has(self, sha256: Sha256Hex) -> bool:
        return validate_sha256(str(sha256)) in self.blobs

    def stat_size(self, sha256: Sha256Hex) -> int | None:
        data = self.blobs.get(validate_sha256(str(sha256)))
        return len(data) if data is not None else None

    def get(self, sha256: Sha256Hex, *, verify: bool = True) -> bytes | None:
        checked = validate_sha256(str(sha256))
        data = self.blobs.get(checked)
        if data is not None and verify and sha256_bytes(data) != checked:
            raise DataIntegrityError("Corrupted fake blob")
        return data

    def read_chunk(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        length: int,
    ) -> bytes | None:
        checked = validate_sha256(str(sha256))
        data = self.blobs.get(checked)
        if data is None:
            return None
        if offset > len(data):
            raise ValidationError(
                f"Chunk offset {offset} exceeds blob size {len(data)}",
                code="BLOB_OFFSET_OUT_OF_RANGE",
            )
        return data[offset : offset + length]

    def open_read_stream(self, sha256: Sha256Hex) -> _FakeReadStream | None:
        data = self.blobs.get(validate_sha256(str(sha256)))
        return _FakeReadStream(data) if data is not None else None

    def put(self, data: bytes, *, expected_sha256: Sha256Hex | None = None) -> Sha256Hex:
        actual = sha256_bytes(data)
        if expected_sha256 is not None and actual != validate_sha256(str(expected_sha256)):
            raise DataIntegrityError("Fake blob hash mismatch")
        self.blobs.setdefault(actual, data)
        return actual

    def begin_ingest(
        self,
        *,
        max_bytes: int | None = None,
        expected_sha256: Sha256Hex | None = None,
    ) -> _FakeIngestWriter:
        return _FakeIngestWriter(self, max_bytes=max_bytes, expected_sha256=expected_sha256)

    def put_stream(
        self,
        chunks: Iterable[bytes],
        *,
        max_bytes: int | None = None,
        expected_sha256: Sha256Hex | None = None,
    ) -> tuple[Sha256Hex, int]:
        writer = self.begin_ingest(max_bytes=max_bytes, expected_sha256=expected_sha256)
        try:
            for chunk in chunks:
                writer.write(chunk)
            return writer.commit()
        except BaseException:
            writer.abort()
            raise

    def missing_from(self, sha256_list: Sequence[Sha256Hex]) -> list[Sha256Hex]:
        unique = sorted({validate_sha256(str(s)) for s in sha256_list})
        return [s for s in unique if s not in self.blobs]


def _mk_diary_entry(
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
    sync_seq: int = 0,
) -> DiaryEntry:
    base = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
    ts = format_utc_us(base + timedelta(seconds=ts_sec))
    created = format_utc_us(base + timedelta(seconds=created_sec))
    actual_vv = vv if vv is not None else {dot_actor: dot_seq}
    if deleted:
        return DiaryEntry(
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
            sync_seq=sync_seq,
        )
    return DiaryEntry(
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
        sync_seq=sync_seq,
    )


def _mk_media_sync_row(
    *,
    mid: str = "med-1",
    payload: bytes = b"img",
    ts_sec: int = 0,
    updated_by: str = "win#1",
    deleted: bool = False,
    transcript: str | None = None,
    sort_order: int = 0,
    created_sec: int = 0,
    sync_seq: int = 0,
) -> SyncRow:
    base = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
    ts = format_utc_us(base + timedelta(seconds=ts_sec))
    created = format_utc_us(base + timedelta(seconds=created_sec))
    return SyncRow(
        table="media_attachments",
        pk=mid,
        payload={
            "owner_type": "diary",
            "owner_id": "2026-12-08",
            "sha256": str(sha256_bytes(payload)),
            "media_kind": "image",
            "ext": "jpg",
            "mime_type": "image/jpeg",
            "size_bytes": len(payload),
            "sort_order": sort_order,
            "transcript_text": transcript,
        },
        created_at=created,
        updated_at=ts,
        updated_by=InstanceId(updated_by),
        deleted_at=ts if deleted else None,
        sync_seq=sync_seq,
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
    assert normalize_mime_type(" Image/JPEG ") == "image/jpeg"
    for bad_mime in ("图片/jpeg", "image/jpeg\x00", "text/html; charset=utf-8", "notamime", ""):
        with pytest.raises(ValueError, match=r"mime_type|valid UTF-8"):
            normalize_mime_type(bad_mime)
    for bad_ext in ("", "..", "tar.gz", "jpg/../../x", "a" * 17, "png\ud800"):
        with pytest.raises(ValueError, match=r"alphanumeric|valid UTF-8"):
            normalize_ext(bad_ext)

    # Validation failures MUST NOT leak orphan blob bytes onto disk!
    for bad_kwargs in (
        {"owner_type": "diary", "ext": "../bad"},
        {"owner_type": " ", "ext": "png"},
        {"owner_type": "diary", "ext": "png", "transcript_text": "hi\ud800"},
        {"owner_type": "diary", "ext": "png", "attachment_id": " spaced "},
        {"owner_type": "diary", "ext": "png", "sort_order": SQLITE_INT64_MAX + 1},
    ):
        with pytest.raises(ValidationError):
            svc.attach_bytes(
                owner_type=str(bad_kwargs["owner_type"]),
                owner_id="2026-12-08",
                data=b"never-stored",
                media_kind=cast(MediaKind, "image"),
                ext=str(bad_kwargs["ext"]),
                mime_type="image/png",
                sort_order=int(cast(int, bad_kwargs.get("sort_order", 0))),
                transcript_text=cast(str | None, bad_kwargs.get("transcript_text")),
                attachment_id=cast(str | None, bad_kwargs.get("attachment_id")),
            )
    assert blobs.blobs == {}

    with pytest.raises(ValidationError, match="Invalid SHA-256"):
        svc.read_blob(Sha256Hex("not-a-sha"))
    with pytest.raises(ValidationError):
        svc.list_for_owner("  ", "2026-12-08")
    with pytest.raises(ValidationError):
        svc.list_for_owner("diary", "2026\ud800")

    m1 = svc.attach_bytes(
        owner_type="diary",
        owner_id="2026-12-08",
        data=b"photo-bytes",
        media_kind="image",
        ext=".PNG",
        mime_type="image/png",
        transcript_text="line1\r\nline2",
        attachment_id="med-fixed-1",
    )
    assert m1.ext == "png"
    assert m1.transcript_text == "line1\nline2"
    assert m1.size_bytes == len(b"photo-bytes")
    assert svc.read_blob(m1.sha256) == b"photo-bytes"

    frozen_attr = "ext"
    with pytest.raises(FrozenInstanceError):
        setattr(m1, frozen_attr, "gif")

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

    with pytest.raises(ValidationError, match="valid UTF-8"):
        svc.update_transcript(m1.id, "bad\ud800")
    clk.rewind(60)
    m2 = svc.update_transcript(m1.id, "hello\r\nvoice")
    assert m2.transcript_text == "hello\nvoice"
    assert m2.updated_at > m1.updated_at
    assert m2.sync_seq > m1.sync_seq
    assert svc.update_transcript(m1.id, "hello\nvoice") == m2

    m3 = svc.update_sort_order(m1.id, 7)
    assert m3.sort_order == 7
    assert svc.update_sort_order(m1.id, 7) == m3
    with pytest.raises(ValidationError):
        svc.update_sort_order(m1.id, SQLITE_INT64_MAX + 1)

    clk.rewind(120)
    assert svc.delete_attachment(m1.id) is True
    assert svc.delete_attachment(m1.id) is False
    assert svc.get_attachment(m1.id) is None
    assert len(svc.list_for_owner("diary", "2026-12-08", include_deleted=True)) == 1
    assert blobs.has(m1.sha256)

    deleted_row = repo.get(m1.id)
    assert deleted_row is not None
    assert deleted_row.updated_at > m3.updated_at
    assert deleted_row.soft_delete(now_utc=clk.now_utc(), actor=actor) == deleted_row
    with pytest.raises(InvalidTransitionError):
        deleted_row.update_transcript(transcript_text="nope", now_utc=clk.now_utc(), actor=actor)
    with pytest.raises(InvalidTransitionError):
        deleted_row.update_sort_order(sort_order=5, now_utc=clk.now_utc(), actor=actor)
    with pytest.raises(NotFoundError):
        svc.update_transcript(m1.id, "nope")
    with pytest.raises(NotFoundError):
        svc.update_sort_order(m1.id, 1)

    # Streaming attach_stream + stat_blob + read_blob_chunk + metadata-before-stream guard
    stream_consumed = False

    def _fail_if_read() -> Generator[bytes]:
        nonlocal stream_consumed
        stream_consumed = True
        yield b"should-never-be-read"

    with pytest.raises(ValidationError):
        svc.attach_stream(
            owner_type="diary",
            owner_id="2026-12-08",
            chunks=_fail_if_read(),
            media_kind="video",
            ext="bad!ext",
            mime_type="video/mp4",
        )
    assert not stream_consumed

    with pytest.raises(ConflictError):
        svc.attach_stream(
            owner_type="diary",
            owner_id="2026-12-08",
            chunks=_fail_if_read(),
            media_kind="video",
            ext="mp4",
            mime_type="video/mp4",
            attachment_id=m1.id,
        )
    assert not stream_consumed

    streamed = svc.attach_stream(
        owner_type="diary",
        owner_id="2026-12-08",
        chunks=[b"abc", b"", b"defgh"],
        media_kind="video",
        ext="MP4",
        mime_type="video/mp4",
        max_bytes=16,
    )
    assert streamed.size_bytes == 8
    assert streamed.sha256 == sha256_bytes(b"abcdefgh")
    assert svc.stat_blob(streamed.sha256) == 8
    assert svc.read_blob_chunk(streamed.sha256, offset=2, length=4) == b"cdef"
    assert svc.read_blob_chunk(streamed.sha256, offset=6, length=10) == b"gh"
    assert svc.stat_blob(sha256_bytes(b"missing")) is None
    with pytest.raises(ValidationError):
        svc.stat_blob(Sha256Hex("bad"))
    with pytest.raises(ValidationError):
        svc.read_blob_chunk(streamed.sha256, offset=0, length=0)
    with pytest.raises(ValidationError, match="exceeds limit"):
        svc.attach_stream(
            owner_type="diary",
            owner_id="2026-12-08",
            chunks=[b"1234", b"5678"],
            media_kind="video",
            ext="mp4",
            mime_type="video/mp4",
            max_bytes=5,
        )


def test_sync_row_batch_blob_chunk_and_adapter_boundary_validation() -> None:
    ts = format_utc_us(datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC))
    actor = InstanceId("ios#bad")

    # SyncRow guards: reserved sync column collision, non-finite float, int64 overflow, surrogate
    with pytest.raises(ValueError, match="reserved sync column"):
        SyncRow(
            table="mood",
            pk="m1",
            payload={"updated_at": "x"},
            created_at=ts,
            updated_at=ts,
            updated_by=actor,
        )
    with pytest.raises(ValueError, match="finite"):
        SyncRow(
            table="mood",
            pk="m1",
            payload={"score": math.nan},
            created_at=ts,
            updated_at=ts,
            updated_by=actor,
        )
    with pytest.raises(ValueError, match="64-bit"):
        SyncRow(
            table="mood",
            pk="m1",
            payload={"count": SQLITE_INT64_MAX + 1},
            created_at=ts,
            updated_at=ts,
            updated_by=actor,
        )
    with pytest.raises(ValueError, match="valid UTF-8"):
        SyncRow(
            table="mood",
            pk="m1",
            payload={"note": "bad\ud800"},
            created_at=ts,
            updated_at=ts,
            updated_by=actor,
        )

    # Cross-language canonical_json parity: -0.0 -> 0.0 and '/' never escaped (Swift contract)
    neg_zero = SyncRow(
        table="mood",
        pk="m1",
        payload={"score": -0.0, "mime": "image/jpeg"},
        created_at=ts,
        updated_at=ts,
        updated_by=actor,
    )
    pos_zero = SyncRow(
        table="mood",
        pk="m1",
        payload={"score": 0.0, "mime": "image/jpeg"},
        created_at=ts,
        updated_at=ts,
        updated_by=actor,
    )
    assert neg_zero.canonical_json() == pos_zero.canonical_json()
    assert neg_zero.canonical_hash() == pos_zero.canonical_hash()
    assert '"image/jpeg"' in neg_zero.canonical_json()
    assert "\\/" not in neg_zero.canonical_json()

    # SyncHello wire validation (server_time_utc & sorted deduplicated registered_tables)
    hello = SyncHello(
        instance_id=actor,
        protocol_version=1,
        current_sync_seq=3,
        server_time_utc=ts,
        registered_tables=("media_attachments", "diary"),
    )
    assert hello.registered_tables == ("diary", "media_attachments")
    with pytest.raises(ValueError, match="Duplicate table"):
        SyncHello(
            instance_id=actor,
            protocol_version=1,
            current_sync_seq=0,
            server_time_utc=ts,
            registered_tables=("diary", "diary"),
        )
    with pytest.raises(ValueError, match="canonical UTC"):
        SyncHello(
            instance_id=actor,
            protocol_version=1,
            current_sync_seq=0,
            server_time_utc=UtcTimestamp("2026-12-08"),
            registered_tables=("diary",),
        )

    # BlobChunk wire consistency checks
    sha = sha256_bytes(b"hello")
    assert BlobChunk(sha256=sha, offset=0, total_size=5, data=b"he", eof=False).offset == 0
    assert BlobChunk(sha256=sha, offset=2, total_size=5, data=b"llo", eof=True).eof is True
    with pytest.raises(ValueError, match="exceeds total_size"):
        BlobChunk(sha256=sha, offset=3, total_size=5, data=b"toolong", eof=True)
    with pytest.raises(ValueError, match="eof"):
        BlobChunk(sha256=sha, offset=0, total_size=5, data=b"hello", eof=False)
    with pytest.raises(ValueError, match="eof"):
        BlobChunk(sha256=sha, offset=0, total_size=5, data=b"he", eof=True)

    # Adapter validation catches CRLF, forged conflict ID, unobserved dot, bad keys/types
    diary_adapter = DiarySyncAdapter()
    conflict_adapter = DiaryConflictSyncAdapter()
    media_adapter = MediaSyncAdapter()

    with pytest.raises(ValidationError, match="canonical LF"):
        diary_adapter.validate_row(
            SyncRow(
                table="diary",
                pk="2026-12-08",
                payload={
                    "content_md": "a\r\nb",
                    "content_hash": str(sha256_text("a\r\nb")),
                    "word_count": 2,
                    "dot_actor": "ios#bad",
                    "dot_seq": 1,
                    "version_json": '{"ios#bad":1}',
                },
                created_at=ts,
                updated_at=ts,
                updated_by=actor,
            )
        )
    with pytest.raises(ValidationError, match="observe its own dot"):
        diary_adapter.validate_row(
            SyncRow(
                table="diary",
                pk="2026-12-08",
                payload={
                    "content_md": "ok",
                    "content_hash": str(sha256_text("ok")),
                    "word_count": 2,
                    "dot_actor": "ios#bad",
                    "dot_seq": 2,
                    "version_json": '{"ios#bad":1}',
                },
                created_at=ts,
                updated_at=ts,
                updated_by=actor,
            )
        )
    with pytest.raises(ValidationError, match="id mismatch"):
        conflict_adapter.validate_row(
            SyncRow(
                table="diary_conflict_copies",
                pk="cf-forged000000000000000000",
                payload={
                    "diary_date": "2026-12-08",
                    "content_md": "loser",
                    "content_hash": str(sha256_text("loser")),
                    "source_device": str(actor),
                    "source_updated_at": str(ts),
                    "resolved_at": None,
                },
                created_at=ts,
                updated_at=ts,
                updated_by=actor,
            )
        )
    with pytest.raises(ValidationError, match="canonical LF"):
        media_adapter.validate_row(_mk_media_sync_row(transcript="a\r\nb"))

    # SyncChangesBatch invariants: padded peer id, bool/int64 max_seq, table mismatch, seq > max, dup PK
    with pytest.raises(ValueError, match="whitespace"):
        SyncChangesBatch(from_instance_id=InstanceId(" ios#1 "), max_seq=0)
    with pytest.raises(ValueError, match="not bool"):
        SyncChangesBatch(from_instance_id=actor, max_seq=cast(int, True))
    with pytest.raises(ValueError, match="between 0"):
        SyncChangesBatch(from_instance_id=actor, max_seq=SQLITE_INT64_MAX + 1)
    with pytest.raises(ValueError, match="does not match batch key"):
        SyncChangesBatch(
            from_instance_id=actor,
            max_seq=5,
            tables={"diary": (_mk_media_sync_row(sync_seq=1),)},
        )
    with pytest.raises(ValueError, match="exceeds batch max_seq"):
        SyncChangesBatch(
            from_instance_id=actor,
            max_seq=5,
            tables={"media_attachments": (_mk_media_sync_row(sync_seq=6),)},
        )
    with pytest.raises(ValueError, match="Duplicate primary key"):
        SyncChangesBatch(
            from_instance_id=actor,
            max_seq=5,
            tables={
                "media_attachments": (
                    _mk_media_sync_row(mid="m1", sync_seq=1),
                    _mk_media_sync_row(mid="m1", sync_seq=2),
                )
            },
        )


def test_quint_and_review_counterexample_regressions_in_pure_merge() -> None:
    peer_ios = InstanceId("ios#1")
    peer_ipad = InstanceId("ipad#1")
    peer_win = InstanceId("win#1")

    # 0. P1-1 & P3-2 regressions: transcript_text None vs "" strictly ordered + symmetric created_at
    m_none = _mk_media_sync_row(ts_sec=10, transcript=None, created_sec=5)
    m_empty = _mk_media_sync_row(ts_sec=10, transcript="", created_sec=1)
    assert m_none.canonical_json() != m_empty.canonical_json()
    assert lww_rank(m_none) != lww_rank(m_empty)
    r_ne, _ = merge_lww_row(m_none, m_empty, peer_ios)
    r_en, _ = merge_lww_row(m_empty, m_none, peer_win)
    assert r_ne.canonical_json() == r_en.canonical_json()
    assert r_ne.created_at == r_en.created_at

    # 0b. Hypothesis catch: when remote wins LWW/DVV but local contributed an earlier created_at,
    # received_from_peer MUST be None so the merged created_at propagates back to peer in 1 round.
    lww_local_early = _mk_media_sync_row(ts_sec=5, created_sec=1, transcript="old")
    lww_remote_late = _mk_media_sync_row(ts_sec=20, created_sec=10, transcript="new")
    lww_merged, lww_changed = merge_lww_row(lww_local_early, lww_remote_late, peer_ios)
    assert lww_changed
    assert lww_merged.created_at == lww_local_early.created_at
    assert lww_merged.received_from_peer is None

    lww_same_created = _mk_media_sync_row(ts_sec=20, created_sec=1, transcript="new")
    lww_pure_remote, _ = merge_lww_row(lww_local_early, lww_same_created, peer_ios)
    assert lww_pure_remote.received_from_peer == peer_ios

    d_local_early = _mk_diary_entry(
        text="v1", vv={"win#1": 1}, dot_actor="win#1", dot_seq=1, ts_sec=5, created_sec=1
    )
    d_remote_late = _mk_diary_entry(
        text="v2",
        vv={"win#1": 1, "ios#1": 1},
        dot_actor="ios#1",
        dot_seq=1,
        ts_sec=20,
        created_sec=10,
        updated_by="ios#1",
    )
    d_merged = merge_diary(d_local_early, d_remote_late, peer_ios)
    assert d_merged.changed
    assert d_merged.row.created_at == d_local_early.created_at
    assert d_merged.row.received_from_peer is None

    # 1. Quint seed=0x99486675a300b6ba: same-tick concurrent LWW delete beats active
    active = _mk_media_sync_row(ts_sec=100, updated_by="zzz#device", deleted=False, transcript="e")
    deleted = _mk_media_sync_row(ts_sec=100, updated_by="aaa#device", deleted=True, transcript="o")
    ab, ab_changed = merge_lww_row(active, deleted, peer_ios)
    ba, ba_changed = merge_lww_row(deleted, active, peer_win)
    assert ab.is_deleted
    assert ab_changed
    assert ba.is_deleted
    assert not ba_changed
    assert ab.canonical_json() == ba.canonical_json()

    # 1b. Conflict copy tie-break: deleted > resolved > active on exact updated_at tie
    ts = format_utc_us(datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC))
    cid = deterministic_conflict_id(
        diary_date=LocalDate("2026-12-08"),
        content_hash=str(sha256_text("loser")),
        source_device="ios#1",
        source_updated_at=ts,
    )
    cf_base_payload: dict[str, SyncScalar] = {
        "diary_date": "2026-12-08",
        "content_md": "loser",
        "content_hash": str(sha256_text("loser")),
        "source_device": "ios#1",
        "source_updated_at": str(ts),
    }
    cf_active = SyncRow(
        table="diary_conflict_copies",
        pk=cid,
        payload={**cf_base_payload, "resolved_at": None},
        created_at=ts,
        updated_at=ts,
        updated_by=InstanceId("zzz#1"),
    )
    cf_resolved = SyncRow(
        table="diary_conflict_copies",
        pk=cid,
        payload={**cf_base_payload, "resolved_at": str(ts)},
        created_at=ts,
        updated_at=ts,
        updated_by=InstanceId("aaa#1"),
    )
    cf_deleted = SyncRow(
        table="diary_conflict_copies",
        pk=cid,
        payload={**cf_base_payload, "resolved_at": None},
        created_at=ts,
        updated_at=ts,
        updated_by=InstanceId("000#1"),
        deleted_at=ts,
    )
    assert lww_rank(cf_deleted, extra_rank=diary_conflict_extra_rank) > lww_rank(
        cf_resolved, extra_rank=diary_conflict_extra_rank
    )
    assert lww_rank(cf_resolved, extra_rank=diary_conflict_extra_rank) > lww_rank(
        cf_active, extra_rank=diary_conflict_extra_rank
    )

    # 2. Quint seed=0xede676efe7221659: 3-node DVV merge MUST NOT create ghost conflict
    win_c2 = _mk_diary_entry(
        text="C2-supersedes-C1",
        dot_actor="win#1",
        dot_seq=1,
        vv={"win#1": 1, "ipad#1": 1},
        ts_sec=20,
        updated_by="win#1",
    )
    ipad_c1_merged = _mk_diary_entry(
        text="C1-old-draft",
        dot_actor="ipad#1",
        dot_seq=1,
        vv={"ipad#1": 1, "ios#1": 1},
        ts_sec=50,
        updated_by="ipad#1",
    )
    out_win = merge_diary(win_c2, ipad_c1_merged, peer_ipad)
    out_ipad = merge_diary(ipad_c1_merged, win_c2, peer_win)
    assert out_win.conflict_copy is None
    assert out_ipad.conflict_copy is None
    assert out_win.row.content_md == "C2-supersedes-C1"
    assert out_ipad.row.content_md == "C2-supersedes-C1"
    assert out_win.row.vv == {"win#1": 1, "ipad#1": 1, "ios#1": 1}
    assert out_win.row.logical_tuple() == out_ipad.row.logical_tuple()

    # 3. Quint seed=0xe27d8e48ac115413: 3-node diamond soft-delete with identical VV
    del_a = _mk_diary_entry(
        vv={"win#1": 1, "ios#1": 1}, ts_sec=10, updated_by="win#1", deleted=True
    )
    del_b = _mk_diary_entry(
        vv={"win#1": 1, "ios#1": 1}, ts_sec=15, updated_by="ios#1", deleted=True
    )
    da = merge_diary(del_a, del_b, peer_ios)
    db = merge_diary(del_b, del_a, peer_win)
    assert da.row.is_deleted
    assert db.row.is_deleted
    assert da.row.dot_actor == ""
    assert da.row.dot_seq == 0
    assert da.row.logical_tuple() == db.row.logical_tuple()

    # 4. Same-VV active vs deleted + both active diff content
    act_eq = _mk_diary_entry(
        text="alive", dot_actor="win#1", dot_seq=1, vv={"win#1": 1, "ios#1": 1}, ts_sec=5
    )
    assert merge_diary(del_a, act_eq, peer_win).row.content_md == "alive"
    assert merge_diary(act_eq, del_a, peer_ios).row.content_md == "alive"

    act_eq2 = _mk_diary_entry(
        text="other",
        dot_actor="ios#1",
        dot_seq=1,
        vv={"win#1": 1, "ios#1": 1},
        ts_sec=25,
        updated_by="ios#1",
    )
    eq_12 = merge_diary(act_eq, act_eq2, peer_ios)
    eq_21 = merge_diary(act_eq2, act_eq, peer_win)
    assert eq_12.row.logical_tuple() == eq_21.row.logical_tuple()
    assert eq_12.conflict_copy is not None
    assert eq_21.conflict_copy is not None
    assert eq_12.conflict_copy.id == eq_21.conflict_copy.id

    # Incomparable: both_deleted, both_seen, same_hash
    inc_del_w = _mk_diary_entry(vv={"win#1": 1}, ts_sec=10, updated_by="win#1", deleted=True)
    inc_del_i = _mk_diary_entry(vv={"ios#1": 1}, ts_sec=20, updated_by="ios#1", deleted=True)
    assert merge_diary(inc_del_w, inc_del_i, peer_ios).row.vv == {"win#1": 1, "ios#1": 1}

    both_seen_a = _mk_diary_entry(
        text="old-a", dot_actor="ipad#1", dot_seq=1, vv={"ipad#1": 1, "win#1": 1}, ts_sec=10
    )
    both_seen_b = _mk_diary_entry(
        text="old-b", dot_actor="ipad#1", dot_seq=1, vv={"ipad#1": 1, "ios#1": 1}, ts_sec=20
    )
    assert merge_diary(both_seen_a, both_seen_b, peer_ios).conflict_copy is None

    same_w = _mk_diary_entry(
        text="identical", dot_actor="win#1", dot_seq=1, vv={"win#1": 1}, ts_sec=10
    )
    same_i = _mk_diary_entry(
        text="identical",
        dot_actor="ios#1",
        dot_seq=1,
        vv={"ios#1": 1},
        ts_sec=20,
        updated_by="ios#1",
    )
    assert merge_diary(same_w, same_i, peer_ios).conflict_copy is None

    # 5. Incomparable concurrent edit vs delete
    unseen_edit = _mk_diary_entry(
        text="keep-me", dot_actor="ios#1", dot_seq=1, vv={"ios#1": 1}, ts_sec=5, updated_by="ios#1"
    )
    win_del = _mk_diary_entry(vv={"win#1": 1}, ts_sec=99, updated_by="win#1", deleted=True)
    assert merge_diary(win_del, unseen_edit, peer_ios).row.content_md == "keep-me"
    assert merge_diary(unseen_edit, win_del, peer_win).row.content_md == "keep-me"

    seen_edit = _mk_diary_entry(
        text="already-seen",
        dot_actor="ipad#1",
        dot_seq=1,
        vv={"ipad#1": 1, "ios#1": 1},
        ts_sec=99,
        updated_by="ipad#1",
    )
    win_del_after_ipad = _mk_diary_entry(
        vv={"ipad#1": 1, "win#1": 1}, ts_sec=10, updated_by="win#1", deleted=True
    )
    assert merge_diary(win_del_after_ipad, seen_edit, peer_ios).row.is_deleted
    assert merge_diary(seen_edit, win_del_after_ipad, peer_win).row.is_deleted

    # 6. True concurrent edit produces symmetric winner + identical deterministic conflict ID
    w_edit = _mk_diary_entry(
        text="win-text",
        dot_actor="win#1",
        dot_seq=1,
        vv={"win#1": 1},
        ts_sec=30,
        updated_by="win#1",
    )
    i_edit = _mk_diary_entry(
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
    assert isinstance(mw.conflict_copy, DiaryConflictCopy)


_ACTORS = st.sampled_from(["win#1", "ios#1", "ipad#1"])


@st.composite
def _lww_sync_row_strategy(draw: st.DrawFn) -> SyncRow:
    base = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
    payload_bytes = draw(st.sampled_from([b"", b"a", b"b"]))
    ts = format_utc_us(base + timedelta(seconds=draw(st.integers(min_value=0, max_value=4))))
    created = format_utc_us(base + timedelta(seconds=draw(st.integers(min_value=0, max_value=3))))
    deleted_at = (
        format_utc_us(base + timedelta(seconds=draw(st.integers(min_value=0, max_value=4))))
        if draw(st.booleans())
        else None
    )
    return SyncRow(
        table="media_attachments",
        pk="med-shared",
        payload={
            "owner_type": draw(st.sampled_from(["diary", "custom_record"])),
            "owner_id": draw(st.sampled_from(["2026-12-08", "2026-12-09"])),
            "sha256": str(sha256_bytes(payload_bytes)),
            "media_kind": draw(st.sampled_from(["image", "audio", "video", "file"])),
            "ext": draw(st.sampled_from(["jpg", "m4a", "mp4"])),
            "mime_type": draw(st.sampled_from(["image/jpeg", "audio/mp4"])),
            "size_bytes": len(payload_bytes),
            "sort_order": draw(st.integers(min_value=0, max_value=3)),
            "flag": draw(
                st.one_of(st.none(), st.booleans(), st.integers(min_value=0, max_value=1))
            ),
            "transcript_text": draw(st.one_of(st.none(), st.sampled_from(["", "t1", "t2"]))),
        },
        created_at=created,
        updated_at=ts,
        updated_by=InstanceId(draw(_ACTORS)),
        deleted_at=deleted_at,
    )


@st.composite
def _conflict_sync_row_strategy(draw: st.DrawFn) -> SyncRow:
    base = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
    src_ts = format_utc_us(base)
    created = format_utc_us(base + timedelta(seconds=draw(st.integers(min_value=0, max_value=3))))
    upd_ts = format_utc_us(base + timedelta(seconds=draw(st.integers(min_value=0, max_value=5))))
    resolved = (
        str(format_utc_us(base + timedelta(seconds=draw(st.integers(min_value=0, max_value=5)))))
        if draw(st.booleans())
        else None
    )
    deleted = (
        format_utc_us(base + timedelta(seconds=draw(st.integers(min_value=0, max_value=5))))
        if draw(st.booleans())
        else None
    )
    content = "loser text"
    chash = str(sha256_text(content))
    cid = deterministic_conflict_id(
        diary_date=LocalDate("2026-12-08"),
        content_hash=chash,
        source_device="ios#1",
        source_updated_at=src_ts,
    )
    return SyncRow(
        table="diary_conflict_copies",
        pk=cid,
        payload={
            "diary_date": "2026-12-08",
            "content_md": content,
            "content_hash": chash,
            "source_device": "ios#1",
            "source_updated_at": str(src_ts),
            "resolved_at": resolved,
        },
        created_at=created,
        updated_at=upd_ts,
        updated_by=InstanceId(draw(_ACTORS)),
        deleted_at=deleted,
    )


@st.composite
def _diary_entry_strategy(draw: st.DrawFn) -> DiaryEntry:
    deleted = draw(st.booleans())
    raw_vv = draw(st.dictionaries(_ACTORS, st.integers(min_value=1, max_value=4), min_size=1))
    actor = draw(_ACTORS)
    ts_sec = draw(st.integers(min_value=0, max_value=5))
    created_sec = draw(st.integers(min_value=0, max_value=3))
    if deleted:
        return _mk_diary_entry(
            vv=raw_vv,
            ts_sec=ts_sec,
            updated_by=actor,
            deleted=True,
            created_sec=created_sec,
        )
    dot_actor = draw(st.sampled_from(sorted(raw_vv.keys())))
    dot_seq = draw(st.integers(min_value=1, max_value=raw_vv[dot_actor]))
    return _mk_diary_entry(
        text=draw(st.sampled_from(["", "alpha", "beta", "gamma"])),
        dot_actor=dot_actor,
        dot_seq=dot_seq,
        vv=dict(raw_vv),
        ts_sec=ts_sec,
        updated_by=actor,
        deleted=False,
        created_sec=created_sec,
    )


@given(a=_lww_sync_row_strategy(), b=_lww_sync_row_strategy(), c=_lww_sync_row_strategy())
def test_merge_lww_row_is_strict_total_order_semilattice(
    a: SyncRow,
    b: SyncRow,
    c: SyncRow,
) -> None:
    if a.canonical_json() != b.canonical_json():
        assert lww_rank(a) != lww_rank(b)

    p = InstanceId("peer#x")
    aa, changed = merge_lww_row(a, a, p)
    assert not changed
    assert aa.canonical_json() == a.canonical_json()
    assert aa.created_at == a.created_at

    ab, _ = merge_lww_row(a, b, p)
    ba, _ = merge_lww_row(b, a, p)
    assert (ab.canonical_json(), ab.created_at) == (ba.canonical_json(), ba.created_at)

    ab_c, _ = merge_lww_row(ab, c, p)
    bc, _ = merge_lww_row(b, c, p)
    a_bc, _ = merge_lww_row(a, bc, p)
    assert (ab_c.canonical_json(), ab_c.created_at) == (a_bc.canonical_json(), a_bc.created_at)


@given(
    a=_conflict_sync_row_strategy(),
    b=_conflict_sync_row_strategy(),
    c=_conflict_sync_row_strategy(),
)
def test_merge_conflict_copy_row_is_strict_total_order_semilattice(
    a: SyncRow,
    b: SyncRow,
    c: SyncRow,
) -> None:
    if a.canonical_json() != b.canonical_json():
        assert lww_rank(a, extra_rank=diary_conflict_extra_rank) != lww_rank(
            b, extra_rank=diary_conflict_extra_rank
        )

    p = InstanceId("peer#x")
    aa, changed = merge_lww_row(a, a, p, extra_rank=diary_conflict_extra_rank)
    assert not changed
    assert aa.canonical_json() == a.canonical_json()
    assert aa.created_at == a.created_at

    ab, _ = merge_lww_row(a, b, p, extra_rank=diary_conflict_extra_rank)
    ba, _ = merge_lww_row(b, a, p, extra_rank=diary_conflict_extra_rank)
    assert (ab.canonical_json(), ab.created_at) == (ba.canonical_json(), ba.created_at)

    ab_c, _ = merge_lww_row(ab, c, p, extra_rank=diary_conflict_extra_rank)
    bc, _ = merge_lww_row(b, c, p, extra_rank=diary_conflict_extra_rank)
    a_bc, _ = merge_lww_row(a, bc, p, extra_rank=diary_conflict_extra_rank)
    assert (ab_c.canonical_json(), ab_c.created_at) == (a_bc.canonical_json(), a_bc.created_at)


@given(a=_diary_entry_strategy(), b=_diary_entry_strategy())
def test_merge_diary_is_commutative_and_idempotent(
    a: DiaryEntry,
    b: DiaryEntry,
) -> None:
    if a.vv == b.vv and a.logical_tuple() != b.logical_tuple() and a.is_deleted == b.is_deleted:
        assert diary_rank(a) != diary_rank(b)

    p = InstanceId("peer#x")
    aa = merge_diary(a, a, p)
    assert not aa.changed
    assert aa.conflict_copy is None
    assert (aa.row.logical_tuple(), aa.row.created_at) == (a.logical_tuple(), a.created_at)

    ab = merge_diary(a, b, p)
    ba = merge_diary(b, a, p)
    assert (ab.row.logical_tuple(), ab.row.created_at) == (
        ba.row.logical_tuple(),
        ba.row.created_at,
    )
    assert (ab.conflict_copy.id if ab.conflict_copy else None) == (
        ba.conflict_copy.id if ba.conflict_copy else None
    )
