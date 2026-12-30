from __future__ import annotations

import sqlite3
from collections.abc import Callable, Iterator
from dataclasses import replace

from lifeprism.contexts.diary.domain import (
    DiaryConflictCopy,
    DiaryEntry,
    count_words,
    diary_conflict_extra_rank,
    merge_diary,
)
from lifeprism.contexts.diary.infra.sqlite_diary_repo import enqueue_mirror_reconcile_on_conn
from lifeprism.infra.db import BaseSqliteSyncTableAdapter
from lifeprism.shared import (
    ClockPort,
    InstanceId,
    LocalDate,
    SyncRow,
    SystemClock,
    TableApplyOutcome,
    UtcTimestamp,
    ValidationError,
    dumps_vv,
    format_utc_us,
    loads_vv,
    merge_lww_row,
    require_identifier,
    require_sqlite_non_neg_int,
)

_DIARY_PAYLOAD_KEYS = frozenset(
    {"content_md", "content_hash", "word_count", "dot_actor", "dot_seq", "version_json"}
)
_CONFLICT_PAYLOAD_KEYS = frozenset(
    {
        "diary_date",
        "content_md",
        "content_hash",
        "source_device",
        "source_updated_at",
        "resolved_at",
    }
)


def _require_str_field(row: SyncRow, key: str) -> str:
    val = row.payload.get(key)
    if not isinstance(val, str):
        raise ValidationError(
            f"{row.table}.{key} must be str, got {type(val).__name__}",
            code="INVALID_SYNC_ROW",
        )
    return val


def _require_opt_str_field(row: SyncRow, key: str) -> str | None:
    val = row.payload.get(key)
    if val is not None and not isinstance(val, str):
        raise ValidationError(
            f"{row.table}.{key} must be str|None, got {type(val).__name__}",
            code="INVALID_SYNC_ROW",
        )
    return val


def _require_int_field(row: SyncRow, key: str) -> int:
    val = row.payload.get(key)
    if isinstance(val, bool) or not isinstance(val, int):
        raise ValidationError(
            f"{row.table}.{key} must be int, got {type(val).__name__}",
            code="INVALID_SYNC_ROW",
        )
    return val


def _entry_to_sync_row(entry: DiaryEntry) -> SyncRow:
    return SyncRow(
        table="diary",
        pk=str(entry.date),
        payload={
            "content_md": entry.content_md,
            "content_hash": entry.content_hash,
            "word_count": entry.word_count,
            "dot_actor": entry.dot_actor,
            "dot_seq": entry.dot_seq,
            "version_json": dumps_vv(entry.vv),
        },
        created_at=entry.created_at,
        updated_at=entry.updated_at,
        updated_by=entry.updated_by,
        deleted_at=entry.deleted_at,
        received_from_peer=entry.received_from_peer,
        sync_seq=entry.sync_seq,
    )


def _sync_row_to_entry(row: SyncRow) -> DiaryEntry:
    if row.table != "diary":
        raise ValidationError(
            f"DiarySyncAdapter expected table 'diary', got {row.table!r}",
            code="INVALID_SYNC_ROW",
        )
    if frozenset(row.payload.keys()) != _DIARY_PAYLOAD_KEYS:
        raise ValidationError(
            f"Diary SyncRow payload keys mismatch: {sorted(row.payload.keys())}",
            code="INVALID_SYNC_ROW",
        )
    try:
        content_md = _require_str_field(row, "content_md")
        raw_word_count = require_sqlite_non_neg_int(
            _require_int_field(row, "word_count"),
            "diary.word_count",
        )
        # word_count is a platform-derived UI metric (Python scalar count vs Swift grapheme
        # cluster count differs on compound Emoji). Validate non-negative int on the wire, keep
        # tombstones strictly at 0, and derive local canonical count for active entries so
        # cross-platform Emoji diaries never stall sync.
        derived_word_count = (
            raw_word_count if row.deleted_at is not None else count_words(content_md)
        )
        return DiaryEntry(
            date=LocalDate(row.pk),
            content_md=content_md,
            content_hash=_require_str_field(row, "content_hash"),
            word_count=derived_word_count,
            dot_actor=_require_str_field(row, "dot_actor"),
            dot_seq=_require_int_field(row, "dot_seq"),
            vv=loads_vv(_require_str_field(row, "version_json")),
            created_at=row.created_at,
            updated_at=row.updated_at,
            updated_by=row.updated_by,
            deleted_at=row.deleted_at,
            received_from_peer=row.received_from_peer,
            sync_seq=row.sync_seq,
        )
    except ValueError as exc:
        raise ValidationError(str(exc), code="INVALID_SYNC_ROW") from exc


