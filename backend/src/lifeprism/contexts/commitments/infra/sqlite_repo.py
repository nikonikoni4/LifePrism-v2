from __future__ import annotations

import sqlite3
from dataclasses import replace
from typing import Literal, cast

from lifeprism.contexts.commitments.domain import Commitment, CommitmentStatus
from lifeprism.infra.db import Database
from lifeprism.shared import InstanceId, UtcTimestamp


def _row_to_commitment(row: sqlite3.Row) -> Commitment:
    return Commitment(
        id=str(row["id"]),
        content=str(row["content"]),
        value_label=str(row["value_label"]),
        status=cast(Literal["active", "completed", "archived"], str(row["status"])),
        status_note=str(row["status_note"]),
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


class SqliteCommitmentRepository:
    def __init__(self, db: Database) -> None:
        self._db = db

    def list_commitments(
        self,
        *,
        status: CommitmentStatus | None = None,
    ) -> list[Commitment]:
        with self._db.read() as conn:
            if status is not None:
                rows = conn.execute(
                    """
                    SELECT * FROM commitments
                    WHERE deleted_at IS NULL AND status = ?
                    ORDER BY created_at DESC, id DESC
                    """,
                    (status,),
                ).fetchall()
            else:
                rows = conn.execute(
                    """
                    SELECT * FROM commitments
                    WHERE deleted_at IS NULL
                    ORDER BY created_at DESC, id DESC
                    """
                ).fetchall()
        return [_row_to_commitment(r) for r in rows]

    def get_commitment(self, commitment_id: str) -> Commitment | None:
        with self._db.read() as conn:
            row = conn.execute(
                "SELECT * FROM commitments WHERE id = ?",
                (commitment_id,),
            ).fetchone()
        return _row_to_commitment(row) if row is not None else None

    def save_commitment(self, item: Commitment) -> Commitment:
        with self._db.transaction() as conn:
            seq = self._db.next_sync_seq()
            stored = replace(item, sync_seq=seq)
            conn.execute(
                """
                INSERT INTO commitments (
                    id, content, value_label, status, status_note,
                    created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    content            = excluded.content,
                    value_label        = excluded.value_label,
                    status             = excluded.status,
                    status_note        = excluded.status_note,
                    updated_at         = excluded.updated_at,
                    updated_by         = excluded.updated_by,
                    deleted_at         = excluded.deleted_at,
                    received_from_peer = excluded.received_from_peer,
                    sync_seq           = excluded.sync_seq
                """,
                (
                    stored.id,
                    stored.content,
                    stored.value_label,
                    stored.status,
                    stored.status_note,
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
