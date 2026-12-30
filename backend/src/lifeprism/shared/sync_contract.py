from __future__ import annotations

import math
from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass, replace
from types import MappingProxyType
from typing import Literal, Protocol, cast

from lifeprism.shared.errors import DomainError
from lifeprism.shared.ids import InstanceId, Sha256Hex, UtcTimestamp, sha256_text, validate_sha256
from lifeprism.shared.time import parse_utc_us
from lifeprism.shared.validation import (
    SQLITE_INT64_MAX,
    require_identifier,
    require_sqlite_non_neg_int,
    require_valid_utf8,
)

SyncScalar = str | int | float | bool | None
# A single changes page has a 16 MiB hard HTTP body ceiling. Record rows keep a
# small fixed margin for the surrounding page, table and deletion metadata so
# a locally accepted row remains transferable after it receives a sync seq.
MAX_SYNC_WIRE_BYTES = 16 * 1024 * 1024
MAX_CUSTOM_RECORD_WIRE_BYTES = MAX_SYNC_WIRE_BYTES - 64 * 1024
SYNC_WIRE_METADATA_RESERVE_BYTES = 512
LwwExtraRankKey = tuple[bool | int | str, ...]
LwwExtraRankFn = Callable[["SyncRow"], LwwExtraRankKey]

_SQLITE_INT64_MIN = -SQLITE_INT64_MAX - 1
_RESERVED_SYNC_COLUMNS = frozenset(
    {
        "created_at",
        "updated_at",
        "updated_by",
        "deleted_at",
        "received_from_peer",
        "sync_seq",
    }
)


_JCS_SIMPLE_ESCAPES: dict[str, str] = {
    '"': '\\"',
    "\\": "\\\\",
    "\b": "\\b",
    "\f": "\\f",
    "\n": "\\n",
    "\r": "\\r",
    "\t": "\\t",
}


def _jcs_string(value: str) -> str:
    """Serialize a valid UTF-8 string per RFC 8785 (JCS): lowercase \\u00xx, never escape '/'."""
    out: list[str] = ['"']
    for ch in value:
        esc = _JCS_SIMPLE_ESCAPES.get(ch)
        if esc is not None:
            out.append(esc)
        elif ord(ch) < 0x20:
            out.append(f"\\u{ord(ch):04x}")
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)


def _jcs_positive_float(m: float) -> str:
    """Format a finite positive IEEE-754 float64 using ECMAScript / RFC 8785 Number::toString."""
    raw = repr(m)
    if "e" in raw:
        mantissa, exp_str = raw.split("e", 1)
        exp = int(exp_str)
    else:
        mantissa = raw
        exp = 0
    if "." in mantissa:
        int_part, frac_part = mantissa.split(".", 1)
    else:
        int_part, frac_part = mantissa, ""
    combined = int_part + frac_part
    stripped_left = combined.lstrip("0")
    leading_zeros = len(combined) - len(stripped_left)
    s = stripped_left.rstrip("0")
    k = len(s)
    n = len(int_part) - leading_zeros + exp

    if k <= n <= 21:
        return s + ("0" * (n - k))
    if 0 < n < k:
        return f"{s[:n]}.{s[n:]}"
    if -6 < n <= 0:
        return f"0.{'0' * (-n)}{s}"
    exp_val = n - 1
    exp_sign = "+" if exp_val >= 0 else "-"
    if k == 1:
        return f"{s}e{exp_sign}{abs(exp_val)}"
    return f"{s[0]}.{s[1:]}e{exp_sign}{abs(exp_val)}"


def _jcs_scalar(value: SyncScalar) -> str:
    if value is None:
        return "null"
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float):
        if value == 0.0:
            return "0"
        if value < 0.0:
            return "-" + _jcs_positive_float(-value)
        return _jcs_positive_float(value)
    return _jcs_string(value)


def _jcs_flat_object(items: Mapping[str, SyncScalar]) -> str:
    parts = [
        f"{_jcs_string(k)}:{_jcs_scalar(v)}"
        for k, v in sorted(items.items(), key=lambda kv: kv[0].encode("utf-8"))
    ]
    return "{" + ",".join(parts) + "}"


