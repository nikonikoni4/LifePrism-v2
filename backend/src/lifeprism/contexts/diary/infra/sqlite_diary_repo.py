from __future__ import annotations

import sqlite3
from dataclasses import replace
from typing import cast

from lifeprism.contexts.diary.domain import (
    DiaryConflictCopy,
    DiaryEntry,
    DiaryMirrorState,
    MirrorOutboxOpType,
    MirrorOutboxPhase,
    MirrorOutboxTask,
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


def enqueue_mirror_reconcile_on_conn(
    conn: sqlite3.Connection,
    diary_date: LocalDate,
    diary_sync_seq: int,
    now_utc: UtcTimestamp,
) -> None:
    """Atomically enqueue or advance desired_diary_sync_seq on an open write transaction.

    Never overwrites an in-flight execution plan (phase, op_id, backup_filename, conflict_id).
    """
    conn.execute(
        """
        INSERT INTO diary_mirror_outbox(
            diary_date,
            desired_diary_sync_seq,
            phase,
            created_at,
            updated_at
        ) VALUES (?, ?, 'RECONCILE', ?, ?)
        ON CONFLICT(diary_date) DO UPDATE SET
            desired_diary_sync_seq = MAX(
                diary_mirror_outbox.desired_diary_sync_seq,
                excluded.desired_diary_sync_seq
            ),
            updated_at = excluded.updated_at
        """,
        (str(diary_date), diary_sync_seq, str(now_utc), str(now_utc)),
    )


def _row_to_outbox_task(row: sqlite3.Row) -> MirrorOutboxTask:
    raw_op_type = row["op_type"]
    op_type = cast(MirrorOutboxOpType, str(raw_op_type)) if raw_op_type is not None else None
    return MirrorOutboxTask(
        diary_date=LocalDate(str(row["diary_date"])),
        desired_diary_sync_seq=int(row["desired_diary_sync_seq"]),
        phase=cast(MirrorOutboxPhase, str(row["phase"])),
        op_id=str(row["op_id"]) if row["op_id"] is not None else None,
        op_type=op_type,
        source_action=str(row["source_action"]) if row["source_action"] is not None else None,
        target_diary_sync_seq=(
            int(row["target_diary_sync_seq"]) if row["target_diary_sync_seq"] is not None else None
        ),
        target_content_md=str(row["target_content_md"]),
        target_content_hash=str(row["target_content_hash"]),
        expected_disk_exists=bool(int(row["expected_disk_exists"])),
        expected_disk_content_hash=str(row["expected_disk_content_hash"]),
        expected_disk_raw_sha256=str(row["expected_disk_raw_sha256"]),
        expected_disk_mtime_ns=int(row["expected_disk_mtime_ns"]),
        expected_disk_size=int(row["expected_disk_size"]),
        source_updated_at=(
            UtcTimestamp(str(row["source_updated_at"]))
            if row["source_updated_at"] is not None
            else None
        ),
        conflict_id=str(row["conflict_id"]) if row["conflict_id"] is not None else None,
        backup_filename=(
            str(row["backup_filename"]) if row["backup_filename"] is not None else None
        ),
        absorbed_disk_raw_sha256=str(row["absorbed_disk_raw_sha256"]),
        absorbed_disk_content_hash=str(row["absorbed_disk_content_hash"]),
        absorbed_source_updated_at=(
            UtcTimestamp(str(row["absorbed_source_updated_at"]))
            if row["absorbed_source_updated_at"] is not None
            else None
        ),
        absorbed_conflict_id=(
            str(row["absorbed_conflict_id"]) if row["absorbed_conflict_id"] is not None else None
        ),
        attempts=int(row["attempts"]),
        last_error_code=(
            str(row["last_error_code"]) if row["last_error_code"] is not None else None
        ),
        last_error=str(row["last_error"]) if row["last_error"] is not None else None,
        next_retry_at=(
            UtcTimestamp(str(row["next_retry_at"])) if row["next_retry_at"] is not None else None
        ),
        created_at=UtcTimestamp(str(row["created_at"])),
        updated_at=UtcTimestamp(str(row["updated_at"])),
    )


class SqliteDiaryMirrorOutboxRepository:
    """Explicit-SQL SQLite repository for Windows local-only diary_mirror_outbox."""

    def __init__(self, db: Database) -> None:
        self._db = db

    def get(self, diary_date: LocalDate) -> MirrorOutboxTask | None:
        with self._db.read() as conn:
            row = conn.execute(
                "SELECT * FROM diary_mirror_outbox WHERE diary_date = ?",
                (str(diary_date),),
            ).fetchone()
        return _row_to_outbox_task(row) if row is not None else None

    def list_all(self) -> list[MirrorOutboxTask]:
        with self._db.read() as conn:
            rows = conn.execute(
                "SELECT * FROM diary_mirror_outbox ORDER BY diary_date ASC"
            ).fetchall()
        return [_row_to_outbox_task(r) for r in rows]

    def list_due(self, now_utc: UtcTimestamp) -> list[MirrorOutboxTask]:
        with self._db.read() as conn:
            rows = conn.execute(
                """
                SELECT * FROM diary_mirror_outbox
                WHERE phase != 'NEEDS_REVIEW'
                  AND (next_retry_at IS NULL OR next_retry_at <= ?)
                ORDER BY diary_date ASC
                """,
                (str(now_utc),),
            ).fetchall()
        return [_row_to_outbox_task(r) for r in rows]

    def enqueue_reconcile(
        self,
        diary_date: LocalDate,
        diary_sync_seq: int,
        now_utc: UtcTimestamp,
    ) -> None:
        with self._db.transaction() as conn:
            enqueue_mirror_reconcile_on_conn(conn, diary_date, diary_sync_seq, now_utc)

    def save(self, task: MirrorOutboxTask) -> None:
        with self._db.transaction() as conn:
            conn.execute(
                """
                INSERT INTO diary_mirror_outbox(
                    diary_date,
                    desired_diary_sync_seq,
                    phase,
                    op_id,
                    op_type,
                    source_action,
                    target_diary_sync_seq,
                    target_content_md,
                    target_content_hash,
                    expected_disk_exists,
                    expected_disk_content_hash,
                    expected_disk_raw_sha256,
                    expected_disk_mtime_ns,
                    expected_disk_size,
                    source_updated_at,
                    conflict_id,
                    backup_filename,
                    absorbed_disk_raw_sha256,
                    absorbed_disk_content_hash,
                    absorbed_source_updated_at,
                    absorbed_conflict_id,
                    attempts,
                    last_error_code,
                    last_error,
                    next_retry_at,
                    created_at,
                    updated_at
                ) VALUES (
                    ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?
                )
                ON CONFLICT(diary_date) DO UPDATE SET
                    desired_diary_sync_seq = MAX(
                        diary_mirror_outbox.desired_diary_sync_seq,
                        excluded.desired_diary_sync_seq
                    ),
                    phase = excluded.phase,
                    op_id = excluded.op_id,
                    op_type = excluded.op_type,
                    source_action = excluded.source_action,
                    target_diary_sync_seq = excluded.target_diary_sync_seq,
                    target_content_md = excluded.target_content_md,
                    target_content_hash = excluded.target_content_hash,
                    expected_disk_exists = excluded.expected_disk_exists,
                    expected_disk_content_hash = excluded.expected_disk_content_hash,
                    expected_disk_raw_sha256 = excluded.expected_disk_raw_sha256,
                    expected_disk_mtime_ns = excluded.expected_disk_mtime_ns,
                    expected_disk_size = excluded.expected_disk_size,
                    source_updated_at = excluded.source_updated_at,
                    conflict_id = excluded.conflict_id,
                    backup_filename = excluded.backup_filename,
                    absorbed_disk_raw_sha256 = excluded.absorbed_disk_raw_sha256,
                    absorbed_disk_content_hash = excluded.absorbed_disk_content_hash,
                    absorbed_source_updated_at = excluded.absorbed_source_updated_at,
                    absorbed_conflict_id = excluded.absorbed_conflict_id,
                    attempts = excluded.attempts,
                    last_error_code = excluded.last_error_code,
                    last_error = excluded.last_error,
                    next_retry_at = excluded.next_retry_at,
                    updated_at = excluded.updated_at
                """,
                (
                    str(task.diary_date),
                    task.desired_diary_sync_seq,
                    task.phase,
                    task.op_id,
                    task.op_type,
                    task.source_action,
                    task.target_diary_sync_seq,
                    task.target_content_md,
                    task.target_content_hash,
                    int(task.expected_disk_exists),
                    task.expected_disk_content_hash,
                    task.expected_disk_raw_sha256,
                    task.expected_disk_mtime_ns,
                    task.expected_disk_size,
                    str(task.source_updated_at) if task.source_updated_at is not None else None,
                    task.conflict_id,
                    task.backup_filename,
                    task.absorbed_disk_raw_sha256,
                    task.absorbed_disk_content_hash,
                    (
                        str(task.absorbed_source_updated_at)
                        if task.absorbed_source_updated_at is not None
                        else None
                    ),
                    task.absorbed_conflict_id,
                    task.attempts,
                    task.last_error_code,
                    task.last_error,
                    str(task.next_retry_at) if task.next_retry_at is not None else None,
                    str(task.created_at),
                    str(task.updated_at),
                ),
            )

    def finish_or_requeue(
        self,
        diary_date: LocalDate,
        *,
        op_id: str | None,
        processed_desired_seq: int,
        now_utc: UtcTimestamp,
    ) -> bool:
        """Delete completed outbox row or reset to RECONCILE if newer desired_diary_sync_seq arrived."""
        with self._db.transaction() as conn:
            row = conn.execute(
                "SELECT desired_diary_sync_seq, op_id FROM diary_mirror_outbox WHERE diary_date = ?",
                (str(diary_date),),
            ).fetchone()
            if row is None:
                return False
            if op_id is not None and row["op_id"] is not None and str(row["op_id"]) != op_id:
                return True
            current_desired = int(row["desired_diary_sync_seq"])
            if current_desired > processed_desired_seq:
                conn.execute(
                    """
                    UPDATE diary_mirror_outbox
                    SET phase = 'RECONCILE',
                        op_id = NULL,
                        op_type = NULL,
                        source_action = NULL,
                        target_diary_sync_seq = NULL,
                        target_content_md = '',
                        target_content_hash = '',
                        expected_disk_exists = 0,
                        expected_disk_content_hash = '',
                        expected_disk_raw_sha256 = '',
                        expected_disk_mtime_ns = 0,
                        expected_disk_size = 0,
                        source_updated_at = NULL,
                        conflict_id = NULL,
                        backup_filename = NULL,
                        absorbed_disk_raw_sha256 = '',
                        absorbed_disk_content_hash = '',
                        absorbed_source_updated_at = NULL,
                        absorbed_conflict_id = NULL,
                        attempts = 0,
                        last_error_code = NULL,
                        last_error = NULL,
                        next_retry_at = NULL,
                        updated_at = ?
                    WHERE diary_date = ?
                    """,
                    (str(now_utc), str(diary_date)),
                )
                return True
            conn.execute(
                "DELETE FROM diary_mirror_outbox WHERE diary_date = ?",
                (str(diary_date),),
            )
            return False
