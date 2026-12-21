from __future__ import annotations

import sqlite3
from dataclasses import replace

from lifeprism.contexts.time_blocks.domain import TimeBlock
from lifeprism.infra.db import Database
from lifeprism.shared import InstanceId, UtcTimestamp


def _row_to_time_block(row: sqlite3.Row) -> TimeBlock:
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


class SqliteTimeBlockRepository:
    def __init__(self, db: Database) -> None:
        self._db = db

    def list_overlapping(
        self,
        *,
        start_utc: UtcTimestamp,
        end_utc: UtcTimestamp,
    ) -> list[TimeBlock]:
        with self._db.read() as conn:
            rows = conn.execute(
                """
                SELECT * FROM time_blocks
                WHERE deleted_at IS NULL
                  AND started_at < ?
                  AND ended_at > ?
                ORDER BY started_at ASC, ended_at DESC, id ASC
                """,
                (str(end_utc), str(start_utc)),
            ).fetchall()
        return [_row_to_time_block(r) for r in rows]

    def get_block(self, block_id: str) -> TimeBlock | None:
        with self._db.read() as conn:
            row = conn.execute(
                "SELECT * FROM time_blocks WHERE id = ?",
                (block_id,),
            ).fetchone()
        return _row_to_time_block(row) if row is not None else None

    def save_block(self, item: TimeBlock) -> TimeBlock:
        with self._db.transaction() as conn:
            seq = self._db.next_sync_seq()
            stored = replace(item, sync_seq=seq)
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
                    (
                        str(stored.received_from_peer)
                        if stored.received_from_peer is not None
                        else None
                    ),
                    stored.sync_seq,
                ),
            )
            return stored
