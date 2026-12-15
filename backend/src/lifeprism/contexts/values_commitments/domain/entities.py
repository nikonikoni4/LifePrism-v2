from __future__ import annotations

import math
import re
from dataclasses import dataclass
from typing import Literal

from lifeprism.shared import (
    InstanceId,
    UtcTimestamp,
    ValidationError,
    require_identifier,
)

ScenarioKind = Literal["situation", "role"]
CommitmentStatus = Literal["active", "completed", "archived"]

_VALID_SCENARIO_KINDS: frozenset[str] = frozenset({"situation", "role"})
_VALID_COMMITMENT_STATUSES: frozenset[str] = frozenset({"active", "completed", "archived"})
_HEX_COLOR_RE = re.compile(r"^#[0-9A-Fa-f]{6}$")


def normalize_hex_color(value: str, field: str = "accent") -> str:
    cleaned = value.strip()
    if not _HEX_COLOR_RE.match(cleaned):
        raise ValidationError(
            f"{field} must be a 7-char hex color like #2B4C6F, got {value!r}",
            code="INVALID_COLOR",
        )
    return cleaned.upper()


def hex_to_halo_rgb(hex_color: str) -> str:
    cleaned = normalize_hex_color(hex_color)
    r = int(cleaned[1:3], 16)
    g = int(cleaned[3:5], 16)
    b = int(cleaned[5:7], 16)
    return f"{r}, {g}, {b}"


def normalize_halo_rgb(value: str, fallback_hex: str = "#2B4C6F") -> str:
    cleaned = value.strip()
    if not cleaned:
        return hex_to_halo_rgb(fallback_hex)
    if len(cleaned) > 32:
        raise ValidationError("halo_rgb must be at most 32 characters", code="INVALID_HALO_RGB")
    return cleaned


def _require_finite_float(value: float, field: str) -> float:
    if isinstance(value, bool):
        raise ValidationError(f"{field} must be a number", code="INVALID_NUMBER")
    fval = float(value)
    if not math.isfinite(fval):
        raise ValidationError(f"{field} must be finite", code="INVALID_NUMBER")
    return fval


@dataclass(frozen=True, slots=True)
class CoreValue:
    id: str
    roman: str
    keyword: str
    english: str
    essence: str
    accent: str
    halo_rgb: str
    world_x: float
    world_y: float
    world_z: float
    mobile_x: float
    mobile_y: float
    sort_order: int
    created_at: UtcTimestamp
    updated_at: UtcTimestamp
    updated_by: InstanceId
    deleted_at: UtcTimestamp | None = None
    received_from_peer: InstanceId | None = None
    sync_seq: int = 0

    def __post_init__(self) -> None:
        require_identifier(self.id, "id")
        if len(self.roman) > 16:
            raise ValidationError("roman must be at most 16 characters", code="INVALID_ROMAN")
        kw = self.keyword.strip()
        if not kw or kw != self.keyword or len(kw) > 32:
            raise ValidationError(
                "keyword must be trimmed and 1..32 characters",
                code="INVALID_KEYWORD",
            )
        if len(self.english) > 48:
            raise ValidationError("english must be at most 48 characters", code="INVALID_ENGLISH")
        if len(self.essence) > 400:
            raise ValidationError("essence must be at most 400 characters", code="INVALID_ESSENCE")
        normalize_hex_color(self.accent, "accent")
        normalize_halo_rgb(self.halo_rgb, self.accent)
        _require_finite_float(self.world_x, "world_x")
        _require_finite_float(self.world_y, "world_y")
        _require_finite_float(self.world_z, "world_z")
        _require_finite_float(self.mobile_x, "mobile_x")
        _require_finite_float(self.mobile_y, "mobile_y")
        if isinstance(self.sort_order, bool) or self.sort_order < 0:
            raise ValidationError("sort_order must be >= 0", code="INVALID_SORT_ORDER")
        if isinstance(self.sync_seq, bool) or self.sync_seq < 0:
            raise ValidationError("sync_seq must be >= 0", code="INVALID_SYNC_SEQ")


@dataclass(frozen=True, slots=True)
class ValueScenario:
    id: str
    value_id: str
    kind: ScenarioKind
    context: str
    commitment: str
    practice: str
    quadrant: int
    sort_order: int
    created_at: UtcTimestamp
    updated_at: UtcTimestamp
    updated_by: InstanceId
    deleted_at: UtcTimestamp | None = None
    received_from_peer: InstanceId | None = None
    sync_seq: int = 0

    def __post_init__(self) -> None:
        require_identifier(self.id, "id")
        require_identifier(self.value_id, "value_id")
        if self.kind not in _VALID_SCENARIO_KINDS:
            raise ValidationError(
                f"kind must be 'situation' or 'role', got {self.kind!r}",
                code="INVALID_SCENARIO_KIND",
            )
        ctx = self.context.strip()
        if not ctx or ctx != self.context or len(ctx) > 200:
            raise ValidationError(
                "context must be trimmed and 1..200 characters",
                code="INVALID_CONTEXT",
            )
        cmt = self.commitment.strip()
        if not cmt or cmt != self.commitment or len(cmt) > 400:
            raise ValidationError(
                "commitment must be trimmed and 1..400 characters",
                code="INVALID_COMMITMENT",
            )
        if len(self.practice) > 1000:
            raise ValidationError(
                "practice must be at most 1000 characters",
                code="INVALID_PRACTICE",
            )
        if isinstance(self.quadrant, bool) or not (0 <= self.quadrant <= 3):
            raise ValidationError("quadrant must be 0..3", code="INVALID_QUADRANT")
        if isinstance(self.sort_order, bool) or self.sort_order < 0:
            raise ValidationError("sort_order must be >= 0", code="INVALID_SORT_ORDER")
        if isinstance(self.sync_seq, bool) or self.sync_seq < 0:
            raise ValidationError("sync_seq must be >= 0", code="INVALID_SYNC_SEQ")


@dataclass(frozen=True, slots=True)
class ValueFilament:
    id: str
    from_value_id: str
    to_value_id: str
    tension: float
    created_at: UtcTimestamp
    updated_at: UtcTimestamp
    updated_by: InstanceId
    deleted_at: UtcTimestamp | None = None
    received_from_peer: InstanceId | None = None
    sync_seq: int = 0

    def __post_init__(self) -> None:
        require_identifier(self.id, "id")
        require_identifier(self.from_value_id, "from_value_id")
        require_identifier(self.to_value_id, "to_value_id")
        if self.from_value_id == self.to_value_id:
            raise ValidationError(
                "from_value_id and to_value_id must differ",
                code="INVALID_FILAMENT",
            )
        t = _require_finite_float(self.tension, "tension")
        if not (0.0 <= t <= 1.0):
            raise ValidationError("tension must be between 0.0 and 1.0", code="INVALID_TENSION")
        if isinstance(self.sync_seq, bool) or self.sync_seq < 0:
            raise ValidationError("sync_seq must be >= 0", code="INVALID_SYNC_SEQ")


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
