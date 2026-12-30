from __future__ import annotations

import json
import sqlite3
from collections.abc import Callable, Collection, Iterable, Iterator, Sequence
from dataclasses import replace
from typing import Any, cast, override

from lifeprism.contexts.custom_records.domain.model import (
    ENTRIES,
    TYPES,
    Entry,
    RecordType,
    Table,
    check,
    classify_record_dependency,
    decode,
)
from lifeprism.infra.db import (
    AcceptedMobileTypeCreationRecord,
    BaseSqliteSyncTableAdapter,
    Database,
)
from lifeprism.shared import (
    DeferredSyncDependencyError,
    InstanceId,
    MobileTypeCreationProof,
    RecordTypeDependencyHint,
    Sha256Hex,
    SyncApplyContext,
    SyncPublishItem,
    SyncRole,
    SyncRow,
    SyncScalar,
    TableApplyOutcome,
    UtcTimestamp,
    ValidationError,
    canonical_json_value,
    compute_mobile_type_creation_digest,
    format_utc_us,
    is_canonical_uuidv7,
    merge_lww_row,
    require_identifier,
    require_sqlite_non_neg_int,
    sha256_text,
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


def _is_intact_type_placeholder(conn: sqlite3.Connection, local: SyncRow) -> bool:
    if local.is_deleted:
        return False
    marker = conn.execute(
        """SELECT initial_updated_at, initial_payload_hash
           FROM local_placeholder_seeds
           WHERE table_name = ? AND pk = ?""",
        (TYPES, local.pk),
    ).fetchone()
    if marker is None:
        return False
    if str(local.updated_at) != str(marker["initial_updated_at"]):
        return False
    current_hash = str(sha256_text(canonical_json_value(dict(local.payload))))
    return current_hash == str(marker["initial_payload_hash"])


def _serialize_creation_row(row: SyncRow) -> str:
    return json.dumps(
        {
            "table": row.table,
            "pk": row.pk,
            "payload": dict(row.payload),
            "created_at": str(row.created_at),
            "updated_at": str(row.updated_at),
            "updated_by": str(row.updated_by),
            "deleted_at": None,
            "received_from_peer": None,
            "sync_seq": row.sync_seq,
        },
        ensure_ascii=False,
        separators=(",", ":"),
    )


def _deserialize_creation_row(raw_json: str, *, original_sync_seq: int) -> SyncRow:
    obj = cast(dict[str, Any], json.loads(raw_json))
    payload = cast(dict[str, SyncScalar], obj["payload"])
    return SyncRow(
        table=TYPES,
        pk=str(obj["pk"]),
        payload=payload,
        created_at=UtcTimestamp(str(obj["created_at"])),
        updated_at=UtcTimestamp(str(obj["updated_at"])),
        updated_by=InstanceId(str(obj["updated_by"])),
        deleted_at=None,
        received_from_peer=None,
        sync_seq=original_sync_seq,
    )


def record_mobile_type_creation(conn: sqlite3.Connection, row: SyncRow) -> MobileTypeCreationProof:
    """Persist an immutable mobile type creation event & proof in the current transaction."""
    if row.table != TYPES or row.sync_seq < 1 or row.is_deleted:
        raise ValidationError("Invalid mobile type creation row", code="INVALID_SYNC_ROW")
    canonical = replace(row, payload=decode(row).payload())
    digest = compute_mobile_type_creation_digest(canonical)
    conn.execute(
        """INSERT INTO mobile_type_creations
        (type_pk, creator_instance_id, original_sync_seq, original_row_json, event_digest, created_at)
        VALUES (?, ?, ?, ?, ?, ?)""",
        (
            canonical.pk,
            str(canonical.updated_by),
            canonical.sync_seq,
            _serialize_creation_row(canonical),
            str(digest),
            str(canonical.created_at),
        ),
    )
    return MobileTypeCreationProof(
        type_pk=canonical.pk,
        creator_instance_id=canonical.updated_by,
        event_digest=digest,
    )


def backfill_accepted_mobile_type_creations(
    db: Database,
    *,
    known_peer_instance_ids: Collection[str],
) -> int:
    """One-time idempotent startup backfill for verifiable legacy mobile-created types on Windows.

    Only registers types whose intact initial creation event is provably unmodified (created_at ==
    updated_at, active, unarchived, manual, canonical UUIDv7, all fields active, updated_by in
    historical paired peers). Never fabricates proofs for modified or unverified types.
    """
    meta_key = "accepted_mobile_type_creations_backfill_v1"
    with db.read() as conn:
        done = conn.execute("SELECT value FROM local_meta WHERE key = ?", (meta_key,)).fetchone()
        if done is not None:
            return 0

    peer_set = set(known_peer_instance_ids)
    local_id = str(db.instance_id)
    now = str(format_utc_us(db.clock.now_utc()))
    inserted = 0
    with db.transaction() as conn:
        done = conn.execute("SELECT value FROM local_meta WHERE key = ?", (meta_key,)).fetchone()
        if done is not None:
            return 0
        rows = conn.execute(
            """SELECT * FROM custom_record_types
               WHERE source_kind = 'manual'
                 AND id != 'quick-note'
                 AND archived = 0
                 AND deleted_at IS NULL
                 AND created_at = updated_at
                 AND updated_by != ?""",
            (local_id,),
        ).fetchall()
        for raw in rows:
            row = _read(TYPES, raw)
            if not is_canonical_uuidv7(row.pk) or str(row.updated_by) not in peer_set:
                continue
            try:
                parsed = decode(row)
            except ValidationError:
                continue
            if not isinstance(parsed, RecordType) or not all(f.active for f in parsed.fields):
                continue
            canonical = replace(row, payload=parsed.payload())
            digest = compute_mobile_type_creation_digest(canonical)
            cur = conn.execute(
                """INSERT OR IGNORE INTO accepted_mobile_type_creations
                   (type_pk, creator_instance_id, event_digest, accepted_at)
                   VALUES (?, ?, ?, ?)""",
                (canonical.pk, str(canonical.updated_by), str(digest), now),
            )
            if cur.rowcount > 0:
                inserted += cur.rowcount
                # Re-allocate sync_seq and clear received_from_peer so the backfilled type + its
                # authoritative acceptance record enter the active vault publish window without
                # being skipped by echo filtering.
                conn.execute(
                    """UPDATE custom_record_types
                       SET received_from_peer = NULL, sync_seq = ?
                       WHERE id = ?""",
                    (db.next_sync_seq(), canonical.pk),
                )
        conn.execute(
            "INSERT OR REPLACE INTO local_meta(key, value) VALUES (?, '1')",
            (meta_key,),
        )
    return inserted


class RecordsRepository:
    def __init__(self, db: Database) -> None:
        self.db = db

    def is_restoring(self) -> bool:
        with self.db.read() as conn:
            row = conn.execute(
                "SELECT value FROM local_meta WHERE key = 'bootstrap_state'"
            ).fetchone()
            return row is not None and str(row["value"]) == "restoring"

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

    def save(self, row: SyncRow, *, mark_placeholder: bool = False) -> SyncRow:
        with self.db.transaction() as conn:
            stored = replace(row, received_from_peer=None, sync_seq=self.db.next_sync_seq())
            _store(conn, stored)
            if mark_placeholder:
                payload_hash = str(sha256_text(canonical_json_value(dict(stored.payload))))
                conn.execute(
                    """INSERT OR REPLACE INTO local_placeholder_seeds
                       (table_name, pk, initial_updated_at, initial_payload_hash, created_at)
                       VALUES (?, ?, ?, ?, ?)""",
                    (
                        stored.table,
                        stored.pk,
                        str(stored.updated_at),
                        payload_hash,
                        str(stored.created_at),
                    ),
                )
            else:
                conn.execute(
                    "DELETE FROM local_placeholder_seeds WHERE table_name = ? AND pk = ?",
                    (stored.table, stored.pk),
                )
            return stored


class RecordsSyncAdapter(BaseSqliteSyncTableAdapter):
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

    def iter_snapshot_rows(self, conn: sqlite3.Connection) -> Iterator[SyncRow]:
        sql = (
            "SELECT * FROM custom_record_types ORDER BY id ASC"
            if self._table == TYPES
            else "SELECT * FROM custom_records ORDER BY id ASC"
        )
        cursor = conn.execute(sql)
        try:
            for row in cursor:
                yield _read(self._table, row)
        finally:
            cursor.close()

    @override
    def iter_changes_for_publish(
        self,
        conn: sqlite3.Connection,
        *,
        since_seq: int,
        upper_seq: int,
        target_peer_id: InstanceId,
        publish_role: SyncRole,
    ) -> Iterator[SyncPublishItem]:
        checked_since = require_sqlite_non_neg_int(since_seq, "since_seq")
        checked_upper = require_sqlite_non_neg_int(upper_seq, "upper_seq")
        if self._table == TYPES:
            if publish_role == "mobile_client":
                # Independent immutable creation stream ordered strictly by original_sync_seq.
                cursor = conn.execute(
                    """SELECT type_pk, creator_instance_id, original_sync_seq, original_row_json, event_digest
                       FROM mobile_type_creations
                       WHERE original_sync_seq > ? AND original_sync_seq <= ?
                       ORDER BY original_sync_seq ASC""",
                    (checked_since, checked_upper),
                )
                try:
                    for raw in cursor:
                        orig_seq = int(raw["original_sync_seq"])
                        orig_row = _deserialize_creation_row(
                            str(raw["original_row_json"]),
                            original_sync_seq=orig_seq,
                        )
                        proof = MobileTypeCreationProof(
                            type_pk=str(raw["type_pk"]),
                            creator_instance_id=InstanceId(str(raw["creator_instance_id"])),
                            event_digest=Sha256Hex(str(raw["event_digest"])),
                        )
                        yield SyncPublishItem(row=orig_row, creation_proof=proof)
                finally:
                    cursor.close()
                return
            for row in self.iter_changes(
                conn,
                since_seq=checked_since,
                upper_seq=checked_upper,
                target_peer_id=target_peer_id,
            ):
                yield SyncPublishItem(row=row)
            return

        # custom_records: filter external rows for mobile_client and attach parent type hints.
        type_cache: dict[str, SyncRow | None] = {}
        for row in self.iter_changes(
            conn,
            since_seq=checked_since,
            upper_seq=checked_upper,
            target_peer_id=target_peer_id,
        ):
            if publish_role == "mobile_client" and row.payload.get("source_kind") != "manual":
                continue
            type_id = str(row.payload["type_id"])
            if type_id not in type_cache:
                raw_type = _get(conn, TYPES, type_id)
                type_cache[type_id] = (
                    replace(raw_type, payload=decode(raw_type).payload())
                    if raw_type is not None
                    else None
                )
            type_row = type_cache[type_id]
            hint = (
                RecordTypeDependencyHint(
                    table=ENTRIES,
                    pk=row.pk,
                    depends_on_table=TYPES,
                    depends_on_pk=type_id,
                    type_updated_at=type_row.updated_at,
                    type_deleted_at=type_row.deleted_at,
                    type_updated_by=type_row.updated_by,
                    type_schema_digest=type_row.canonical_hash(),
                )
                if type_row is not None
                else None
            )
            yield SyncPublishItem(row=row, dependency_hint=hint)

    def list_accepted_for_type_pks(
        self,
        conn: sqlite3.Connection,
        type_pks: Iterable[str],
    ) -> tuple[AcceptedMobileTypeCreationRecord, ...]:
        if self._table != TYPES:
            return ()
        unique = sorted(set(type_pks))
        if not unique:
            return ()
        placeholders = ",".join("?" for _ in unique)
        rows = conn.execute(
            f"""SELECT type_pk, creator_instance_id, event_digest, accepted_at
                FROM accepted_mobile_type_creations
                WHERE type_pk IN ({placeholders})
                ORDER BY type_pk ASC""",  # noqa: S608
            unique,
        ).fetchall()
        return tuple(
            AcceptedMobileTypeCreationRecord(
                type_pk=str(r["type_pk"]),
                creator_instance_id=InstanceId(str(r["creator_instance_id"])),
                event_digest=Sha256Hex(str(r["event_digest"])),
                accepted_at=UtcTimestamp(str(r["accepted_at"])),
            )
            for r in rows
        )

    def list_all_accepted(
        self,
        conn: sqlite3.Connection,
    ) -> tuple[AcceptedMobileTypeCreationRecord, ...]:
        if self._table != TYPES:
            return ()
        rows = conn.execute(
            """SELECT type_pk, creator_instance_id, event_digest, accepted_at
               FROM accepted_mobile_type_creations
               ORDER BY type_pk ASC"""
        ).fetchall()
        return tuple(
            AcceptedMobileTypeCreationRecord(
                type_pk=str(r["type_pk"]),
                creator_instance_id=InstanceId(str(r["creator_instance_id"])),
                event_digest=Sha256Hex(str(r["event_digest"])),
                accepted_at=UtcTimestamp(str(r["accepted_at"])),
            )
            for r in rows
        )

    def restore_accepted_in_tx(
        self,
        conn: sqlite3.Connection,
        records: Sequence[AcceptedMobileTypeCreationRecord],
    ) -> int:
        if self._table != TYPES or not records:
            return 0
        restored = 0
        for rec in records:
            # No orphan accepted registrations: require a trusted custom_record_types row in DB.
            type_exists = conn.execute(
                "SELECT 1 FROM custom_record_types WHERE id = ?",
                (rec.type_pk,),
            ).fetchone()
            if type_exists is None:
                raise ValidationError(
                    f"Cannot restore accepted_mobile_type_creations for missing type {rec.type_pk!r}",
                    code="ORPHAN_ACCEPTED_TYPE_CREATION",
                )
            existing = conn.execute(
                """SELECT creator_instance_id, event_digest
                   FROM accepted_mobile_type_creations
                   WHERE type_pk = ?""",
                (rec.type_pk,),
            ).fetchone()
            if existing is not None:
                # Semantic identity is (type_pk, creator_instance_id, event_digest); accepted_at ignored.
                if str(existing["creator_instance_id"]) == str(rec.creator_instance_id) and str(
                    existing["event_digest"]
                ) == str(rec.event_digest):
                    continue
                raise ValidationError(
                    f"Conflicting accepted_mobile_type_creations for type {rec.type_pk!r}",
                    code="CONFLICTING_ACCEPTED_TYPE_CREATION",
                )
            conn.execute(
                """INSERT INTO accepted_mobile_type_creations
                   (type_pk, creator_instance_id, event_digest, accepted_at)
                   VALUES (?, ?, ?, ?)""",
                (
                    rec.type_pk,
                    str(rec.creator_instance_id),
                    str(rec.event_digest),
                    str(rec.accepted_at),
                ),
            )
            restored += 1
        return restored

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
        return self.apply_row_with_context(
            conn,
            row,
            context=SyncApplyContext.for_lan_push(
                peer_instance_id=peer_instance_id,
                trusted_role="mobile_client",
            ),
            next_sync_seq=next_sync_seq,
        )

    @override
    def apply_row_with_context(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        context: SyncApplyContext,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        self.validate_row(row)
        decoded_remote = decode(row)
        remote = replace(row, payload=decoded_remote.payload())
        local = _get(conn, self._table, row.pk)

        if self._table == TYPES:
            if not isinstance(decoded_remote, RecordType):
                raise ValidationError("记录类型格式无效", code="INVALID_SYNC_ROW")
            return self._apply_type_row(
                conn,
                remote=remote,
                incoming=decoded_remote,
                local=local,
                context=context,
                next_sync_seq=next_sync_seq,
            )

        if not isinstance(decoded_remote, Entry):
            raise ValidationError("自定义记录格式无效", code="INVALID_SYNC_ROW")
        return self._apply_entry_row(
            conn,
            remote=remote,
            remote_entry=decoded_remote,
            local=local,
            context=context,
            next_sync_seq=next_sync_seq,
        )

    def _apply_type_row(
        self,
        conn: sqlite3.Connection,
        *,
        remote: SyncRow,
        incoming: RecordType,
        local: SyncRow | None,
        context: SyncApplyContext,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        if context.trusted_role == "windows_primary":
            if (
                context.restore_mode
                and local is not None
                and _is_intact_type_placeholder(conn, local)
            ):
                replaced = replace(
                    remote,
                    received_from_peer=context.channel_peer_id,
                    sync_seq=next_sync_seq(),
                )
                _store(conn, replaced)
                conn.execute(
                    "DELETE FROM local_placeholder_seeds WHERE table_name = ? AND pk = ?",
                    (TYPES, remote.pk),
                )
                conn.execute(
                    "DELETE FROM sync_publish_outbox WHERE table_name = ? AND pk = ? AND sync_seq <= ?",
                    (TYPES, remote.pk, local.sync_seq),
                )
                return TableApplyOutcome(
                    mutated=1,
                    generated_local_merges=0,
                    changed_keys_by_table={TYPES: frozenset({remote.pk})},
                )
            local_norm = replace(local, payload=decode(local).payload()) if local else None
            merged, changed = merge_lww_row(local_norm, remote, context.channel_peer_id)
            if not changed:
                return TableApplyOutcome(mutated=0, generated_local_merges=0)
            _store(conn, replace(merged, sync_seq=next_sync_seq()))
            conn.execute(
                "DELETE FROM local_placeholder_seeds WHERE table_name = ? AND pk = ?",
                (TYPES, remote.pk),
            )
            return TableApplyOutcome(
                mutated=1,
                generated_local_merges=int(merged.received_from_peer is None),
                changed_keys_by_table={TYPES: frozenset({remote.pk})},
            )

        # trusted_role == "mobile_client": enforce strict immutable creation proof BEFORE LWW.
        proof = context.creation_proofs.get(remote.pk)
        if (
            proof is None
            or not is_canonical_uuidv7(remote.pk)
            or remote.pk == "quick-note"
            or proof.type_pk != remote.pk
            or str(proof.creator_instance_id) != str(remote.updated_by)
            or str(remote.updated_by) != str(context.peer_instance_id)
            or str(remote.created_at) != str(remote.updated_at)
            or remote.is_deleted
            or incoming.source_kind != "manual"
            or incoming.archived
            or not all(field.active for field in incoming.fields)
        ):
            raise ValidationError(
                "移动端仅允许携带有效创建证明新建未归档的手动记录类型",
                code="WINDOWS_ONLY_TABLE",
            )

        expected_digest = compute_mobile_type_creation_digest(remote)
        if proof.event_digest != expected_digest:
            raise ValidationError(
                "记录类型创建证明摘要不匹配",
                code="WINDOWS_ONLY_TABLE",
            )

        accepted = conn.execute(
            """SELECT creator_instance_id, event_digest
               FROM accepted_mobile_type_creations
               WHERE type_pk = ?""",
            (remote.pk,),
        ).fetchone()
        if accepted is not None:
            if str(accepted["creator_instance_id"]) == str(proof.creator_instance_id) and str(
                accepted["event_digest"]
            ) == str(proof.event_digest):
                return TableApplyOutcome(mutated=0, generated_local_merges=0)
            raise ValidationError(
                "已有类型定义与字段仅允许在 Windows 修改",
                code="WINDOWS_ONLY_TABLE",
            )

        if local is not None:
            # Valid creation proof arrived for an existing unregistered local type (legacy data):
            # quarantine for manual review without overwriting local type or blocking batch peers.
            raise DeferredSyncDependencyError(
                f"本地已存在未登记的记录类型 {remote.pk}, 已隔离避免覆盖现有定义",
                reason_code="UNVERIFIED_LEGACY_TYPE_CREATION",
                depends_on_table=TYPES,
                depends_on_pk=remote.pk,
                quarantine=True,
            )

        accepted_at = str(context.received_at or remote.updated_at)
        stored = replace(
            remote,
            received_from_peer=context.channel_peer_id,
            sync_seq=next_sync_seq(),
        )
        _store(conn, stored)
        conn.execute(
            """INSERT INTO accepted_mobile_type_creations
               (type_pk, creator_instance_id, event_digest, accepted_at)
               VALUES (?, ?, ?, ?)""",
            (remote.pk, str(proof.creator_instance_id), str(proof.event_digest), accepted_at),
        )
        return TableApplyOutcome(
            mutated=1,
            generated_local_merges=0,
            changed_keys_by_table={TYPES: frozenset({remote.pk})},
        )

    def _apply_entry_row(
        self,
        conn: sqlite3.Connection,
        *,
        remote: SyncRow,
        remote_entry: Entry,
        local: SyncRow | None,
        context: SyncApplyContext,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        if context.trusted_role == "mobile_client" and remote_entry.source_kind != "manual":
            raise ValidationError("不允许从移动端修改外部导入记录", code="WINDOWS_ONLY_TABLE")

        if local is not None:
            previous = decode(local)
            if not isinstance(previous, Entry) or (
                previous.type_id != remote_entry.type_id
                or previous.source_kind != remote_entry.source_kind
            ):
                if context.is_deferred_replay:
                    raise DeferredSyncDependencyError(
                        "不能变更记录类型或来源",
                        reason_code="IMMUTABLE_FIELD_VIOLATION",
                        depends_on_table=TYPES,
                        depends_on_pk=remote_entry.type_id,
                        quarantine=True,
                    )
                raise ValidationError("不能变更记录类型", code="IMMUTABLE_FIELD_VIOLATION")

        local_norm = replace(local, payload=decode(local).payload()) if local else None
        merged, changed = merge_lww_row(local_norm, remote, context.channel_peer_id)
        if not changed:
            return TableApplyOutcome(mutated=0, generated_local_merges=0)

        incoming = cast(Entry, decode(merged))
        schema_row = _get(conn, TYPES, incoming.type_id)
        required_hint = context.dependency_hints.get((ENTRIES, remote.pk))

        if merged.is_deleted:
            if schema_row is None:
                raise DeferredSyncDependencyError(
                    "未知的记录类型",
                    reason_code="MISSING_TYPE",
                    depends_on_table=TYPES,
                    depends_on_pk=incoming.type_id,
                    quarantine=False,
                    required_hint=required_hint,
                )
        else:
            schema_norm = (
                replace(schema_row, payload=decode(schema_row).payload())
                if schema_row is not None
                else None
            )
            definition = cast(RecordType, decode(schema_norm)) if schema_norm is not None else None
            dep = classify_record_dependency(
                incoming,
                definition,
                local_type_row=schema_norm,
                required_hint=required_hint,
            )
            if dep.status == "missing_type":
                raise DeferredSyncDependencyError(
                    dep.detail,
                    reason_code="MISSING_TYPE",
                    depends_on_table=TYPES,
                    depends_on_pk=incoming.type_id,
                    quarantine=False,
                    required_hint=required_hint,
                )
            if dep.status == "stale_type_schema":
                raise DeferredSyncDependencyError(
                    dep.detail,
                    reason_code="STALE_TYPE_SCHEMA",
                    depends_on_table=TYPES,
                    depends_on_pk=incoming.type_id,
                    quarantine=dep.quarantine,
                    required_hint=required_hint,
                )
            if dep.status in ("invalid_field_value", "source_kind_mismatch"):
                raise DeferredSyncDependencyError(
                    dep.detail,
                    reason_code="INVALID_FIELD_VALUE",
                    depends_on_table=TYPES,
                    depends_on_pk=incoming.type_id,
                    quarantine=True,
                    required_hint=required_hint,
                )

        _store(conn, replace(merged, sync_seq=next_sync_seq()))
        return TableApplyOutcome(
            mutated=1,
            generated_local_merges=int(merged.received_from_peer is None),
            changed_keys_by_table={ENTRIES: frozenset({remote.pk})},
        )
