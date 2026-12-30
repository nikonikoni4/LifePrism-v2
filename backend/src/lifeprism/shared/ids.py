from __future__ import annotations

import hashlib
import os
import threading
import time
import uuid
from datetime import date
from typing import NewType

InstanceId = NewType("InstanceId", str)
UtcTimestamp = NewType("UtcTimestamp", str)
LocalDate = NewType("LocalDate", str)
Sha256Hex = NewType("Sha256Hex", str)

_HEX_LOWER = frozenset("0123456789abcdef")

# Monotonic sub-millisecond counter so UUIDv7 values generated within the same
# millisecond remain strictly time-ordered (RFC 9562 Section 6.2, Method 1).
_uuid7_lock = threading.Lock()
_last_ms = 0
_last_seq = 0
_MAX_RAND_A = 0x0FFF


def new_uuid7() -> str:
    """Generate a monotonic RFC 9562 UUIDv7 string using only the standard library."""
    global _last_ms, _last_seq
    with _uuid7_lock:
        now_ms = time.time_ns() // 1_000_000
        if now_ms > _last_ms:
            _last_ms = now_ms
            _last_seq = int.from_bytes(os.urandom(2), "big") & 0x07FF
        elif _last_seq < _MAX_RAND_A:
            _last_seq += 1
        else:
            _last_ms += 1
            _last_seq = 0
        ts_ms = _last_ms
        rand_a = _last_seq

    rand_b = int.from_bytes(os.urandom(8), "big") & 0x3FFFFFFFFFFFFFFF
    value = ((ts_ms & 0xFFFFFFFFFFFF) << 80) | (0x7 << 76) | (rand_a << 64) | (0x2 << 62) | rand_b
    return str(uuid.UUID(int=value))


def sha256_bytes(data: bytes) -> Sha256Hex:
    """Compute lowercase hexadecimal SHA-256 digest of raw bytes."""
    return Sha256Hex(hashlib.sha256(data).hexdigest())


def sha256_text(text: str) -> Sha256Hex:
    """Compute lowercase hexadecimal SHA-256 digest of UTF-8 encoded text."""
    return sha256_bytes(text.encode("utf-8"))


def validate_sha256(value: str) -> Sha256Hex:
    """Validate and narrow a 64-char lowercase hexadecimal SHA-256 string."""
    if len(value) != 64 or any(c not in _HEX_LOWER for c in value):
        raise ValueError(f"Invalid SHA-256 hex string: {value!r}")
    return Sha256Hex(value)


def is_canonical_uuidv7(value: str) -> bool:
    """Return True iff `value` is a canonical 36-char lowercase RFC 9562 UUIDv7 string."""
    if len(value) != 36:
        return False
    if value[8] != "-" or value[13] != "-" or value[18] != "-" or value[23] != "-":
        return False
    if value[14] != "7" or value[19] not in "89ab":
        return False
    for idx, ch in enumerate(value):
        if idx in (8, 13, 18, 23):
            continue
        if ch not in _HEX_LOWER:
            return False
    return True


def parse_local_date(value: str) -> LocalDate:
    """Validate strict YYYY-MM-DD calendar date format."""
    if len(value) != 10 or value[4] != "-" or value[7] != "-":
        raise ValueError(f"Expected YYYY-MM-DD local date, got {value!r}")
    date.fromisoformat(value)
    return LocalDate(value)
