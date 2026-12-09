from __future__ import annotations

import re
from dataclasses import dataclass
from types import MappingProxyType
from typing import Literal, get_args

from lifeprism.shared import (
    InstanceId,
    LocalDate,
    Sha256Hex,
    UtcTimestamp,
    VersionVector,
    canonical_vv,
    dumps_vv,
    parse_local_date,
    parse_utc_us,
    require_identifier,
    require_sqlite_non_neg_int,
    require_valid_utf8,
    sha256_text,
    validate_sha256,
)

SYNC_PROTOCOL_VERSION = 1
MAX_SYNC_ROUNDS = 16
DEFAULT_MAX_BLOB_BYTES = 512 * 1024 * 1024  # 512 MiB sanity ceiling per immutable blob

SyncMediaKind = Literal["image", "video", "audio", "file"]
VALID_SYNC_MEDIA_KINDS: frozenset[str] = frozenset(get_args(SyncMediaKind))
_EXT_RE = re.compile(r"^[a-z0-9]{1,16}$")


def _count_non_ws(content_md: str) -> int:
    return sum(not ch.isspace() for ch in content_md)


def sync_conflict_id(
    *,
    diary_date: LocalDate,
    content_hash: str,
    source_device: str,
    source_updated_at: UtcTimestamp,
) -> str:
    """Deterministic conflict copy ID (must match diary.deterministic_conflict_id)."""
    raw = f"{diary_date}|{content_hash}|{source_device}|{source_updated_at}"
    return "cf-" + str(sha256_text(raw))[:24]


@dataclass(frozen=True, slots=True)
class SyncHello:
    """Handshake descriptor identifying a peer's unique DB epoch (instance_id)."""

    instance_id: InstanceId
    protocol_version: int
    current_sync_seq: int

    def __post_init__(self) -> None:
        require_identifier(str(self.instance_id), "instance_id")
        ver = require_sqlite_non_neg_int(self.protocol_version, "protocol_version")
        if ver < 1:
            raise ValueError(f"protocol_version must be >= 1, got {self.protocol_version!r}")
        require_sqlite_non_neg_int(self.current_sync_seq, "current_sync_seq")


@dataclass(frozen=True, slots=True)
class SyncCursor:
    """Per-peer incremental sync watermark stored in local-only sync_peer_cursors."""

    peer_instance_id: InstanceId
    last_pulled_seq: int = 0
    last_pushed_seq: int = 0
    last_synced_at: UtcTimestamp | None = None

    def __post_init__(self) -> None:
        require_identifier(str(self.peer_instance_id), "peer_instance_id")
        require_sqlite_non_neg_int(self.last_pulled_seq, "last_pulled_seq")
        require_sqlite_non_neg_int(self.last_pushed_seq, "last_pushed_seq")
        if self.last_synced_at is not None:
            parse_utc_us(self.last_synced_at)


@dataclass(frozen=True, slots=True)
class DiarySyncRecord:
    """Immutable wire/storage snapshot of a syncable diary row (strictly validated)."""

    date: LocalDate
    content_md: str
    content_hash: str
    word_count: int
    dot_actor: str
    dot_seq: int
    vv: VersionVector
    created_at: UtcTimestamp
    updated_at: UtcTimestamp
    updated_by: InstanceId
    deleted_at: UtcTimestamp | None = None
    received_from_peer: InstanceId | None = None
    sync_seq: int = 0

    def __post_init__(self) -> None:
        parse_local_date(str(self.date))
        canonical = canonical_vv(self.vv)
        object.__setattr__(self, "vv", MappingProxyType(canonical))

        require_sqlite_non_neg_int(self.word_count, "word_count")
        require_sqlite_non_neg_int(self.dot_seq, "dot_seq")
        require_sqlite_non_neg_int(self.sync_seq, "sync_seq")
        require_identifier(str(self.updated_by), "updated_by")
        if self.received_from_peer is not None:
            require_identifier(str(self.received_from_peer), "received_from_peer")
        parse_utc_us(self.created_at)
        parse_utc_us(self.updated_at)

        if self.deleted_at is not None:
            parse_utc_us(self.deleted_at)
            if (
                self.content_md != ""
                or self.content_hash != ""
                or self.word_count != 0
                or self.dot_actor != ""
                or self.dot_seq != 0
            ):
                raise ValueError(
                    "Soft-deleted DiarySyncRecord must have canonical empty content/hash/"
                    "word_count and tombstone dot ('', 0)"
                )
        else:
            require_valid_utf8(self.content_md, "DiarySyncRecord content_md")
            if "\r" in self.content_md:
                raise ValueError("DiarySyncRecord content_md must use canonical LF line endings")
            if self.content_hash != str(sha256_text(self.content_md)):
                raise ValueError("DiarySyncRecord content_hash does not match content_md")
            if self.word_count != _count_non_ws(self.content_md):
                raise ValueError("DiarySyncRecord word_count does not match content_md")
            if not self.dot_actor or self.dot_seq < 1:
                raise ValueError(
                    "Active DiarySyncRecord must have non-empty dot_actor and dot_seq >= 1"
                )
            require_identifier(self.dot_actor, "dot_actor")
            if canonical.get(self.dot_actor, 0) < self.dot_seq:
                raise ValueError(
                    f"Active DiarySyncRecord vv must observe its own dot "
                    f"({self.dot_actor!r}, {self.dot_seq})"
                )

    @property
    def is_deleted(self) -> bool:
        return self.deleted_at is not None

    def logical_tuple(self) -> tuple[object, ...]:
        return (
            str(self.date),
            self.content_md,
            self.content_hash,
            self.word_count,
            self.dot_actor,
            self.dot_seq,
            dumps_vv(canonical_vv(self.vv)),
            str(self.updated_at),
            str(self.updated_by),
            str(self.deleted_at) if self.deleted_at is not None else None,
        )


