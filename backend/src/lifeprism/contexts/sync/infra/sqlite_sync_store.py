from __future__ import annotations

import heapq
import json
import sqlite3
from collections.abc import Callable, Iterable, Iterator, Mapping, Sequence
from contextlib import AbstractContextManager
from dataclasses import replace
from typing import Any, cast

from lifeprism.contexts.sync.domain import (
    DEFAULT_CHANGES_PAGE_BYTES,
    MAX_CHANGES_PAYLOAD_BYTES,
    BatchApplyResult,
    DeferredRowStatus,
    OutboxPriority,
    SyncChangesBatch,
    SyncChangesPage,
    SyncChangesWireEncoderPort,
    SyncCursor,
    SyncDeferredRow,
    SyncInboundWatermark,
)
from lifeprism.contexts.sync.infra.outbox import SyncPublishOutboxStore
from lifeprism.infra.db import (
    AcceptedMobileTypeCreationRecord,
    ActiveBlobRef,
    Database,
    SqliteAcceptedCreationRegistryPort,
    SqliteBlobReferenceProvider,
    SqliteSyncTableAdapter,
)
from lifeprism.shared import (
    ConflictError,
    DataIntegrityError,
    DeferredReasonCode,
    DeferredSyncDependencyError,
    InstanceId,
    MobileTypeCreationProof,
    PayloadTooLargeError,
    RecordTypeDependencyHint,
    Sha256Hex,
    SyncApplyContext,
    SyncPublishItem,
    SyncRole,
    SyncRow,
    SyncScalar,
    UtcTimestamp,
    ValidationError,
    format_utc_us,
    new_uuid7,
    require_identifier,
    require_sqlite_non_neg_int,
    sha256_text,
)

_MAX_DRAIN_PASSES = 16


def _read_seq_from_conn(conn: sqlite3.Connection) -> int:
    row = conn.execute("SELECT value FROM local_meta WHERE key = 'current_sync_seq'").fetchone()
    return int(row["value"]) if row is not None else 0


def _row_to_json_dict(row: SyncRow) -> dict[str, object]:
    return {
        "table": row.table,
        "pk": row.pk,
        "payload": dict(row.payload),
        "created_at": str(row.created_at),
        "updated_at": str(row.updated_at),
        "updated_by": str(row.updated_by),
        "deleted_at": str(row.deleted_at) if row.deleted_at is not None else None,
        "received_from_peer": (
            str(row.received_from_peer) if row.received_from_peer is not None else None
        ),
        "sync_seq": row.sync_seq,
    }


def _row_from_json_str(raw: str) -> SyncRow:
    obj = cast(dict[str, Any], json.loads(raw))
    payload = cast(dict[str, SyncScalar], obj["payload"])
    deleted = obj.get("deleted_at")
    received = obj.get("received_from_peer")
    return SyncRow(
        table=str(obj["table"]),
        pk=str(obj["pk"]),
        payload=payload,
        created_at=UtcTimestamp(str(obj["created_at"])),
        updated_at=UtcTimestamp(str(obj["updated_at"])),
        updated_by=InstanceId(str(obj["updated_by"])),
        deleted_at=UtcTimestamp(str(deleted)) if deleted is not None else None,
        received_from_peer=InstanceId(str(received)) if received is not None else None,
        sync_seq=int(obj.get("sync_seq", 0)),
    )


def _proof_to_json_dict(proof: MobileTypeCreationProof) -> dict[str, object]:
    return {
        "type_pk": proof.type_pk,
        "creator_instance_id": str(proof.creator_instance_id),
        "event_digest": str(proof.event_digest),
    }


def _proof_from_json_str(raw: str) -> MobileTypeCreationProof | None:
    obj = cast(dict[str, Any], json.loads(raw))
    if not obj:
        return None
    return MobileTypeCreationProof(
        type_pk=str(obj["type_pk"]),
        creator_instance_id=InstanceId(str(obj["creator_instance_id"])),
        event_digest=Sha256Hex(str(obj["event_digest"])),
    )


def _hint_to_json_dict(hint: RecordTypeDependencyHint) -> dict[str, object]:
    return {
        "table": hint.table,
        "pk": hint.pk,
        "depends_on_table": hint.depends_on_table,
        "depends_on_pk": hint.depends_on_pk,
        "type_updated_at": str(hint.type_updated_at),
        "type_deleted_at": (
            str(hint.type_deleted_at) if hint.type_deleted_at is not None else None
        ),
        "type_updated_by": str(hint.type_updated_by),
        "type_schema_digest": str(hint.type_schema_digest),
    }


class _DefaultJsonWireEncoder:
    """Compact UTF-8 wire JSON encoder matching adapters/sync/wire.py field-for-field."""

    def encode_row_bytes(self, row: SyncRow) -> int:
        return len(
            json.dumps(_row_to_json_dict(row), ensure_ascii=False, separators=(",", ":")).encode(
                "utf-8"
            )
        )

    def encode_creation_proof_bytes(self, proof: MobileTypeCreationProof) -> int:
        return len(
            json.dumps(
                _proof_to_json_dict(proof), ensure_ascii=False, separators=(",", ":")
            ).encode("utf-8")
        )

    def encode_dependency_hint_bytes(self, hint: RecordTypeDependencyHint) -> int:
        return len(
            json.dumps(_hint_to_json_dict(hint), ensure_ascii=False, separators=(",", ":")).encode(
                "utf-8"
            )
        )

    def encode_page(self, page: SyncChangesPage) -> bytes:
        obj = {
            "from_instance_id": str(page.batch.from_instance_id),
            "max_seq": page.batch.max_seq,
            "upper_seq": page.upper_seq,
            "current_seq": page.current_seq,
            "tables": {
                tbl: [_row_to_json_dict(r) for r in rows] for tbl, rows in page.batch.tables.items()
            },
            "creation_proofs": [_proof_to_json_dict(p) for p in page.batch.creation_proofs],
            "dependency_hints": [_hint_to_json_dict(h) for h in page.batch.dependency_hints],
            "has_more": page.has_more,
        }
        return json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")

    def encode_push_batch(self, batch: SyncChangesBatch) -> bytes:
        obj = {
            "from_instance_id": str(batch.from_instance_id),
            "max_seq": batch.max_seq,
            "tables": {
                tbl: [_row_to_json_dict(r) for r in rows] for tbl, rows in batch.tables.items()
            },
            "creation_proofs": [_proof_to_json_dict(p) for p in batch.creation_proofs],
            "dependency_hints": [_hint_to_json_dict(h) for h in batch.dependency_hints],
            "has_more": False,
        }
        return json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


