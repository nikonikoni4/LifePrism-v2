from __future__ import annotations

import json
import re
from collections.abc import Sequence
from dataclasses import dataclass, replace
from datetime import UTC, datetime
from typing import cast

from lifeprism.shared import (
    InstanceId,
    InvalidTransitionError,
    UtcTimestamp,
    format_utc_us,
    hlc_next,
    new_uuid7,
    normalize_lf,
    parse_utc_us,
    require_identifier,
    require_sqlite_non_neg_int,
    require_valid_utf8,
)

MAX_MOOD_CONTENT_CHARS = 50_000
MAX_LEXICON_NAME_CHARS = 32
MAX_TAGS_PER_ENTRY = 50
_HEX_COLOR_RE = re.compile(r"^#[0-9a-f]{6}$")
_ICON_NAME_RE = re.compile(r"^[A-Za-z0-9_-]{1,32}$")

SEED_TIMESTAMP = UtcTimestamp("2000-01-01T00:00:00.000000Z")
SEED_ACTOR = InstanceId("seed#000000000000")

# Deterministic presets aligned with LifeWatch-AI defaults (sort_order ASC: 0 = first).
DEFAULT_MOOD_WORDS_PRESETS: tuple[tuple[str, str, str, str, int, int], ...] = (
    ("preset-word-joy", "喜悦", "Sun", "#fed7aa", 90, 0),
    ("preset-word-calm", "宁静", "Wind", "#d1fae5", 70, 1),
    ("preset-word-pensive", "沉思", "Cloud", "#cbd5e1", 50, 2),
    ("preset-word-anger", "愤怒", "Flame", "#fb7185", 40, 3),
    ("preset-word-guilt", "内疚", "ShieldAlert", "#8589c9", 35, 4),
    ("preset-word-melancholy", "忧郁", "Moon", "#a5b4fc", 30, 5),
    ("preset-word-sorrow", "悲伤", "Heart", "#52525b", 10, 6),
)

DEFAULT_MOOD_FACTORS_PRESETS: tuple[tuple[str, str, int], ...] = (
    ("preset-factor-health", "健康", 0),
    ("preset-factor-fitness", "健身", 1),
    ("preset-factor-self-care", "自我照顾", 2),
    ("preset-factor-hobby", "爱好", 3),
    ("preset-factor-identity", "身份", 4),
    ("preset-factor-mind", "心灵", 5),
    ("preset-factor-community", "社群", 6),
    ("preset-factor-family", "家人", 7),
    ("preset-factor-friends", "朋友", 8),
    ("preset-factor-intimacy", "亲密关系", 9),
    ("preset-factor-dating", "约会", 10),
    ("preset-factor-chores", "家务", 11),
    ("preset-factor-work", "工作", 12),
    ("preset-factor-education", "教育", 13),
    ("preset-factor-travel", "旅行", 14),
    ("preset-factor-weather", "天气", 15),
    ("preset-factor-news", "时事", 16),
    ("preset-factor-money", "金钱", 17),
)


def normalize_score(value: object, label: str = "score") -> int:
    if isinstance(value, bool) or not isinstance(value, int):
        raise ValueError(f"{label} must be an integer between 0 and 100, got {value!r}")
    if value < 0 or value > 100:
        raise ValueError(f"{label} must be between 0 and 100, got {value}")
    return value


def normalize_lexicon_name(raw: str, label: str = "name") -> str:
    require_valid_utf8(raw, label)
    cleaned = raw.strip()
    if not cleaned:
        raise ValueError(f"{label} must not be empty")
    if len(cleaned) > MAX_LEXICON_NAME_CHARS:
        raise ValueError(f"{label} exceeds maximum length of {MAX_LEXICON_NAME_CHARS} chars")
    return cleaned


def normalize_icon_name(raw: str) -> str:
    require_valid_utf8(raw, "icon")
    cleaned = raw.strip()
    if _ICON_NAME_RE.match(cleaned) is None:
        raise ValueError(f"icon must be 1-32 ASCII identifier chars, got {raw!r}")
    return cleaned


