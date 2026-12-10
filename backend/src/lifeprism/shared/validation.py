from __future__ import annotations

SQLITE_INT64_MAX = (1 << 63) - 1


def normalize_lf(text: str) -> str:
    """Normalize CRLF/CR line endings to canonical LF for cross-platform hash parity."""
    return text.replace("\r\n", "\n").replace("\r", "\n")


def require_valid_utf8(value: str, label: str) -> str:
    """Ensure text contains only valid Unicode scalar values (rejects UTF-16 surrogates)."""
    try:
        value.encode("utf-8")
    except UnicodeEncodeError as exc:
        raise ValueError(
            f"{label} must be valid UTF-8 (unpaired surrogates are forbidden)"
        ) from exc
    return value


def require_identifier(value: str, label: str) -> str:
    """Ensure an identifier is non-empty, valid UTF-8, and free of leading/trailing whitespace."""
    require_valid_utf8(value, label)
    if not value or value != value.strip():
        raise ValueError(
            f"{label} must be non-empty without leading or trailing whitespace, got {value!r}"
        )
    return value


MAX_DEVICE_PREFIX_LENGTH = 32


def require_ascii_device_prefix(value: str, label: str = "device_prefix") -> str:
    """Ensure device_prefix is printable non-whitespace ASCII excluding '#' (<= 32 chars).

    Guarantees generated instance_id values (`<prefix>#<12hex>`) have identical sort order
    across Python str, Swift String, and SQLite BINARY comparisons, and fit inside both
    X.509 CN (<= 64 chars) and RFC 6763 mDNS DNS labels (<= 63 chars).
    """
    if not value or any(ord(ch) < 33 or ord(ch) > 126 or ch == "#" for ch in value):
        raise ValueError(
            f"{label} must be non-empty printable ASCII without whitespace or '#', got {value!r}"
        )
    if len(value) > MAX_DEVICE_PREFIX_LENGTH:
        raise ValueError(f"{label} length {len(value)} exceeds maximum {MAX_DEVICE_PREFIX_LENGTH}")
    return value


def require_sqlite_non_neg_int(value: object, label: str) -> int:
    """Ensure a value is an exact int (not bool) within SQLite signed 64-bit [0, 2^63 - 1]."""
    if isinstance(value, bool) or not isinstance(value, int):
        raise ValueError(f"{label} must be an int (not bool), got {value!r}")
    if value < 0 or value > SQLITE_INT64_MAX:
        raise ValueError(f"{label} must be between 0 and {SQLITE_INT64_MAX}, got {value}")
    return value