def canonical_json_value(value: object) -> str:
    """Serialize nested JSON values per RFC 8785 (JCS) for cross-language JSON-in-TEXT parity.

    Supports None, bool, SQLite int64, finite float (ECMAScript Number::toString: -0.0 -> 0,
    1.0 -> 1), valid UTF-8 str (never escapes '/'), lists/tuples, and string-keyed mappings
    (keys ordered by UTF-8 byte order).
    """
    if value is None or isinstance(value, bool):
        return _jcs_scalar(value)
    if isinstance(value, int):
        if value < _SQLITE_INT64_MIN or value > SQLITE_INT64_MAX:
            raise ValueError(f"Canonical JSON int exceeds signed 64-bit SQLite range: {value}")
        return str(value)
    if isinstance(value, float):
        if not math.isfinite(value):
            raise ValueError(f"Canonical JSON float must be finite, got {value!r}")
        return _jcs_scalar(0.0 if value == 0.0 else value)
    if isinstance(value, str):
        require_valid_utf8(value, "Canonical JSON string")
        return _jcs_string(value)
    if isinstance(value, Mapping):
        entries: list[tuple[str, object]] = []
        raw_mapping = cast(Mapping[object, object], value)
        for raw_key, item in raw_mapping.items():
            if not isinstance(raw_key, str):
                raise ValueError(
                    f"Canonical JSON object keys must be str, got {type(raw_key).__name__}"
                )
            require_valid_utf8(raw_key, "Canonical JSON key")
            entries.append((raw_key, item))
        entries.sort(key=lambda kv: kv[0].encode("utf-8"))
        return (
            "{" + ",".join(f"{_jcs_string(k)}:{canonical_json_value(v)}" for k, v in entries) + "}"
        )
    if isinstance(value, Sequence) and not isinstance(value, (bytes, bytearray)):
        seq_items = cast(Sequence[object], value)
        return "[" + ",".join(canonical_json_value(item) for item in seq_items) + "]"
    raise ValueError(f"Unsupported type for canonical JSON: {type(value).__name__}")


def _validate_sync_scalar(key: str, value: object) -> SyncScalar:
    if value is None or isinstance(value, bool):
        return value
    if isinstance(value, int):
        if value < _SQLITE_INT64_MIN or value > SQLITE_INT64_MAX:
            raise ValueError(
                f"SyncRow payload[{key!r}] int exceeds signed 64-bit SQLite range: {value}"
            )
        return value
    if isinstance(value, float):
        if not math.isfinite(value):
            raise ValueError(f"SyncRow payload[{key!r}] float must be finite, got {value!r}")
        # Canonicalize IEEE-754 negative zero (-0.0) to 0.0 for cross-language JSON hash parity.
        return 0.0 if value == 0.0 else value
    if isinstance(value, str):
        require_valid_utf8(value, f"SyncRow payload[{key!r}]")
        return value
    raise ValueError(
        f"SyncRow payload[{key!r}] must be str|int|float|bool|None, got {type(value).__name__}"
    )


@dataclass(frozen=True, slots=True)
class SyncRow:
    """Table-agnostic immutable wire/storage snapshot for any syncable LifePrism row.

    Every syncable table carries one TEXT primary key (`pk`), flat SQLite-compatible `payload`
    columns, and the 6 mandatory LifePrism sync columns (`created_at`, `updated_at`,
    `updated_by`, `deleted_at`, `received_from_peer`, `sync_seq`).
    """

    table: str
    pk: str
    payload: Mapping[str, SyncScalar]
    created_at: UtcTimestamp
    updated_at: UtcTimestamp
    updated_by: InstanceId
    deleted_at: UtcTimestamp | None = None
    received_from_peer: InstanceId | None = None
    sync_seq: int = 0

    def __post_init__(self) -> None:
        require_identifier(self.table, "SyncRow table")
        require_identifier(self.pk, "SyncRow pk")
        parse_utc_us(self.created_at)
        parse_utc_us(self.updated_at)
        require_identifier(str(self.updated_by), "SyncRow updated_by")
        if self.deleted_at is not None:
            parse_utc_us(self.deleted_at)
        if self.received_from_peer is not None:
            require_identifier(str(self.received_from_peer), "SyncRow received_from_peer")
        require_sqlite_non_neg_int(self.sync_seq, "SyncRow sync_seq")

        cleaned_payload: dict[str, SyncScalar] = {}
        for raw_key in sorted(self.payload.keys()):
            key = require_identifier(raw_key, "SyncRow payload key")
            if key in _RESERVED_SYNC_COLUMNS:
                raise ValueError(f"SyncRow payload must not duplicate reserved sync column {key!r}")
            cleaned_payload[key] = _validate_sync_scalar(key, self.payload[raw_key])
        object.__setattr__(self, "payload", MappingProxyType(cleaned_payload))

    @property
    def is_deleted(self) -> bool:
        return self.deleted_at is not None

    def canonical_json(self) -> str:
        """Return deterministic RFC 8785 (JCS) UTF-8 canonical JSON of logical row state.

        Cross-language wire contract (Python <-> Swift):
        - UTF-8 encoded, keys ordered by UTF-8 byte order (identical to Unicode scalar order),
          compact separators (`,` and `:`), lowercase `\\u00xx` control escapes, NEVER escape `/`.
        - Numbers follow ECMAScript / RFC 8785 Section 3.2.2.3 (`0.0`, `-0.0`, and `0` all format
          as `0`; `1.0` formats as `1`; `1e-5` formats as `0.00001`; `1e-7` formats as `1e-7`),
          eliminating Python vs Swift JSON float and int/float round-trip hash divergence.
        - Unambiguously separates None (`null`), empty string (`""`), bool, number, and str.
        """
        deleted = _jcs_string(str(self.deleted_at)) if self.deleted_at is not None else "null"
        return (
            "{"
            f'"deleted_at":{deleted},'
            f'"payload":{_jcs_flat_object(self.payload)},'
            f'"pk":{_jcs_string(self.pk)},'
            f'"table":{_jcs_string(self.table)},'
            f'"updated_at":{_jcs_string(str(self.updated_at))},'
            f'"updated_by":{_jcs_string(str(self.updated_by))}'
            "}"
        )

    def canonical_hash(self) -> Sha256Hex:
        """SHA-256 digest of canonical_json() for portable fixed-size tie-breaking."""
        return sha256_text(self.canonical_json())

    def estimated_wire_bytes(self) -> int:
        """Conservative UTF-8 size estimate for one SyncRowWire JSON object.

        ``canonical_json`` contains the payload and the variable row metadata.
        The wire object adds created_at, received_from_peer, sync_seq and their
        JSON keys. The fixed reserve covers those fields and the JSON envelope.
        """
        return len(self.canonical_json().encode("utf-8")) + SYNC_WIRE_METADATA_RESERVE_BYTES


