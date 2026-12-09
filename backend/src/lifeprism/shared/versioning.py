from __future__ import annotations

import json
from collections.abc import Mapping
from typing import cast

from lifeprism.shared.validation import require_identifier, require_sqlite_non_neg_int

VersionVector = Mapping[str, int]


def canonical_vv(vv: VersionVector) -> dict[str, int]:
    """Validate and return a sorted dict copy containing only strictly positive counters."""
    out: dict[str, int] = {}
    for actor, seq in sorted(vv.items()):
        require_identifier(actor, "VersionVector actor key")
        checked = require_sqlite_non_neg_int(seq, "VersionVector counter")
        if checked > 0:
            out[actor] = checked
    return out


def vv_get(vv: VersionVector, actor: str) -> int:
    require_identifier(actor, "VersionVector actor key")
    return canonical_vv(vv).get(actor, 0)


def vv_inc(vv: VersionVector, actor: str) -> dict[str, int]:
    require_identifier(actor, "VersionVector actor key")
    nxt = canonical_vv(vv)
    nxt[actor] = require_sqlite_non_neg_int(nxt.get(actor, 0) + 1, "VersionVector counter")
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
    checked_seq = require_sqlite_non_neg_int(seq, "DVV dot_seq")
    cvv = canonical_vv(vv)
    if actor == "":
        if checked_seq != 0:
            raise ValueError(
                f"Tombstone dot with empty actor must have seq == 0, got {checked_seq}"
            )
        return True
    require_identifier(actor, "DVV dot_actor")
    if checked_seq < 1:
        raise ValueError(f"Active dot for actor {actor!r} must have seq >= 1, got {checked_seq}")
    return checked_seq <= cvv.get(actor, 0)


def dumps_vv(vv: VersionVector) -> str:
    return json.dumps(canonical_vv(vv), separators=(",", ":"), sort_keys=True, ensure_ascii=False)


def loads_vv(raw: str) -> dict[str, int]:
    parsed: object = json.loads(raw)
    if not isinstance(parsed, dict):
        raise ValueError("version_json must be a JSON object")
    out: dict[str, int] = {}
    for k, v in cast(dict[object, object], parsed).items():
        if not isinstance(k, str):
            raise ValueError("version_json keys must be non-empty strings")
        require_identifier(k, "version_json key")
        checked = require_sqlite_non_neg_int(v, "version_json counter")
        if checked > 0:
            out[k] = checked
    return canonical_vv(out)
