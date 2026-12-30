from __future__ import annotations

from collections.abc import Mapping
from dataclasses import dataclass, field
from types import MappingProxyType
from typing import Literal

from lifeprism.shared import (
    MAX_SYNC_WIRE_BYTES,
    VALID_DEFERRED_REASON_CODES,
    VALID_SYNC_ROLES,
    DeferredReasonCode,
    InstanceId,
    MobileTypeCreationProof,
    RecordTypeDependencyHint,
    Sha256Hex,
    SyncRole,
    SyncRow,
    UtcTimestamp,
    parse_utc_us,
    require_identifier,
    require_sqlite_non_neg_int,
    validate_sha256,
)

SYNC_PROTOCOL_VERSION = 3
SYNC_PROTOCOL_HEADER = "X-LifePrism-Sync-Protocol"
SYNC_SESSION_HEADER = "X-LifePrism-Sync-Session"
SYNC_LEASE_GEN_HEADER = "X-LifePrism-Sync-Lease-Gen"
DEFAULT_LAN_SESSION_TTL_SECONDS = 60.0
MIN_LAN_SESSION_TTL_SECONDS = 10.0
MAX_LAN_SESSION_TTL_SECONDS = 300.0
# 14-char service name (<= 15-char RFC 6335 / Apple Bonjour limit).
MDNS_SERVICE_TYPE = "_lifeprism-sync._tcp.local."
MAX_SYNC_ROUNDS = 16
DEFAULT_MAX_CLOCK_SKEW_SECONDS = 15 * 60  # 15-minute HLC poisoning guard during handshake
DEFAULT_MAX_BLOB_BYTES = 512 * 1024 * 1024  # 512 MiB sanity ceiling per immutable blob
DEFAULT_BLOB_CHUNK_BYTES = 1024 * 1024  # 1 MiB default streaming transfer chunk
MAX_BLOB_CHUNK_BYTES = 4 * 1024 * 1024  # 4 MiB hard ceiling per single RPC chunk
MAX_MISSING_BLOBS_BATCH = 10_000  # Max SHA-256 items per /sync/v1/blobs/missing request
DEFAULT_CHANGES_PAGE_BYTES = 8 * 1024 * 1024  # 8 MiB target soft budget per changes page
MIN_CHANGES_PAGE_BYTES = 64 * 1024  # 64 KiB minimum HTTP client-requested page budget
MAX_CHANGES_PAGE_BYTES = 8 * 1024 * 1024  # 8 MiB maximum HTTP client-requested page budget
MAX_CHANGES_PAYLOAD_BYTES = MAX_SYNC_WIRE_BYTES
MAX_PULL_PAGES_PER_ROUND = 256
MAX_PUSH_PAGES_PER_ROUND = 256

SyncStopReason = Literal["converged", "pull_page_limit", "push_page_limit", "round_limit"]
_VALID_STOP_REASONS: frozenset[str] = frozenset(
    {"converged", "pull_page_limit", "push_page_limit", "round_limit"}
)
OutboxPriority = Literal["interactive", "background_activity", "merge", "lan_relay"]
VALID_OUTBOX_PRIORITIES: frozenset[str] = frozenset(
    {"interactive", "background_activity", "merge", "lan_relay"}
)
DeferredRowStatus = Literal["pending", "resolved", "quarantined"]
VALID_DEFERRED_STATUSES: frozenset[str] = frozenset({"pending", "resolved", "quarantined"})


@dataclass(frozen=True, slots=True)
class LanSyncSessionLease:
    """Explicit generation-fenced LAN sync session lease granted by SyncCoordinator."""

    session_id: str
    peer_instance_id: InstanceId
    lease_generation: int
    expires_at: UtcTimestamp
    ttl_seconds: float

    def __post_init__(self) -> None:
        require_identifier(self.session_id, "session_id")
        require_identifier(str(self.peer_instance_id), "peer_instance_id")
        if isinstance(self.lease_generation, bool) or self.lease_generation < 1:
            raise ValueError(f"lease_generation must be int >= 1, got {self.lease_generation!r}")
        parse_utc_us(self.expires_at)
        if self.ttl_seconds <= 0:
            raise ValueError(f"ttl_seconds must be > 0, got {self.ttl_seconds!r}")