@dataclass(frozen=True, slots=True)
class DiaryConflictSyncRecord:
    """Immutable wire/storage snapshot of a syncable diary_conflict_copies row."""

    id: str
    diary_date: LocalDate
    content_md: str
    content_hash: str
    source_device: InstanceId
    source_updated_at: UtcTimestamp
    resolved_at: UtcTimestamp | None
    created_at: UtcTimestamp
    updated_at: UtcTimestamp
    updated_by: InstanceId
    deleted_at: UtcTimestamp | None = None
    received_from_peer: InstanceId | None = None
    sync_seq: int = 0

    def __post_init__(self) -> None:
        require_identifier(self.id, "id")
        valid_date = parse_local_date(str(self.diary_date))
        require_valid_utf8(self.content_md, "DiaryConflictSyncRecord content_md")
        if "\r" in self.content_md:
            raise ValueError(
                "DiaryConflictSyncRecord content_md must use canonical LF line endings"
            )
        if self.content_hash != str(sha256_text(self.content_md)):
            raise ValueError("DiaryConflictSyncRecord content_hash does not match content_md")
        require_identifier(str(self.source_device), "source_device")
        require_identifier(str(self.updated_by), "updated_by")
        if self.received_from_peer is not None:
            require_identifier(str(self.received_from_peer), "received_from_peer")
        parse_utc_us(self.source_updated_at)
        parse_utc_us(self.created_at)
        parse_utc_us(self.updated_at)
        if self.resolved_at is not None:
            parse_utc_us(self.resolved_at)
        if self.deleted_at is not None:
            parse_utc_us(self.deleted_at)
        require_sqlite_non_neg_int(self.sync_seq, "sync_seq")
        expected_id = sync_conflict_id(
            diary_date=valid_date,
            content_hash=self.content_hash,
            source_device=str(self.source_device),
            source_updated_at=self.source_updated_at,
        )
        if self.id != expected_id:
            raise ValueError(
                f"DiaryConflictSyncRecord id mismatch: expected {expected_id!r}, got {self.id!r}"
            )

    def logical_tuple(self) -> tuple[object, ...]:
        return (
            self.id,
            str(self.diary_date),
            self.content_md,
            self.content_hash,
            str(self.source_device),
            str(self.source_updated_at),
            str(self.resolved_at) if self.resolved_at is not None else None,
            str(self.updated_at),
            str(self.updated_by),
            str(self.deleted_at) if self.deleted_at is not None else None,
        )


@dataclass(frozen=True, slots=True)
class MediaSyncRecord:
    """Immutable wire/storage snapshot of a syncable media_attachments row."""

    id: str
    owner_type: str
    owner_id: str
    sha256: Sha256Hex
    media_kind: SyncMediaKind
    ext: str
    mime_type: str
    size_bytes: int
    sort_order: int
    transcript_text: str | None
    created_at: UtcTimestamp
    updated_at: UtcTimestamp
    updated_by: InstanceId
    deleted_at: UtcTimestamp | None = None
    received_from_peer: InstanceId | None = None
    sync_seq: int = 0

    def __post_init__(self) -> None:
        require_identifier(self.id, "id")
        require_identifier(self.owner_type, "owner_type")
        require_identifier(self.owner_id, "owner_id")
        validate_sha256(str(self.sha256))
        if self.media_kind not in VALID_SYNC_MEDIA_KINDS:
            raise ValueError(f"Unsupported media_kind: {self.media_kind!r}")
        if _EXT_RE.match(self.ext) is None:
            raise ValueError(
                f"MediaSyncRecord ext must be lowercase alphanumeric, got {self.ext!r}"
            )
        require_identifier(self.mime_type, "mime_type")
        require_sqlite_non_neg_int(self.size_bytes, "size_bytes")
        require_sqlite_non_neg_int(self.sort_order, "sort_order")
        require_sqlite_non_neg_int(self.sync_seq, "sync_seq")
        if self.transcript_text is not None:
            require_valid_utf8(self.transcript_text, "MediaSyncRecord transcript_text")
            if "\r" in self.transcript_text:
                raise ValueError(
                    "MediaSyncRecord transcript_text must use canonical LF line endings"
                )
        require_identifier(str(self.updated_by), "updated_by")
        if self.received_from_peer is not None:
            require_identifier(str(self.received_from_peer), "received_from_peer")
        parse_utc_us(self.created_at)
        parse_utc_us(self.updated_at)
        if self.deleted_at is not None:
            parse_utc_us(self.deleted_at)

    @property
    def is_deleted(self) -> bool:
        return self.deleted_at is not None

    def logical_tuple(self) -> tuple[object, ...]:
        return (
            self.id,
            self.owner_type,
            self.owner_id,
            str(self.sha256),
            self.media_kind,
            self.ext,
            self.mime_type,
            self.size_bytes,
            self.sort_order,
            self.transcript_text,
            str(self.updated_at),
            str(self.updated_by),
            str(self.deleted_at) if self.deleted_at is not None else None,
        )


