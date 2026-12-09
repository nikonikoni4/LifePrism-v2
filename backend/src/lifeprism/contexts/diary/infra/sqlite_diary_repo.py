from __future__ import annotations

import sqlite3
from dataclasses import replace

from lifeprism.contexts.diary.domain import (
    DiaryConflictCopy,
    DiaryEntry,
    DiaryMirrorState,
)
from lifeprism.infra.db import Database
from lifeprism.shared import (
    InstanceId,
    LocalDate,
    UtcTimestamp,
    dumps_vv,
    loads_vv,
)


def _escape_like(term: str) -> str:
    return term.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")


class SqliteDiaryRepository:
    """Explicit-SQL SQLite repository for the diary table (no generic CRUD, no raw dicts)."""

    def __init__(self, db: Database) -> None:
        self._db = db

    @staticmethod
    def _row_to_entity(row: sqlite3.Row) -> DiaryEntry:
        return DiaryEntry(
            date=LocalDate(str(row["date"])),
            content_md=str(row["content_md"]),
            content_hash=str(row["content_hash"]),
            word_count=int(row["word_count"]),
            dot_actor=str(row["dot_actor"]),
            dot_seq=int(row["dot_seq"]),
            vv=loads_vv(str(row["version_json"])),
            created_at=UtcTimestamp(str(row["created_at"])),
            updated_at=UtcTimestamp(str(row["updated_at"])),
            updated_by=InstanceId(str(row["updated_by"])),
            deleted_at=(
                UtcTimestamp(str(row["deleted_at"])) if row["deleted_at"] is not None else None
            ),
            received_from_peer=(
                InstanceId(str(row["received_from_peer"]))
                if row["received_from_peer"] is not None
                else None
            ),
            sync_seq=int(row["sync_seq"]),
        )

    def get(self, diary_date: LocalDate) -> DiaryEntry | None:
        with self._db.read() as conn:
            row = conn.execute(
                "SELECT * FROM diary WHERE date = ?",
                (str(diary_date),),
            ).fetchone()
        return self._row_to_entity(row) if row is not None else None

    def list_range(
        self,
        *,
        start_date: LocalDate | None = None,
        end_date: LocalDate | None = None,
        keyword: str | None = None,
        include_deleted: bool = False,
    ) -> list[DiaryEntry]:
        start_val = str(start_date) if start_date is not None else None
        end_val = str(end_date) if end_date is not None else None
        like_val = f"%{_escape_like(keyword)}%" if keyword is not None else None
        with self._db.read() as conn:
            rows = conn.execute(
                """
                SELECT * FROM diary
                WHERE (? = 1 OR deleted_at IS NULL)
                  AND (? IS NULL OR date >= ?)
                  AND (? IS NULL OR date <= ?)
                  AND (? IS NULL OR content_md LIKE ? ESCAPE '\\')
                ORDER BY date DESC
                """,
                (
                    int(include_deleted),
                    start_val,
                    start_val,
                    end_val,
                    end_val,
                    like_val,
                    like_val,
                ),
            ).fetchall()
        return [self._row_to_entity(r) for r in rows]

    def list_all_dates(self) -> list[LocalDate]:
        with self._db.read() as conn:
            rows = conn.execute("SELECT date FROM diary ORDER BY date ASC").fetchall()
        return [LocalDate(str(r["date"])) for r in rows]

    def save(self, entry: DiaryEntry) -> DiaryEntry:
        with self._db.transaction() as conn:
            seq = self._db.next_sync_seq()
            saved = replace(entry, sync_seq=seq)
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
                    str(saved.date),
                    saved.content_md,
                    saved.content_hash,
                    saved.word_count,
                    saved.dot_actor,
                    saved.dot_seq,
                    dumps_vv(saved.vv),
                    str(saved.created_at),
                    str(saved.updated_at),
                    str(saved.updated_by),
                    str(saved.deleted_at) if saved.deleted_at is not None else None,
                    str(saved.received_from_peer) if saved.received_from_peer is not None else None,
                    saved.sync_seq,
                ),
            )
            return saved


