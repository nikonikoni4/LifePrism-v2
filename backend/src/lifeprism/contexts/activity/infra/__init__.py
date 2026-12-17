from __future__ import annotations

import sqlite3
from collections.abc import Callable, Iterator
from dataclasses import replace

from lifeprism.contexts.activity.application import Segment
from lifeprism.infra.db import Database
from lifeprism.shared import (
    InstanceId,
    SyncRow,
    TableApplyOutcome,
    ValidationError,
    format_utc_us,
    hlc_next,
    merge_lww_row,
    parse_utc_us,
    require_identifier,
    require_sqlite_non_neg_int,
)

_TABLE = "window_activity"


def _read(row: sqlite3.Row) -> SyncRow:
    return SyncRow(
        table=_TABLE,
        pk=row["id"],
        payload={key: row[key] for key in ("app", "title", "started_at", "ended_at")},
        created_at=row["created_at"],
        updated_at=row["updated_at"],
        updated_by=row["updated_by"],
        deleted_at=row["deleted_at"],
        received_from_peer=row["received_from_peer"],
        sync_seq=row["sync_seq"],
    )


def _get(conn: sqlite3.Connection, key: str) -> SyncRow | None:
    row = conn.execute("SELECT * FROM window_activity WHERE id=?", (key,)).fetchone()
    return _read(row) if row else None


def _write(conn: sqlite3.Connection, row: SyncRow, next_sync_seq: Callable[[], int]) -> None:
    conn.execute(
        """INSERT INTO window_activity
        (id,app,title,started_at,ended_at,created_at,updated_at,updated_by,deleted_at,received_from_peer,sync_seq)
        VALUES (?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(id) DO UPDATE SET
            app=excluded.app, title=excluded.title, started_at=excluded.started_at,
            ended_at=excluded.ended_at, created_at=excluded.created_at,
            updated_at=excluded.updated_at, updated_by=excluded.updated_by,
            deleted_at=excluded.deleted_at, received_from_peer=excluded.received_from_peer,
            sync_seq=excluded.sync_seq""",
        (
            row.pk,
            row.payload["app"],
            row.payload["title"],
            row.payload["started_at"],
            row.payload["ended_at"],
            row.created_at,
            row.updated_at,
            row.updated_by,
            row.deleted_at,
            row.received_from_peer,
            row.sync_seq,
        ),
    )
    # A revised input and the removal of its old derived result must sync together.
    previous = conn.execute(
        """SELECT updated_at FROM activity_labels WHERE id=? AND deleted_at IS NULL
           AND (source!='manual' OR ?)""",
        (row.pk, row.is_deleted),
    ).fetchone()
    if previous:
        stamp = hlc_next(parse_utc_us(row.updated_at), previous["updated_at"])
        conn.execute(
            """UPDATE activity_labels SET updated_at=?,deleted_at=?,sync_seq=? WHERE id=?""",
            (stamp, stamp, next_sync_seq(), row.pk),
        )


class ActivityRepository:
    def __init__(self, db: Database):
        self._db = db

    def delete(self, keys: list[str]) -> None:
        with self._db.transaction() as conn:
            for key in dict.fromkeys(keys):
                row = _get(conn, key)
                if row is None:
                    raise ValidationError("活动记录不存在")
                if row.is_deleted:
                    continue
                stamp = hlc_next(self._db.clock.now_utc(), row.updated_at)
                _write(
                    conn,
                    replace(
                        row,
                        updated_at=stamp,
                        deleted_at=stamp,
                        updated_by=self._db.instance_id,
                        received_from_peer=None,
                        sync_seq=self._db.next_sync_seq(),
                    ),
                    self._db.next_sync_seq,
                )

    def save(self, segment: Segment) -> None:
        with self._db.transaction() as conn:
            previous = _get(conn, segment.id)
            if previous and previous.is_deleted:
                return
            stamp = hlc_next(self._db.clock.now_utc(), previous.updated_at if previous else None)
            _write(
                conn,
                SyncRow(
                    table=_TABLE,
                    pk=segment.id,
                    payload={
                        "app": segment.window.app,
                        "title": segment.window.title,
                        "started_at": format_utc_us(segment.start),
                        "ended_at": format_utc_us(segment.end),
                    },
                    created_at=previous.created_at if previous else stamp,
                    updated_at=stamp,
                    updated_by=self._db.instance_id,
                    sync_seq=self._db.next_sync_seq(),
                ),
                self._db.next_sync_seq,
            )


class ActivitySyncAdapter:
    @property
    def table_name(self) -> str:
        return _TABLE

    @property
    def apply_order(self) -> int:
        return 49

    def extract_changes(
        self,
        conn: sqlite3.Connection,
        since_seq: int,
        target_peer_id: InstanceId,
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
        cursor = conn.execute(
            """SELECT * FROM window_activity WHERE sync_seq > ? AND sync_seq <= ?
            AND (received_from_peer IS NULL OR received_from_peer != ?) ORDER BY sync_seq""",
            (
                require_sqlite_non_neg_int(since_seq, "since_seq"),
                require_sqlite_non_neg_int(upper_seq, "upper_seq"),
                require_identifier(target_peer_id, "target_peer_id"),
            ),
        )
        try:
            for row in cursor:
                yield _read(row)
        finally:
            cursor.close()

    def validate_row(self, row: SyncRow) -> None:
        p = row.payload
        if row.table != _TABLE or set(p) != {"app", "title", "started_at", "ended_at"}:
            raise ValidationError("Invalid window activity schema")
        app, title, start, end = p["app"], p["title"], p["started_at"], p["ended_at"]
        if (
            not isinstance(app, str)
            or not 0 < len(app) <= 260
            or not isinstance(title, str)
            or len(title) > 4096
            or "\x00" in app + title
            or not isinstance(start, str)
            or not isinstance(end, str)
        ):
            raise ValidationError("Invalid foreground window")
        try:
            if parse_utc_us(end) > parse_utc_us(start):
                return
        except ValueError as exc:
            raise ValidationError("Invalid window activity timestamp") from exc
        raise ValidationError("Empty or reversed window activity")

    def apply_row(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        peer_instance_id: InstanceId,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        self.validate_row(row)
        merged, changed = merge_lww_row(_get(conn, row.pk), row, peer_instance_id)
        if not changed:
            return TableApplyOutcome(0, 0)
        _write(conn, replace(merged, sync_seq=next_sync_seq()), next_sync_seq)
        return TableApplyOutcome(
            1, int(merged.received_from_peer is None), {_TABLE: frozenset({row.pk})}
        )
