from __future__ import annotations

import sqlite3
from collections.abc import Callable, Iterator
from dataclasses import replace
from typing import cast

from lifeprism.contexts.commitments.domain import Commitment, CommitmentStatus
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

_COMMITMENT_KEYS = frozenset({"content", "value_label", "status", "status_note"})


def _req_str(row: SyncRow, table: str, key: str) -> str:
    val = row.payload.get(key)
    if not isinstance(val, str):
        raise ValidationError(
            f"{table}.{key} must be str, got {type(val).__name__}",
            code="INVALID_SYNC_ROW",
        )
    return val


def _commitment_to_sync_row(item: Commitment) -> SyncRow:
    return SyncRow(
        table="commitments",
        pk=item.id,
        payload={
            "content": item.content,
            "value_label": item.value_label,
            "status": item.status,
            "status_note": item.status_note,
        },
        created_at=item.created_at,
        updated_at=item.updated_at,
        updated_by=item.updated_by,
        deleted_at=item.deleted_at,
        received_from_peer=item.received_from_peer,
        sync_seq=item.sync_seq,
    )


def _sync_row_to_commitment(row: SyncRow) -> Commitment:
    if row.table != "commitments" or frozenset(row.payload.keys()) != _COMMITMENT_KEYS:
        raise ValidationError("Invalid commitments SyncRow", code="INVALID_SYNC_ROW")
    try:
        return Commitment(
            id=row.pk,
            content=_req_str(row, "commitments", "content"),
            value_label=_req_str(row, "commitments", "value_label"),
            status=cast(CommitmentStatus, _req_str(row, "commitments", "status")),
            status_note=_req_str(row, "commitments", "status_note"),
            created_at=row.created_at,
            updated_at=row.updated_at,
            updated_by=row.updated_by,
            deleted_at=row.deleted_at,
            received_from_peer=row.received_from_peer,
            sync_seq=row.sync_seq,
        )
    except ValueError as exc:
        raise ValidationError(str(exc), code="INVALID_SYNC_ROW") from exc


def _sql_to_commitment(row: sqlite3.Row) -> Commitment:
    return Commitment(
        id=str(row["id"]),
        content=str(row["content"]),
        value_label=str(row["value_label"]),
        status=cast(CommitmentStatus, str(row["status"])),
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


def _upsert_commitment(conn: sqlite3.Connection, stored: Commitment) -> None:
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
            stored.value_label,
            stored.status,
            stored.status_note,
            str(stored.created_at),
            str(stored.updated_at),
            str(stored.updated_by),
            str(stored.deleted_at) if stored.deleted_at is not None else None,
            str(stored.received_from_peer) if stored.received_from_peer is not None else None,
            stored.sync_seq,
        ),
    )


class CommitmentSyncAdapter(BaseSqliteSyncTableAdapter):
    @property
    def table_name(self) -> str:
        return "commitments"

    @property
    def apply_order(self) -> int:
        return 46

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
            SELECT * FROM commitments
            WHERE sync_seq > ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            (checked_since, peer_str),
        ).fetchall()
        return tuple(_commitment_to_sync_row(_sql_to_commitment(r)) for r in rows)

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
            SELECT * FROM commitments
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
                yield _commitment_to_sync_row(_sql_to_commitment(r))
        finally:
            cur.close()

    def iter_snapshot_rows(self, conn: sqlite3.Connection) -> Iterator[SyncRow]:
        cur = conn.execute("SELECT * FROM commitments ORDER BY id ASC")
        try:
            while True:
                r = cur.fetchone()
                if r is None:
                    break
                yield _commitment_to_sync_row(_sql_to_commitment(r))
        finally:
            cur.close()

    def validate_row(self, row: SyncRow) -> None:
        _sync_row_to_commitment(row)

    def apply_row(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        peer_instance_id: InstanceId,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        remote_entity = _sync_row_to_commitment(row)
        remote_row = _commitment_to_sync_row(remote_entity)
        existing = conn.execute(
            "SELECT * FROM commitments WHERE id = ?",
            (remote_entity.id,),
        ).fetchone()
        local_row = (
            _commitment_to_sync_row(_sql_to_commitment(existing)) if existing is not None else None
        )
        merged_row, changed = merge_lww_row(local_row, remote_row, peer_instance_id)
        if not changed:
            return TableApplyOutcome(mutated=0, generated_local_merges=0)
        seq = next_sync_seq()
        merged_entity = replace(_sync_row_to_commitment(merged_row), sync_seq=seq)
        _upsert_commitment(conn, merged_entity)
        return TableApplyOutcome(
            mutated=1,
            generated_local_merges=1 if merged_entity.received_from_peer is None else 0,
            changed_keys_by_table={"commitments": frozenset({merged_entity.id})},
        )