def _conflict_to_sync_row(conflict: DiaryConflictCopy) -> SyncRow:
    return SyncRow(
        table="diary_conflict_copies",
        pk=conflict.id,
        payload={
            "diary_date": str(conflict.diary_date),
            "content_md": conflict.content_md,
            "content_hash": conflict.content_hash,
            "source_device": str(conflict.source_device),
            "source_updated_at": str(conflict.source_updated_at),
            "resolved_at": str(conflict.resolved_at) if conflict.resolved_at is not None else None,
        },
        created_at=conflict.created_at,
        updated_at=conflict.updated_at,
        updated_by=conflict.updated_by,
        deleted_at=conflict.deleted_at,
        received_from_peer=conflict.received_from_peer,
        sync_seq=conflict.sync_seq,
    )


def _sync_row_to_conflict(row: SyncRow) -> DiaryConflictCopy:
    if row.table != "diary_conflict_copies":
        raise ValidationError(
            f"DiaryConflictSyncAdapter expected 'diary_conflict_copies', got {row.table!r}",
            code="INVALID_SYNC_ROW",
        )
    if frozenset(row.payload.keys()) != _CONFLICT_PAYLOAD_KEYS:
        raise ValidationError(
            f"DiaryConflict SyncRow payload keys mismatch: {sorted(row.payload.keys())}",
            code="INVALID_SYNC_ROW",
        )
    resolved_raw = _require_opt_str_field(row, "resolved_at")
    try:
        return DiaryConflictCopy(
            id=row.pk,
            diary_date=LocalDate(_require_str_field(row, "diary_date")),
            content_md=_require_str_field(row, "content_md"),
            content_hash=_require_str_field(row, "content_hash"),
            source_device=InstanceId(_require_str_field(row, "source_device")),
            source_updated_at=UtcTimestamp(_require_str_field(row, "source_updated_at")),
            resolved_at=UtcTimestamp(resolved_raw) if resolved_raw is not None else None,
            created_at=row.created_at,
            updated_at=row.updated_at,
            updated_by=row.updated_by,
            deleted_at=row.deleted_at,
            received_from_peer=row.received_from_peer,
            sync_seq=row.sync_seq,
        )
    except ValueError as exc:
        raise ValidationError(str(exc), code="INVALID_SYNC_ROW") from exc


def _sqlite_row_to_entry(r: sqlite3.Row) -> DiaryEntry:
    return DiaryEntry(
        date=LocalDate(str(r["date"])),
        content_md=str(r["content_md"]),
        content_hash=str(r["content_hash"]),
        word_count=int(r["word_count"]),
        dot_actor=str(r["dot_actor"]),
        dot_seq=int(r["dot_seq"]),
        vv=loads_vv(str(r["version_json"])),
        created_at=UtcTimestamp(str(r["created_at"])),
        updated_at=UtcTimestamp(str(r["updated_at"])),
        updated_by=InstanceId(str(r["updated_by"])),
        deleted_at=UtcTimestamp(str(r["deleted_at"])) if r["deleted_at"] is not None else None,
        received_from_peer=(
            InstanceId(str(r["received_from_peer"]))
            if r["received_from_peer"] is not None
            else None
        ),
        sync_seq=int(r["sync_seq"]),
    )


def _sqlite_row_to_conflict(r: sqlite3.Row) -> DiaryConflictCopy:
    return DiaryConflictCopy(
        id=str(r["id"]),
        diary_date=LocalDate(str(r["diary_date"])),
        content_md=str(r["content_md"]),
        content_hash=str(r["content_hash"]),
        source_device=InstanceId(str(r["source_device"])),
        source_updated_at=UtcTimestamp(str(r["source_updated_at"])),
        resolved_at=UtcTimestamp(str(r["resolved_at"])) if r["resolved_at"] is not None else None,
        created_at=UtcTimestamp(str(r["created_at"])),
        updated_at=UtcTimestamp(str(r["updated_at"])),
        updated_by=InstanceId(str(r["updated_by"])),
        deleted_at=UtcTimestamp(str(r["deleted_at"])) if r["deleted_at"] is not None else None,
        received_from_peer=(
            InstanceId(str(r["received_from_peer"]))
            if r["received_from_peer"] is not None
            else None
        ),
        sync_seq=int(r["sync_seq"]),
    )


