from __future__ import annotations

from dataclasses import dataclass, replace
from datetime import datetime
from types import MappingProxyType
from typing import Literal

from lifeprism.shared import (
    InstanceId,
    InvalidTransitionError,
    LocalDate,
    UtcTimestamp,
    VersionVector,
    canonical_vv,
    dumps_vv,
    hlc_next,
    normalize_lf,
    parse_local_date,
    parse_utc_us,
    require_identifier,
    require_sqlite_non_neg_int,
    require_valid_utf8,
    sha256_text,
    vv_inc,
)

EXTERNAL_MD_SOURCE = InstanceId("win-external-md")


def normalize_diary_content(content_md: str) -> str:
    """Normalize CRLF/CR line endings to canonical LF so Windows/iOS/.md hashes always agree."""
    return normalize_lf(content_md)


def count_words(content_md: str) -> int:
    """Count non-whitespace characters for consistent CJK + Latin diary summaries."""
    return sum(not ch.isspace() for ch in content_md)


def deterministic_conflict_id(
    *,
    diary_date: LocalDate,
    content_hash: str,
    source_device: str,
    source_updated_at: UtcTimestamp,
) -> str:
    """Derive a stable, idempotent conflict copy ID so retries never duplicate conflict rows."""
    raw = f"{diary_date}|{content_hash}|{source_device}|{source_updated_at}"
    return "cf-" + str(sha256_text(raw))[:24]


@dataclass(frozen=True, slots=True)
class DiaryEntry:
    """Core diary aggregate root (one immutable entry per YYYY-MM-DD calendar day)."""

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
                    "Soft-deleted DiaryEntry must have canonical empty content/hash/word_count "
                    "and tombstone dot ('', 0)"
                )
        else:
            require_valid_utf8(self.content_md, "content_md")
            if "\r" in self.content_md:
                raise ValueError("DiaryEntry content_md must use canonical LF line endings")
            expected_hash = str(sha256_text(self.content_md))
            if self.content_hash != expected_hash:
                raise ValueError("DiaryEntry content_hash does not match content_md")
            expected_words = count_words(self.content_md)
            if self.word_count != expected_words:
                raise ValueError("DiaryEntry word_count does not match content_md")
            if not self.dot_actor or self.dot_seq < 1:
                raise ValueError("Active DiaryEntry must have non-empty dot_actor and dot_seq >= 1")
            require_identifier(self.dot_actor, "dot_actor")
            if canonical.get(self.dot_actor, 0) < self.dot_seq:
                raise ValueError(
                    f"Active DiaryEntry vv must observe its own dot "
                    f"({self.dot_actor!r}, {self.dot_seq})"
                )

    @property
    def is_deleted(self) -> bool:
        return self.deleted_at is not None

    @classmethod
    def create(
        cls,
        *,
        diary_date: str,
        content_md: str,
        now_utc: datetime,
        actor: InstanceId,
    ) -> DiaryEntry:
        valid_date = parse_local_date(diary_date)
        normalized = normalize_diary_content(content_md)
        ts = hlc_next(now_utc, None)
        vv = vv_inc({}, str(actor))
        return cls(
            date=valid_date,
            content_md=normalized,
            content_hash=str(sha256_text(normalized)),
            word_count=count_words(normalized),
            dot_actor=str(actor),
            dot_seq=vv[str(actor)],
            vv=vv,
            created_at=ts,
            updated_at=ts,
            updated_by=actor,
            deleted_at=None,
            received_from_peer=None,
            sync_seq=0,
        )

    def edit(
        self,
        *,
        content_md: str,
        now_utc: datetime,
        actor: InstanceId,
    ) -> DiaryEntry:
        """Return a new DiaryEntry updated with monotonic HLC and incremented DVV dot."""
        normalized = normalize_diary_content(content_md)
        ts = hlc_next(now_utc, self.updated_at)
        new_vv = vv_inc(self.vv, str(actor))
        return replace(
            self,
            content_md=normalized,
            content_hash=str(sha256_text(normalized)),
            word_count=count_words(normalized),
            dot_actor=str(actor),
            dot_seq=new_vv[str(actor)],
            vv=new_vv,
            updated_at=ts,
            updated_by=actor,
            deleted_at=None,
            received_from_peer=None,
        )

    def soft_delete(
        self,
        *,
        now_utc: datetime,
        actor: InstanceId,
    ) -> DiaryEntry:
        """Soft-delete entry with canonical tombstone dot ('', 0) and monotonic HLC."""
        if self.is_deleted:
            return self
        ts = hlc_next(now_utc, self.updated_at)
        new_vv = vv_inc(self.vv, str(actor))
        return replace(
            self,
            content_md="",
            content_hash="",
            word_count=0,
            dot_actor="",
            dot_seq=0,
            vv=new_vv,
            updated_at=ts,
            updated_by=actor,
            deleted_at=ts,
            received_from_peer=None,
        )

    def absorb_external_conflict_db_wins(self, *, actor: InstanceId) -> DiaryEntry:
        """Advance VV after winning a Windows .md mirror conflict while preserving original dot.

        Preserving (dot_actor, dot_seq, updated_at, updated_by) ensures another peer that already
        edited on top of this DB version still causally dominates it without creating a ghost copy.
        """
        if self.is_deleted:
            raise InvalidTransitionError(
                f"Cannot absorb external mirror conflict on deleted diary {self.date}"
            )
        new_vv = vv_inc(self.vv, str(actor))
        return replace(
            self,
            vv=new_vv,
            received_from_peer=None,
        )

    def logical_tuple(self) -> tuple[object, ...]:
        return (
            str(self.date),
            self.content_md,
            self.content_hash,
            self.dot_actor,
            self.dot_seq,
            dumps_vv(canonical_vv(self.vv)),
            str(self.updated_at),
            str(self.updated_by),
            str(self.deleted_at) if self.deleted_at is not None else None,
        )