def lww_rank(
    row: SyncRow,
    *,
    extra_rank: LwwExtraRankFn | None = None,
) -> tuple[str, bool, LwwExtraRankKey, str, str, str]:
    """Strict total-order LWW rank: updated_at -> delete beats active -> extra -> actor -> hash.

    Portable to Swift (UTF-8 byte order) and provably bijective on canonical_json() so any two
    logically distinct rows always compare strictly unequal without hand-listing every column.
    """
    extra: LwwExtraRankKey = extra_rank(row) if extra_rank is not None else ()
    canon = row.canonical_json()
    return (
        str(row.updated_at),
        row.is_deleted,
        extra,
        str(row.updated_by),
        str(sha256_text(canon)),
        canon,
    )


def merge_lww_row(
    local: SyncRow | None,
    remote: SyncRow,
    peer_instance_id: InstanceId,
    *,
    extra_rank: LwwExtraRankFn | None = None,
) -> tuple[SyncRow, bool]:
    """Symmetric product join-semilattice LWW merge for any standard syncable table.

    - Preserves earliest created_at symmetrically regardless of winner.
    - Guarantees commutativity, associativity, idempotency, and delete-beats-active on ties.
    """
    if local is None:
        return replace(remote, received_from_peer=peer_instance_id), True
    if local.table != remote.table or local.pk != remote.pk:
        raise ValueError(
            f"Cannot merge mismatched SyncRows: "
            f"({local.table!r}, {local.pk!r}) vs ({remote.table!r}, {remote.pk!r})"
        )

    created = (
        local.created_at if str(local.created_at) <= str(remote.created_at) else remote.created_at
    )
    if local.canonical_json() == remote.canonical_json():
        if created != local.created_at:
            return replace(local, created_at=created, received_from_peer=peer_instance_id), True
        return local, False

    if lww_rank(remote, extra_rank=extra_rank) <= lww_rank(local, extra_rank=extra_rank):
        if created != local.created_at:
            return replace(local, created_at=created, received_from_peer=None), True
        return local, False

    # If local contributed an earlier created_at, peer lacks this combined row -> local merge.
    origin = None if created != remote.created_at else peer_instance_id
    return replace(remote, created_at=created, received_from_peer=origin), True


@dataclass(frozen=True, slots=True)
class TableApplyOutcome:
    """Atomic per-row merge result returned by a table sync adapter to SqliteSyncStore."""

    mutated: int
    generated_local_merges: int
    changed_keys_by_table: Mapping[str, frozenset[str]] = MappingProxyType({})

    def __post_init__(self) -> None:
        require_sqlite_non_neg_int(self.mutated, "TableApplyOutcome mutated")
        require_sqlite_non_neg_int(
            self.generated_local_merges,
            "TableApplyOutcome generated_local_merges",
        )
        normalized: dict[str, frozenset[str]] = {}
        for table_name in sorted(self.changed_keys_by_table.keys()):
            require_identifier(table_name, "changed_keys_by_table table")
            keys = frozenset(self.changed_keys_by_table[table_name])
            if keys:
                normalized[table_name] = keys
        object.__setattr__(self, "changed_keys_by_table", MappingProxyType(normalized))


