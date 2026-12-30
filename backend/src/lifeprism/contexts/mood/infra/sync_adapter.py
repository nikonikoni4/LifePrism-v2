from __future__ import annotations

import sqlite3
from collections.abc import Callable, Iterator
from dataclasses import replace

from lifeprism.contexts.mood.domain import MoodEntry, MoodFactor, MoodWord, parse_tags_json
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

_ENTRY_PAYLOAD_KEYS = frozenset(
    {"score", "mood_words_json", "factors_json", "content", "occurred_at"}
)
_WORD_PAYLOAD_KEYS = frozenset({"name", "icon", "color", "suggested_score", "sort_order"})
_FACTOR_PAYLOAD_KEYS = frozenset({"name", "sort_order"})


def _require_str(row: SyncRow, table: str, key: str) -> str:
    val = row.payload.get(key)
    if not isinstance(val, str):
        raise ValidationError(
            f"{table}.{key} must be str, got {type(val).__name__}",
            code="INVALID_SYNC_ROW",
        )
    return val


def _require_int(row: SyncRow, table: str, key: str) -> int:
    val = row.payload.get(key)
    if isinstance(val, bool) or not isinstance(val, int):
        raise ValidationError(
            f"{table}.{key} must be int, got {type(val).__name__}",
            code="INVALID_SYNC_ROW",
        )
    return val


# ==================== MoodEntrySyncAdapter ====================


def _entry_to_sync_row(item: MoodEntry) -> SyncRow:
    return SyncRow(
        table="mood_entries",
        pk=item.id,
        payload={
            "score": item.score,
            "mood_words_json": item.mood_words_json,
            "factors_json": item.factors_json,
            "content": item.content,
            "occurred_at": str(item.occurred_at),
        },
        created_at=item.created_at,
        updated_at=item.updated_at,
        updated_by=item.updated_by,
        deleted_at=item.deleted_at,
        received_from_peer=item.received_from_peer,
        sync_seq=item.sync_seq,
    )


def _sync_row_to_entry(row: SyncRow) -> MoodEntry:
    if row.table != "mood_entries":
        raise ValidationError(
            f"MoodEntrySyncAdapter expected 'mood_entries', got {row.table!r}",
            code="INVALID_SYNC_ROW",
        )
    if frozenset(row.payload.keys()) != _ENTRY_PAYLOAD_KEYS:
        raise ValidationError(
            f"mood_entries SyncRow payload keys mismatch: {sorted(row.payload.keys())}",
            code="INVALID_SYNC_ROW",
        )
    try:
        return MoodEntry(
            id=row.pk,
            score=_require_int(row, "mood_entries", "score"),
            mood_words=parse_tags_json(
                _require_str(row, "mood_entries", "mood_words_json"),
                "mood_words_json",
            ),
            factors=parse_tags_json(
                _require_str(row, "mood_entries", "factors_json"),
                "factors_json",
            ),
            content=_require_str(row, "mood_entries", "content"),
            occurred_at=UtcTimestamp(_require_str(row, "mood_entries", "occurred_at")),
            created_at=row.created_at,
            updated_at=row.updated_at,
            updated_by=row.updated_by,
            deleted_at=row.deleted_at,
            received_from_peer=row.received_from_peer,
            sync_seq=row.sync_seq,
        )
    except ValueError as exc:
        raise ValidationError(str(exc), code="INVALID_SYNC_ROW") from exc


