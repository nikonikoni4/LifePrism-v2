from __future__ import annotations

import json
from collections.abc import Mapping
from typing import cast

VersionVector = Mapping[str, int]


def _validate_non_negative_int(value: object, *, label: str) -> int:
    # In Python, bool is a subclass of int; explicitly reject booleans.
    if isinstance(value, bool) or not isinstance(value, int):
        raise ValueError(f"{label} must be an int (not bool), got {value!r}")
    if value < 0:
        raise ValueError(f"{label} must be non-negative, got {value}")
    return value


def canonical_vv(vv: VersionVector) -> dict[str, int]:
    """Validate and return a sorted dict copy containing only strictly positive counters."""
    out: dict[str, int] = {}
    for actor, seq in sorted(vv.items()):
        if not actor:
            raise ValueError("VersionVector actor key must be non-empty")
        checked = _validate_non_negative_int(seq, label="VersionVector counter")
        if checked > 0:
            out[actor] = checked
    return out


def vv_get(vv: VersionVector, actor: str) -> int:
    if not actor:
        raise ValueError("VersionVector actor key must be non-empty")
    return canonical_vv(vv).get(actor, 0)


def vv_inc(vv: VersionVector, actor: str) -> dict[str, int]:
    if not actor:
        raise ValueError("VersionVector actor key must be non-empty")
    nxt = canonical_vv(vv)
    nxt[actor] = nxt.get(actor, 0) + 1
    return canonical_vv(nxt)


def vv_merge(a: VersionVector, b: VersionVector) -> dict[str, int]:
    """Point-wise maximum (join-semilattice supremum) of two version vectors."""
    ca = canonical_vv(a)
    cb = canonical_vv(b)
    keys = set(ca.keys()) | set(cb.keys())
    return canonical_vv({k: max(ca.get(k, 0), cb.get(k, 0)) for k in keys})


def vv_leq(a: VersionVector, b: VersionVector) -> bool:
    ca = canonical_vv(a)
    cb = canonical_vv(b)
    return all(seq <= cb.get(actor, 0) for actor, seq in ca.items())


def vv_eq(a: VersionVector, b: VersionVector) -> bool:
    ca = canonical_vv(a)
    cb = canonical_vv(b)
    return ca == cb


def vv_strict_lt(a: VersionVector, b: VersionVector) -> bool:
    ca = canonical_vv(a)
    cb = canonical_vv(b)
    return all(seq <= cb.get(actor, 0) for actor, seq in ca.items()) and ca != cb


def dot_seen(actor: str, seq: int, vv: VersionVector) -> bool:
    """Return True if Dotted Version Vector write dot (actor, seq) is already observed in vv.

    Canonical tombstone dot is ("", 0); active content dots must have non-empty actor and seq >= 1.
    """
    checked_seq = _validate_non_negative_int(seq, label="DVV dot_seq")
    cvv = canonical_vv(vv)
    if actor == "":
        if checked_seq != 0:
            raise ValueError(
                f"Tombstone dot with empty actor must have seq == 0, got {checked_seq}"
            )
        return True
    if checked_seq < 1:
        raise ValueError(f"Active dot for actor {actor!r} must have seq >= 1, got {checked_seq}")
    return checked_seq <= cvv.get(actor, 0)


def dumps_vv(vv: VersionVector) -> str:
    return json.dumps(canonical_vv(vv), separators=(",", ":"), sort_keys=True)


def loads_vv(raw: str) -> dict[str, int]:
    parsed: object = json.loads(raw)
    if not isinstance(parsed, dict):
        raise ValueError("version_json must be a JSON object")
    out: dict[str, int] = {}
    for k, v in cast(dict[object, object], parsed).items():
        if not isinstance(k, str) or not k:
            raise ValueError("version_json keys must be non-empty strings")
        checked = _validate_non_negative_int(v, label="version_json counter")
        if checked > 0:
            out[k] = checked
    return canonical_vv(out)