@dataclass(frozen=True, slots=True)
class DiaryConflictCopy:
    """Immutable preserved losing full text from a concurrent diary edit (sync or external .md)."""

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
        require_identifier(self.id, "DiaryConflictCopy id")
        valid_date = parse_local_date(str(self.diary_date))
        require_valid_utf8(self.content_md, "DiaryConflictCopy content_md")
        if "\r" in self.content_md:
            raise ValueError("DiaryConflictCopy content_md must use canonical LF line endings")
        if self.content_hash != str(sha256_text(self.content_md)):
            raise ValueError("DiaryConflictCopy content_hash does not match content_md")
        require_identifier(str(self.source_device), "DiaryConflictCopy source_device")
        require_identifier(str(self.updated_by), "DiaryConflictCopy updated_by")
        if self.received_from_peer is not None:
            require_identifier(str(self.received_from_peer), "DiaryConflictCopy received_from_peer")
        parse_utc_us(self.source_updated_at)
        parse_utc_us(self.created_at)
        parse_utc_us(self.updated_at)
        if self.resolved_at is not None:
            parse_utc_us(self.resolved_at)
        if self.deleted_at is not None:
            parse_utc_us(self.deleted_at)
        require_sqlite_non_neg_int(self.sync_seq, "sync_seq")
        expected_id = deterministic_conflict_id(
            diary_date=valid_date,
            content_hash=self.content_hash,
            source_device=str(self.source_device),
            source_updated_at=self.source_updated_at,
        )
        if self.id != expected_id:
            raise ValueError(
                f"DiaryConflictCopy id mismatch: expected {expected_id!r}, got {self.id!r}"
            )

    @property
    def is_resolved(self) -> bool:
        return self.resolved_at is not None

    @classmethod
    def create(
        cls,
        *,
        diary_date: LocalDate,
        content_md: str,
        source_device: InstanceId,
        source_updated_at: UtcTimestamp,
    ) -> DiaryConflictCopy:
        valid_date = parse_local_date(str(diary_date))
        normalized = normalize_diary_content(content_md)
        content_hash = str(sha256_text(normalized))
        cid = deterministic_conflict_id(
            diary_date=valid_date,
            content_hash=content_hash,
            source_device=str(source_device),
            source_updated_at=source_updated_at,
        )
        return cls(
            id=cid,
            diary_date=valid_date,
            content_md=normalized,
            content_hash=content_hash,
            source_device=source_device,
            source_updated_at=source_updated_at,
            resolved_at=None,
            created_at=source_updated_at,
            updated_at=source_updated_at,
            updated_by=source_device,
            deleted_at=None,
            received_from_peer=None,
            sync_seq=0,
        )

    def resolve(self, *, now_utc: datetime, actor: InstanceId) -> DiaryConflictCopy:
        if self.deleted_at is not None:
            raise InvalidTransitionError(f"Cannot resolve deleted diary conflict copy {self.id}")
        if self.is_resolved:
            return self
        ts = hlc_next(now_utc, self.updated_at)
        return replace(
            self,
            resolved_at=ts,
            updated_at=ts,
            updated_by=actor,
            received_from_peer=None,
        )


