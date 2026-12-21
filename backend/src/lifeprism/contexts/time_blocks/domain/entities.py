from __future__ import annotations

import re
from dataclasses import dataclass

from lifeprism.shared import (
    InstanceId,
    UtcTimestamp,
    ValidationError,
    normalize_lf,
    parse_utc_us,
    require_identifier,
    require_valid_utf8,
)

_LOWER_HEX_COLOR_RE = re.compile(r"^#[0-9a-f]{6}$")
_ANY_HEX_COLOR_RE = re.compile(r"^#[0-9a-fA-F]{6}$")

TIME_BLOCK_MAX_CONTENT_LEN = 200


def normalize_time_block_color(raw: str) -> str:
    """Validate and normalize a hex color string to strict lowercase '#rrggbb'."""
    cleaned = require_valid_utf8(raw, "color").strip()
    if not _ANY_HEX_COLOR_RE.match(cleaned):
        raise ValidationError(
            f"color must be a 6-digit hex string '#rrggbb', got {raw!r}",
            code="INVALID_TIME_BLOCK_COLOR",
        )
    return cleaned.lower()


def normalize_time_block_content(raw: str) -> str:
    """Normalize LF line endings, trim whitespace, and enforce 1..200 chars."""
    cleaned = normalize_lf(require_valid_utf8(raw, "content")).strip()
    if not cleaned or len(cleaned) > TIME_BLOCK_MAX_CONTENT_LEN:
        raise ValidationError(
            f"content must be trimmed and 1..{TIME_BLOCK_MAX_CONTENT_LEN} characters",
            code="INVALID_TIME_BLOCK_CONTENT",
        )
    return cleaned


@dataclass(frozen=True, slots=True)
class TimeBlock:
    id: str
    content: str
    started_at: UtcTimestamp
    ended_at: UtcTimestamp
    color: str
    created_at: UtcTimestamp
    updated_at: UtcTimestamp
    updated_by: InstanceId
    deleted_at: UtcTimestamp | None = None
    received_from_peer: InstanceId | None = None
    sync_seq: int = 0

    def __post_init__(self) -> None:
        require_identifier(self.id, "id")
        require_valid_utf8(self.content, "content")
        if "\r" in self.content:
            raise ValidationError(
                "content must use LF line endings only",
                code="INVALID_TIME_BLOCK_CONTENT",
            )
        body = self.content.strip()
        if not body or body != self.content or len(body) > TIME_BLOCK_MAX_CONTENT_LEN:
            raise ValidationError(
                f"content must be trimmed and 1..{TIME_BLOCK_MAX_CONTENT_LEN} characters",
                code="INVALID_TIME_BLOCK_CONTENT",
            )
        if not _LOWER_HEX_COLOR_RE.match(self.color):
            raise ValidationError(
                f"color must match ^#[0-9a-f]{{6}}$, got {self.color!r}",
                code="INVALID_TIME_BLOCK_COLOR",
            )
        if isinstance(self.sync_seq, bool) or self.sync_seq < 0:
            raise ValidationError("sync_seq must be >= 0", code="INVALID_SYNC_SEQ")
        try:
            start_us = parse_utc_us(self.started_at)
            end_us = parse_utc_us(self.ended_at)
            parse_utc_us(self.created_at)
            parse_utc_us(self.updated_at)
            if self.deleted_at is not None:
                parse_utc_us(self.deleted_at)
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_TIMESTAMP") from exc
        if end_us <= start_us:
            raise ValidationError(
                "ended_at must be strictly greater than started_at",
                code="INVALID_TIME_BLOCK_RANGE",
            )