def _upsert_diary(conn: sqlite3.Connection, row: DiaryEntry) -> None:
    conn.execute(
        """
        INSERT INTO diary(
            date, content_md, content_hash, word_count, dot_actor, dot_seq, version_json,
            created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(date) DO UPDATE SET
            content_md = excluded.content_md,
            content_hash = excluded.content_hash,
            word_count = excluded.word_count,
            dot_actor = excluded.dot_actor,
            dot_seq = excluded.dot_seq,
            version_json = excluded.version_json,
            created_at = excluded.created_at,
            updated_at = excluded.updated_at,
            updated_by = excluded.updated_by,
            deleted_at = excluded.deleted_at,
            received_from_peer = excluded.received_from_peer,
            sync_seq = excluded.sync_seq
        """,
        (
            str(row.date),
            row.content_md,
            row.content_hash,
            row.word_count,
            row.dot_actor,
            row.dot_seq,
            dumps_vv(row.vv),
            str(row.created_at),
            str(row.updated_at),
            str(row.updated_by),
            str(row.deleted_at) if row.deleted_at is not None else None,
            str(row.received_from_peer) if row.received_from_peer is not None else None,
            row.sync_seq,
        ),
    )


def _upsert_conflict(conn: sqlite3.Connection, row: DiaryConflictCopy) -> None:
    conn.execute(
        """
        INSERT INTO diary_conflict_copies(
            id, diary_date, content_md, content_hash, source_device, source_updated_at,
            resolved_at, created_at, updated_at, updated_by, deleted_at,
            received_from_peer, sync_seq
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            diary_date = excluded.diary_date,
            content_md = excluded.content_md,
            content_hash = excluded.content_hash,
            source_device = excluded.source_device,
            source_updated_at = excluded.source_updated_at,
            resolved_at = excluded.resolved_at,
            created_at = excluded.created_at,
            updated_at = excluded.updated_at,
            updated_by = excluded.updated_by,
            deleted_at = excluded.deleted_at,
            received_from_peer = excluded.received_from_peer,
            sync_seq = excluded.sync_seq
        """,
        (
            row.id,
            str(row.diary_date),
            row.content_md,
            row.content_hash,
            str(row.source_device),
            str(row.source_updated_at),
            str(row.resolved_at) if row.resolved_at is not None else None,
            str(row.created_at),
            str(row.updated_at),
            str(row.updated_by),
            str(row.deleted_at) if row.deleted_at is not None else None,
            str(row.received_from_peer) if row.received_from_peer is not None else None,
            row.sync_seq,
        ),
    )


