from __future__ import annotations

import sqlite3
from collections.abc import Callable, Iterator
from typing import Protocol

from lifeprism.shared import InstanceId, Sha256Hex, SyncRow, TableApplyOutcome


class SqliteSyncTableAdapter(Protocol):
    """Plugin SPI implemented by each bounded context's infra/ to participate in SQLite sync.

    Adding a new syncable table only requires implementing this explicit-SQL adapter inside that
    context's infra/ layer and registering it in bootstrap.py — zero edits to contexts/sync/.
    """

    @property
    def table_name(self) -> str: ...

    @property
    def apply_order(self) -> int: ...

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

    def validate_row(self, row: SyncRow) -> None: ...

    def apply_row(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        peer_instance_id: InstanceId,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome: ...


class SqliteBlobReferenceProvider(Protocol):
    """Plugin SPI exposing actively referenced content-addressed blob hashes & byte sizes."""

    def active_blob_sizes(
        self,
        conn: sqlite3.Connection,
    ) -> dict[Sha256Hex, frozenset[int]]: ...
