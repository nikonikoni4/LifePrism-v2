"""One LWW manifest per logical conversation. The payload never contains events."""

from __future__ import annotations

import sqlite3
from collections.abc import Callable, Iterable, Iterator
from dataclasses import replace
from uuid import UUID

from lifeprism.contexts.chat.application import DEFAULT_SESSION
from lifeprism.infra.db import (
    ActiveBlobRef,
    BaseSqliteSyncTableAdapter,
    BlobPartition,
    make_blob_ref_version,
)
from lifeprism.shared import (
    InstanceId,
    Sha256Hex,
    SyncRow,
    TableApplyOutcome,
    ValidationError,
    merge_lww_row,
    require_identifier,
    require_sqlite_non_neg_int,
    validate_sha256,
)

TABLE = "chat_session_files"


def check_id(value: object) -> str:
    if not isinstance(value, str) or len(value) != 36 or str(UUID(value)) != value:
        raise ValueError("Invalid session UUID")
    return value


def manifest(conn: sqlite3.Connection, sid: str) -> SyncRow | None:
    row = conn.execute("SELECT * FROM chat_session_files WHERE id=?", (sid,)).fetchone()
    return _row(row) if row else None


def _row(r: sqlite3.Row) -> SyncRow:
    return SyncRow(
        table=TABLE,
        pk=r["id"],
        payload={k: r[k] for k in ("trace_id", "sha256", "size_bytes", "format_version")},
        created_at=r["created_at"],
        updated_at=r["updated_at"],
        updated_by=r["updated_by"],
        deleted_at=r["deleted_at"],
        received_from_peer=r["received_from_peer"],
        sync_seq=r["sync_seq"],
    )


def save_manifest(conn: sqlite3.Connection, row: SyncRow) -> None:
    p = row.payload
    conn.execute(
        """INSERT INTO chat_session_files
      (id,trace_id,sha256,size_bytes,format_version,created_at,updated_at,updated_by,deleted_at,received_from_peer,sync_seq)
      VALUES (?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET
      trace_id=excluded.trace_id, sha256=excluded.sha256, size_bytes=excluded.size_bytes,
      format_version=excluded.format_version,created_at=excluded.created_at,updated_at=excluded.updated_at,
      updated_by=excluded.updated_by,deleted_at=excluded.deleted_at,received_from_peer=excluded.received_from_peer,sync_seq=excluded.sync_seq""",
        (
            row.pk,
            p["trace_id"],
            p["sha256"],
            p["size_bytes"],
            p["format_version"],
            row.created_at,
            row.updated_at,
            row.updated_by,
            row.deleted_at,
            row.received_from_peer,
            row.sync_seq,
        ),
    )


