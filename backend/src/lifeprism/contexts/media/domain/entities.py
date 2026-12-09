from __future__ import annotations

import re
from dataclasses import dataclass, replace
from datetime import datetime
from typing import Literal, get_args

from lifeprism.shared import (
    InstanceId,
    InvalidTransitionError,
    Sha256Hex,
    UtcTimestamp,
    hlc_next,
    new_uuid7,
    parse_utc_us,
    validate_sha256,
)

MediaKind = Literal["image", "video", "audio", "file"]
VALID_MEDIA_KINDS: frozenset[str] = frozenset(get_args(MediaKind))
_EXT_RE = re.compile(r"^[a-z0-9]{1,16}$")


def normalize_ext(raw_ext: str) -> str:
    """Normalize a file extension (strip leading dots, lowercase ASCII alphanumeric only)."""
    cleaned = raw_ext.strip().lstrip(".").lower()
    if _EXT_RE.match(cleaned) is None:
        raise ValueError(f"Media extension must be 1-16 ASCII alphanumeric chars, got {raw_ext!r}")
    return cleaned


def _require_non_neg_int(value: int, label: str) -> None:
    if isinstance(value, bool) or value < 0:
        raise ValueError(f"{label} must be a non-negative int, got {value!r}")


@dataclass(frozen=True, slots=True)
class MediaAttachment:
    """Immutable shared media attachment metadata (syncable via LWW, delete wins on tie)."""

    id: str
    owner_type: str
    owner_id: str
    sha256: Sha256Hex
    media_kind: MediaKind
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
        if not self.id or not self.id.strip():
            raise ValueError("MediaAttachment id must be non-empty")
        if not self.owner_type or not self.owner_type.strip():
            raise ValueError("MediaAttachment owner_type must be non-empty")
        if not self.owner_id or not self.owner_id.strip():
            raise ValueError("MediaAttachment owner_id must be non-empty")
        validate_sha256(str(self.sha256))
        if self.media_kind not in VALID_MEDIA_KINDS:
            raise ValueError(f"Unsupported media_kind: {self.media_kind!r}")
        if _EXT_RE.match(self.ext) is None:
            raise ValueError(f"MediaAttachment ext must be normalized lowercase, got {self.ext!r}")
        if not self.mime_type or not self.mime_type.strip():
            raise ValueError("MediaAttachment mime_type must be non-empty")
        _require_non_neg_int(self.size_bytes, "size_bytes")
        _require_non_neg_int(self.sort_order, "sort_order")
        _require_non_neg_int(self.sync_seq, "sync_seq")
        if not str(self.updated_by):
            raise ValueError("MediaAttachment updated_by must be non-empty")
        parse_utc_us(self.created_at)
        parse_utc_us(self.updated_at)
        if self.deleted_at is not None:
            parse_utc_us(self.deleted_at)

    @property
    def is_deleted(self) -> bool:
        return self.deleted_at is not None

    @classmethod
    def create(
        cls,
        *,
        owner_type: str,
        owner_id: str,
        sha256: Sha256Hex,
        media_kind: MediaKind,
        ext: str,
        mime_type: str,
        size_bytes: int,
        now_utc: datetime,
        actor: InstanceId,
        sort_order: int = 0,
        transcript_text: str | None = None,
        attachment_id: str | None = None,
    ) -> MediaAttachment:
        ts = hlc_next(now_utc, None)
        return cls(
            id=attachment_id if attachment_id is not None else new_uuid7(),
            owner_type=owner_type.strip(),
            owner_id=owner_id.strip(),
            sha256=validate_sha256(str(sha256)),
            media_kind=media_kind,
            ext=normalize_ext(ext),
            mime_type=mime_type.strip(),
            size_bytes=size_bytes,
            sort_order=sort_order,
            transcript_text=transcript_text,
            created_at=ts,
            updated_at=ts,
            updated_by=actor,
            deleted_at=None,
            received_from_peer=None,
            sync_seq=0,
        )

    def update_transcript(
        self,
        *,
        transcript_text: str | None,
        now_utc: datetime,
        actor: InstanceId,
    ) -> MediaAttachment:
        """Backfill or update ASR transcript text on an active attachment."""
        if self.is_deleted:
            raise InvalidTransitionError(
                f"Cannot update transcript on deleted media attachment {self.id}"
            )
        if self.transcript_text == transcript_text:
            return self
        ts = hlc_next(now_utc, self.updated_at)
        return replace(
            self,
            transcript_text=transcript_text,
            updated_at=ts,
            updated_by=actor,
            received_from_peer=None,
        )

    def update_sort_order(
        self,
        *,
        sort_order: int,
        now_utc: datetime,
        actor: InstanceId,
    ) -> MediaAttachment:
        """Reorder an active attachment monotonically."""
        if self.is_deleted:
            raise InvalidTransitionError(f"Cannot reorder deleted media attachment {self.id}")
        _require_non_neg_int(sort_order, "sort_order")
        if self.sort_order == sort_order:
            return self
        ts = hlc_next(now_utc, self.updated_at)
        return replace(
            self,
            sort_order=sort_order,
            updated_at=ts,
            updated_by=actor,
            received_from_peer=None,
        )

    def soft_delete(self, *, now_utc: datetime, actor: InstanceId) -> MediaAttachment:
        """Soft-delete attachment with monotonic HLC (idempotent when already deleted)."""
        if self.is_deleted:
            return self
        ts = hlc_next(now_utc, self.updated_at)
        return replace(
            self,
            deleted_at=ts,
            updated_at=ts,
            updated_by=actor,
            received_from_peer=None,
        )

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
