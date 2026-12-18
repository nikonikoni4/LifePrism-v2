from __future__ import annotations

import re
from datetime import UTC, datetime, timedelta
from typing import Protocol

from lifeprism.shared.ids import InstanceId, UtcTimestamp
from lifeprism.shared.validation import require_valid_utf8

_UTC_US_FMT = "%Y-%m-%dT%H:%M:%S.%fZ"
_UTC_US_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z$")
_UNIX_EPOCH_UTC = datetime(1970, 1, 1, tzinfo=UTC)
_MAX_UTC_DT = datetime(9999, 12, 31, 23, 59, 59, 999999, tzinfo=UTC)
_MAX_UTC_EPOCH_US = (_MAX_UTC_DT - _UNIX_EPOCH_UTC) // timedelta(microseconds=1)

# Deterministic seed anchor for built-in presets so any real user edit/delete always wins LWW.
SEED_TIMESTAMP = UtcTimestamp("2000-01-01T00:00:00.000000Z")
SEED_ACTOR = InstanceId("seed#000000000000")


def epoch_ns_to_utc(epoch_ns: int, *, clamp_max: datetime | None = None) -> datetime:
    """Safely convert integer Unix epoch nanoseconds to UTC datetime without float/OS crashes.

    - Uses exact integer microsecond arithmetic (zero IEEE-754 float64 precision loss).
    - Clamps negative/pre-1970 values to 1970-01-01T00:00:00Z and extreme values to 9999-12-31,
      avoiding Windows MSVC OSError: [Errno 22] and Python OverflowError.
    - When clamp_max is provided, clamps untrusted future timestamps to <= clamp_max (monotonic),
      preventing skewed file mtimes from permanently poisoning monotonic HLC clocks.
    """
    if isinstance(epoch_ns, bool):
        raise TypeError("epoch_ns must be an int, not bool")
    us = epoch_ns // 1_000
    if us <= 0:
        dt = _UNIX_EPOCH_UTC
    elif us >= _MAX_UTC_EPOCH_US:
        dt = _MAX_UTC_DT
    else:
        dt = _UNIX_EPOCH_UTC + timedelta(microseconds=us)

    if clamp_max is not None:
        if clamp_max.tzinfo is None or clamp_max.utcoffset() is None:
            raise ValueError("Naive clamp_max datetime is forbidden; pass a timezone-aware UTC dt.")
        max_utc = clamp_max.astimezone(UTC)
        if dt > max_utc:
            dt = max_utc
    return dt


class ClockPort(Protocol):
    """Injectable clock abstraction so domain/application code never calls datetime.now directly."""

    def now_utc(self) -> datetime: ...


class SystemClock:
    """Production wall-clock adapter returning timezone-aware UTC datetimes."""

    def now_utc(self) -> datetime:
        return datetime.now(UTC)


def format_utc_us(dt: datetime) -> UtcTimestamp:
    """Format a timezone-aware datetime as canonical ISO-8601 UTC with microsecond precision."""
    if dt.tzinfo is None or dt.utcoffset() is None:
        raise ValueError("Naive datetime is forbidden; pass a timezone-aware datetime.")
    return UtcTimestamp(dt.astimezone(UTC).strftime(_UTC_US_FMT))


def parse_utc_us(ts: str) -> datetime:
    """Parse a strict fixed-width microsecond ISO-8601 UTC timestamp string.

    Fixed width (YYYY-MM-DDTHH:MM:SS.ffffffZ) is mandatory so SQLite TEXT
    lexicographic comparisons match chronological order.
    """
    if _UTC_US_RE.match(ts) is None:
        raise ValueError(
            f"Expected canonical UTC timestamp YYYY-MM-DDTHH:MM:SS.ffffffZ, got {ts!r}"
        )
    return datetime.fromisoformat(ts).astimezone(UTC)


def normalize_utc_us(raw: str, *, field_name: str = "timestamp") -> UtcTimestamp:
    """Normalize any timezone-aware ISO-8601 timestamp to canonical 27-char UTC microseconds."""
    require_valid_utf8(raw, field_name)
    cleaned = raw.strip()
    if not cleaned:
        raise ValueError(f"{field_name} must not be empty")
    try:
        dt = datetime.fromisoformat(cleaned)
    except ValueError as exc:
        raise ValueError(f"Invalid ISO-8601 {field_name} timestamp: {raw!r}") from exc
    if dt.tzinfo is None or dt.utcoffset() is None:
        raise ValueError(f"{field_name} must include timezone offset or 'Z', got {raw!r}")
    return format_utc_us(dt.astimezone(UTC))


def hlc_next(now_utc: datetime, prev_ts: UtcTimestamp | None) -> UtcTimestamp:
    """Return a strictly monotonic Hybrid Logical Clock timestamp: max(now_utc, prev_ts + 1us).

    Prevents LWW delete resurrection when a peer's local wall clock runs behind.
    """
    if now_utc.tzinfo is None or now_utc.utcoffset() is None:
        raise ValueError("Naive datetime is forbidden; pass a timezone-aware datetime.")
    now_norm = now_utc.astimezone(UTC)
    if prev_ts is None:
        return format_utc_us(now_norm)
    prev_dt = parse_utc_us(prev_ts)
    if now_norm <= prev_dt:
        return format_utc_us(prev_dt + timedelta(microseconds=1))
    return format_utc_us(now_norm)


def utc_abs_diff_exceeds(a: UtcTimestamp, b: UtcTimestamp, max_seconds: int) -> bool:
    """Return True iff |a - b| strictly exceeds max_seconds (exact microsecond comparison)."""
    if isinstance(max_seconds, bool) or max_seconds < 0:
        raise ValueError(f"max_seconds must be an int >= 0, got {max_seconds!r}")
    return abs(parse_utc_us(a) - parse_utc_us(b)) > timedelta(seconds=max_seconds)
