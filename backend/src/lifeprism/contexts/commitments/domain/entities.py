from __future__ import annotations

from dataclasses import dataclass
from typing import Literal

from lifeprism.shared import (
    InstanceId,
    UtcTimestamp,
    ValidationError,
    parse_utc_us,
    require_identifier,
)

CommitmentStatus = Literal["active", "completed", "archived"]

_VALID_COMMITMENT_STATUSES: frozenset[str] = frozenset({"active", "completed", "archived"})


@dataclass(frozen=True, slots=True)
class Commitment:
    id: str
    content: str
    value_label: str
    status: CommitmentStatus
    status_note: str
    created_at: UtcTimestamp
    updated_at: UtcTimestamp
    updated_by: InstanceId
    deleted_at: UtcTimestamp | None = None
    received_from_peer: InstanceId | None = None
    sync_seq: int = 0

    def __post_init__(self) -> None:
        require_identifier(self.id, "id")
        body = self.content.strip()
        if not body or body != self.content or len(body) > 500:
            raise ValidationError(
                "content must be trimmed and 1..500 characters",
                code="INVALID_COMMITMENT_CONTENT",
            )
        if len(self.value_label) > 120:
            raise ValidationError(
                "value_label must be at most 120 characters",
                code="INVALID_VALUE_LABEL",
            )
        if self.status not in _VALID_COMMITMENT_STATUSES:
            raise ValidationError(
                f"status must be active/completed/archived, got {self.status!r}",
                code="INVALID_COMMITMENT_STATUS",
            )
        if len(self.status_note) > 300:
            raise ValidationError(
                "status_note must be at most 300 characters",
                code="INVALID_STATUS_NOTE",
            )
        if isinstance(self.sync_seq, bool) or self.sync_seq < 0:
            raise ValidationError("sync_seq must be >= 0", code="INVALID_SYNC_SEQ")
        try:
            parse_utc_us(self.created_at)
            parse_utc_us(self.updated_at)
            if self.deleted_at is not None:
                parse_utc_us(self.deleted_at)
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_TIMESTAMP") from exc
