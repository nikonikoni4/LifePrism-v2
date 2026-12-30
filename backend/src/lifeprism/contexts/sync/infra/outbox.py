from __future__ import annotations

import sqlite3
from collections.abc import Sequence
from typing import cast

from lifeprism.contexts.sync.domain import (
    VALID_OUTBOX_PRIORITIES,
    OutboxPriority,
    SyncPublishOutboxItem,
)
from lifeprism.infra.db import Database, SqliteSyncTableAdapter
from lifeprism.shared import (
    InstanceId,
    SyncRole,
    UtcTimestamp,
    format_utc_us,
    require_identifier,
    require_sqlite_non_neg_int,
)


class SyncPublishOutboxStore:
    """Versioned per-destination publish outbox (cleared strictly by `sync_seq <= confirmed_seq`)."""

    def __init__(self, db: Database) -> None:
        self._db = db

    def record_pending_in_tx(
        self,
        conn: sqlite3.Connection,
        *,
        destination_key: str,
        table_name: str,
        pk: str,
        sync_seq: int,
        priority: OutboxPriority,
        created_at: UtcTimestamp | None = None,
    ) -> None:
        dest = require_identifier(destination_key, "destination_key")
        tbl = require_identifier(table_name, "table_name")
        key = require_identifier(pk, "pk")
        seq = require_sqlite_non_neg_int(sync_seq, "sync_seq")
        if seq < 1:
            raise ValueError(f"Outbox sync_seq must be >= 1, got {sync_seq}")
        if priority not in VALID_OUTBOX_PRIORITIES:
            raise ValueError(f"Invalid outbox priority: {priority!r}")
        now = str(created_at or format_utc_us(self._db.clock.now_utc()))
        conn.execute(
            """INSERT OR REPLACE INTO sync_publish_outbox
               (destination_key, table_name, pk, sync_seq, priority, created_at)
               VALUES (?, ?, ?, ?, ?, ?)""",
            (dest, tbl, key, seq, priority, now),
        )

    def record_pending(
        self,
        *,
        destination_key: str,
        table_name: str,
        pk: str,
        sync_seq: int,
        priority: OutboxPriority,
    ) -> None:
        with self._db.transaction() as conn:
            self.record_pending_in_tx(
                conn,
                destination_key=destination_key,
                table_name=table_name,
                pk=pk,
                sync_seq=sync_seq,
                priority=priority,
            )

    def confirm_through_seq_in_tx(
        self,
        conn: sqlite3.Connection,
        destination_key: str,
        max_seq: int,
    ) -> int:
        """Delete ONLY entries with `sync_seq <= max_seq` inside caller's transaction."""
        dest = require_identifier(destination_key, "destination_key")
        checked = require_sqlite_non_neg_int(max_seq, "max_seq")
        cur = conn.execute(
            """DELETE FROM sync_publish_outbox
               WHERE destination_key = ? AND sync_seq <= ?""",
            (dest, checked),
        )
        return cur.rowcount

    def confirm_through_seq(self, destination_key: str, max_seq: int) -> int:
        """Delete ONLY entries with `sync_seq <= max_seq`, preserving concurrent newer writes."""
        with self._db.transaction() as conn:
            return self.confirm_through_seq_in_tx(conn, destination_key, max_seq)

    def list_pending(self, destination_key: str) -> list[SyncPublishOutboxItem]:
        dest = require_identifier(destination_key, "destination_key")
        with self._db.read() as conn:
            rows = conn.execute(
                """SELECT destination_key, table_name, pk, sync_seq, priority, created_at
                   FROM sync_publish_outbox
                   WHERE destination_key = ?
                   ORDER BY sync_seq ASC, table_name ASC, pk ASC""",
                (dest,),
            ).fetchall()
        return [
            SyncPublishOutboxItem(
                destination_key=str(r["destination_key"]),
                table_name=str(r["table_name"]),
                pk=str(r["pk"]),
                sync_seq=int(r["sync_seq"]),
                priority=cast(OutboxPriority, str(r["priority"])),
                created_at=UtcTimestamp(str(r["created_at"])),
            )
            for r in rows
        ]

    def rescan_destination_in_tx(
        self,
        conn: sqlite3.Connection,
        destination_key: str,
        *,
        since_seq: int,
        target_peer_id: InstanceId,
        publish_role: SyncRole,
        adapters: Sequence[SqliteSyncTableAdapter],
        priority: OutboxPriority | None = None,
    ) -> int:
        """Re-populate pending outbox entries from registered adapters inside caller's transaction."""
        dest = require_identifier(destination_key, "destination_key")
        checked_since = require_sqlite_non_neg_int(since_seq, "since_seq")
        now = format_utc_us(self._db.clock.now_utc())
        inserted = 0
        upper_row = conn.execute(
            "SELECT value FROM local_meta WHERE key = 'current_sync_seq'"
        ).fetchone()
        upper_seq = int(upper_row["value"]) if upper_row is not None else 0
        if checked_since >= upper_seq:
            return 0
        for adapter in adapters:
            effective_priority: OutboxPriority = (
                priority if priority is not None else adapter.outbox_priority
            )
            for item in adapter.iter_changes_for_publish(
                conn,
                since_seq=checked_since,
                upper_seq=upper_seq,
                target_peer_id=target_peer_id,
                publish_role=publish_role,
            ):
                if item.row.sync_seq < 1:
                    continue
                self.record_pending_in_tx(
                    conn,
                    destination_key=dest,
                    table_name=item.row.table,
                    pk=item.row.pk,
                    sync_seq=item.row.sync_seq,
                    priority=effective_priority,
                    created_at=now,
                )
                inserted += 1
        return inserted

    def rescan_destination(
        self,
        destination_key: str,
        *,
        since_seq: int,
        target_peer_id: InstanceId,
        publish_role: SyncRole,
        adapters: Sequence[SqliteSyncTableAdapter],
        priority: OutboxPriority | None = None,
    ) -> int:
        """Re-populate pending outbox entries from registered adapters for seq > since_seq."""
        with self._db.transaction() as conn:
            return self.rescan_destination_in_tx(
                conn,
                destination_key,
                since_seq=since_seq,
                target_peer_id=target_peer_id,
                publish_role=publish_role,
                adapters=adapters,
                priority=priority,
            )