class PreSyncHookPort(Protocol):
    """Table-agnostic hook triggered before reading local sync deltas."""

    def before_sync_read(self) -> None: ...


class PostSyncHookPort(Protocol):
    """Table-agnostic hook triggered after incoming sync batches commit.

    Implementations subscribe to whichever table names they care about in `changed_keys_by_table`
    and return True if their side effect mutated local syncable DB rows (requiring peer repull).
    """

    def on_sync_applied(
        self,
        changed_keys_by_table: Mapping[str, frozenset[str]],
    ) -> bool: ...


SyncRole = Literal["windows_primary", "mobile_client"]
VALID_SYNC_ROLES: frozenset[str] = frozenset({"windows_primary", "mobile_client"})

DeferredReasonCode = Literal[
    "MISSING_TYPE",
    "STALE_TYPE_SCHEMA",
    "INVALID_FIELD_VALUE",
    "IMMUTABLE_FIELD_VIOLATION",
    "UNVERIFIED_LEGACY_TYPE_CREATION",
]
VALID_DEFERRED_REASON_CODES: frozenset[str] = frozenset(
    {
        "MISSING_TYPE",
        "STALE_TYPE_SCHEMA",
        "INVALID_FIELD_VALUE",
        "IMMUTABLE_FIELD_VIOLATION",
        "UNVERIFIED_LEGACY_TYPE_CREATION",
    }
)


def compute_mobile_type_creation_digest(row: SyncRow) -> Sha256Hex:
    """Compute the frozen RFC 8785 (JCS) SHA-256 digest of a mobile type creation event."""
    event_obj: dict[str, object] = {
        "created_at": str(row.created_at),
        "creator_instance_id": str(row.updated_by),
        "payload": dict(row.payload),
        "pk": row.pk,
        "updated_at": str(row.updated_at),
        "updated_by": str(row.updated_by),
    }
    return sha256_text(canonical_json_value(event_obj))


@dataclass(frozen=True, slots=True)
class MobileTypeCreationProof:
    """Immutable proof binding a mobile-created custom_record_types row to its creator and digest."""

    type_pk: str
    creator_instance_id: InstanceId
    event_digest: Sha256Hex

    def __post_init__(self) -> None:
        require_identifier(self.type_pk, "MobileTypeCreationProof type_pk")
        require_identifier(
            str(self.creator_instance_id), "MobileTypeCreationProof creator_instance_id"
        )
        validate_sha256(str(self.event_digest))

    @classmethod
    def for_row(cls, row: SyncRow) -> MobileTypeCreationProof:
        return cls(
            type_pk=row.pk,
            creator_instance_id=row.updated_by,
            event_digest=compute_mobile_type_creation_digest(row),
        )


@dataclass(frozen=True, slots=True)
class RecordTypeDependencyHint:
    """Sender-declared LWW rank tuple & digest of the parent type row for a custom record."""

    table: str
    pk: str
    depends_on_table: str
    depends_on_pk: str
    type_updated_at: UtcTimestamp
    type_deleted_at: UtcTimestamp | None
    type_updated_by: InstanceId
    type_schema_digest: Sha256Hex

    def __post_init__(self) -> None:
        require_identifier(self.table, "RecordTypeDependencyHint table")
        require_identifier(self.pk, "RecordTypeDependencyHint pk")
        require_identifier(self.depends_on_table, "RecordTypeDependencyHint depends_on_table")
        require_identifier(self.depends_on_pk, "RecordTypeDependencyHint depends_on_pk")
        parse_utc_us(self.type_updated_at)
        if self.type_deleted_at is not None:
            parse_utc_us(self.type_deleted_at)
        require_identifier(str(self.type_updated_by), "RecordTypeDependencyHint type_updated_by")
        validate_sha256(str(self.type_schema_digest))