@dataclass(frozen=True, slots=True)
class S3LeaseToken:
    """Exclusive S3 channel lease token granted by SyncCoordinator."""

    owner_id: str
    lease_generation: int

    def __post_init__(self) -> None:
        require_identifier(self.owner_id, "owner_id")
        if isinstance(self.lease_generation, bool) or self.lease_generation < 1:
            raise ValueError(f"lease_generation must be int >= 1, got {self.lease_generation!r}")


@dataclass(frozen=True, slots=True)
class SyncInboundWatermark:
    """Per-(source_scope, source_actor_id) dual inbound watermark separating receipt from resolution."""

    source_scope: str
    source_actor_id: str
    received_through_seq: int = 0
    resolved_through_seq: int = 0
    updated_at: UtcTimestamp | None = None

    def __post_init__(self) -> None:
        require_identifier(self.source_scope, "source_scope")
        require_identifier(self.source_actor_id, "source_actor_id")
        require_sqlite_non_neg_int(self.received_through_seq, "received_through_seq")
        require_sqlite_non_neg_int(self.resolved_through_seq, "resolved_through_seq")
        if self.resolved_through_seq > self.received_through_seq:
            raise ValueError(
                f"resolved_through_seq ({self.resolved_through_seq}) > "
                f"received_through_seq ({self.received_through_seq})"
            )
        if self.updated_at is not None:
            parse_utc_us(self.updated_at)


@dataclass(frozen=True, slots=True)
class SyncDeferredRow:
    """Immutable persisted entry in local-only `sync_deferred_rows`."""

    deferred_id: str
    source_scope: str
    source_actor_id: str
    commit_id: str | None
    table_name: str
    pk: str
    row_sync_seq: int
    trusted_role: SyncRole
    channel_peer_id: InstanceId
    depends_on_table: str
    depends_on_pk: str
    reason_code: DeferredReasonCode
    status: DeferredRowStatus
    last_error: str | None
    created_at: UtcTimestamp
    updated_at: UtcTimestamp

    def __post_init__(self) -> None:
        require_identifier(self.deferred_id, "deferred_id")
        require_identifier(self.source_scope, "source_scope")
        require_identifier(self.source_actor_id, "source_actor_id")
        require_identifier(self.table_name, "table_name")
        require_identifier(self.pk, "pk")
        if require_sqlite_non_neg_int(self.row_sync_seq, "row_sync_seq") < 1:
            raise ValueError("row_sync_seq must be >= 1")
        if self.trusted_role not in VALID_SYNC_ROLES:
            raise ValueError(f"Invalid trusted_role: {self.trusted_role!r}")
        if self.reason_code not in VALID_DEFERRED_REASON_CODES:
            raise ValueError(f"Invalid reason_code: {self.reason_code!r}")
        if self.status not in VALID_DEFERRED_STATUSES:
            raise ValueError(f"Invalid status: {self.status!r}")
        parse_utc_us(self.created_at)
        parse_utc_us(self.updated_at)


@dataclass(frozen=True, slots=True)
class SyncPublishOutboxItem:
    """Versioned per-destination pending publish item."""

    destination_key: str
    table_name: str
    pk: str
    sync_seq: int
    priority: OutboxPriority
    created_at: UtcTimestamp

    def __post_init__(self) -> None:
        require_identifier(self.destination_key, "destination_key")
        require_identifier(self.table_name, "table_name")
        require_identifier(self.pk, "pk")
        if require_sqlite_non_neg_int(self.sync_seq, "sync_seq") < 1:
            raise ValueError("sync_seq must be >= 1")
        if self.priority not in VALID_OUTBOX_PRIORITIES:
            raise ValueError(f"Invalid outbox priority: {self.priority!r}")
        parse_utc_us(self.created_at)


