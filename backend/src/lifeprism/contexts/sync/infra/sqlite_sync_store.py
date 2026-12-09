from __future__ import annotations

import sqlite3
from collections.abc import Sequence

from lifeprism.contexts.sync.domain import (
    BatchApplyResult,
    SyncChangesBatch,
    SyncCursor,
)
from lifeprism.infra.db import (
    Database,
    SqliteBlobReferenceProvider,
    SqliteSyncTableAdapter,
)
from lifeprism.shared import (
    InstanceId,
    Sha256Hex,
    SyncRow,
    UtcTimestamp,
    ValidationError,
    format_utc_us,
    require_identifier,
    require_sqlite_non_neg_int,
)


def _read_seq_from_conn(conn: sqlite3.Connection) -> int:
    row = conn.execute("SELECT value FROM local_meta WHERE key = 'current_sync_seq'").fetchone()
    return int(row["value"]) if row is not None else 0


class SqliteSyncStore:
    """Table-agnostic SQLite SyncStorePort orchestrated via registered table adapter plugins.

    Open for extension (register new SqliteSyncTableAdapter plugins in bootstrap.py),
    closed for modification (zero business-table SQL or context knowledge inside contexts/sync/).
    """

    def __init__(
        self,
        db: Database,
        *,
        adapters: Sequence[SqliteSyncTableAdapter],
        blob_providers: Sequence[SqliteBlobReferenceProvider] = (),
    ) -> None:
        if not adapters:
            raise ValueError("SqliteSyncStore requires at least one SqliteSyncTableAdapter")
        by_table: dict[str, SqliteSyncTableAdapter] = {}
        for adapter in adapters:
            name = require_identifier(adapter.table_name, "adapter.table_name")
            if name in by_table:
                raise ValueError(f"Duplicate SqliteSyncTableAdapter registered for table {name!r}")
            by_table[name] = adapter

        self._db = db
        self._adapters_by_table = by_table
        self._ordered_adapters = tuple(
            sorted(adapters, key=lambda a: (a.apply_order, a.table_name))
        )
        self._blob_providers = tuple(blob_providers)

    @property
    def instance_id(self) -> InstanceId:
        return self._db.instance_id

    @property
    def registered_tables(self) -> frozenset[str]:
        return frozenset(self._adapters_by_table.keys())

    def current_sync_seq(self) -> int:
        return self._db.current_sync_seq()

    # ---- Peer Cursors (keyed by unique per-DB epoch instance_id) ----

    def get_cursor(self, peer_instance_id: InstanceId) -> SyncCursor:
        peer_str = require_identifier(str(peer_instance_id), "peer_instance_id")
        with self._db.read() as conn:
            row = conn.execute(
                """
                SELECT peer_instance_id, last_pulled_seq, last_pushed_seq, last_synced_at
                FROM sync_peer_cursors
                WHERE peer_instance_id = ?
                """,
                (peer_str,),
            ).fetchone()
        if row is None:
            return SyncCursor(peer_instance_id=InstanceId(peer_str))
        return SyncCursor(
            peer_instance_id=InstanceId(str(row["peer_instance_id"])),
            last_pulled_seq=int(row["last_pulled_seq"]),
            last_pushed_seq=int(row["last_pushed_seq"]),
            last_synced_at=(
                UtcTimestamp(str(row["last_synced_at"]))
                if row["last_synced_at"] is not None
                else None
            ),
        )

    def _advance_pulled_seq_in_tx(
        self,
        conn: sqlite3.Connection,
        peer_instance_id: InstanceId,
        seq: int,
    ) -> None:
        peer_str = require_identifier(str(peer_instance_id), "peer_instance_id")
        checked = require_sqlite_non_neg_int(seq, "last_pulled_seq")
        now = str(format_utc_us(self._db.clock.now_utc()))
        conn.execute(
            """
            INSERT INTO sync_peer_cursors(
                peer_instance_id, last_pulled_seq, last_pushed_seq, last_synced_at
            ) VALUES (?, ?, 0, ?)
            ON CONFLICT(peer_instance_id) DO UPDATE SET
                last_pulled_seq = max(sync_peer_cursors.last_pulled_seq, excluded.last_pulled_seq),
                last_synced_at = excluded.last_synced_at
            """,
            (peer_str, checked, now),
        )

    def advance_pushed_seq(self, peer_instance_id: InstanceId, seq: int) -> None:
        peer_str = require_identifier(str(peer_instance_id), "peer_instance_id")
        checked = require_sqlite_non_neg_int(seq, "last_pushed_seq")
        with self._db.transaction() as conn:
            now = str(format_utc_us(self._db.clock.now_utc()))
            conn.execute(
                """
                INSERT INTO sync_peer_cursors(
                    peer_instance_id, last_pulled_seq, last_pushed_seq, last_synced_at
                ) VALUES (?, 0, ?, ?)
                ON CONFLICT(peer_instance_id) DO UPDATE SET
                    last_pushed_seq = max(
                        sync_peer_cursors.last_pushed_seq, excluded.last_pushed_seq
                    ),
                    last_synced_at = excluded.last_synced_at
                """,
                (peer_str, checked, now),
            )

    # ---- Incremental Extraction & Atomic Symmetric Merge ----

    def get_changes_since(
        self,
        since_seq: int,
        target_peer_id: InstanceId,
    ) -> SyncChangesBatch:
        """Extract all registered syncable tables > since_seq from one BEGIN DEFERRED snapshot."""
        checked_since = require_sqlite_non_neg_int(since_seq, "since_seq")
        checked_peer = InstanceId(require_identifier(str(target_peer_id), "target_peer_id"))
        tables: dict[str, tuple[SyncRow, ...]] = {}
        with self._db.read() as conn:
            max_seq = _read_seq_from_conn(conn)
            for adapter in self._ordered_adapters:
                rows = adapter.extract_changes(conn, checked_since, checked_peer)
                if rows:
                    tables[adapter.table_name] = rows
        return SyncChangesBatch(
            from_instance_id=self._db.instance_id,
            max_seq=max_seq,
            tables=tables,
        )

    def apply_batch(
        self,
        batch: SyncChangesBatch,
        *,
        advance_pull_cursor: bool = False,
    ) -> BatchApplyResult:
        """Atomically validate and merge all tables in an incoming batch inside one transaction."""
        for table_name, rows in batch.tables.items():
            adapter = self._adapters_by_table.get(table_name)
            if adapter is None:
                raise ValidationError(
                    f"Unregistered sync table in incoming batch: {table_name!r}",
                    code="UNKNOWN_SYNC_TABLE",
                )
            for row in rows:
                adapter.validate_row(row)

        mutated = 0
        generated_local_merges = 0
        changed_by_table: dict[str, set[str]] = {}
        peer = batch.from_instance_id

        with self._db.transaction() as conn:
            for adapter in self._ordered_adapters:
                rows = batch.tables.get(adapter.table_name, ())
                for row in rows:
                    outcome = adapter.apply_row(
                        conn,
                        row,
                        peer_instance_id=peer,
                        next_sync_seq=self._db.next_sync_seq,
                    )
                    mutated += outcome.mutated
                    generated_local_merges += outcome.generated_local_merges
                    for tbl, keys in outcome.changed_keys_by_table.items():
                        changed_by_table.setdefault(tbl, set()).update(keys)

            if advance_pull_cursor:
                self._advance_pulled_seq_in_tx(conn, peer, batch.max_seq)

            local_seq = _read_seq_from_conn(conn)

        return BatchApplyResult(
            mutated=mutated,
            generated_local_merges=generated_local_merges,
            changed_keys_by_table={tbl: frozenset(keys) for tbl, keys in changed_by_table.items()},
            local_sync_seq=local_seq,
        )

    def active_blob_hashes(self) -> list[Sha256Hex]:
        return sorted(self.active_blob_sizes().keys())

    def active_blob_sizes(self) -> dict[Sha256Hex, frozenset[int]]:
        if not self._blob_providers:
            return {}
        merged: dict[Sha256Hex, set[int]] = {}
        with self._db.read() as conn:
            for provider in self._blob_providers:
                for sha, sizes in provider.active_blob_sizes(conn).items():
                    merged.setdefault(sha, set()).update(sizes)
        return {sha: frozenset(sizes) for sha, sizes in merged.items()}
