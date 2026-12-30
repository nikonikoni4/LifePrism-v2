from __future__ import annotations

import sqlite3
from collections.abc import Callable, Iterator
from dataclasses import replace

from lifeprism.contexts.time_blocks.domain import TimeBlock
from lifeprism.infra.db import BaseSqliteSyncTableAdapter
from lifeprism.shared import (
    InstanceId,
    SyncRow,
    TableApplyOutcome,
    UtcTimestamp,
    ValidationError,
    merge_lww_row,
    require_identifier,
    require_sqlite_non_neg_int,
)

_TIME_BLOCK_KEYS = frozenset({"content", "started_at", "ended_at", "color"})


def _req_str(row: SyncRow, key: str) -> str:
    val = row.payload.get(key)
    if not isinstance(val, str):
        raise ValidationError(
            f"time_blocks.{key} must be str, got {type(val).__name__}",
            code="INVALID_SYNC_ROW",
        )
    return val


def _time_block_to_sync_row(item: TimeBlock) -> SyncRow:
    return SyncRow(
        table="time_blocks",
        pk=item.id,
        payload={
            "content": item.content,
            "started_at": str(item.started_at),
            "ended_at": str(item.ended_at),
            "color": item.color,
        },
        created_at=item.created_at,
        updated_at=item.updated_at,
        updated_by=item.updated_by,
        deleted_at=item.deleted_at,
        received_from_peer=item.received_from_peer,
        sync_seq=item.sync_seq,
    )


def _sync_row_to_time_block(row: SyncRow) -> TimeBlock:
    if row.table != "time_blocks" or frozenset(row.payload.keys()) != _TIME_BLOCK_KEYS:
        raise ValidationError("Invalid time_blocks SyncRow", code="INVALID_SYNC_ROW")
    try:
        return TimeBlock(
            id=row.pk,
            content=_req_str(row, "content"),
            started_at=UtcTimestamp(_req_str(row, "started_at")),
            ended_at=UtcTimestamp(_req_str(row, "ended_at")),
            color=_req_str(row, "color"),
            created_at=row.created_at,
            updated_at=row.updated_at,
            updated_by=row.updated_by,
            deleted_at=row.deleted_at,
            received_from_peer=row.received_from_peer,
            sync_seq=row.sync_seq,
        )
    except ValueError as exc:
        raise ValidationError(str(exc), code="INVALID_SYNC_ROW") from exc


def _sql_to_time_block(row: sqlite3.Row) -> TimeBlock:
    return TimeBlock(
        id=str(row["id"]),
        content=str(row["content"]),
        started_at=UtcTimestamp(str(row["started_at"])),
        ended_at=UtcTimestamp(str(row["ended_at"])),
        color=str(row["color"]),
        created_at=UtcTimestamp(str(row["created_at"])),
        updated_at=UtcTimestamp(str(row["updated_at"])),
        updated_by=InstanceId(str(row["updated_by"])),
        deleted_at=UtcTimestamp(str(row["deleted_at"])) if row["deleted_at"] is not None else None,
        received_from_peer=(
            InstanceId(str(row["received_from_peer"]))
            if row["received_from_peer"] is not None
            else None
        ),
        sync_seq=int(row["sync_seq"]),
    )


def _upsert_time_block(conn: sqlite3.Connection, stored: TimeBlock) -> None:
    conn.execute(
        """
        INSERT INTO time_blocks (
            id, content, started_at, ended_at, color,
            created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            content            = excluded.content,
            started_at         = excluded.started_at,
            ended_at           = excluded.ended_at,
            color              = excluded.color,
            created_at         = excluded.created_at,
            updated_at         = excluded.updated_at,
            updated_by         = excluded.updated_by,
            deleted_at         = excluded.deleted_at,
            received_from_peer = excluded.received_from_peer,
            sync_seq           = excluded.sync_seq
        """,
        (
            stored.id,
            stored.content,
            str(stored.started_at),
            str(stored.ended_at),
            stored.color,
            str(stored.created_at),
            str(stored.updated_at),
            str(stored.updated_by),
            str(stored.deleted_at) if stored.deleted_at is not None else None,
            str(stored.received_from_peer) if stored.received_from_peer is not None else None,
            stored.sync_seq,
        ),
    )


class TimeBlockSyncAdapter(BaseSqliteSyncTableAdapter):
    @property
    def table_name(self) -> str:
        return "time_blocks"

    @property
    def apply_order(self) -> int:
        return 52

    def extract_changes(
        self,
        conn: sqlite3.Connection,
        since_seq: int,
        target_peer_id: InstanceId,
    ) -> tuple[SyncRow, ...]:
        checked_since = require_sqlite_non_neg_int(since_seq, "since_seq")
        peer_str = require_identifier(str(target_peer_id), "target_peer_id")
        rows = conn.execute(
            """
            SELECT * FROM time_blocks
            WHERE sync_seq > ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            (checked_since, peer_str),
        ).fetchall()
        return tuple(_time_block_to_sync_row(_sql_to_time_block(r)) for r in rows)

    def iter_changes(
        self,
        conn: sqlite3.Connection,
        *,
        since_seq: int,
        upper_seq: int,
        target_peer_id: InstanceId,
    ) -> Iterator[SyncRow]:
        checked_since = require_sqlite_non_neg_int(since_seq, "since_seq")
        checked_upper = require_sqlite_non_neg_int(upper_seq, "upper_seq")
        peer_str = require_identifier(str(target_peer_id), "target_peer_id")
        cur = conn.execute(
            """
            SELECT * FROM time_blocks
            WHERE sync_seq > ?
              AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            (checked_since, checked_upper, peer_str),
        )
        try:
            while True:
                r = cur.fetchone()
                if r is None:
                    break
                yield _time_block_to_sync_row(_sql_to_time_block(r))
        finally:
            cur.close()

    def iter_snapshot_rows(self, conn: sqlite3.Connection) -> Iterator[SyncRow]:
        cur = conn.execute("SELECT * FROM time_blocks ORDER BY id ASC")
        try:
            while True:
                r = cur.fetchone()
                if r is None:
                    break
                yield _time_block_to_sync_row(_sql_to_time_block(r))
        finally:
            cur.close()

    def validate_row(self, row: SyncRow) -> None:
        _sync_row_to_time_block(row)

    def apply_row(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        peer_instance_id: InstanceId,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        remote_entity = _sync_row_to_time_block(row)
        remote_row = _time_block_to_sync_row(remote_entity)
        existing = conn.execute(
            "SELECT * FROM time_blocks WHERE id = ?",
            (remote_entity.id,),
        ).fetchone()
        local_row = (
            _time_block_to_sync_row(_sql_to_time_block(existing)) if existing is not None else None
        )
        merged_row, changed = merge_lww_row(local_row, remote_row, peer_instance_id)
        if not changed:
            return TableApplyOutcome(mutated=0, generated_local_merges=0)
        seq = next_sync_seq()
        merged_entity = replace(_sync_row_to_time_block(merged_row), sync_seq=seq)
        _upsert_time_block(conn, merged_entity)
        return TableApplyOutcome(
            mutated=1,
            generated_local_merges=1 if merged_entity.received_from_peer is None else 0,
            changed_keys_by_table={"time_blocks": frozenset({merged_entity.id})},
        )
