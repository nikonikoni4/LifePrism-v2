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
    normalize_lf,
    parse_utc_us,
    require_identifier,
    require_sqlite_non_neg_int,
    require_valid_utf8,
    validate_sha256,
)

MediaKind = Literal["image", "video", "audio", "file"]
VALID_MEDIA_KINDS: frozenset[str] = frozenset(get_args(MediaKind))
_EXT_RE = re.compile(r"^[a-z0-9]{1,16}$")
_MIME_RE = re.compile(r"^[a-z0-9][a-z0-9!#$&^_.+-]{0,62}/[a-z0-9][a-z0-9!#$&^_.+-]{0,62}$")


def normalize_ext(raw_ext: str) -> str:
    """Normalize a file extension (strip leading dots, lowercase ASCII alphanumeric only)."""
    require_valid_utf8(raw_ext, "ext")
    cleaned = raw_ext.strip().lstrip(".").lower()
    if _EXT_RE.match(cleaned) is None:
        raise ValueError(f"Media extension must be 1-16 ASCII alphanumeric chars, got {raw_ext!r}")
    return cleaned


def normalize_mime_type(raw_mime: str) -> str:
    """Normalize and validate an RFC 6838 ASCII `type/subtype` MIME string (no params/CTL)."""
    require_valid_utf8(raw_mime, "mime_type")
    cleaned = raw_mime.strip().lower()
    if _MIME_RE.match(cleaned) is None:
        raise ValueError(
            f"Media mime_type must be a valid ASCII type/subtype without parameters, "
            f"got {raw_mime!r}"
        )
    return cleaned


def _normalize_optional_transcript(transcript_text: str | None) -> str | None:
    if transcript_text is None:
        return None
    require_valid_utf8(transcript_text, "transcript_text")
    return normalize_lf(transcript_text)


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
        require_identifier(self.id, "MediaAttachment id")
        require_identifier(self.owner_type, "MediaAttachment owner_type")
        require_identifier(self.owner_id, "MediaAttachment owner_id")
        validate_sha256(str(self.sha256))
        if self.media_kind not in VALID_MEDIA_KINDS:
            raise ValueError(f"Unsupported media_kind: {self.media_kind!r}")
        if _EXT_RE.match(self.ext) is None:
            raise ValueError(f"MediaAttachment ext must be normalized lowercase, got {self.ext!r}")
        if _MIME_RE.match(self.mime_type) is None:
            raise ValueError(
                f"MediaAttachment mime_type must be normalized ASCII type/subtype, "
                f"got {self.mime_type!r}"
            )
        require_sqlite_non_neg_int(self.size_bytes, "size_bytes")
        require_sqlite_non_neg_int(self.sort_order, "sort_order")
        require_sqlite_non_neg_int(self.sync_seq, "sync_seq")
        if self.transcript_text is not None:
            require_valid_utf8(self.transcript_text, "MediaAttachment transcript_text")
            if "\r" in self.transcript_text:
                raise ValueError(
                    "MediaAttachment transcript_text must use canonical LF line endings"
                )
        require_identifier(str(self.updated_by), "MediaAttachment updated_by")
        if self.received_from_peer is not None:
            require_identifier(str(self.received_from_peer), "MediaAttachment received_from_peer")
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
        checked_id = (
            require_identifier(attachment_id, "attachment_id")
            if attachment_id is not None
            else new_uuid7()
        )
        ts = hlc_next(now_utc, None)
        return cls(
            id=checked_id,
            owner_type=require_identifier(owner_type.strip(), "owner_type"),
            owner_id=require_identifier(owner_id.strip(), "owner_id"),
            sha256=validate_sha256(str(sha256)),
            media_kind=media_kind,
            ext=normalize_ext(ext),
            mime_type=normalize_mime_type(mime_type),
            size_bytes=size_bytes,
            sort_order=sort_order,
            transcript_text=_normalize_optional_transcript(transcript_text),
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
        """Backfill or update ASR transcript text on an active attachment (canonical LF)."""
        if self.is_deleted:
            raise InvalidTransitionError(
                f"Cannot update transcript on deleted media attachment {self.id}"
            )
        normalized = _normalize_optional_transcript(transcript_text)
        if self.transcript_text == normalized:
            return self
        ts = hlc_next(now_utc, self.updated_at)
        return replace(
            self,
            transcript_text=normalized,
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
        checked_order = require_sqlite_non_neg_int(sort_order, "sort_order")
        if self.sort_order == checked_order:
            return self
        ts = hlc_next(now_utc, self.updated_at)
        return replace(
            self,
            sort_order=checked_order,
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