def normalize_hex_color(raw: str) -> str:
    require_valid_utf8(raw, "color")
    cleaned = raw.strip().lower()
    if _HEX_COLOR_RE.match(cleaned) is None:
        raise ValueError(f"color must be a 7-char hex string #rrggbb, got {raw!r}")
    return cleaned


def normalize_mood_content(raw: str) -> str:
    require_valid_utf8(raw, "content")
    normalized = normalize_lf(raw)
    if len(normalized) > MAX_MOOD_CONTENT_CHARS:
        raise ValueError(
            f"content length {len(normalized)} exceeds maximum {MAX_MOOD_CONTENT_CHARS} chars"
        )
    return normalized


def normalize_tag_list(tags: Sequence[object], label: str) -> tuple[str, ...]:
    seen: set[str] = set()
    result: list[str] = []
    for raw in tags:
        if not isinstance(raw, str):
            raise ValueError(f"{label} items must be strings, got {type(raw).__name__}")
        cleaned = normalize_lexicon_name(raw, f"{label} item")
        if cleaned not in seen:
            seen.add(cleaned)
            result.append(cleaned)
    if len(result) > MAX_TAGS_PER_ENTRY:
        raise ValueError(f"{label} cannot exceed {MAX_TAGS_PER_ENTRY} items")
    return tuple(result)


def serialize_tags_json(tags: Sequence[str]) -> str:
    """Canonical compact UTF-8 JSON array string for cross-device hash stability."""
    return json.dumps(list(tags), ensure_ascii=False, separators=(",", ":"))


def parse_tags_json(raw_json: str, label: str) -> tuple[str, ...]:
    require_valid_utf8(raw_json, label)
    try:
        parsed: object = json.loads(raw_json)
    except json.JSONDecodeError as exc:
        raise ValueError(f"{label} must be a valid JSON array: {exc}") from exc
    if not isinstance(parsed, list):
        raise ValueError(f"{label} must be a JSON array, got {type(parsed).__name__}")
    raw_items = cast(list[object], parsed)
    return normalize_tag_list(raw_items, label)


def normalize_occurred_at(raw: str | None, *, fallback_utc: datetime) -> UtcTimestamp:
    """Normalize any timezone-aware ISO-8601 timestamp to canonical UTC microseconds."""
    if raw is None:
        return format_utc_us(fallback_utc)
    require_valid_utf8(raw, "occurred_at")
    cleaned = raw.strip()
    if not cleaned:
        raise ValueError("occurred_at must not be empty")
    try:
        dt = datetime.fromisoformat(cleaned)
    except ValueError as exc:
        raise ValueError(f"Invalid ISO-8601 occurred_at timestamp: {raw!r}") from exc
    if dt.tzinfo is None or dt.utcoffset() is None:
        raise ValueError(f"occurred_at must include timezone offset or 'Z', got {raw!r}")
    return format_utc_us(dt.astimezone(UTC))