@dataclass(frozen=True, slots=True)
class DiskFileStat:
    """Lightweight stat snapshot (mtime_ns + raw byte size) from a single stat syscall."""

    mtime_ns: int
    file_size: int


@dataclass(frozen=True, slots=True)
class DiskDiaryFile:
    """Pure value object representing a local .md diary file read from disk."""

    exists: bool
    content_md: str
    content_hash: str
    mtime_ns: int
    file_size: int = 0
    raw_sha256: str = ""


@dataclass(frozen=True, slots=True)
class BackupFileSnapshot:
    """Raw snapshot of a private pre-overwrite backup file (never decodes UTF-8 eagerly)."""

    exists: bool
    filename: str
    raw_bytes: bytes = b""
    raw_sha256: str = ""
    mtime_ns: int = 0
    file_size: int = 0


class MirrorInvalidTargetError(OSError):
    """Raised when a mirror target path is a directory, symlink, or non-regular file."""


MirrorStatus = Literal["synced", "pending_retry", "needs_review", "disabled"]
MirrorOutboxPhase = Literal[
    "RECONCILE",
    "PREPARED",
    "CAPTURED",
    "APPLIED",
    "CLEANUP_PENDING",
    "NEEDS_REVIEW",
]
MirrorOutboxOpType = Literal["write", "delete"]


@dataclass(frozen=True, slots=True)
class MirrorOutcome:
    """Non-fatal local mirror status reported independently from diary DB commit."""

    status: MirrorStatus
    error_code: str | None = None
    error: str | None = None


@dataclass(frozen=True, slots=True)
class MirrorHealthSnapshot:
    """Unified durable mirror health view derived from persisted outbox & backup checks."""

    pending_count: int
    review_count: int
    errors: dict[LocalDate, str]


@dataclass(frozen=True, slots=True)
class DiaryMirrorState:
    """Windows local-only mirror baseline stored in diary_file_mirror_state."""

    diary_date: LocalDate
    file_mtime_ns: int
    last_mirrored_hash: str
    mirrored_exists: bool
    last_synced_at: UtcTimestamp
    file_size: int = 0


@dataclass(frozen=True, slots=True)
class MirrorOutboxTask:
    """Durable per-date Transactional Outbox row separating latest demand from active plan."""

    diary_date: LocalDate
    desired_diary_sync_seq: int
    phase: MirrorOutboxPhase
    created_at: UtcTimestamp
    updated_at: UtcTimestamp
    op_id: str | None = None
    op_type: MirrorOutboxOpType | None = None
    source_action: str | None = None
    target_diary_sync_seq: int | None = None
    target_content_md: str = ""
    target_content_hash: str = ""
    expected_disk_exists: bool = False
    expected_disk_content_hash: str = ""
    expected_disk_raw_sha256: str = ""
    expected_disk_mtime_ns: int = 0
    expected_disk_size: int = 0
    source_updated_at: UtcTimestamp | None = None
    conflict_id: str | None = None
    backup_filename: str | None = None
    absorbed_disk_raw_sha256: str = ""
    absorbed_disk_content_hash: str = ""
    absorbed_source_updated_at: UtcTimestamp | None = None
    absorbed_conflict_id: str | None = None
    attempts: int = 0
    last_error_code: str | None = None
    last_error: str | None = None
    next_retry_at: UtcTimestamp | None = None
