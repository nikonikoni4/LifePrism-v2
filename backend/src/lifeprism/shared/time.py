from __future__ import annotations

import re
from datetime import UTC, datetime, timedelta
from typing import Protocol

from lifeprism.shared.ids import UtcTimestamp

_UTC_US_FMT = "%Y-%m-%dT%H:%M:%S.%fZ"
_UTC_US_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z$")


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