@dataclass(frozen=True, slots=True)
class MoodEntry:
    """Immutable subjective mood record (LWW + soft-delete, snapshot tags decoupled from lexicons)."""

    id: str
    score: int
    mood_words: tuple[str, ...]
    factors: tuple[str, ...]
    content: str
    occurred_at: UtcTimestamp
    created_at: UtcTimestamp
    updated_at: UtcTimestamp
    updated_by: InstanceId
    deleted_at: UtcTimestamp | None = None
    received_from_peer: InstanceId | None = None
    sync_seq: int = 0

    def __post_init__(self) -> None:
        require_identifier(self.id, "MoodEntry id")
        normalize_score(self.score, "MoodEntry score")
        checked_words = normalize_tag_list(self.mood_words, "MoodEntry mood_words")
        if checked_words != self.mood_words:
            raise ValueError("MoodEntry mood_words must be pre-normalized and deduplicated")
        checked_factors = normalize_tag_list(self.factors, "MoodEntry factors")
        if checked_factors != self.factors:
            raise ValueError("MoodEntry factors must be pre-normalized and deduplicated")
        require_valid_utf8(self.content, "MoodEntry content")
        if "\r" in self.content:
            raise ValueError("MoodEntry content must use canonical LF line endings")
        if len(self.content) > MAX_MOOD_CONTENT_CHARS:
            raise ValueError(f"MoodEntry content exceeds maximum length {MAX_MOOD_CONTENT_CHARS}")
        parse_utc_us(self.occurred_at)
        parse_utc_us(self.created_at)
        parse_utc_us(self.updated_at)
        require_identifier(str(self.updated_by), "MoodEntry updated_by")
        if self.deleted_at is not None:
            parse_utc_us(self.deleted_at)
        if self.received_from_peer is not None:
            require_identifier(str(self.received_from_peer), "MoodEntry received_from_peer")
        require_sqlite_non_neg_int(self.sync_seq, "MoodEntry sync_seq")

    @property
    def is_deleted(self) -> bool:
        return self.deleted_at is not None

    @property
    def mood_words_json(self) -> str:
        return serialize_tags_json(self.mood_words)

    @property
    def factors_json(self) -> str:
        return serialize_tags_json(self.factors)

    @classmethod
    def create(
        cls,
        *,
        score: int,
        mood_words: Sequence[str] = (),
        factors: Sequence[str] = (),
        content: str = "",
        occurred_at: str | None = None,
        now_utc: datetime,
        actor: InstanceId,
        entry_id: str | None = None,
    ) -> MoodEntry:
        checked_id = (
            require_identifier(entry_id, "entry_id") if entry_id is not None else new_uuid7()
        )
        ts = hlc_next(now_utc, None)
        return cls(
            id=checked_id,
            score=normalize_score(score, "score"),
            mood_words=normalize_tag_list(mood_words, "mood_words"),
            factors=normalize_tag_list(factors, "factors"),
            content=normalize_mood_content(content),
            occurred_at=normalize_occurred_at(occurred_at, fallback_utc=now_utc),
            created_at=ts,
            updated_at=ts,
            updated_by=actor,
            deleted_at=None,
            received_from_peer=None,
            sync_seq=0,
        )

    def update(
        self,
        *,
        score: int | None = None,
        mood_words: Sequence[str] | None = None,
        factors: Sequence[str] | None = None,
        content: str | None = None,
        occurred_at: str | None = None,
        now_utc: datetime,
        actor: InstanceId,
    ) -> MoodEntry:
        if self.is_deleted:
            raise InvalidTransitionError(f"Cannot update deleted mood entry {self.id}")
        next_score = normalize_score(score, "score") if score is not None else self.score
        next_words = (
            normalize_tag_list(mood_words, "mood_words")
            if mood_words is not None
            else self.mood_words
        )
        next_factors = (
            normalize_tag_list(factors, "factors") if factors is not None else self.factors
        )
        next_content = normalize_mood_content(content) if content is not None else self.content
        next_occurred = (
            normalize_occurred_at(occurred_at, fallback_utc=now_utc)
            if occurred_at is not None
            else self.occurred_at
        )
        if (
            next_score == self.score
            and next_words == self.mood_words
            and next_factors == self.factors
            and next_content == self.content
            and next_occurred == self.occurred_at
        ):
            return self
        ts = hlc_next(now_utc, self.updated_at)
        return replace(
            self,
            score=next_score,
            mood_words=next_words,
            factors=next_factors,
            content=next_content,
            occurred_at=next_occurred,
            updated_at=ts,
            updated_by=actor,
            received_from_peer=None,
        )

    def soft_delete(self, *, now_utc: datetime, actor: InstanceId) -> MoodEntry:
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


