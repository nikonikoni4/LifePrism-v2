from __future__ import annotations

import heapq
import json
import sqlite3
from collections.abc import Iterator, Sequence
from dataclasses import replace

from lifeprism.contexts.sync.domain import (
    DEFAULT_CHANGES_PAGE_BYTES,
    MAX_CHANGES_PAYLOAD_BYTES,
    BatchApplyResult,
    SyncChangesBatch,
    SyncChangesPage,
    SyncChangesWireEncoderPort,
    SyncCursor,
)
from lifeprism.infra.db import (
    Database,
    SqliteBlobReferenceProvider,
    SqliteSyncTableAdapter,
)
from lifeprism.shared import (
    ConflictError,
    DataIntegrityError,
    InstanceId,
    PayloadTooLargeError,
    Sha256Hex,
    SyncRow,
    UtcTimestamp,
    ValidationError,
    format_utc_us,
    require_identifier,
    require_sqlite_non_neg_int,
)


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


class _DefaultJsonWireEncoder:
    """Compact UTF-8 wire JSON encoder matching adapters/sync/wire.py field-for-field."""

    def encode_row_bytes(self, row: SyncRow) -> int:
        return len(
            json.dumps(_row_to_json_dict(row), ensure_ascii=False, separators=(",", ":")).encode(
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
            "has_more": False,
        }
        return json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


def _group_rows_by_table(rows: Sequence[SyncRow]) -> dict[str, tuple[SyncRow, ...]]:
    grouped: dict[str, list[SyncRow]] = {}
    for row in rows:
        grouped.setdefault(row.table, []).append(row)
    return {tbl: tuple(items) for tbl, items in grouped.items()}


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
        wire_encoder: SyncChangesWireEncoderPort | None = None,
        hard_payload_limit_bytes: int = MAX_CHANGES_PAYLOAD_BYTES,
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
        self._wire_encoder: SyncChangesWireEncoderPort = (
            wire_encoder if wire_encoder is not None else _DefaultJsonWireEncoder()
        )
        self._hard_limit_bytes = hard_payload_limit_bytes
        self._last_page_rows_fetched_from_db = 0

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

    # ---- Peer Cursors (keyed by unique per-DB epoch instance_id) ----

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
    ) -> SyncChangesBatch:
        """Extract all registered syncable tables > since_seq from one BEGIN DEFERRED snapshot."""
        checked_since = require_sqlite_non_neg_int(since_seq, "since_seq")
        checked_peer = InstanceId(require_identifier(str(target_peer_id), "target_peer_id"))
        tables: dict[str, tuple[SyncRow, ...]] = {}
        with self._db.read() as conn:
            max_seq = _read_seq_from_conn(conn)
            for adapter in self._ordered_adapters:
                rows = adapter.extract_changes(conn, checked_since, checked_peer)
                if rows:
                    tables[adapter.table_name] = rows
        return SyncChangesBatch(
            from_instance_id=self._db.instance_id,
            max_seq=max_seq,
            tables=tables,
        )

    def get_changes_page(
        self,
        since_seq: int,
        target_peer_id: InstanceId,
        *,
        upper_seq: int | None = None,
        max_bytes: int = DEFAULT_CHANGES_PAGE_BYTES,
        for_push: bool = False,
    ) -> SyncChangesPage:
        """Extract one bounded-memory global-seq-ordered page inside a single BEGIN DEFERRED snapshot.

        - Uses per-table streaming iterators merged via a min-heap (at most 1 lookahead row per
          table in memory) and closes all SQLite cursors immediately when the page budget fills.
        - Rejects duplicate global `sync_seq` with `DUPLICATE_SYNC_SEQ` before advancing past it.
        - Measures exact wire UTF-8 bytes incrementally and hard-asserts the final encoded page is
          <= `hard_payload_limit_bytes` (16 MiB); single rows in `(max_bytes, 16 MiB]` get a
          dedicated page, while single rows > 16 MiB raise `PayloadTooLargeError` (after allowing
          any preceding normal rows to commit first).
        """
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
        with self._db.read() as conn:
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

            iters: list[Iterator[SyncRow]] = [
                adapter.iter_changes(
                    conn,
                    since_seq=checked_since,
                    upper_seq=effective_upper,
                    target_peer_id=checked_peer,
                )
                for adapter in self._ordered_adapters
            ]
            selected_rows: list[SyncRow] = []
            tables_seen: set[str] = set()
            estimated_bytes = envelope_overhead
            has_more = False
            prev_seq: int | None = None

            try:
                heap: list[tuple[int, int, SyncRow]] = []
                for idx, it in enumerate(iters):
                    first = next(it, None)
                    if first is not None:
                        rows_fetched += 1
                        heapq.heappush(heap, (first.sync_seq, idx, first))

                while heap:
                    seq, idx, row = heapq.heappop(heap)
                    nxt = next(iters[idx], None)
                    if nxt is not None:
                        rows_fetched += 1
                        heapq.heappush(heap, (nxt.sync_seq, idx, nxt))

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
                    projected_row_total = row_bytes + table_overhead

                    # Estimation only decides multi-row page cuts; single-row hard-ceiling
                    # adjudication happens strictly against exact final encoded wire bytes in Layer 2.
                    if selected_rows and (
                        estimated_bytes + projected_row_total > soft_budget
                        or envelope_overhead + projected_row_total > self._hard_limit_bytes
                    ):
                        has_more = True
                        break

                    selected_rows.append(row)
                    tables_seen.add(row.table)
                    estimated_bytes += projected_row_total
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
            page_max_seq = selected_rows[-1].sync_seq if page_has_more else effective_upper
            candidate_batch = SyncChangesBatch(
                from_instance_id=self._db.instance_id,
                max_seq=page_max_seq,
                tables=_group_rows_by_table(selected_rows),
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
                len(selected_rows) <= 1 or encoded_len <= max_bytes
            ):
                if for_push:
                    return replace(
                        page,
                        batch=replace(candidate_batch, encoded_wire_bytes=encoded),
                        encoded_wire_bytes=encoded,
                    )
                return replace(page, encoded_wire_bytes=encoded)

            if len(selected_rows) <= 1:
                if not selected_rows:
                    raise PayloadTooLargeError(
                        f"Empty sync page envelope encodes to {encoded_len} bytes, "
                        f"exceeding {self._hard_limit_bytes}-byte transfer ceiling",
                        limit_bytes=self._hard_limit_bytes,
                    )
                only = selected_rows[0]
                raise PayloadTooLargeError(
                    f"Single sync row ({only.table}, {only.pk}) encodes to {encoded_len} bytes, "
                    f"exceeding {self._hard_limit_bytes}-byte transfer ceiling",
                    table=only.table,
                    pk=only.pk,
                    sync_seq=only.sync_seq,
                    limit_bytes=self._hard_limit_bytes,
                )

            selected_rows.pop()
            page_has_more = True

    def apply_batch(
        self,
        batch: SyncChangesBatch,
        *,
        advance_pull_cursor: bool = False,
    ) -> BatchApplyResult:
        """Atomically validate and merge all tables in an incoming batch inside one transaction."""
        for table_name, rows in batch.tables.items():
            adapter = self._adapters_by_table.get(table_name)
            if adapter is None:
                raise ValidationError(
                    f"Unregistered sync table in incoming batch: {table_name!r}",
                    code="UNKNOWN_SYNC_TABLE",
                )
            for row in rows:
                adapter.validate_row(row)

        mutated = 0
        generated_local_merges = 0
        changed_by_table: dict[str, set[str]] = {}
        peer = batch.from_instance_id

        with self._db.transaction() as conn:
            for adapter in self._ordered_adapters:
                rows = batch.tables.get(adapter.table_name, ())
                for row in rows:
                    outcome = adapter.apply_row(
                        conn,
                        row,
                        peer_instance_id=peer,
                        next_sync_seq=self._db.next_sync_seq,
                    )
                    mutated += outcome.mutated
                    generated_local_merges += outcome.generated_local_merges
                    for tbl, keys in outcome.changed_keys_by_table.items():
                        changed_by_table.setdefault(tbl, set()).update(keys)

            if advance_pull_cursor:
                self._advance_pulled_seq_in_tx(conn, peer, batch.max_seq)

            local_seq = _read_seq_from_conn(conn)

        return BatchApplyResult(
            mutated=mutated,
            generated_local_merges=generated_local_merges,
            changed_keys_by_table={tbl: frozenset(keys) for tbl, keys in changed_by_table.items()},
            local_sync_seq=local_seq,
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