class DiarySyncAdapter(BaseSqliteSyncTableAdapter):
    """Explicit-SQL DVV sync adapter for `diary` (special-case DVV + conflict copy creation)."""

    def __init__(
        self,
        *,
        enable_mirror_outbox: bool = False,
        clock: ClockPort | None = None,
    ) -> None:
        self._enable_mirror_outbox = enable_mirror_outbox
        self._clock: ClockPort = clock or SystemClock()

    @property
    def table_name(self) -> str:
        return "diary"

    @property
    def apply_order(self) -> int:
        return 10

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
            SELECT * FROM diary
            WHERE sync_seq > ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            (checked_since, peer_str),
        ).fetchall()
        return tuple(_entry_to_sync_row(_sqlite_row_to_entry(r)) for r in rows)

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
            SELECT * FROM diary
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
                yield _entry_to_sync_row(_sqlite_row_to_entry(r))
        finally:
            cur.close()

    def iter_snapshot_rows(self, conn: sqlite3.Connection) -> Iterator[SyncRow]:
        cur = conn.execute("SELECT * FROM diary ORDER BY date ASC")
        try:
            while True:
                r = cur.fetchone()
                if r is None:
                    break
                yield _entry_to_sync_row(_sqlite_row_to_entry(r))
        finally:
            cur.close()

    def validate_row(self, row: SyncRow) -> None:
        _sync_row_to_entry(row)

    def apply_row(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        peer_instance_id: InstanceId,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        remote = _sync_row_to_entry(row)
        existing = conn.execute(
            "SELECT * FROM diary WHERE date = ?",
            (str(remote.date),),
        ).fetchone()
        local = _sqlite_row_to_entry(existing) if existing is not None else None
        outcome = merge_diary(local, remote, peer_instance_id)

        mutated = 0
        generated_local_merges = 0
        changed_diary: set[str] = set()
        changed_conflicts: set[str] = set()

        if outcome.changed:
            seq = next_sync_seq()
            _upsert_diary(conn, replace(outcome.row, sync_seq=seq))
            if self._enable_mirror_outbox:
                enqueue_mirror_reconcile_on_conn(
                    conn,
                    remote.date,
                    seq,
                    format_utc_us(self._clock.now_utc()),
                )
            mutated += 1
            changed_diary.add(str(remote.date))
            if outcome.row.received_from_peer is None:
                generated_local_merges += 1

        if outcome.conflict_copy is not None:
            existing_c = conn.execute(
                "SELECT 1 FROM diary_conflict_copies WHERE id = ?",
                (outcome.conflict_copy.id,),
            ).fetchone()
            if existing_c is None:
                cseq = next_sync_seq()
                _upsert_conflict(
                    conn,
                    replace(outcome.conflict_copy, received_from_peer=None, sync_seq=cseq),
                )
                mutated += 1
                generated_local_merges += 1
                changed_conflicts.add(outcome.conflict_copy.id)

        changed_by_table: dict[str, frozenset[str]] = {}
        if changed_diary:
            changed_by_table["diary"] = frozenset(changed_diary)
        if changed_conflicts:
            changed_by_table["diary_conflict_copies"] = frozenset(changed_conflicts)
        return TableApplyOutcome(
            mutated=mutated,
            generated_local_merges=generated_local_merges,
            changed_keys_by_table=changed_by_table,
        )


class DiaryConflictSyncAdapter(BaseSqliteSyncTableAdapter):
    """Explicit-SQL LWW sync adapter for `diary_conflict_copies` (reuses shared merge_lww_row)."""

    @property
    def table_name(self) -> str:
        return "diary_conflict_copies"

    @property
    def apply_order(self) -> int:
        return 20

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
            SELECT * FROM diary_conflict_copies
            WHERE sync_seq > ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            (checked_since, peer_str),
        ).fetchall()
        return tuple(_conflict_to_sync_row(_sqlite_row_to_conflict(r)) for r in rows)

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
            SELECT * FROM diary_conflict_copies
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
                yield _conflict_to_sync_row(_sqlite_row_to_conflict(r))
        finally:
            cur.close()

    def iter_snapshot_rows(self, conn: sqlite3.Connection) -> Iterator[SyncRow]:
        cur = conn.execute("SELECT * FROM diary_conflict_copies ORDER BY id ASC")
        try:
            while True:
                r = cur.fetchone()
                if r is None:
                    break
                yield _conflict_to_sync_row(_sqlite_row_to_conflict(r))
        finally:
            cur.close()

    def validate_row(self, row: SyncRow) -> None:
        _sync_row_to_conflict(row)

    def apply_row(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        peer_instance_id: InstanceId,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        remote_entity = _sync_row_to_conflict(row)
        remote_row = _conflict_to_sync_row(remote_entity)
        existing = conn.execute(
            "SELECT * FROM diary_conflict_copies WHERE id = ?",
            (remote_entity.id,),
        ).fetchone()
        local_row = (
            _conflict_to_sync_row(_sqlite_row_to_conflict(existing))
            if existing is not None
            else None
        )
        merged_row, changed = merge_lww_row(
            local_row,
            remote_row,
            peer_instance_id,
            extra_rank=diary_conflict_extra_rank,
        )
        if not changed:
            return TableApplyOutcome(mutated=0, generated_local_merges=0)

        seq = next_sync_seq()
        merged_entity = replace(_sync_row_to_conflict(merged_row), sync_seq=seq)
        _upsert_conflict(conn, merged_entity)
        return TableApplyOutcome(
            mutated=1,
            generated_local_merges=1 if merged_entity.received_from_peer is None else 0,
            changed_keys_by_table={"diary_conflict_copies": frozenset({merged_entity.id})},
        )