@dataclass(frozen=True, slots=True)
class MoodWord:
    """Personal mood word lexicon entry (LWW + soft-delete, zero FK coupling to entries)."""

    id: str
    name: str
    icon: str
    color: str
    suggested_score: int
    sort_order: int
    created_at: UtcTimestamp
    updated_at: UtcTimestamp
    updated_by: InstanceId
    deleted_at: UtcTimestamp | None = None
    received_from_peer: InstanceId | None = None
    sync_seq: int = 0

    def __post_init__(self) -> None:
        require_identifier(self.id, "MoodWord id")
        if normalize_lexicon_name(self.name, "MoodWord name") != self.name:
            raise ValueError("MoodWord name must be trimmed")
        if normalize_icon_name(self.icon) != self.icon:
            raise ValueError("MoodWord icon must be normalized")
        if normalize_hex_color(self.color) != self.color:
            raise ValueError("MoodWord color must be normalized lowercase #rrggbb")
        normalize_score(self.suggested_score, "MoodWord suggested_score")
        require_sqlite_non_neg_int(self.sort_order, "MoodWord sort_order")
        parse_utc_us(self.created_at)
        parse_utc_us(self.updated_at)
        require_identifier(str(self.updated_by), "MoodWord updated_by")
        if self.deleted_at is not None:
            parse_utc_us(self.deleted_at)
        if self.received_from_peer is not None:
            require_identifier(str(self.received_from_peer), "MoodWord received_from_peer")
        require_sqlite_non_neg_int(self.sync_seq, "MoodWord sync_seq")

    @property
    def is_deleted(self) -> bool:
        return self.deleted_at is not None

    @classmethod
    def create(
        cls,
        *,
        name: str,
        icon: str = "Sparkles",
        color: str = "#94a3b8",
        suggested_score: int = 50,
        sort_order: int = 0,
        now_utc: datetime,
        actor: InstanceId,
        word_id: str | None = None,
    ) -> MoodWord:
        checked_id = require_identifier(word_id, "word_id") if word_id is not None else new_uuid7()
        ts = hlc_next(now_utc, None)
        return cls(
            id=checked_id,
            name=normalize_lexicon_name(name, "name"),
            icon=normalize_icon_name(icon),
            color=normalize_hex_color(color),
            suggested_score=normalize_score(suggested_score, "suggested_score"),
            sort_order=require_sqlite_non_neg_int(sort_order, "sort_order"),
            created_at=ts,
            updated_at=ts,
            updated_by=actor,
            deleted_at=None,
            received_from_peer=None,
            sync_seq=0,
        )

    @classmethod
    def preset(
        cls,
        *,
        word_id: str,
        name: str,
        icon: str,
        color: str,
        suggested_score: int,
        sort_order: int,
    ) -> MoodWord:
        return cls(
            id=require_identifier(word_id, "word_id"),
            name=normalize_lexicon_name(name, "name"),
            icon=normalize_icon_name(icon),
            color=normalize_hex_color(color),
            suggested_score=normalize_score(suggested_score, "suggested_score"),
            sort_order=require_sqlite_non_neg_int(sort_order, "sort_order"),
            created_at=SEED_TIMESTAMP,
            updated_at=SEED_TIMESTAMP,
            updated_by=SEED_ACTOR,
            deleted_at=None,
            received_from_peer=None,
            sync_seq=0,
        )

    def update(
        self,
        *,
        name: str | None = None,
        icon: str | None = None,
        color: str | None = None,
        suggested_score: int | None = None,
        sort_order: int | None = None,
        now_utc: datetime,
        actor: InstanceId,
    ) -> MoodWord:
        if self.is_deleted:
            raise InvalidTransitionError(f"Cannot update deleted mood word {self.id}")
        next_name = normalize_lexicon_name(name, "name") if name is not None else self.name
        next_icon = normalize_icon_name(icon) if icon is not None else self.icon
        next_color = normalize_hex_color(color) if color is not None else self.color
        next_score = (
            normalize_score(suggested_score, "suggested_score")
            if suggested_score is not None
            else self.suggested_score
        )
        next_order = (
            require_sqlite_non_neg_int(sort_order, "sort_order")
            if sort_order is not None
            else self.sort_order
        )
        if (
            next_name == self.name
            and next_icon == self.icon
            and next_color == self.color
            and next_score == self.suggested_score
            and next_order == self.sort_order
        ):
            return self
        ts = hlc_next(now_utc, self.updated_at)
        return replace(
            self,
            name=next_name,
            icon=next_icon,
            color=next_color,
            suggested_score=next_score,
            sort_order=next_order,
            updated_at=ts,
            updated_by=actor,
            received_from_peer=None,
        )

    def soft_delete(self, *, now_utc: datetime, actor: InstanceId) -> MoodWord:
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