@dataclass(frozen=True, slots=True)
class SyncHello:
    """Handshake descriptor identifying a peer's DB epoch, wall clock, and registered tables."""

    instance_id: InstanceId
    protocol_version: int
    current_sync_seq: int
    server_time_utc: UtcTimestamp
    registered_tables: tuple[str, ...] = ()

    def __post_init__(self) -> None:
        require_identifier(str(self.instance_id), "instance_id")
        ver = require_sqlite_non_neg_int(self.protocol_version, "protocol_version")
        if ver < 1:
            raise ValueError(f"protocol_version must be >= 1, got {self.protocol_version!r}")
        require_sqlite_non_neg_int(self.current_sync_seq, "current_sync_seq")
        parse_utc_us(self.server_time_utc)
        seen: set[str] = set()
        cleaned: list[str] = []
        for raw_table in self.registered_tables:
            tbl = require_identifier(raw_table, "SyncHello registered_tables entry")
            if tbl in seen:
                raise ValueError(f"Duplicate table in SyncHello registered_tables: {tbl!r}")
            seen.add(tbl)
            cleaned.append(tbl)
        object.__setattr__(self, "registered_tables", tuple(sorted(cleaned)))


@dataclass(frozen=True, slots=True)
class SyncCursor:
    """Per-peer incremental sync watermark stored in local-only sync_peer_cursors."""

    peer_instance_id: InstanceId
    last_pulled_seq: int = 0
    last_pushed_seq: int = 0
    last_synced_at: UtcTimestamp | None = None

    def __post_init__(self) -> None:
        require_identifier(str(self.peer_instance_id), "peer_instance_id")
        require_sqlite_non_neg_int(self.last_pulled_seq, "last_pulled_seq")
        require_sqlite_non_neg_int(self.last_pushed_seq, "last_pushed_seq")
        if self.last_synced_at is not None:
            parse_utc_us(self.last_synced_at)


@dataclass(frozen=True, slots=True)
class BlobChunk:
    """Immutable byte slice returned by resumable chunked blob downloads."""

    sha256: Sha256Hex
    offset: int
    total_size: int
    data: bytes
    eof: bool

    def __post_init__(self) -> None:
        validate_sha256(str(self.sha256))
        require_sqlite_non_neg_int(self.offset, "BlobChunk offset")
        require_sqlite_non_neg_int(self.total_size, "BlobChunk total_size")
        end = self.offset + len(self.data)
        if end > self.total_size:
            raise ValueError(
                f"BlobChunk end ({end}) exceeds total_size ({self.total_size}) for {self.sha256}"
            )
        expected_eof = end == self.total_size
        if self.eof != expected_eof:
            raise ValueError(
                f"BlobChunk eof={self.eof!r} inconsistent with offset={self.offset}, "
                f"len={len(self.data)}, total_size={self.total_size}"
            )