def _group_rows_by_table(rows: Sequence[SyncRow]) -> dict[str, tuple[SyncRow, ...]]:
    grouped: dict[str, list[SyncRow]] = {}
    for row in rows:
        grouped.setdefault(row.table, []).append(row)
    return {tbl: tuple(items) for tbl, items in grouped.items()}


def recompute_inbound_watermark_in_tx(
    conn: sqlite3.Connection,
    *,
    source_scope: str,
    source_actor_id: str,
    received_seq: int | None,
    now: str,
) -> None:
    existing = conn.execute(
        """SELECT received_through_seq
           FROM sync_inbound_watermarks
           WHERE source_scope = ? AND source_actor_id = ?""",
        (source_scope, source_actor_id),
    ).fetchone()
    prev_received = int(existing["received_through_seq"]) if existing is not None else 0
    effective_received = (
        max(prev_received, received_seq) if received_seq is not None else prev_received
    )
    min_row = conn.execute(
        """SELECT MIN(row_sync_seq) AS min_seq
           FROM sync_deferred_rows
           WHERE source_scope = ? AND source_actor_id = ?
             AND status IN ('pending', 'quarantined')""",
        (source_scope, source_actor_id),
    ).fetchone()
    min_unresolved = (
        int(min_row["min_seq"]) if min_row is not None and min_row["min_seq"] is not None else None
    )
    if min_unresolved is None:
        resolved = effective_received
    else:
        resolved = min(effective_received, max(0, min_unresolved - 1))

    conn.execute(
        """INSERT INTO sync_inbound_watermarks
           (source_scope, source_actor_id, received_through_seq, resolved_through_seq, updated_at)
           VALUES (?, ?, ?, ?, ?)
           ON CONFLICT(source_scope, source_actor_id) DO UPDATE SET
               received_through_seq = excluded.received_through_seq,
               resolved_through_seq = excluded.resolved_through_seq,
               updated_at = excluded.updated_at""",
        (source_scope, source_actor_id, effective_received, resolved, now),
    )