def _sqlite_row_to_entry(r: sqlite3.Row) -> MoodEntry:
    return MoodEntry(
        id=str(r["id"]),
        score=int(r["score"]),
        mood_words=parse_tags_json(str(r["mood_words_json"]), "mood_words_json"),
        factors=parse_tags_json(str(r["factors_json"]), "factors_json"),
        content=str(r["content"]),
        occurred_at=UtcTimestamp(str(r["occurred_at"])),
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


def _upsert_entry(conn: sqlite3.Connection, item: MoodEntry) -> None:
    conn.execute(
        """
        INSERT INTO mood_entries(
            id, score, mood_words_json, factors_json, content, occurred_at,
            created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            score = excluded.score,
            mood_words_json = excluded.mood_words_json,
            factors_json = excluded.factors_json,
            content = excluded.content,
            occurred_at = excluded.occurred_at,
            created_at = excluded.created_at,
            updated_at = excluded.updated_at,
            updated_by = excluded.updated_by,
            deleted_at = excluded.deleted_at,
            received_from_peer = excluded.received_from_peer,
            sync_seq = excluded.sync_seq
        """,
        (
            item.id,
            item.score,
            item.mood_words_json,
            item.factors_json,
            item.content,
            str(item.occurred_at),
            str(item.created_at),
            str(item.updated_at),
            str(item.updated_by),
            str(item.deleted_at) if item.deleted_at is not None else None,
            str(item.received_from_peer) if item.received_from_peer is not None else None,
            item.sync_seq,
        ),
    )


class MoodEntrySyncAdapter(BaseSqliteSyncTableAdapter):
    """Standard LWW sync adapter for `mood_entries`."""

    @property
    def table_name(self) -> str:
        return "mood_entries"

    @property
    def apply_order(self) -> int:
        return 30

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
            SELECT * FROM mood_entries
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
            SELECT * FROM mood_entries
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
        cur = conn.execute("SELECT * FROM mood_entries ORDER BY id ASC")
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
        remote_entity = _sync_row_to_entry(row)
        remote_row = _entry_to_sync_row(remote_entity)
        existing = conn.execute(
            "SELECT * FROM mood_entries WHERE id = ?",
            (remote_entity.id,),
        ).fetchone()
        local_row = (
            _entry_to_sync_row(_sqlite_row_to_entry(existing)) if existing is not None else None
        )
        merged_row, changed = merge_lww_row(local_row, remote_row, peer_instance_id)
        if not changed:
            return TableApplyOutcome(mutated=0, generated_local_merges=0)

        seq = next_sync_seq()
        merged_entity = replace(_sync_row_to_entry(merged_row), sync_seq=seq)
        _upsert_entry(conn, merged_entity)
        return TableApplyOutcome(
            mutated=1,
            generated_local_merges=1 if merged_entity.received_from_peer is None else 0,
            changed_keys_by_table={"mood_entries": frozenset({merged_entity.id})},
        )


# ==================== MoodWordSyncAdapter ====================


def _word_to_sync_row(item: MoodWord) -> SyncRow:
    return SyncRow(
        table="mood_words",
        pk=item.id,
        payload={
            "name": item.name,
            "icon": item.icon,
            "color": item.color,
            "suggested_score": item.suggested_score,
            "sort_order": item.sort_order,
        },
        created_at=item.created_at,
        updated_at=item.updated_at,
        updated_by=item.updated_by,
        deleted_at=item.deleted_at,
        received_from_peer=item.received_from_peer,
        sync_seq=item.sync_seq,
    )


def _sync_row_to_word(row: SyncRow) -> MoodWord:
    if row.table != "mood_words":
        raise ValidationError(
            f"MoodWordSyncAdapter expected 'mood_words', got {row.table!r}",
            code="INVALID_SYNC_ROW",
        )
    if frozenset(row.payload.keys()) != _WORD_PAYLOAD_KEYS:
        raise ValidationError(
            f"mood_words SyncRow payload keys mismatch: {sorted(row.payload.keys())}",
            code="INVALID_SYNC_ROW",
        )
    try:
        return MoodWord(
            id=row.pk,
            name=_require_str(row, "mood_words", "name"),
            icon=_require_str(row, "mood_words", "icon"),
            color=_require_str(row, "mood_words", "color"),
            suggested_score=_require_int(row, "mood_words", "suggested_score"),
            sort_order=_require_int(row, "mood_words", "sort_order"),
            created_at=row.created_at,
            updated_at=row.updated_at,
            updated_by=row.updated_by,
            deleted_at=row.deleted_at,
            received_from_peer=row.received_from_peer,
            sync_seq=row.sync_seq,
        )
    except ValueError as exc:
        raise ValidationError(str(exc), code="INVALID_SYNC_ROW") from exc


def _sqlite_row_to_word(r: sqlite3.Row) -> MoodWord:
    return MoodWord(
        id=str(r["id"]),
        name=str(r["name"]),
        icon=str(r["icon"]),
        color=str(r["color"]),
        suggested_score=int(r["suggested_score"]),
        sort_order=int(r["sort_order"]),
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


def _upsert_word(conn: sqlite3.Connection, item: MoodWord) -> None:
    conn.execute(
        """
        INSERT INTO mood_words(
            id, name, icon, color, suggested_score, sort_order,
            created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            name = excluded.name,
            icon = excluded.icon,
            color = excluded.color,
            suggested_score = excluded.suggested_score,
            sort_order = excluded.sort_order,
            created_at = excluded.created_at,
            updated_at = excluded.updated_at,
            updated_by = excluded.updated_by,
            deleted_at = excluded.deleted_at,
            received_from_peer = excluded.received_from_peer,
            sync_seq = excluded.sync_seq
        """,
        (
            item.id,
            item.name,
            item.icon,
            item.color,
            item.suggested_score,
            item.sort_order,
            str(item.created_at),
            str(item.updated_at),
            str(item.updated_by),
            str(item.deleted_at) if item.deleted_at is not None else None,
            str(item.received_from_peer) if item.received_from_peer is not None else None,
            item.sync_seq,
        ),
    )


class MoodWordSyncAdapter(BaseSqliteSyncTableAdapter):
    """Standard LWW sync adapter for `mood_words`."""

    @property
    def table_name(self) -> str:
        return "mood_words"

    @property
    def apply_order(self) -> int:
        return 31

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
            SELECT * FROM mood_words
            WHERE sync_seq > ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            (checked_since, peer_str),
        ).fetchall()
        return tuple(_word_to_sync_row(_sqlite_row_to_word(r)) for r in rows)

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
            SELECT * FROM mood_words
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
                yield _word_to_sync_row(_sqlite_row_to_word(r))
        finally:
            cur.close()

    def iter_snapshot_rows(self, conn: sqlite3.Connection) -> Iterator[SyncRow]:
        cur = conn.execute("SELECT * FROM mood_words ORDER BY id ASC")
        try:
            while True:
                r = cur.fetchone()
                if r is None:
                    break
                yield _word_to_sync_row(_sqlite_row_to_word(r))
        finally:
            cur.close()

    def validate_row(self, row: SyncRow) -> None:
        _sync_row_to_word(row)

    def apply_row(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        peer_instance_id: InstanceId,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        remote_entity = _sync_row_to_word(row)
        remote_row = _word_to_sync_row(remote_entity)
        existing = conn.execute(
            "SELECT * FROM mood_words WHERE id = ?",
            (remote_entity.id,),
        ).fetchone()
        local_row = (
            _word_to_sync_row(_sqlite_row_to_word(existing)) if existing is not None else None
        )
        merged_row, changed = merge_lww_row(local_row, remote_row, peer_instance_id)
        if not changed:
            return TableApplyOutcome(mutated=0, generated_local_merges=0)

        seq = next_sync_seq()
        merged_entity = replace(_sync_row_to_word(merged_row), sync_seq=seq)
        _upsert_word(conn, merged_entity)
        return TableApplyOutcome(
            mutated=1,
            generated_local_merges=1 if merged_entity.received_from_peer is None else 0,
            changed_keys_by_table={"mood_words": frozenset({merged_entity.id})},
        )


# ==================== MoodFactorSyncAdapter ====================


def _factor_to_sync_row(item: MoodFactor) -> SyncRow:
    return SyncRow(
        table="mood_factors",
        pk=item.id,
        payload={
            "name": item.name,
            "sort_order": item.sort_order,
        },
        created_at=item.created_at,
        updated_at=item.updated_at,
        updated_by=item.updated_by,
        deleted_at=item.deleted_at,
        received_from_peer=item.received_from_peer,
        sync_seq=item.sync_seq,
    )


def _sync_row_to_factor(row: SyncRow) -> MoodFactor:
    if row.table != "mood_factors":
        raise ValidationError(
            f"MoodFactorSyncAdapter expected 'mood_factors', got {row.table!r}",
            code="INVALID_SYNC_ROW",
        )
    if frozenset(row.payload.keys()) != _FACTOR_PAYLOAD_KEYS:
        raise ValidationError(
            f"mood_factors SyncRow payload keys mismatch: {sorted(row.payload.keys())}",
            code="INVALID_SYNC_ROW",
        )
    try:
        return MoodFactor(
            id=row.pk,
            name=_require_str(row, "mood_factors", "name"),
            sort_order=_require_int(row, "mood_factors", "sort_order"),
            created_at=row.created_at,
            updated_at=row.updated_at,
            updated_by=row.updated_by,
            deleted_at=row.deleted_at,
            received_from_peer=row.received_from_peer,
            sync_seq=row.sync_seq,
        )
    except ValueError as exc:
        raise ValidationError(str(exc), code="INVALID_SYNC_ROW") from exc


def _sqlite_row_to_factor(r: sqlite3.Row) -> MoodFactor:
    return MoodFactor(
        id=str(r["id"]),
        name=str(r["name"]),
        sort_order=int(r["sort_order"]),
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


def _upsert_factor(conn: sqlite3.Connection, item: MoodFactor) -> None:
    conn.execute(
        """
        INSERT INTO mood_factors(
            id, name, sort_order,
            created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            name = excluded.name,
            sort_order = excluded.sort_order,
            created_at = excluded.created_at,
            updated_at = excluded.updated_at,
            updated_by = excluded.updated_by,
            deleted_at = excluded.deleted_at,
            received_from_peer = excluded.received_from_peer,
            sync_seq = excluded.sync_seq
        """,
        (
            item.id,
            item.name,
            item.sort_order,
            str(item.created_at),
            str(item.updated_at),
            str(item.updated_by),
            str(item.deleted_at) if item.deleted_at is not None else None,
            str(item.received_from_peer) if item.received_from_peer is not None else None,
            item.sync_seq,
        ),
    )


class MoodFactorSyncAdapter(BaseSqliteSyncTableAdapter):
    """Standard LWW sync adapter for `mood_factors`."""

    @property
    def table_name(self) -> str:
        return "mood_factors"

    @property
    def apply_order(self) -> int:
        return 32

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
            SELECT * FROM mood_factors
            WHERE sync_seq > ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            (checked_since, peer_str),
        ).fetchall()
        return tuple(_factor_to_sync_row(_sqlite_row_to_factor(r)) for r in rows)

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
            SELECT * FROM mood_factors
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
                yield _factor_to_sync_row(_sqlite_row_to_factor(r))
        finally:
            cur.close()

    def iter_snapshot_rows(self, conn: sqlite3.Connection) -> Iterator[SyncRow]:
        cur = conn.execute("SELECT * FROM mood_factors ORDER BY id ASC")
        try:
            while True:
                r = cur.fetchone()
                if r is None:
                    break
                yield _factor_to_sync_row(_sqlite_row_to_factor(r))
        finally:
            cur.close()

    def validate_row(self, row: SyncRow) -> None:
        _sync_row_to_factor(row)

    def apply_row(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        peer_instance_id: InstanceId,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        remote_entity = _sync_row_to_factor(row)
        remote_row = _factor_to_sync_row(remote_entity)
        existing = conn.execute(
            "SELECT * FROM mood_factors WHERE id = ?",
            (remote_entity.id,),
        ).fetchone()
        local_row = (
            _factor_to_sync_row(_sqlite_row_to_factor(existing)) if existing is not None else None
        )
        merged_row, changed = merge_lww_row(local_row, remote_row, peer_instance_id)
        if not changed:
            return TableApplyOutcome(mutated=0, generated_local_merges=0)

        seq = next_sync_seq()
        merged_entity = replace(_sync_row_to_factor(merged_row), sync_seq=seq)
        _upsert_factor(conn, merged_entity)
        return TableApplyOutcome(
            mutated=1,
            generated_local_merges=1 if merged_entity.received_from_peer is None else 0,
            changed_keys_by_table={"mood_factors": frozenset({merged_entity.id})},
        )