@dataclass(frozen=True, slots=True)
class SyncChangesBatch:
    """Table-agnostic immutable incremental delta payload exchanged during pull and push.

    Enforces snapshot integrity across arbitrary registered tables: every row must match its
    table key, satisfy `row.sync_seq <= max_seq`, and have strictly unique `pk` per table.
    """

    from_instance_id: InstanceId
    max_seq: int
    tables: Mapping[str, tuple[SyncRow, ...]] = MappingProxyType({})
    creation_proofs: tuple[MobileTypeCreationProof, ...] = ()
    dependency_hints: tuple[RecordTypeDependencyHint, ...] = ()
    encoded_wire_bytes: bytes | None = field(default=None, compare=False, repr=False)

    def __post_init__(self) -> None:
        require_identifier(str(self.from_instance_id), "from_instance_id")
        require_sqlite_non_neg_int(self.max_seq, "max_seq")

        normalized: dict[str, tuple[SyncRow, ...]] = {}
        for raw_table in sorted(self.tables.keys()):
            table_name = require_identifier(raw_table, "SyncChangesBatch table")
            rows = tuple(self.tables[raw_table])
            seen_pks: set[str] = set()
            for row in rows:
                if row.table != table_name:
                    raise ValueError(
                        f"SyncRow table {row.table!r} does not match batch key {table_name!r}"
                    )
                if row.sync_seq > self.max_seq:
                    raise ValueError(
                        f"Row {table_name}/{row.pk} sync_seq ({row.sync_seq}) exceeds "
                        f"batch max_seq ({self.max_seq})"
                    )
                if row.pk in seen_pks:
                    raise ValueError(
                        f"Duplicate primary key in SyncChangesBatch for {table_name}: {row.pk}"
                    )
                seen_pks.add(row.pk)
            if rows:
                normalized[table_name] = rows
        object.__setattr__(self, "tables", MappingProxyType(normalized))

        seen_proofs: set[str] = set()
        cleaned_proofs: list[MobileTypeCreationProof] = []
        for proof in self.creation_proofs:
            if proof.type_pk in seen_proofs:
                raise ValueError(
                    f"Duplicate creation_proof type_pk in SyncChangesBatch: {proof.type_pk!r}"
                )
            seen_proofs.add(proof.type_pk)
            cleaned_proofs.append(proof)
        cleaned_proofs.sort(key=lambda p: p.type_pk.encode("utf-8"))
        object.__setattr__(self, "creation_proofs", tuple(cleaned_proofs))

        seen_hints: set[tuple[str, str]] = set()
        cleaned_hints: list[RecordTypeDependencyHint] = []
        for hint in self.dependency_hints:
            hkey = (hint.table, hint.pk)
            if hkey in seen_hints:
                raise ValueError(
                    f"Duplicate dependency_hint in SyncChangesBatch: {hint.table}/{hint.pk}"
                )
            seen_hints.add(hkey)
            cleaned_hints.append(hint)
        cleaned_hints.sort(key=lambda h: (h.table.encode("utf-8"), h.pk.encode("utf-8")))
        object.__setattr__(self, "dependency_hints", tuple(cleaned_hints))

    @property
    def row_count(self) -> int:
        return sum(len(rows) for rows in self.tables.values())

    def rows_for(self, table_name: str) -> tuple[SyncRow, ...]:
        return self.tables.get(table_name, ())


@dataclass(frozen=True, slots=True)
class SyncChangesPage:
    """Paginated incremental sync slice with fixed round high-watermark and exact wire bytes."""

    batch: SyncChangesBatch
    upper_seq: int
    current_seq: int
    has_more: bool
    encoded_wire_bytes: bytes | None = field(default=None, compare=False, repr=False)

    def __post_init__(self) -> None:
        require_sqlite_non_neg_int(self.upper_seq, "SyncChangesPage upper_seq")
        require_sqlite_non_neg_int(self.current_seq, "SyncChangesPage current_seq")
        if self.batch.max_seq > self.upper_seq:
            raise ValueError(
                f"SyncChangesPage max_seq ({self.batch.max_seq}) exceeds "
                f"upper_seq ({self.upper_seq})"
            )
        if self.upper_seq > self.current_seq:
            raise ValueError(
                f"SyncChangesPage upper_seq ({self.upper_seq}) exceeds "
                f"current_seq ({self.current_seq})"
            )
        if self.has_more:
            if self.batch.row_count == 0:
                raise ValueError("SyncChangesPage with has_more=True must contain at least one row")
        elif self.batch.max_seq != self.upper_seq:
            raise ValueError(
                f"Final SyncChangesPage (has_more=False) must advance max_seq "
                f"({self.batch.max_seq}) to upper_seq ({self.upper_seq})"
            )


def _freeze_changed_keys(
    raw: Mapping[str, frozenset[str]],
) -> Mapping[str, frozenset[str]]:
    normalized: dict[str, frozenset[str]] = {}
    for table_name in sorted(raw.keys()):
        checked = require_identifier(table_name, "changed_keys_by_table key")
        keys = frozenset(raw[table_name])
        if keys:
            normalized[checked] = keys
    return MappingProxyType(normalized)