@dataclass(frozen=True, slots=True)
class SyncChangesBatch:
    """Immutable incremental delta payload exchanged during pull and push.

    Enforces snapshot integrity: every row must satisfy row.sync_seq <= max_seq and contain
    strictly unique primary keys within the batch.
    """

    from_instance_id: InstanceId
    max_seq: int
    diaries: tuple[DiarySyncRecord, ...] = ()
    conflicts: tuple[DiaryConflictSyncRecord, ...] = ()
    media: tuple[MediaSyncRecord, ...] = ()

    def __post_init__(self) -> None:
        require_identifier(str(self.from_instance_id), "from_instance_id")
        require_sqlite_non_neg_int(self.max_seq, "max_seq")

        seen_dates: set[LocalDate] = set()
        for d in self.diaries:
            if d.sync_seq > self.max_seq:
                raise ValueError(
                    f"Diary row {d.date} sync_seq ({d.sync_seq}) exceeds batch max_seq "
                    f"({self.max_seq})"
                )
            if d.date in seen_dates:
                raise ValueError(f"Duplicate diary date in SyncChangesBatch: {d.date}")
            seen_dates.add(d.date)

        seen_conflicts: set[str] = set()
        for c in self.conflicts:
            if c.sync_seq > self.max_seq:
                raise ValueError(
                    f"Conflict row {c.id} sync_seq ({c.sync_seq}) exceeds batch max_seq "
                    f"({self.max_seq})"
                )
            if c.id in seen_conflicts:
                raise ValueError(f"Duplicate conflict id in SyncChangesBatch: {c.id}")
            seen_conflicts.add(c.id)

        seen_media: set[str] = set()
        for m in self.media:
            if m.sync_seq > self.max_seq:
                raise ValueError(
                    f"Media row {m.id} sync_seq ({m.sync_seq}) exceeds batch max_seq "
                    f"({self.max_seq})"
                )
            if m.id in seen_media:
                raise ValueError(f"Duplicate media id in SyncChangesBatch: {m.id}")
            seen_media.add(m.id)

    @property
    def row_count(self) -> int:
        return len(self.diaries) + len(self.conflicts) + len(self.media)


@dataclass(frozen=True, slots=True)
class BatchApplyResult:
    """Result of atomically merging an incoming SyncChangesBatch into local SQLite."""

    mutated: int
    generated_local_merges: int
    changed_diary_dates: frozenset[LocalDate]
    local_sync_seq: int = 0

    def __post_init__(self) -> None:
        require_sqlite_non_neg_int(self.mutated, "mutated")
        require_sqlite_non_neg_int(self.generated_local_merges, "generated_local_merges")
        require_sqlite_non_neg_int(self.local_sync_seq, "local_sync_seq")


@dataclass(frozen=True, slots=True)
class PushAck:
    """Host acknowledgement returned after applying a client's pushed SyncChangesBatch."""

    host_instance_id: InstanceId
    acked_client_seq: int
    mutated: int
    host_current_seq: int
    requires_repull: bool = False

    def __post_init__(self) -> None:
        require_identifier(str(self.host_instance_id), "host_instance_id")
        require_sqlite_non_neg_int(self.acked_client_seq, "acked_client_seq")
        require_sqlite_non_neg_int(self.mutated, "mutated")
        require_sqlite_non_neg_int(self.host_current_seq, "host_current_seq")


@dataclass(frozen=True, slots=True)
class SyncSummary:
    """Summary counters produced by a completed initiator sync session."""

    peer_instance_id: InstanceId
    rounds: int
    pulled_rows: int
    local_mutated: int
    pushed_rows: int
    remote_mutated: int
    blobs_downloaded: int
    blobs_uploaded: int
    changed_diary_dates: frozenset[LocalDate]
    converged: bool = True