class SqliteDiaryConflictRepository:
    """Explicit-SQL SQLite repository for diary_conflict_copies."""

    def __init__(self, db: Database) -> None:
        self._db = db

    @staticmethod
    def _row_to_entity(row: sqlite3.Row) -> DiaryConflictCopy:
        return DiaryConflictCopy(
            id=str(row["id"]),
            diary_date=LocalDate(str(row["diary_date"])),
            content_md=str(row["content_md"]),
            content_hash=str(row["content_hash"]),
            source_device=InstanceId(str(row["source_device"])),
            source_updated_at=UtcTimestamp(str(row["source_updated_at"])),
            resolved_at=(
                UtcTimestamp(str(row["resolved_at"])) if row["resolved_at"] is not None else None
            ),
            created_at=UtcTimestamp(str(row["created_at"])),
            updated_at=UtcTimestamp(str(row["updated_at"])),
            updated_by=InstanceId(str(row["updated_by"])),
            deleted_at=(
                UtcTimestamp(str(row["deleted_at"])) if row["deleted_at"] is not None else None
            ),
            received_from_peer=(
                InstanceId(str(row["received_from_peer"]))
                if row["received_from_peer"] is not None
                else None
            ),
            sync_seq=int(row["sync_seq"]),
        )

    def get(self, conflict_id: str) -> DiaryConflictCopy | None:
        with self._db.read() as conn:
            row = conn.execute(
                "SELECT * FROM diary_conflict_copies WHERE id = ?",
                (conflict_id,),
            ).fetchone()
        return self._row_to_entity(row) if row is not None else None

    def list_by_date(
        self,
        diary_date: LocalDate | None = None,
        *,
        unresolved_only: bool = False,
    ) -> list[DiaryConflictCopy]:
        date_val = str(diary_date) if diary_date is not None else None
        with self._db.read() as conn:
            rows = conn.execute(
                """
                SELECT * FROM diary_conflict_copies
                WHERE deleted_at IS NULL
                  AND (? IS NULL OR diary_date = ?)
                  AND (? = 0 OR resolved_at IS NULL)
                ORDER BY source_updated_at DESC, id ASC
                """,
                (date_val, date_val, int(unresolved_only)),
            ).fetchall()
        return [self._row_to_entity(r) for r in rows]

    def save(self, conflict: DiaryConflictCopy) -> DiaryConflictCopy:
        with self._db.transaction() as conn:
            seq = self._db.next_sync_seq()
            saved = replace(conflict, sync_seq=seq)
            conn.execute(
                """
                INSERT INTO diary_conflict_copies(
                    id, diary_date, content_md, content_hash, source_device, source_updated_at,
                    resolved_at, created_at, updated_at, updated_by, deleted_at,
                    received_from_peer, sync_seq
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    resolved_at = excluded.resolved_at,
                    updated_at = excluded.updated_at,
                    updated_by = excluded.updated_by,
                    deleted_at = excluded.deleted_at,
                    received_from_peer = excluded.received_from_peer,
                    sync_seq = excluded.sync_seq
                """,
                (
                    saved.id,
                    str(saved.diary_date),
                    saved.content_md,
                    saved.content_hash,
                    str(saved.source_device),
                    str(saved.source_updated_at),
                    str(saved.resolved_at) if saved.resolved_at is not None else None,
                    str(saved.created_at),
                    str(saved.updated_at),
                    str(saved.updated_by),
                    str(saved.deleted_at) if saved.deleted_at is not None else None,
                    str(saved.received_from_peer) if saved.received_from_peer is not None else None,
                    saved.sync_seq,
                ),
            )
            return saved


class SqliteDiaryMirrorStateRepository:
    """Explicit-SQL SQLite repository for Windows local-only diary_file_mirror_state."""

    def __init__(self, db: Database) -> None:
        self._db = db

    def get(self, diary_date: LocalDate) -> DiaryMirrorState | None:
        with self._db.read() as conn:
            row = conn.execute(
                """
                SELECT
                    diary_date,
                    file_mtime_ns,
                    file_size,
                    last_mirrored_hash,
                    mirrored_exists,
                    last_synced_at
                FROM diary_file_mirror_state
                WHERE diary_date = ?
                """,
                (str(diary_date),),
            ).fetchone()
        if row is None:
            return None
        return DiaryMirrorState(
            diary_date=LocalDate(str(row["diary_date"])),
            file_mtime_ns=int(row["file_mtime_ns"]),
            file_size=int(row["file_size"]),
            last_mirrored_hash=str(row["last_mirrored_hash"]),
            mirrored_exists=bool(int(row["mirrored_exists"])),
            last_synced_at=UtcTimestamp(str(row["last_synced_at"])),
        )

    def save(self, state: DiaryMirrorState) -> None:
        with self._db.transaction() as conn:
            conn.execute(
                """
                INSERT INTO diary_file_mirror_state(
                    diary_date,
                    file_mtime_ns,
                    file_size,
                    last_mirrored_hash,
                    mirrored_exists,
                    last_synced_at
                ) VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(diary_date) DO UPDATE SET
                    file_mtime_ns = excluded.file_mtime_ns,
                    file_size = excluded.file_size,
                    last_mirrored_hash = excluded.last_mirrored_hash,
                    mirrored_exists = excluded.mirrored_exists,
                    last_synced_at = excluded.last_synced_at
                """,
                (
                    str(state.diary_date),
                    state.file_mtime_ns,
                    state.file_size,
                    state.last_mirrored_hash,
                    int(state.mirrored_exists),
                    str(state.last_synced_at),
                ),
            )
