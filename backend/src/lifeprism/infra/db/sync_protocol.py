from __future__ import annotations

import sqlite3
from collections.abc import Callable, Iterable, Iterator, Sequence
from dataclasses import dataclass
from typing import Literal, Protocol

from lifeprism.shared import (
    InstanceId,
    Sha256Hex,
    SyncApplyContext,
    SyncPublishItem,
    SyncRole,
    SyncRow,
    TableApplyOutcome,
    UtcTimestamp,
    require_identifier,
    require_sqlite_non_neg_int,
    validate_sha256,
)

BlobPartition = Literal["media", "session_snapshot"]
SyncOutboxPriority = Literal["interactive", "background_activity", "merge", "lan_relay"]


def make_blob_ref_version(
    *,
    owner_table: str,
    owner_pk: str,
    updated_at: UtcTimestamp | str,
    updated_by: InstanceId | str,
    sha256: Sha256Hex | str,
    size_bytes: int,
) -> str:
    """Stable cross-device blob reference version (never includes local sync_seq)."""
    return (
        f"{owner_table}:{owner_pk}|{updated_at}|{updated_by}|"
        f"{validate_sha256(str(sha256))}|{require_sqlite_non_neg_int(size_bytes, 'size_bytes')}"
    )


@dataclass(frozen=True, slots=True)
class ActiveBlobRef:
    """Explicit-partition blob reference extracted from an active synced business row."""

    partition: BlobPartition
    sha256: Sha256Hex
    size_bytes: int
    owner_table: str
    owner_pk: str
    ref_version: str
    local_sync_seq: int | None = None

    def __post_init__(self) -> None:
        if self.partition not in ("media", "session_snapshot"):
            raise ValueError(f"Invalid blob partition: {self.partition!r}")
        validate_sha256(str(self.sha256))
        require_sqlite_non_neg_int(self.size_bytes, "size_bytes")
        require_identifier(self.owner_table, "owner_table")
        require_identifier(self.owner_pk, "owner_pk")
        if not self.ref_version.strip():
            raise ValueError("ref_version must be non-empty")
        if self.local_sync_seq is not None:
            require_sqlite_non_neg_int(self.local_sync_seq, "local_sync_seq")


@dataclass(frozen=True, slots=True)
class AcceptedMobileTypeCreationRecord:
    """Authoritative Windows acceptance record carried in Windows-signed S3 segments."""

    type_pk: str
    creator_instance_id: InstanceId
    event_digest: Sha256Hex
    accepted_at: UtcTimestamp

    def __post_init__(self) -> None:
        require_identifier(self.type_pk, "type_pk")
        require_identifier(str(self.creator_instance_id), "creator_instance_id")
        validate_sha256(str(self.event_digest))
        if not str(self.accepted_at).strip():
            raise ValueError("accepted_at must be non-empty")


class SqliteSyncTableAdapter(Protocol):
    """Plugin SPI implemented by each bounded context's infra/ to participate in SQLite sync.

    Adding a new syncable table only requires implementing this explicit-SQL adapter inside that
    context's infra/ layer (inheriting `BaseSqliteSyncTableAdapter`) and registering it in
    bootstrap.py — zero edits to contexts/sync/.
    """

    @property
    def table_name(self) -> str: ...

    @property
    def apply_order(self) -> int: ...

    @property
    def outbox_priority(self) -> SyncOutboxPriority: ...

    def extract_changes(
        self,
        conn: sqlite3.Connection,
        since_seq: int,
        target_peer_id: InstanceId,
    ) -> tuple[SyncRow, ...]: ...

    def iter_changes(
        self,
        conn: sqlite3.Connection,
        *,
        since_seq: int,
        upper_seq: int,
        target_peer_id: InstanceId,
    ) -> Iterator[SyncRow]: ...

    def iter_changes_for_publish(
        self,
        conn: sqlite3.Connection,
        *,
        since_seq: int,
        upper_seq: int,
        target_peer_id: InstanceId,
        publish_role: SyncRole,
    ) -> Iterator[SyncPublishItem]: ...

    def iter_snapshot_rows(
        self,
        conn: sqlite3.Connection,
    ) -> Iterator[SyncRow]: ...

    def validate_row(self, row: SyncRow) -> None: ...

    def apply_row(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        peer_instance_id: InstanceId,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome: ...

    def apply_row_with_context(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        context: SyncApplyContext,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome: ...


class BaseSqliteSyncTableAdapter:
    """Explicit base class implementing default publish/apply hooks for all 19 sync adapters."""

    @property
    def outbox_priority(self) -> SyncOutboxPriority:
        return "interactive"

    def iter_changes_for_publish(
        self: SqliteSyncTableAdapter,
        conn: sqlite3.Connection,
        *,
        since_seq: int,
        upper_seq: int,
        target_peer_id: InstanceId,
        publish_role: SyncRole,
    ) -> Iterator[SyncPublishItem]:
        _ = publish_role
        for row in self.iter_changes(
            conn,
            since_seq=since_seq,
            upper_seq=upper_seq,
            target_peer_id=target_peer_id,
        ):
            yield SyncPublishItem(row=row)

    def apply_row_with_context(
        self: SqliteSyncTableAdapter,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        context: SyncApplyContext,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        return self.apply_row(
            conn,
            row,
            peer_instance_id=context.channel_peer_id,
            next_sync_seq=next_sync_seq,
        )


class SqliteBlobReferenceProvider(Protocol):
    """Plugin SPI exposing actively referenced content-addressed blobs with explicit partitions."""

    @property
    def table_name(self) -> str: ...

    @property
    def blob_partition(self) -> BlobPartition: ...

    def active_blob_sizes(
        self,
        conn: sqlite3.Connection,
    ) -> dict[Sha256Hex, frozenset[int]]: ...

    def active_blob_refs(
        self,
        conn: sqlite3.Connection,
    ) -> tuple[ActiveBlobRef, ...]: ...

    def active_blob_refs_for_pks(
        self,
        conn: sqlite3.Connection,
        pks: Iterable[str],
    ) -> tuple[ActiveBlobRef, ...]: ...

    def extract_blob_refs_from_row(
        self,
        row: SyncRow,
    ) -> tuple[ActiveBlobRef, ...]: ...


class SqliteAcceptedCreationRegistryPort(Protocol):
    """OCP SPI for carrying authoritative Windows-accepted mobile type creations in S3 segments."""

    @property
    def table_name(self) -> str: ...

    def list_accepted_for_type_pks(
        self,
        conn: sqlite3.Connection,
        type_pks: Iterable[str],
    ) -> tuple[AcceptedMobileTypeCreationRecord, ...]: ...

    def list_all_accepted(
        self,
        conn: sqlite3.Connection,
    ) -> tuple[AcceptedMobileTypeCreationRecord, ...]: ...

    def restore_accepted_in_tx(
        self,
        conn: sqlite3.Connection,
        records: Sequence[AcceptedMobileTypeCreationRecord],
    ) -> int: ...
