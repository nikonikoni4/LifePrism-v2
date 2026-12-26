from __future__ import annotations

import re
import sqlite3
from collections.abc import Callable, Iterator
from dataclasses import replace

from lifeprism.contexts.custom_records.domain.model import (
    ENTRIES,
    TYPES,
    Entry,
    RecordType,
    Table,
    check,
    decode,
)
from lifeprism.infra.db import Database
from lifeprism.shared import (
    InstanceId,
    SyncRow,
    TableApplyOutcome,
    ValidationError,
    merge_lww_row,
    require_identifier,
    require_sqlite_non_neg_int,
)

_TYPE_UPSERT = """
INSERT INTO custom_record_types (id, name, description, icon, color, source_kind, archived, sort_order, fields_json, created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq)
VALUES (:id, :name, :description, :icon, :color, :source_kind, :archived, :sort_order, :fields_json, :created_at, :updated_at, :updated_by, :deleted_at, :received_from_peer, :sync_seq)
ON CONFLICT(id) DO UPDATE SET
    name = excluded.name,
    description = excluded.description,
    icon = excluded.icon,
    color = excluded.color,
    source_kind = excluded.source_kind,
    archived = excluded.archived,
    sort_order = excluded.sort_order,
    fields_json = excluded.fields_json,
    created_at = excluded.created_at,
    updated_at = excluded.updated_at,
    updated_by = excluded.updated_by,
    deleted_at = excluded.deleted_at,
    received_from_peer = excluded.received_from_peer,
    sync_seq = excluded.sync_seq
"""
_ENTRY_UPSERT = """
INSERT INTO custom_records (id, type_id, source_kind, occurred_at, content_md, value_snapshot, fields_json, created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq)
VALUES (:id, :type_id, :source_kind, :occurred_at, :content_md, :value_snapshot, :fields_json, :created_at, :updated_at, :updated_by, :deleted_at, :received_from_peer, :sync_seq)
ON CONFLICT(id) DO UPDATE SET
    type_id = excluded.type_id,
    source_kind = excluded.source_kind,
    occurred_at = excluded.occurred_at,
    content_md = excluded.content_md,
    value_snapshot = excluded.value_snapshot,
    fields_json = excluded.fields_json,
    created_at = excluded.created_at,
    updated_at = excluded.updated_at,
    updated_by = excluded.updated_by,
    deleted_at = excluded.deleted_at,
    received_from_peer = excluded.received_from_peer,
    sync_seq = excluded.sync_seq
"""


def _read(table: Table, row: sqlite3.Row) -> SyncRow:
    d = dict(row)
    return SyncRow(
        table=table,
        pk=d.pop("id"),
        created_at=d.pop("created_at"),
        updated_at=d.pop("updated_at"),
        updated_by=d.pop("updated_by"),
        deleted_at=d.pop("deleted_at"),
        received_from_peer=d.pop("received_from_peer"),
        sync_seq=d.pop("sync_seq"),
        payload=d,
    )


def _store(conn: sqlite3.Connection, row: SyncRow) -> None:
    conn.execute(
        _TYPE_UPSERT if row.table == TYPES else _ENTRY_UPSERT,
        dict(
            row.payload,
            id=row.pk,
            created_at=row.created_at,
            updated_at=row.updated_at,
            updated_by=row.updated_by,
            deleted_at=row.deleted_at,
            received_from_peer=row.received_from_peer,
            sync_seq=row.sync_seq,
        ),
    )


def _get(conn: sqlite3.Connection, table: Table, key: str) -> SyncRow | None:
    row = conn.execute(
        "SELECT * FROM custom_record_types WHERE id=?"
        if table == TYPES
        else "SELECT * FROM custom_records WHERE id=?",
        (key,),
    ).fetchone()
    return _read(table, row) if row else None


