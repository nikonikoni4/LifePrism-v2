from __future__ import annotations

from collections.abc import Mapping
from dataclasses import dataclass
from types import MappingProxyType

from lifeprism.shared import (
    InstanceId,
    Sha256Hex,
    SyncRow,
    UtcTimestamp,
    parse_utc_us,
    require_identifier,
    require_sqlite_non_neg_int,
    validate_sha256,
)

SYNC_PROTOCOL_VERSION = 1
# 14-char service name (<= 15-char RFC 6335 / Apple Bonjour limit).
MDNS_SERVICE_TYPE = "_lifeprism-sync._tcp.local."
MAX_SYNC_ROUNDS = 16
DEFAULT_MAX_CLOCK_SKEW_SECONDS = 15 * 60  # 15-minute HLC poisoning guard during handshake
DEFAULT_MAX_BLOB_BYTES = 512 * 1024 * 1024  # 512 MiB sanity ceiling per immutable blob
DEFAULT_BLOB_CHUNK_BYTES = 1024 * 1024  # 1 MiB default streaming transfer chunk
MAX_BLOB_CHUNK_BYTES = 4 * 1024 * 1024  # 4 MiB hard ceiling per single RPC chunk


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

    @property
    def row_count(self) -> int:
        return sum(len(rows) for rows in self.tables.values())

    def rows_for(self, table_name: str) -> tuple[SyncRow, ...]:
        return self.tables.get(table_name, ())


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

    def __post_init__(self) -> None:
        require_sqlite_non_neg_int(self.mutated, "mutated")
        require_sqlite_non_neg_int(self.generated_local_merges, "generated_local_merges")
        require_sqlite_non_neg_int(self.local_sync_seq, "local_sync_seq")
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

    def __post_init__(self) -> None:
        require_sqlite_non_neg_int(self.blobs_downloaded, "blobs_downloaded")
        require_sqlite_non_neg_int(self.blobs_uploaded, "blobs_uploaded")
        require_sqlite_non_neg_int(self.bytes_downloaded, "bytes_downloaded")
        require_sqlite_non_neg_int(self.bytes_uploaded, "bytes_uploaded")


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
        object.__setattr__(
            self,
            "changed_keys_by_table",
            _freeze_changed_keys(self.changed_keys_by_table),
        )