def lww_type_version_reached(
    local_type_row: SyncRow,
    hint: RecordTypeDependencyHint,
) -> bool:
    """Return True iff local_type_row has reached or surpassed the sender's declared type version.

    Compares by exact digest first, then by the 4-field LWW rank tuple:
    `(updated_at, is_deleted, updated_by_utf8, canonical_hash)`.
    """
    local_digest = str(local_type_row.canonical_hash())
    hint_digest = str(hint.type_schema_digest)
    if local_digest == hint_digest:
        return True
    local_key = (
        str(local_type_row.updated_at).encode("utf-8"),
        local_type_row.is_deleted,
        str(local_type_row.updated_by).encode("utf-8"),
        local_digest.encode("utf-8"),
    )
    hint_key = (
        str(hint.type_updated_at).encode("utf-8"),
        hint.type_deleted_at is not None,
        str(hint.type_updated_by).encode("utf-8"),
        hint_digest.encode("utf-8"),
    )
    return local_key >= hint_key


@dataclass(frozen=True, slots=True)
class SyncPublishItem:
    """One extracted sync row plus optional v3 creation proof and/or parent dependency hint."""

    row: SyncRow
    creation_proof: MobileTypeCreationProof | None = None
    dependency_hint: RecordTypeDependencyHint | None = None


@dataclass(frozen=True, slots=True)
class SyncApplyContext:
    """Explicit authenticated apply context decoupling peer identity from direct channel echo."""

    peer_instance_id: InstanceId
    trusted_role: SyncRole
    channel_peer_id: InstanceId
    source_scope: str
    source_actor_id: str
    restore_mode: bool = False
    commit_id: str | None = None
    creation_proofs: Mapping[str, MobileTypeCreationProof] = MappingProxyType({})
    dependency_hints: Mapping[tuple[str, str], RecordTypeDependencyHint] = MappingProxyType({})
    is_deferred_replay: bool = False
    received_at: UtcTimestamp | None = None

    def __post_init__(self) -> None:
        require_identifier(str(self.peer_instance_id), "SyncApplyContext peer_instance_id")
        if self.trusted_role not in VALID_SYNC_ROLES:
            raise ValueError(f"Invalid SyncApplyContext trusted_role: {self.trusted_role!r}")
        require_identifier(str(self.channel_peer_id), "SyncApplyContext channel_peer_id")
        require_identifier(self.source_scope, "SyncApplyContext source_scope")
        require_identifier(self.source_actor_id, "SyncApplyContext source_actor_id")
        if self.received_at is not None:
            parse_utc_us(self.received_at)
        object.__setattr__(self, "creation_proofs", MappingProxyType(dict(self.creation_proofs)))
        object.__setattr__(self, "dependency_hints", MappingProxyType(dict(self.dependency_hints)))

    @classmethod
    def for_lan_push(
        cls,
        *,
        peer_instance_id: InstanceId,
        trusted_role: SyncRole = "mobile_client",
        creation_proofs: Sequence[MobileTypeCreationProof] = (),
        dependency_hints: Sequence[RecordTypeDependencyHint] = (),
    ) -> SyncApplyContext:
        return cls(
            peer_instance_id=peer_instance_id,
            trusted_role=trusted_role,
            channel_peer_id=peer_instance_id,
            source_scope=f"lan_push:{peer_instance_id}",
            source_actor_id=str(peer_instance_id),
            creation_proofs={p.type_pk: p for p in creation_proofs},
            dependency_hints={(h.table, h.pk): h for h in dependency_hints},
        )

    @classmethod
    def for_lan_pull(
        cls,
        *,
        peer_instance_id: InstanceId,
        trusted_role: SyncRole,
        creation_proofs: Sequence[MobileTypeCreationProof] = (),
        dependency_hints: Sequence[RecordTypeDependencyHint] = (),
    ) -> SyncApplyContext:
        return cls(
            peer_instance_id=peer_instance_id,
            trusted_role=trusted_role,
            channel_peer_id=peer_instance_id,
            source_scope=f"lan_pull:{peer_instance_id}",
            source_actor_id=str(peer_instance_id),
            creation_proofs={p.type_pk: p for p in creation_proofs},
            dependency_hints={(h.table, h.pk): h for h in dependency_hints},
        )


class DeferredSyncDependencyError(DomainError):
    """Raised by a table adapter when a row must be persisted to sync_deferred_rows."""

    def __init__(
        self,
        message: str,
        *,
        reason_code: DeferredReasonCode,
        depends_on_table: str,
        depends_on_pk: str,
        quarantine: bool = False,
        required_hint: RecordTypeDependencyHint | None = None,
    ) -> None:
        if reason_code not in VALID_DEFERRED_REASON_CODES:
            raise ValueError(f"Invalid deferred reason_code: {reason_code!r}")
        super().__init__(message, code=reason_code)
        self.reason_code: DeferredReasonCode = reason_code
        self.depends_on_table = depends_on_table
        self.depends_on_pk = depends_on_pk
        self.quarantine = quarantine
        self.required_hint = required_hint
