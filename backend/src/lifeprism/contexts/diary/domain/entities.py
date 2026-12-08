from __future__ import annotations

from dataclasses import dataclass, replace
from datetime import datetime

from lifeprism.shared import (
    InstanceId,
    LocalDate,
    UtcTimestamp,
    VersionVector,
    canonical_vv,
    dumps_vv,
    hlc_next,
    parse_local_date,
    sha256_text,
    vv_inc,
)

EXTERNAL_MD_SOURCE = InstanceId("win-external-md")


def count_words(content_md: str) -> int:
    """Count non-surrounding-whitespace characters for diary list/calendar summaries."""
    return len(content_md.strip())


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


@dataclass(slots=True)
class DiaryEntry:
    """Core diary aggregate root (one entry per YYYY-MM-DD calendar day)."""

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
        ts = hlc_next(now_utc, None)
        vv = vv_inc({}, str(actor))
        return cls(
            date=valid_date,
            content_md=content_md,
            content_hash=str(sha256_text(content_md)),
            word_count=count_words(content_md),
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
        ts = hlc_next(now_utc, self.updated_at)
        new_vv = vv_inc(self.vv, str(actor))
        return replace(
            self,
            content_md=content_md,
            content_hash=str(sha256_text(content_md)),
            word_count=count_words(content_md),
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
            self.word_count,
            self.dot_actor,
            self.dot_seq,
            dumps_vv(canonical_vv(self.vv)),
            str(self.updated_at),
            str(self.updated_by),
            str(self.deleted_at) if self.deleted_at is not None else None,
        )


@dataclass(slots=True)
class DiaryConflictCopy:
    """Preserved losing full text from a concurrent diary edit (sync or external .md)."""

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
        content_hash = str(sha256_text(content_md))
        cid = deterministic_conflict_id(
            diary_date=diary_date,
            content_hash=content_hash,
            source_device=str(source_device),
            source_updated_at=source_updated_at,
        )
        return cls(
            id=cid,
            diary_date=diary_date,
            content_md=content_md,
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
class DiskDiaryFile:
    """Pure value object representing a local .md diary file read from disk."""

    exists: bool
    content_md: str
    content_hash: str
    mtime_ns: int


@dataclass(frozen=True, slots=True)
class DiaryMirrorState:
    """Windows local-only mirror baseline stored in diary_file_mirror_state."""

    diary_date: LocalDate
    file_mtime_ns: int
    last_mirrored_hash: str
    mirrored_exists: bool
    last_synced_at: UtcTimestamp