@dataclass(frozen=True, slots=True)
class BatchApplyResult:
    """Table-agnostic result of atomically merging an incoming SyncChangesBatch."""

    mutated: int
    generated_local_merges: int
    changed_keys_by_table: Mapping[str, frozenset[str]] = MappingProxyType({})
    local_sync_seq: int = 0
    deferred_count: int = 0
    quarantined_count: int = 0

    def __post_init__(self) -> None:
        require_sqlite_non_neg_int(self.mutated, "mutated")
        require_sqlite_non_neg_int(self.generated_local_merges, "generated_local_merges")
        require_sqlite_non_neg_int(self.local_sync_seq, "local_sync_seq")
        require_sqlite_non_neg_int(self.deferred_count, "deferred_count")
        require_sqlite_non_neg_int(self.quarantined_count, "quarantined_count")
        object.__setattr__(
            self,
            "changed_keys_by_table",
            _freeze_changed_keys(self.changed_keys_by_table),
        )


@dataclass(frozen=True, slots=True)
class PushAck:
    """Host acknowledgement returned after applying a client's pushed SyncChangesBatch."""

    host_instance_id: InstanceId
    acked_client_seq: int
    mutated: int
    host_current_seq: int
    requires_repull: bool = False

    def __post_init__(self) -> None:
        require_identifier(str(self.host_instance_id), "host_instance_id")
        require_sqlite_non_neg_int(self.acked_client_seq, "acked_client_seq")
        require_sqlite_non_neg_int(self.mutated, "mutated")
        require_sqlite_non_neg_int(self.host_current_seq, "host_current_seq")


@dataclass(frozen=True, slots=True)
class BlobSyncSummary:
    """Summary counters produced by a resumable chunked blob sync pass."""

    blobs_downloaded: int = 0
    blobs_uploaded: int = 0
    bytes_downloaded: int = 0
    bytes_uploaded: int = 0
    blobs_skipped_missing: int = 0

    def __post_init__(self) -> None:
        require_sqlite_non_neg_int(self.blobs_downloaded, "blobs_downloaded")
        require_sqlite_non_neg_int(self.blobs_uploaded, "blobs_uploaded")
        require_sqlite_non_neg_int(self.bytes_downloaded, "bytes_downloaded")
        require_sqlite_non_neg_int(self.bytes_uploaded, "bytes_uploaded")
        require_sqlite_non_neg_int(self.blobs_skipped_missing, "blobs_skipped_missing")


@dataclass(frozen=True, slots=True)
class SyncSummary:
    """Table-agnostic summary counters produced by a completed initiator sync session."""

    peer_instance_id: InstanceId
    rounds: int
    pulled_rows: int
    local_mutated: int
    pushed_rows: int
    remote_mutated: int
    blobs_downloaded: int = 0
    blobs_uploaded: int = 0
    bytes_downloaded: int = 0
    bytes_uploaded: int = 0
    blobs_skipped_missing: int = 0
    pull_pages: int = 0
    push_pages: int = 0
    stop_reason: SyncStopReason = "converged"
    changed_keys_by_table: Mapping[str, frozenset[str]] = MappingProxyType({})
    converged: bool = True

    def __post_init__(self) -> None:
        require_identifier(str(self.peer_instance_id), "peer_instance_id")
        require_sqlite_non_neg_int(self.rounds, "rounds")
        require_sqlite_non_neg_int(self.pulled_rows, "pulled_rows")
        require_sqlite_non_neg_int(self.local_mutated, "local_mutated")
        require_sqlite_non_neg_int(self.pushed_rows, "pushed_rows")
        require_sqlite_non_neg_int(self.remote_mutated, "remote_mutated")
        require_sqlite_non_neg_int(self.blobs_downloaded, "blobs_downloaded")
        require_sqlite_non_neg_int(self.blobs_uploaded, "blobs_uploaded")
        require_sqlite_non_neg_int(self.bytes_downloaded, "bytes_downloaded")
        require_sqlite_non_neg_int(self.bytes_uploaded, "bytes_uploaded")
        require_sqlite_non_neg_int(self.blobs_skipped_missing, "blobs_skipped_missing")
        require_sqlite_non_neg_int(self.pull_pages, "pull_pages")
        require_sqlite_non_neg_int(self.push_pages, "push_pages")
        if self.stop_reason not in _VALID_STOP_REASONS:
            raise ValueError(f"Invalid SyncSummary stop_reason: {self.stop_reason!r}")
        object.__setattr__(
            self,
            "changed_keys_by_table",
            _freeze_changed_keys(self.changed_keys_by_table),
        )