@dataclass(frozen=True, slots=True)
class MoodFactor:
    """Personal impact factor lexicon entry (LWW + soft-delete, zero FK coupling to entries)."""

    id: str
    name: str
    sort_order: int
    created_at: UtcTimestamp
    updated_at: UtcTimestamp
    updated_by: InstanceId
    deleted_at: UtcTimestamp | None = None
    received_from_peer: InstanceId | None = None
    sync_seq: int = 0

    def __post_init__(self) -> None:
        require_identifier(self.id, "MoodFactor id")
        if normalize_lexicon_name(self.name, "MoodFactor name") != self.name:
            raise ValueError("MoodFactor name must be trimmed")
        require_sqlite_non_neg_int(self.sort_order, "MoodFactor sort_order")
        parse_utc_us(self.created_at)
        parse_utc_us(self.updated_at)
        require_identifier(str(self.updated_by), "MoodFactor updated_by")
        if self.deleted_at is not None:
            parse_utc_us(self.deleted_at)
        if self.received_from_peer is not None:
            require_identifier(str(self.received_from_peer), "MoodFactor received_from_peer")
        require_sqlite_non_neg_int(self.sync_seq, "MoodFactor sync_seq")

    @property
    def is_deleted(self) -> bool:
        return self.deleted_at is not None

    @classmethod
    def create(
        cls,
        *,
        name: str,
        sort_order: int = 0,
        now_utc: datetime,
        actor: InstanceId,
        factor_id: str | None = None,
    ) -> MoodFactor:
        checked_id = (
            require_identifier(factor_id, "factor_id") if factor_id is not None else new_uuid7()
        )
        ts = hlc_next(now_utc, None)
        return cls(
            id=checked_id,
            name=normalize_lexicon_name(name, "name"),
            sort_order=require_sqlite_non_neg_int(sort_order, "sort_order"),
            created_at=ts,
            updated_at=ts,
            updated_by=actor,
            deleted_at=None,
            received_from_peer=None,
            sync_seq=0,
        )

    @classmethod
    def preset(cls, *, factor_id: str, name: str, sort_order: int) -> MoodFactor:
        return cls(
            id=require_identifier(factor_id, "factor_id"),
            name=normalize_lexicon_name(name, "name"),
            sort_order=require_sqlite_non_neg_int(sort_order, "sort_order"),
            created_at=SEED_TIMESTAMP,
            updated_at=SEED_TIMESTAMP,
            updated_by=SEED_ACTOR,
            deleted_at=None,
            received_from_peer=None,
            sync_seq=0,
        )

    def update(
        self,
        *,
        name: str | None = None,
        sort_order: int | None = None,
        now_utc: datetime,
        actor: InstanceId,
    ) -> MoodFactor:
        if self.is_deleted:
            raise InvalidTransitionError(f"Cannot update deleted mood factor {self.id}")
        next_name = normalize_lexicon_name(name, "name") if name is not None else self.name
        next_order = (
            require_sqlite_non_neg_int(sort_order, "sort_order")
            if sort_order is not None
            else self.sort_order
        )
        if next_name == self.name and next_order == self.sort_order:
            return self
        ts = hlc_next(now_utc, self.updated_at)
        return replace(
            self,
            name=next_name,
            sort_order=next_order,
            updated_at=ts,
            updated_by=actor,
            received_from_peer=None,
        )

    def soft_delete(self, *, now_utc: datetime, actor: InstanceId) -> MoodFactor:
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