class RecordsRepository:
    def __init__(self, db: Database) -> None:
        self.db = db

    def get(self, table: Table, key: str) -> SyncRow | None:
        with self.db.read() as conn:
            return _get(conn, table, key)

    def types(self, *, deleted_only: bool = False) -> list[SyncRow]:
        with self.db.read() as conn:
            return [
                _read(TYPES, row)
                for row in conn.execute(
                    """SELECT * FROM custom_record_types
                       WHERE (deleted_at IS NOT NULL) = ? ORDER BY sort_order, created_at, id""",
                    (deleted_only,),
                )
            ]

    def entries(
        self,
        limit: int,
        offset: int,
        *,
        start_time: str | None = None,
        end_time: str | None = None,
    ) -> list[SyncRow]:
        with self.db.read() as conn:
            if start_time is not None and end_time is not None:
                sql = """SELECT * FROM custom_records
                    WHERE deleted_at IS NULL AND occurred_at >= ? AND occurred_at <= ?
                    ORDER BY occurred_at DESC,id DESC LIMIT ? OFFSET ?"""
                params: tuple[object, ...] = (start_time, end_time, limit, offset)
            elif start_time is not None:
                sql = """SELECT * FROM custom_records
                    WHERE deleted_at IS NULL AND occurred_at >= ?
                    ORDER BY occurred_at DESC,id DESC LIMIT ? OFFSET ?"""
                params = (start_time, limit, offset)
            elif end_time is not None:
                sql = """SELECT * FROM custom_records
                    WHERE deleted_at IS NULL AND occurred_at <= ?
                    ORDER BY occurred_at DESC,id DESC LIMIT ? OFFSET ?"""
                params = (end_time, limit, offset)
            else:
                sql = """SELECT * FROM custom_records
                    WHERE deleted_at IS NULL
                    ORDER BY occurred_at DESC,id DESC LIMIT ? OFFSET ?"""
                params = (limit, offset)
            return [
                _read(ENTRIES, row)
                for row in conn.execute(
                    sql,
                    params,
                )
            ]

    def has_entries(self, key: str) -> bool:
        with self.db.read() as conn:
            return (
                conn.execute(
                    "SELECT 1 FROM custom_records WHERE type_id=? AND deleted_at IS NULL LIMIT 1",
                    (key,),
                ).fetchone()
                is not None
            )

    def save(self, row: SyncRow) -> SyncRow:
        with self.db.transaction() as conn:
            stored = replace(row, sync_seq=self.db.next_sync_seq())
            _store(conn, stored)
            return stored


class RecordsSyncAdapter:
    def __init__(self, table: Table) -> None:
        self._table: Table = table

    @property
    def table_name(self) -> str:
        return self._table

    @property
    def apply_order(self) -> int:
        return 47 if self._table == TYPES else 48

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
        sql = (
            """SELECT * FROM custom_record_types
            WHERE sync_seq > ? AND sync_seq <= ?
            AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq"""
            if self._table == TYPES
            else """SELECT * FROM custom_records
            WHERE sync_seq > ? AND sync_seq <= ?
            AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq
        """
        )
        cursor = conn.execute(
            sql,
            (
                require_sqlite_non_neg_int(since_seq, "since_seq"),
                require_sqlite_non_neg_int(upper_seq, "upper_seq"),
                require_identifier(target_peer_id, "target_peer_id"),
            ),
        )
        try:
            for row in cursor:
                yield _read(self._table, row)
        finally:
            cursor.close()

    def validate_row(self, row: SyncRow) -> None:
        check(row.table == self._table, "记录表不匹配")
        decode(row)

    def apply_row(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        peer_instance_id: InstanceId,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        self.validate_row(row)
        remote = replace(row, payload=decode(row).payload())
        local = _get(conn, self._table, row.pk)
        local_norm = replace(local, payload=decode(local).payload()) if local else None
        merged, changed = merge_lww_row(local_norm, remote, peer_instance_id)
        if not changed:
            return TableApplyOutcome(mutated=0, generated_local_merges=0)
        incoming = decode(merged)
        if isinstance(incoming, RecordType):
            # Mobile peers may create brand-new active manual types (including initial active
            # fields), but modifying or deleting any existing type remains Windows-only.
            if local is None:
                if not re.fullmatch(r"[a-zA-Z0-9_-]{1,128}", row.pk):
                    raise ValidationError("记录类型标识无效", code="INVALID_SYNC_ROW")
                if (
                    row.pk == "quick-note"
                    or incoming.source_kind != "manual"
                    or merged.is_deleted
                    or incoming.archived
                    or not all(field.active for field in incoming.fields)
                ):
                    raise ValidationError(
                        "移动端仅允许新建未归档的手动记录类型", code="WINDOWS_ONLY_TABLE"
                    )
            elif not (local.payload == merged.payload and local.deleted_at == merged.deleted_at):
                raise ValidationError(
                    "已有类型定义与字段仅允许在 Windows 修改", code="WINDOWS_ONLY_TABLE"
                )
        else:
            schema = _get(conn, TYPES, incoming.type_id)
            check(incoming.source_kind == "manual", "不允许从移动端修改外部导入记录")
            if schema is None:
                raise ValidationError("未知的记录类型", code="INVALID_SYNC_ROW")
            if not merged.is_deleted:
                definition = decode(schema)
                if isinstance(definition, RecordType):
                    # An offline device may still have values for since-disabled fields,
                    # or entries created before the type was soft-deleted on Windows.
                    incoming.validate_fields(definition, incoming)
            if local:
                previous = decode(local)
                check(
                    isinstance(previous, Entry)
                    and previous.type_id == incoming.type_id
                    and previous.source_kind == incoming.source_kind,
                    "不能变更记录类型",
                )
        _store(conn, replace(merged, sync_seq=next_sync_seq()))
        return TableApplyOutcome(
            mutated=1,
            generated_local_merges=int(merged.received_from_peer is None),
            changed_keys_by_table={self._table: frozenset({row.pk})},
        )