def _map_deferred_row(r: sqlite3.Row) -> SyncDeferredRow:
    return SyncDeferredRow(
        deferred_id=str(r["deferred_id"]),
        source_scope=str(r["source_scope"]),
        source_actor_id=str(r["source_actor_id"]),
        commit_id=str(r["commit_id"]) if r["commit_id"] is not None else None,
        table_name=str(r["table_name"]),
        pk=str(r["pk"]),
        row_sync_seq=int(r["row_sync_seq"]),
        trusted_role=cast(SyncRole, str(r["trusted_role"])),
        channel_peer_id=InstanceId(str(r["channel_peer_id"])),
        depends_on_table=str(r["depends_on_table"]),
        depends_on_pk=str(r["depends_on_pk"]),
        reason_code=cast(DeferredReasonCode, str(r["reason_code"])),
        status=cast(DeferredRowStatus, str(r["status"])),
        last_error=str(r["last_error"]) if r["last_error"] is not None else None,
        created_at=UtcTimestamp(str(r["created_at"])),
        updated_at=UtcTimestamp(str(r["updated_at"])),
    )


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
        accepted_creation_registries: Sequence[SqliteAcceptedCreationRegistryPort] = (),
        wire_encoder: SyncChangesWireEncoderPort | None = None,
        hard_payload_limit_bytes: int = MAX_CHANGES_PAYLOAD_BYTES,
        outbox_store: SyncPublishOutboxStore | None = None,
        outbox_destinations_provider: Callable[[], Sequence[str]] | None = None,
        local_role: SyncRole = "windows_primary",
    ) -> None:
        if not adapters:
            raise ValueError("SqliteSyncStore requires at least one SqliteSyncTableAdapter")
        if isinstance(hard_payload_limit_bytes, bool) or hard_payload_limit_bytes < 512:
            raise ValueError(
                f"hard_payload_limit_bytes must be int >= 512, got {hard_payload_limit_bytes!r}"
            )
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
        self._blob_providers_by_table = {p.table_name: p for p in blob_providers}
        self._accepted_creation_registries = tuple(accepted_creation_registries)
        self._wire_encoder: SyncChangesWireEncoderPort = (
            wire_encoder if wire_encoder is not None else _DefaultJsonWireEncoder()
        )
        self._hard_limit_bytes = hard_payload_limit_bytes
        self._outbox_store = outbox_store
        self._outbox_destinations_provider = outbox_destinations_provider
        self._on_mutated_in_tx: Callable[[sqlite3.Connection, str], None] | None = None
        self._local_role: SyncRole = local_role
        self._last_page_rows_fetched_from_db = 0

    def set_on_mutated_in_tx(
        self,
        hook: Callable[[sqlite3.Connection, str], None] | None,
    ) -> None:
        self._on_mutated_in_tx = hook

    def set_outbox_destinations_provider(
        self,
        provider: Callable[[], Sequence[str]] | None,
    ) -> None:
        """Late-bind active publish destinations provider (e.g. active S3 vault destination)."""
        self._outbox_destinations_provider = provider

    def record_local_sync_seq_outbox_in_tx(
        self,
        conn: sqlite3.Connection,
        prev_seq: int,
        last_seq: int,
    ) -> None:
        """Same-transaction outbox hook recording newly committed local business rows."""
        if (
            self._outbox_store is None
            or self._outbox_destinations_provider is None
            or last_seq <= prev_seq
        ):
            return
        destinations = tuple(self._outbox_destinations_provider())
        if not destinations:
            return
        now = format_utc_us(self._db.clock.now_utc())
        for dest in destinations:
            dest_peer = InstanceId(dest.replace(":", "#"))
            for adapter in self._ordered_adapters:
                for item in adapter.iter_changes_for_publish(
                    conn,
                    since_seq=prev_seq,
                    upper_seq=last_seq,
                    target_peer_id=dest_peer,
                    publish_role=self._local_role,
                ):
                    if item.row.sync_seq < 1:
                        continue
                    self._outbox_store.record_pending_in_tx(
                        conn,
                        destination_key=dest,
                        table_name=item.row.table,
                        pk=item.row.pk,
                        sync_seq=item.row.sync_seq,
                        priority=adapter.outbox_priority,
                        created_at=now,
                    )

    @property
    def last_page_rows_fetched_from_db(self) -> int:
        """Number of rows fetched from SQLite cursors during the most recent get_changes_page()."""
        return self._last_page_rows_fetched_from_db

    @property
    def instance_id(self) -> InstanceId:
        return self._db.instance_id

    @property
    def registered_tables(self) -> frozenset[str]:
        return frozenset(self._adapters_by_table.keys())

    @property
    def registered_adapters(self) -> tuple[SqliteSyncTableAdapter, ...]:
        """Return registered table adapters ordered deterministically by (apply_order, table_name)."""
        return self._ordered_adapters

    def current_sync_seq(self) -> int:
        return self._db.current_sync_seq()

    # ---- Peer Cursors & Inbound Dual Watermarks ----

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

    def get_inbound_watermark(
        self,
        source_scope: str,
        source_actor_id: str,
    ) -> SyncInboundWatermark:
        scope = require_identifier(source_scope, "source_scope")
        actor = require_identifier(source_actor_id, "source_actor_id")
        with self._db.read() as conn:
            row = conn.execute(
                """SELECT source_scope, source_actor_id, received_through_seq,
                          resolved_through_seq, updated_at
                   FROM sync_inbound_watermarks
                   WHERE source_scope = ? AND source_actor_id = ?""",
                (scope, actor),
            ).fetchone()
        if row is None:
            return SyncInboundWatermark(source_scope=scope, source_actor_id=actor)
        return SyncInboundWatermark(
            source_scope=str(row["source_scope"]),
            source_actor_id=str(row["source_actor_id"]),
            received_through_seq=int(row["received_through_seq"]),
            resolved_through_seq=int(row["resolved_through_seq"]),
            updated_at=UtcTimestamp(str(row["updated_at"])),
        )

    def list_deferred_rows(
        self,
        *,
        status: DeferredRowStatus | None = None,
        source_scope: str | None = None,
    ) -> list[SyncDeferredRow]:
        sql = "SELECT * FROM sync_deferred_rows WHERE 1=1"
        params: list[object] = []
        if status is not None:
            sql += " AND status = ?"
            params.append(status)
        if source_scope is not None:
            sql += " AND source_scope = ?"
            params.append(source_scope)
        sql += " ORDER BY row_sync_seq ASC, created_at ASC, deferred_id ASC"
        with self._db.read() as conn:
            rows = conn.execute(sql, params).fetchall()
        return [_map_deferred_row(r) for r in rows]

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
        *,
        publish_role: SyncRole = "windows_primary",
    ) -> SyncChangesBatch:
        """Extract all registered syncable tables > since_seq from one BEGIN DEFERRED snapshot."""
        checked_since = require_sqlite_non_neg_int(since_seq, "since_seq")
        checked_peer = InstanceId(require_identifier(str(target_peer_id), "target_peer_id"))
        tables: dict[str, tuple[SyncRow, ...]] = {}
        proofs: list[MobileTypeCreationProof] = []
        hints: list[RecordTypeDependencyHint] = []
        with self._db.read() as conn:
            max_seq = _read_seq_from_conn(conn)
            for adapter in self._ordered_adapters:
                items = list(
                    adapter.iter_changes_for_publish(
                        conn,
                        since_seq=checked_since,
                        upper_seq=max_seq,
                        target_peer_id=checked_peer,
                        publish_role=publish_role,
                    )
                )
                if items:
                    tables[adapter.table_name] = tuple(i.row for i in items)
                    for item in items:
                        if item.creation_proof is not None:
                            proofs.append(item.creation_proof)
                        if item.dependency_hint is not None:
                            hints.append(item.dependency_hint)
        return SyncChangesBatch(
            from_instance_id=self._db.instance_id,
            max_seq=max_seq,
            tables=tables,
            creation_proofs=tuple(proofs),
            dependency_hints=tuple(hints),
        )

    def get_changes_page(
        self,
        since_seq: int,
        target_peer_id: InstanceId,
        *,
        upper_seq: int | None = None,
        max_bytes: int = DEFAULT_CHANGES_PAGE_BYTES,
        for_push: bool = False,
        publish_role: SyncRole = "windows_primary",
    ) -> SyncChangesPage:
        """Extract one bounded-memory global-seq-ordered page inside a single BEGIN DEFERRED snapshot."""
        with self._db.read() as conn:
            return self.get_changes_page_on_conn(
                conn,
                since_seq,
                target_peer_id,
                upper_seq=upper_seq,
                max_bytes=max_bytes,
                for_push=for_push,
                publish_role=publish_role,
            )

    def get_changes_page_on_conn(
        self,
        conn: sqlite3.Connection,
        since_seq: int,
        target_peer_id: InstanceId,
        *,
        upper_seq: int | None = None,
        max_bytes: int = DEFAULT_CHANGES_PAGE_BYTES,
        for_push: bool = False,
        publish_role: SyncRole = "windows_primary",
    ) -> SyncChangesPage:
        """Extract one bounded-memory global-seq-ordered page using caller's read-only snapshot conn."""
        try:
            checked_since = require_sqlite_non_neg_int(since_seq, "since_seq")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_SYNC_SEQ") from exc
        try:
            checked_peer = InstanceId(require_identifier(str(target_peer_id), "target_peer_id"))
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_PEER_ID") from exc
        if isinstance(max_bytes, bool) or max_bytes < 1:
            raise ValidationError(
                f"max_bytes must be a positive int, got {max_bytes!r}",
                code="INVALID_PAGE_LIMIT",
            )

        checked_upper_arg: int | None = None
        if upper_seq is not None:
            try:
                checked_upper_arg = require_sqlite_non_neg_int(upper_seq, "upper_seq")
            except ValueError as exc:
                raise ValidationError(str(exc), code="INVALID_SYNC_PAGE") from exc

        rows_fetched = 0
        current_seq = _read_seq_from_conn(conn)
        if checked_upper_arg is None:
            effective_upper = current_seq
        else:
            if checked_upper_arg > current_seq:
                raise ConflictError(
                    f"Requested upper_seq ({checked_upper_arg}) exceeds host "
                    f"current_seq ({current_seq})",
                    code="PEER_SEQ_REGRESSED",
                )
            if checked_upper_arg < checked_since:
                raise ValidationError(
                    f"Requested upper_seq ({checked_upper_arg}) < since_seq ({checked_since})",
                    code="INVALID_SYNC_PAGE",
                )
            effective_upper = checked_upper_arg

        if checked_since >= effective_upper:
            self._last_page_rows_fetched_from_db = 0
            empty_batch = SyncChangesBatch(
                from_instance_id=self._db.instance_id,
                max_seq=effective_upper,
                tables={},
            )
            empty_page = SyncChangesPage(
                batch=empty_batch,
                upper_seq=effective_upper,
                current_seq=current_seq,
                has_more=False,
            )
            if for_push:
                empty_push_wire = self._wire_encoder.encode_push_batch(empty_batch)
                return replace(
                    empty_page,
                    batch=replace(empty_batch, encoded_wire_bytes=empty_push_wire),
                    encoded_wire_bytes=empty_push_wire,
                )
            return replace(
                empty_page,
                encoded_wire_bytes=self._wire_encoder.encode_page(empty_page),
            )

        empty_probe_batch = SyncChangesBatch(
            from_instance_id=self._db.instance_id,
            max_seq=effective_upper,
            tables={},
        )
        empty_probe = SyncChangesPage(
            batch=empty_probe_batch,
            upper_seq=effective_upper,
            current_seq=current_seq,
            has_more=False,
        )
        envelope_overhead = (
            len(self._wire_encoder.encode_push_batch(empty_probe_batch))
            if for_push
            else len(self._wire_encoder.encode_page(empty_probe))
        )
        soft_budget = min(max_bytes, self._hard_limit_bytes)

        iters: list[Iterator[SyncPublishItem]] = [
            adapter.iter_changes_for_publish(
                conn,
                since_seq=checked_since,
                upper_seq=effective_upper,
                target_peer_id=checked_peer,
                publish_role=publish_role,
            )
            for adapter in self._ordered_adapters
        ]
        selected_items: list[SyncPublishItem] = []
        tables_seen: set[str] = set()
        estimated_bytes = envelope_overhead
        has_more = False
        prev_seq: int | None = None

        try:
            heap: list[tuple[int, int, SyncPublishItem]] = []
            for idx, it in enumerate(iters):
                first = next(it, None)
                if first is not None:
                    rows_fetched += 1
                    heapq.heappush(heap, (first.row.sync_seq, idx, first))

            while heap:
                seq, idx, item = heapq.heappop(heap)
                nxt = next(iters[idx], None)
                if nxt is not None:
                    rows_fetched += 1
                    heapq.heappush(heap, (nxt.row.sync_seq, idx, nxt))

                row = item.row
                if (prev_seq is not None and seq == prev_seq) or (heap and heap[0][0] == seq):
                    raise DataIntegrityError(
                        f"Duplicate global sync_seq={seq} detected while paginating changes",
                        code="DUPLICATE_SYNC_SEQ",
                    )
                if prev_seq is not None and seq < prev_seq:
                    raise DataIntegrityError(
                        f"Non-monotonic sync_seq={seq} < {prev_seq} in table {row.table!r}",
                        code="INVALID_SYNC_SEQ",
                    )

                row_bytes = self._wire_encoder.encode_row_bytes(row)
                table_overhead = (
                    len(row.table.encode("utf-8")) + 6 if row.table not in tables_seen else 1
                )
                proof_bytes = (
                    self._wire_encoder.encode_creation_proof_bytes(item.creation_proof) + 1
                    if item.creation_proof is not None
                    else 0
                )
                hint_bytes = (
                    self._wire_encoder.encode_dependency_hint_bytes(item.dependency_hint) + 1
                    if item.dependency_hint is not None
                    else 0
                )
                projected_item_total = row_bytes + table_overhead + proof_bytes + hint_bytes

                if selected_items and (
                    estimated_bytes + projected_item_total > soft_budget
                    or envelope_overhead + projected_item_total > self._hard_limit_bytes
                ):
                    has_more = True
                    break

                selected_items.append(item)
                tables_seen.add(row.table)
                estimated_bytes += projected_item_total
                prev_seq = seq
        finally:
            for it in iters:
                close_fn = getattr(it, "close", None)
                if callable(close_fn):
                    close_fn()

        self._last_page_rows_fetched_from_db = rows_fetched

        # Layer 2: exact final wire encoding + hard ceiling & multi-row soft budget verification.
        page_has_more = has_more
        while True:
            page_max_seq = selected_items[-1].row.sync_seq if page_has_more else effective_upper
            selected_rows = [i.row for i in selected_items]
            selected_proofs = tuple(
                i.creation_proof for i in selected_items if i.creation_proof is not None
            )
            selected_hints = tuple(
                i.dependency_hint for i in selected_items if i.dependency_hint is not None
            )
            candidate_batch = SyncChangesBatch(
                from_instance_id=self._db.instance_id,
                max_seq=page_max_seq,
                tables=_group_rows_by_table(selected_rows),
                creation_proofs=selected_proofs,
                dependency_hints=selected_hints,
            )
            page = SyncChangesPage(
                batch=candidate_batch,
                upper_seq=effective_upper,
                current_seq=current_seq,
                has_more=page_has_more,
            )
            encoded = (
                self._wire_encoder.encode_push_batch(candidate_batch)
                if for_push
                else self._wire_encoder.encode_page(page)
            )
            encoded_len = len(encoded)

            if encoded_len <= self._hard_limit_bytes and (
                len(selected_items) <= 1 or encoded_len <= max_bytes
            ):
                if for_push:
                    return replace(
                        page,
                        batch=replace(candidate_batch, encoded_wire_bytes=encoded),
                        encoded_wire_bytes=encoded,
                    )
                return replace(page, encoded_wire_bytes=encoded)

            if len(selected_items) <= 1:
                if not selected_items:
                    raise PayloadTooLargeError(
                        f"Empty sync page envelope encodes to {encoded_len} bytes, "
                        f"exceeding {self._hard_limit_bytes}-byte transfer ceiling",
                        limit_bytes=self._hard_limit_bytes,
                    )
                only = selected_items[0].row
                raise PayloadTooLargeError(
                    f"Single sync row ({only.table}, {only.pk}) encodes to {encoded_len} bytes, "
                    f"exceeding {self._hard_limit_bytes}-byte transfer ceiling",
                    table=only.table,
                    pk=only.pk,
                    sync_seq=only.sync_seq,
                    limit_bytes=self._hard_limit_bytes,
                )

            selected_items.pop()
            page_has_more = True

    def _enqueue_deferred_in_tx(
        self,
        conn: sqlite3.Connection,
        *,
        row: SyncRow,
        batch_max_seq: int,
        context: SyncApplyContext,
        dep: DeferredSyncDependencyError,
        now: str,
    ) -> DeferredRowStatus:
        raw_row_json = json.dumps(_row_to_json_dict(row), ensure_ascii=False, separators=(",", ":"))
        raw_row_digest = str(sha256_text(raw_row_json))
        row_seq = row.sync_seq if row.sync_seq >= 1 else max(1, batch_max_seq)
        proof = context.creation_proofs.get(row.pk)
        auth_proof_json = (
            json.dumps(_proof_to_json_dict(proof), ensure_ascii=False, separators=(",", ":"))
            if proof is not None
            else "{}"
        )
        hint = dep.required_hint or context.dependency_hints.get((row.table, row.pk))
        status: DeferredRowStatus = "quarantined" if dep.quarantine else "pending"
        conn.execute(
            """INSERT INTO sync_deferred_rows (
                   deferred_id, source_scope, source_actor_id, peer_instance_id, commit_id,
                   table_name, pk, row_sync_seq, raw_row_json, raw_row_digest,
                   trusted_role, channel_peer_id, auth_proof_json,
                   depends_on_table, depends_on_pk,
                   required_type_updated_at, required_type_deleted_at,
                   required_type_updated_by, required_type_digest,
                   reason_code, status, last_error, created_at, updated_at
               ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
               ON CONFLICT(source_scope, source_actor_id, table_name, pk, row_sync_seq, raw_row_digest)
               DO UPDATE SET
                   peer_instance_id = COALESCE(excluded.peer_instance_id, sync_deferred_rows.peer_instance_id),
                   status = CASE
                       WHEN excluded.status = 'quarantined' THEN 'quarantined'
                       ELSE sync_deferred_rows.status
                   END,
                   reason_code = CASE
                       WHEN excluded.status = 'quarantined' THEN excluded.reason_code
                       ELSE sync_deferred_rows.reason_code
                   END,
                   last_error = CASE
                       WHEN excluded.status = 'quarantined' THEN excluded.last_error
                       ELSE sync_deferred_rows.last_error
                   END,
                   updated_at = CASE
                       WHEN excluded.status = 'quarantined' THEN excluded.updated_at
                       ELSE sync_deferred_rows.updated_at
                   END""",
            (
                new_uuid7(),
                context.source_scope,
                context.source_actor_id,
                str(context.peer_instance_id),
                context.commit_id,
                row.table,
                row.pk,
                row_seq,
                raw_row_json,
                raw_row_digest,
                context.trusted_role,
                str(context.channel_peer_id),
                auth_proof_json,
                dep.depends_on_table,
                dep.depends_on_pk,
                str(hint.type_updated_at) if hint is not None else None,
                str(hint.type_deleted_at)
                if hint is not None and hint.type_deleted_at is not None
                else None,
                str(hint.type_updated_by) if hint is not None else None,
                str(hint.type_schema_digest) if hint is not None else None,
                dep.reason_code,
                status,
                str(dep),
                now,
                now,
            ),
        )
        return status

    def _record_outbox_for_applied_range_in_tx(
        self,
        conn: sqlite3.Connection,
        *,
        context: SyncApplyContext,
        touched_tables: Iterable[str],
        seq_before: int,
        seq_after: int,
        now_ts: UtcTimestamp,
    ) -> None:
        if (
            self._outbox_store is None
            or self._outbox_destinations_provider is None
            or seq_after <= seq_before
        ):
            return
        destinations = tuple(self._outbox_destinations_provider())
        if not destinations:
            return
        is_lan = context.source_scope.startswith("lan_")
        touched = sorted(set(touched_tables))
        if not touched:
            return
        for dest in destinations:
            dest_peer = InstanceId(dest.replace(":", "#"))
            for table_name in touched:
                adapter = self._adapters_by_table.get(table_name)
                if adapter is None:
                    continue
                for item in adapter.iter_changes_for_publish(
                    conn,
                    since_seq=seq_before,
                    upper_seq=seq_after,
                    target_peer_id=dest_peer,
                    publish_role=self._local_role,
                ):
                    row = item.row
                    if row.sync_seq < 1:
                        continue
                    is_local_merge = row.received_from_peer is None
                    if dest == context.source_scope and not is_local_merge:
                        continue
                    if is_local_merge:
                        priority: OutboxPriority = "merge"
                    elif is_lan:
                        priority = "lan_relay"
                    else:
                        continue
                    self._outbox_store.record_pending_in_tx(
                        conn,
                        destination_key=dest,
                        table_name=row.table,
                        pk=row.pk,
                        sync_seq=row.sync_seq,
                        priority=priority,
                        created_at=now_ts,
                    )

    def apply_batch_in_tx(
        self,
        conn: sqlite3.Connection,
        batch: SyncChangesBatch,
        *,
        advance_pull_cursor: bool = False,
        apply_context: SyncApplyContext | None = None,
        accepted_creation_records: Sequence[AcceptedMobileTypeCreationRecord] = (),
    ) -> BatchApplyResult:
        """Pure in-transaction merge with ZERO internal commit, deferred drain, or post-hooks."""
        for table_name, rows in batch.tables.items():
            adapter = self._adapters_by_table.get(table_name)
            if adapter is None:
                raise ValidationError(
                    f"Unregistered sync table in incoming batch: {table_name!r}",
                    code="UNKNOWN_SYNC_TABLE",
                )
            for row in rows:
                adapter.validate_row(row)

        now_ts = format_utc_us(self._db.clock.now_utc())
        now_str = str(now_ts)
        if apply_context is None:
            ctx = SyncApplyContext.for_lan_push(
                peer_instance_id=batch.from_instance_id,
                trusted_role="mobile_client",
                creation_proofs=batch.creation_proofs,
                dependency_hints=batch.dependency_hints,
            )
            ctx = replace(ctx, received_at=now_ts)
        else:
            proofs_map = (
                dict(apply_context.creation_proofs)
                if apply_context.creation_proofs
                else {p.type_pk: p for p in batch.creation_proofs}
            )
            hints_map = (
                dict(apply_context.dependency_hints)
                if apply_context.dependency_hints
                else {(h.table, h.pk): h for h in batch.dependency_hints}
            )
            ctx = replace(
                apply_context,
                creation_proofs=proofs_map,
                dependency_hints=hints_map,
                received_at=apply_context.received_at or now_ts,
            )

        if accepted_creation_records and ctx.trusted_role != "windows_primary":
            raise ValidationError(
                "Only windows_primary segments may carry accepted_mobile_type_creations",
                code="UNAUTHORIZED_ACCEPTED_TYPE_CREATIONS",
            )

        mutated = 0
        generated_local_merges = 0
        deferred_count = 0
        quarantined_count = 0
        changed_by_table: dict[str, set[str]] = {}
        peer = batch.from_instance_id

        with self._db.suppress_sync_seq_outbox_hook():
            seq_before_batch = _read_seq_from_conn(conn)
            for adapter in self._ordered_adapters:
                rows = batch.tables.get(adapter.table_name, ())
                for row in rows:
                    try:
                        outcome = adapter.apply_row_with_context(
                            conn,
                            row,
                            context=ctx,
                            next_sync_seq=self._db.next_sync_seq,
                        )
                    except DeferredSyncDependencyError as dep:
                        status = self._enqueue_deferred_in_tx(
                            conn,
                            row=row,
                            batch_max_seq=batch.max_seq,
                            context=ctx,
                            dep=dep,
                            now=now_str,
                        )
                        if status == "quarantined":
                            quarantined_count += 1
                        else:
                            deferred_count += 1
                        continue

                    mutated += outcome.mutated
                    generated_local_merges += outcome.generated_local_merges
                    for tbl, keys in outcome.changed_keys_by_table.items():
                        changed_by_table.setdefault(tbl, set()).update(keys)

            if accepted_creation_records:
                for registry in self._accepted_creation_registries:
                    registry.restore_accepted_in_tx(conn, accepted_creation_records)

            seq_after_batch = _read_seq_from_conn(conn)
            self._record_outbox_for_applied_range_in_tx(
                conn,
                context=ctx,
                touched_tables=changed_by_table.keys(),
                seq_before=seq_before_batch,
                seq_after=seq_after_batch,
                now_ts=now_ts,
            )

            recompute_inbound_watermark_in_tx(
                conn,
                source_scope=ctx.source_scope,
                source_actor_id=ctx.source_actor_id,
                received_seq=batch.max_seq,
                now=now_str,
            )

            if advance_pull_cursor:
                self._advance_pulled_seq_in_tx(conn, peer, batch.max_seq)

            if self._on_mutated_in_tx is not None and (
                mutated > 0 or deferred_count > 0 or quarantined_count > 0
            ):
                self._on_mutated_in_tx(conn, "SYNC_BATCH_APPLIED")

            local_seq = _read_seq_from_conn(conn)

        return BatchApplyResult(
            mutated=mutated,
            generated_local_merges=generated_local_merges,
            changed_keys_by_table={tbl: frozenset(keys) for tbl, keys in changed_by_table.items()},
            local_sync_seq=local_seq,
            deferred_count=deferred_count,
            quarantined_count=quarantined_count,
        )

    def apply_snapshot_in_tx(
        self,
        conn: sqlite3.Connection,
        *,
        tables: Mapping[str, Sequence[SyncRow]],
        accepted_creation_records: Sequence[AcceptedMobileTypeCreationRecord],
        apply_context: SyncApplyContext,
    ) -> BatchApplyResult:
        """Apply an authenticated multi-slot snapshot inside caller's SQLite transaction.

        Strictly applies `custom_record_types` FIRST, immediately restores
        `accepted_mobile_type_creations` via strict `restore_accepted_in_tx`, then applies all
        remaining tables in deterministic `(apply_order, table_name)` order.
        Never updates single-source `sync_inbound_watermarks` (caller advances per-slot cursors
        and watermarks from `SnapshotMeta.covered_checkpoints`).
        """
        for table_name, rows in tables.items():
            adapter = self._adapters_by_table.get(table_name)
            if adapter is None:
                raise ValidationError(
                    f"Unregistered sync table in incoming snapshot: {table_name!r}",
                    code="UNKNOWN_SYNC_TABLE",
                )
            for row in rows:
                adapter.validate_row(row)

        if apply_context.trusted_role != "windows_primary":
            raise ValidationError(
                "Only windows_primary snapshots may be applied via apply_snapshot_in_tx",
                code="UNAUTHORIZED_SNAPSHOT_SIGNER",
            )

        now_ts = format_utc_us(self._db.clock.now_utc())
        now_str = str(now_ts)
        ctx = replace(apply_context, received_at=apply_context.received_at or now_ts)

        mutated = 0
        generated_local_merges = 0
        deferred_count = 0
        quarantined_count = 0
        changed_by_table: dict[str, set[str]] = {}

        def _apply_adapter_rows(adapter: SqliteSyncTableAdapter) -> None:
            nonlocal mutated, generated_local_merges, deferred_count, quarantined_count
            rows = tables.get(adapter.table_name, ())
            for row in rows:
                try:
                    outcome = adapter.apply_row_with_context(
                        conn,
                        row,
                        context=ctx,
                        next_sync_seq=self._db.next_sync_seq,
                    )
                except DeferredSyncDependencyError as dep:
                    status = self._enqueue_deferred_in_tx(
                        conn,
                        row=row,
                        batch_max_seq=max(1, row.sync_seq),
                        context=ctx,
                        dep=dep,
                        now=now_str,
                    )
                    if status == "quarantined":
                        quarantined_count += 1
                    else:
                        deferred_count += 1
                    continue

                mutated += outcome.mutated
                generated_local_merges += outcome.generated_local_merges
                for tbl, keys in outcome.changed_keys_by_table.items():
                    changed_by_table.setdefault(tbl, set()).update(keys)

        with self._db.suppress_sync_seq_outbox_hook():
            seq_before = _read_seq_from_conn(conn)

            # 1. Apply custom_record_types FIRST and immediately restore accepted_mobile_type_creations.
            types_adapter = self._adapters_by_table.get("custom_record_types")
            if types_adapter is not None:
                _apply_adapter_rows(types_adapter)

            if accepted_creation_records:
                for registry in self._accepted_creation_registries:
                    registry.restore_accepted_in_tx(conn, accepted_creation_records)

            # 2. Apply all remaining tables in deterministic (apply_order, table_name) order.
            for adapter in self._ordered_adapters:
                if adapter.table_name == "custom_record_types":
                    continue
                _apply_adapter_rows(adapter)

            seq_after = _read_seq_from_conn(conn)
            self._record_outbox_for_applied_range_in_tx(
                conn,
                context=ctx,
                touched_tables=changed_by_table.keys(),
                seq_before=seq_before,
                seq_after=seq_after,
                now_ts=now_ts,
            )

            if self._on_mutated_in_tx is not None and (
                mutated > 0 or deferred_count > 0 or quarantined_count > 0
            ):
                self._on_mutated_in_tx(conn, "SNAPSHOT_APPLIED")

            local_seq = _read_seq_from_conn(conn)

        return BatchApplyResult(
            mutated=mutated,
            generated_local_merges=generated_local_merges,
            changed_keys_by_table={tbl: frozenset(keys) for tbl, keys in changed_by_table.items()},
            local_sync_seq=local_seq,
            deferred_count=deferred_count,
            quarantined_count=quarantined_count,
        )

    def export_all_snapshot_tables_on_conn(
        self,
        conn: sqlite3.Connection,
    ) -> dict[str, tuple[SyncRow, ...]]:
        """Export full synced table contents (active + tombstones) in deterministic apply_order."""
        exported: dict[str, tuple[SyncRow, ...]] = {}
        for adapter in self._ordered_adapters:
            rows = tuple(adapter.iter_snapshot_rows(conn))
            if rows:
                exported[adapter.table_name] = rows
        return exported

    def list_all_accepted_creations_on_conn(
        self,
        conn: sqlite3.Connection,
    ) -> tuple[AcceptedMobileTypeCreationRecord, ...]:
        out: list[AcceptedMobileTypeCreationRecord] = []
        for registry in self._accepted_creation_registries:
            out.extend(registry.list_all_accepted(conn))
        out.sort(key=lambda rec: rec.type_pk)
        return tuple(out)

    def apply_batch(
        self,
        batch: SyncChangesBatch,
        *,
        advance_pull_cursor: bool = False,
        apply_context: SyncApplyContext | None = None,
        before_commit: Callable[[], AbstractContextManager[None]] | None = None,
    ) -> BatchApplyResult:
        """Atomically validate and merge all tables in an incoming batch inside one transaction."""
        with self._db.transaction(before_commit=before_commit) as conn:
            in_tx = self.apply_batch_in_tx(
                conn,
                batch,
                advance_pull_cursor=advance_pull_cursor,
                apply_context=apply_context,
            )

        mutated = in_tx.mutated
        generated_local_merges = in_tx.generated_local_merges
        quarantined_count = in_tx.quarantined_count
        changed_by_table: dict[str, set[str]] = {
            tbl: set(keys) for tbl, keys in in_tx.changed_keys_by_table.items()
        }
        local_seq = in_tx.local_sync_seq

        # Post-commit SAVEPOINT-isolated deferred drain: bad deferred rows quarantine without
        # ever rolling back the already-committed parent rows.
        if changed_by_table:
            frozen_changed = {tbl: frozenset(keys) for tbl, keys in changed_by_table.items()}
            drained = self.drain_deferred_rows(depends_on_filter=frozen_changed)
            mutated += drained.mutated
            generated_local_merges += drained.generated_local_merges
            quarantined_count += drained.quarantined_count
            for tbl, keys in drained.changed_keys_by_table.items():
                changed_by_table.setdefault(tbl, set()).update(keys)
            local_seq = max(local_seq, drained.local_sync_seq)

        return BatchApplyResult(
            mutated=mutated,
            generated_local_merges=generated_local_merges,
            changed_keys_by_table={tbl: frozenset(keys) for tbl, keys in changed_by_table.items()},
            local_sync_seq=local_seq,
            deferred_count=in_tx.deferred_count,
            quarantined_count=quarantined_count,
        )

    def drain_deferred_rows(
        self,
        *,
        depends_on_table: str | None = None,
        depends_on_pk: str | None = None,
        depends_on_filter: Mapping[str, frozenset[str]] | None = None,
    ) -> BatchApplyResult:
        """Drain eligible pending deferred rows in independent SAVEPOINT-isolated transactions."""
        total_mutated = 0
        total_merges = 0
        total_quarantined = 0
        all_changed: dict[str, set[str]] = {}
        active_filter: Mapping[str, frozenset[str]] | None = depends_on_filter

        for _ in range(_MAX_DRAIN_PASSES):
            with self._db.read() as conn:
                if depends_on_table is not None and depends_on_pk is not None:
                    candidates = conn.execute(
                        """SELECT deferred_id FROM sync_deferred_rows
                           WHERE status = 'pending'
                             AND depends_on_table = ? AND depends_on_pk = ?
                           ORDER BY row_sync_seq ASC, created_at ASC, deferred_id ASC""",
                        (depends_on_table, depends_on_pk),
                    ).fetchall()
                elif active_filter is not None:
                    candidates: list[sqlite3.Row] = []
                    for dep_tbl, dep_pks in sorted(active_filter.items()):
                        for dep_pk in sorted(dep_pks):
                            candidates.extend(
                                conn.execute(
                                    """SELECT deferred_id FROM sync_deferred_rows
                                       WHERE status = 'pending'
                                         AND depends_on_table = ? AND depends_on_pk = ?
                                       ORDER BY row_sync_seq ASC, created_at ASC, deferred_id ASC""",
                                    (dep_tbl, dep_pk),
                                ).fetchall()
                            )
                else:
                    candidates = conn.execute(
                        """SELECT deferred_id FROM sync_deferred_rows
                           WHERE status = 'pending'
                           ORDER BY row_sync_seq ASC, created_at ASC, deferred_id ASC"""
                    ).fetchall()

            if not candidates:
                break

            seen_ids: set[str] = set()
            pass_changed: dict[str, set[str]] = {}
            resolved_any = False

            for cand in candidates:
                deferred_id = str(cand["deferred_id"])
                if deferred_id in seen_ids:
                    continue
                seen_ids.add(deferred_id)
                resolved, mutated_inc, merges_inc, quarantined_inc, delta_keys = (
                    self._drain_one_deferred_row(deferred_id)
                )
                if resolved:
                    resolved_any = True
                total_mutated += mutated_inc
                total_merges += merges_inc
                total_quarantined += quarantined_inc
                for tbl, keys in delta_keys.items():
                    all_changed.setdefault(tbl, set()).update(keys)
                    pass_changed.setdefault(tbl, set()).update(keys)

            if not resolved_any or not pass_changed:
                break
            depends_on_table = None
            depends_on_pk = None
            active_filter = {tbl: frozenset(keys) for tbl, keys in pass_changed.items()}

        return BatchApplyResult(
            mutated=total_mutated,
            generated_local_merges=total_merges,
            changed_keys_by_table={tbl: frozenset(keys) for tbl, keys in all_changed.items()},
            local_sync_seq=self.current_sync_seq(),
            quarantined_count=total_quarantined,
        )

    def _drain_one_deferred_row(
        self,
        deferred_id: str,
    ) -> tuple[bool, int, int, int, Mapping[str, frozenset[str]]]:
        now_ts = format_utc_us(self._db.clock.now_utc())
        now_str = str(now_ts)

        with self._db.transaction() as conn:
            rec = conn.execute(
                "SELECT * FROM sync_deferred_rows WHERE deferred_id = ? AND status = 'pending'",
                (deferred_id,),
            ).fetchone()
            if rec is None:
                return False, 0, 0, 0, {}

            source_scope = str(rec["source_scope"])
            source_actor_id = str(rec["source_actor_id"])
            table_name = str(rec["table_name"])
            adapter = self._adapters_by_table.get(table_name)
            if adapter is None:
                conn.execute(
                    """UPDATE sync_deferred_rows
                       SET status = 'quarantined', last_error = ?, updated_at = ?
                       WHERE deferred_id = ?""",
                    (f"Unregistered table {table_name!r}", now_str, deferred_id),
                )
                recompute_inbound_watermark_in_tx(
                    conn,
                    source_scope=source_scope,
                    source_actor_id=source_actor_id,
                    received_seq=None,
                    now=now_str,
                )
                return False, 0, 0, 1, {}

            row = _row_from_json_str(str(rec["raw_row_json"]))
            proof = _proof_from_json_str(str(rec["auth_proof_json"]))
            hint: RecordTypeDependencyHint | None = None
            if (
                rec["required_type_updated_at"] is not None
                and rec["required_type_updated_by"] is not None
                and rec["required_type_digest"] is not None
            ):
                hint = RecordTypeDependencyHint(
                    table=table_name,
                    pk=str(rec["pk"]),
                    depends_on_table=str(rec["depends_on_table"]),
                    depends_on_pk=str(rec["depends_on_pk"]),
                    type_updated_at=UtcTimestamp(str(rec["required_type_updated_at"])),
                    type_deleted_at=(
                        UtcTimestamp(str(rec["required_type_deleted_at"]))
                        if rec["required_type_deleted_at"] is not None
                        else None
                    ),
                    type_updated_by=InstanceId(str(rec["required_type_updated_by"])),
                    type_schema_digest=Sha256Hex(str(rec["required_type_digest"])),
                )

            peer_inst_raw = rec["peer_instance_id"]
            peer_inst = InstanceId(
                str(peer_inst_raw) if peer_inst_raw is not None else source_actor_id
            )
            ctx = SyncApplyContext(
                peer_instance_id=peer_inst,
                trusted_role=cast(SyncRole, str(rec["trusted_role"])),
                channel_peer_id=InstanceId(str(rec["channel_peer_id"])),
                source_scope=source_scope,
                source_actor_id=source_actor_id,
                commit_id=str(rec["commit_id"]) if rec["commit_id"] is not None else None,
                creation_proofs={proof.type_pk: proof} if proof is not None else {},
                dependency_hints={(hint.table, hint.pk): hint} if hint is not None else {},
                is_deferred_replay=True,
                received_at=now_ts,
            )

            seq_before_replay = _read_seq_from_conn(conn)
            try:
                # Independent nested SAVEPOINT isolates adapter mutation from outer bookkeeping.
                with self._db.suppress_sync_seq_outbox_hook(), self._db.transaction() as inner_conn:
                    outcome = adapter.apply_row_with_context(
                        inner_conn,
                        row,
                        context=ctx,
                        next_sync_seq=self._db.next_sync_seq,
                    )
            except DeferredSyncDependencyError as dep:
                if dep.quarantine:
                    conn.execute(
                        """UPDATE sync_deferred_rows
                           SET status = 'quarantined', reason_code = ?, last_error = ?, updated_at = ?
                           WHERE deferred_id = ?""",
                        (dep.reason_code, str(dep), now_str, deferred_id),
                    )
                    recompute_inbound_watermark_in_tx(
                        conn,
                        source_scope=source_scope,
                        source_actor_id=source_actor_id,
                        received_seq=None,
                        now=now_str,
                    )
                    return False, 0, 0, 1, {}
                conn.execute(
                    """UPDATE sync_deferred_rows
                       SET reason_code = ?, last_error = ?, updated_at = ?
                       WHERE deferred_id = ?""",
                    (dep.reason_code, str(dep), now_str, deferred_id),
                )
                return False, 0, 0, 0, {}
            except ValidationError as exc:
                quarantine_reason: DeferredReasonCode = (
                    "IMMUTABLE_FIELD_VIOLATION"
                    if exc.code == "IMMUTABLE_FIELD_VIOLATION"
                    else "INVALID_FIELD_VALUE"
                )
                conn.execute(
                    """UPDATE sync_deferred_rows
                       SET status = 'quarantined', reason_code = ?, last_error = ?, updated_at = ?
                       WHERE deferred_id = ?""",
                    (quarantine_reason, str(exc), now_str, deferred_id),
                )
                recompute_inbound_watermark_in_tx(
                    conn,
                    source_scope=source_scope,
                    source_actor_id=source_actor_id,
                    received_seq=None,
                    now=now_str,
                )
                return False, 0, 0, 1, {}

            seq_after_replay = _read_seq_from_conn(conn)
            if outcome.mutated > 0 and seq_after_replay > seq_before_replay:
                self._record_outbox_for_applied_range_in_tx(
                    conn,
                    context=ctx,
                    touched_tables=outcome.changed_keys_by_table.keys(),
                    seq_before=seq_before_replay,
                    seq_after=seq_after_replay,
                    now_ts=now_ts,
                )

            conn.execute(
                """UPDATE sync_deferred_rows
                   SET status = 'resolved', last_error = NULL, updated_at = ?
                   WHERE deferred_id = ?""",
                (now_str, deferred_id),
            )
            recompute_inbound_watermark_in_tx(
                conn,
                source_scope=source_scope,
                source_actor_id=source_actor_id,
                received_seq=None,
                now=now_str,
            )
            if self._on_mutated_in_tx is not None and outcome.mutated > 0:
                self._on_mutated_in_tx(conn, "DEFERRED_ROW_RESOLVED")
            return (
                True,
                outcome.mutated,
                outcome.generated_local_merges,
                0,
                outcome.changed_keys_by_table,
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

    def active_blob_refs_on_conn(self, conn: sqlite3.Connection) -> tuple[ActiveBlobRef, ...]:
        refs: list[ActiveBlobRef] = []
        for provider in self._blob_providers:
            refs.extend(provider.active_blob_refs(conn))
        refs.sort(key=lambda r: (r.partition, r.owner_table, r.owner_pk, str(r.sha256)))
        return tuple(refs)

    def active_blob_refs(self) -> tuple[ActiveBlobRef, ...]:
        with self._db.read() as conn:
            return self.active_blob_refs_on_conn(conn)

    def active_blob_refs_for_changed_in_tx(
        self,
        conn: sqlite3.Connection,
        changed_by_table: Mapping[str, frozenset[str]],
    ) -> tuple[ActiveBlobRef, ...]:
        refs: list[ActiveBlobRef] = []
        for table_name, pks in sorted(changed_by_table.items()):
            provider = self._blob_providers_by_table.get(table_name)
            if provider is None or not pks:
                continue
            refs.extend(provider.active_blob_refs_for_pks(conn, pks))
        refs.sort(key=lambda r: (r.partition, r.owner_table, r.owner_pk, str(r.sha256)))
        return tuple(refs)

    def extract_blob_refs_from_row(self, row: SyncRow) -> tuple[ActiveBlobRef, ...]:
        provider = self._blob_providers_by_table.get(row.table)
        if provider is None:
            return ()
        return provider.extract_blob_refs_from_row(row)

    def list_accepted_creations_for_tables_on_conn(
        self,
        conn: sqlite3.Connection,
        tables: Mapping[str, Sequence[SyncRow]],
    ) -> tuple[AcceptedMobileTypeCreationRecord, ...]:
        out: list[AcceptedMobileTypeCreationRecord] = []
        for registry in self._accepted_creation_registries:
            rows = tables.get(registry.table_name)
            if not rows:
                continue
            pks = [r.pk for r in rows]
            out.extend(registry.list_accepted_for_type_pks(conn, pks))
        out.sort(key=lambda rec: rec.type_pk)
        return tuple(out)