class SessionSyncAdapter(BaseSqliteSyncTableAdapter):
    table_name = TABLE
    apply_order = 60

    def __init__(self, max_bytes: int):
        self.max_bytes = max_bytes

    def extract_changes(
        self, conn: sqlite3.Connection, since_seq: int, target_peer_id: InstanceId
    ) -> tuple[SyncRow, ...]:
        return tuple(
            self.iter_changes(
                conn, since_seq=since_seq, upper_seq=2**63 - 1, target_peer_id=target_peer_id
            )
        )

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
        checked_peer = require_identifier(target_peer_id, "target_peer_id")
        cursor = conn.execute(
            """SELECT * FROM chat_session_files WHERE sync_seq>? AND sync_seq<=?
            AND (received_from_peer IS NULL OR received_from_peer!=?) ORDER BY sync_seq""",
            (checked_since, checked_upper, checked_peer),
        )
        try:
            for row in cursor:
                yield _row(row)
        finally:
            cursor.close()

    def iter_snapshot_rows(self, conn: sqlite3.Connection) -> Iterator[SyncRow]:
        cursor = conn.execute("SELECT * FROM chat_session_files ORDER BY id ASC")
        try:
            for row in cursor:
                yield _row(row)
        finally:
            cursor.close()

    def validate_row(self, row: SyncRow) -> None:
        try:
            if row.pk != DEFAULT_SESSION:
                check_id(row.pk)
            p = row.payload
            if row.table != TABLE or set(p) != {
                "trace_id",
                "sha256",
                "size_bytes",
                "format_version",
            }:
                raise ValueError
            check_id(p["trace_id"])
            raw_sha = p["sha256"]
            if not isinstance(raw_sha, str):
                raise ValueError
            validate_sha256(raw_sha)
            size = p["size_bytes"]
            if (
                type(size) is not int
                or not 0 < size <= self.max_bytes
                or type(p["format_version"]) is not int
                or p["format_version"] != 1
            ):
                raise ValueError
        except ValueError as exc:
            raise ValidationError("Invalid chat session manifest", code="INVALID_SYNC_ROW") from exc

    def apply_row(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        peer_instance_id: InstanceId,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        self.validate_row(row)
        winner, changed = merge_lww_row(manifest(conn, row.pk), row, peer_instance_id)
        if not changed:
            return TableApplyOutcome(0, 0)
        save_manifest(conn, replace(winner, sync_seq=next_sync_seq()))
        return TableApplyOutcome(
            1, int(winner.received_from_peer is None), {TABLE: frozenset({row.pk})}
        )

    @property
    def blob_partition(self) -> BlobPartition:
        return "session_snapshot"

    def active_blob_sizes(self, conn: sqlite3.Connection) -> dict[Sha256Hex, frozenset[int]]:
        groups: dict[Sha256Hex, set[int]] = {}
        for r in conn.execute(
            "SELECT sha256,size_bytes FROM chat_session_files WHERE deleted_at IS NULL"
        ):
            groups.setdefault(validate_sha256(r[0]), set()).add(r[1])
        return {k: frozenset(v) for k, v in groups.items()}

    def active_blob_refs(self, conn: sqlite3.Connection) -> tuple[ActiveBlobRef, ...]:
        rows = conn.execute(
            """SELECT id, sha256, size_bytes, updated_at, updated_by, sync_seq
               FROM chat_session_files
               WHERE deleted_at IS NULL
               ORDER BY id ASC"""
        ).fetchall()
        return tuple(
            ActiveBlobRef(
                partition="session_snapshot",
                sha256=validate_sha256(str(r["sha256"])),
                size_bytes=int(r["size_bytes"]),
                owner_table=TABLE,
                owner_pk=str(r["id"]),
                ref_version=make_blob_ref_version(
                    owner_table=TABLE,
                    owner_pk=str(r["id"]),
                    updated_at=str(r["updated_at"]),
                    updated_by=str(r["updated_by"]),
                    sha256=str(r["sha256"]),
                    size_bytes=int(r["size_bytes"]),
                ),
                local_sync_seq=int(r["sync_seq"]),
            )
            for r in rows
        )

    def active_blob_refs_for_pks(
        self,
        conn: sqlite3.Connection,
        pks: Iterable[str],
    ) -> tuple[ActiveBlobRef, ...]:
        unique = sorted(set(pks))
        if not unique:
            return ()
        placeholders = ",".join("?" for _ in unique)
        rows = conn.execute(
            f"""SELECT id, sha256, size_bytes, updated_at, updated_by, sync_seq
                FROM chat_session_files
                WHERE deleted_at IS NULL AND id IN ({placeholders})
                ORDER BY id ASC""",  # noqa: S608
            unique,
        ).fetchall()
        return tuple(
            ActiveBlobRef(
                partition="session_snapshot",
                sha256=validate_sha256(str(r["sha256"])),
                size_bytes=int(r["size_bytes"]),
                owner_table=TABLE,
                owner_pk=str(r["id"]),
                ref_version=make_blob_ref_version(
                    owner_table=TABLE,
                    owner_pk=str(r["id"]),
                    updated_at=str(r["updated_at"]),
                    updated_by=str(r["updated_by"]),
                    sha256=str(r["sha256"]),
                    size_bytes=int(r["size_bytes"]),
                ),
                local_sync_seq=int(r["sync_seq"]),
            )
            for r in rows
        )

    def extract_blob_refs_from_row(self, row: SyncRow) -> tuple[ActiveBlobRef, ...]:
        if row.table != TABLE or row.is_deleted:
            return ()
        self.validate_row(row)
        sha = validate_sha256(str(row.payload["sha256"]))
        size = int(str(row.payload["size_bytes"]))
        return (
            ActiveBlobRef(
                partition="session_snapshot",
                sha256=sha,
                size_bytes=size,
                owner_table=TABLE,
                owner_pk=row.pk,
                ref_version=make_blob_ref_version(
                    owner_table=TABLE,
                    owner_pk=row.pk,
                    updated_at=row.updated_at,
                    updated_by=row.updated_by,
                    sha256=sha,
                    size_bytes=size,
                ),
                local_sync_seq=row.sync_seq,
            ),
        )
