from __future__ import annotations

import sqlite3
from dataclasses import replace

from lifeprism.contexts.mood.domain import MoodEntry, MoodFactor, MoodWord, parse_tags_json
from lifeprism.infra.db import Database
from lifeprism.shared import InstanceId, UtcTimestamp


class SqliteMoodRepository:
    """Explicit-SQL SQLite repository for mood_entries, mood_words, and mood_factors."""

    def __init__(self, db: Database) -> None:
        self._db = db

    @staticmethod
    def _row_to_entry(row: sqlite3.Row) -> MoodEntry:
        return MoodEntry(
            id=str(row["id"]),
            score=int(row["score"]),
            mood_words=parse_tags_json(str(row["mood_words_json"]), "mood_words_json"),
            factors=parse_tags_json(str(row["factors_json"]), "factors_json"),
            content=str(row["content"]),
            occurred_at=UtcTimestamp(str(row["occurred_at"])),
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

    @staticmethod
    def _row_to_word(row: sqlite3.Row) -> MoodWord:
        return MoodWord(
            id=str(row["id"]),
            name=str(row["name"]),
            icon=str(row["icon"]),
            color=str(row["color"]),
            suggested_score=int(row["suggested_score"]),
            sort_order=int(row["sort_order"]),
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

    @staticmethod
    def _row_to_factor(row: sqlite3.Row) -> MoodFactor:
        return MoodFactor(
            id=str(row["id"]),
            name=str(row["name"]),
            sort_order=int(row["sort_order"]),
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

    def get_entry(self, entry_id: str) -> MoodEntry | None:
        with self._db.read() as conn:
            row = conn.execute(
                "SELECT * FROM mood_entries WHERE id = ?",
                (entry_id,),
            ).fetchone()
        return self._row_to_entry(row) if row is not None else None

    def list_entries(
        self,
        *,
        start_time: UtcTimestamp | None = None,
        end_time: UtcTimestamp | None = None,
        include_deleted: bool = False,
    ) -> list[MoodEntry]:
        with self._db.read() as conn:
            rows = conn.execute(
                """
                SELECT * FROM mood_entries
                WHERE (? = 1 OR deleted_at IS NULL)
                  AND (? IS NULL OR occurred_at >= ?)
                  AND (? IS NULL OR occurred_at <= ?)
                ORDER BY occurred_at DESC, created_at DESC, id DESC
                """,
                (
                    int(include_deleted),
                    str(start_time) if start_time is not None else None,
                    str(start_time) if start_time is not None else None,
                    str(end_time) if end_time is not None else None,
                    str(end_time) if end_time is not None else None,
                ),
            ).fetchall()
        return [self._row_to_entry(r) for r in rows]

    def save_entry(self, entry: MoodEntry) -> MoodEntry:
        with self._db.transaction() as conn:
            seq = self._db.next_sync_seq()
            saved = replace(entry, sync_seq=seq)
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
                    updated_at = excluded.updated_at,
                    updated_by = excluded.updated_by,
                    deleted_at = excluded.deleted_at,
                    received_from_peer = excluded.received_from_peer,
                    sync_seq = excluded.sync_seq
                """,
                (
                    saved.id,
                    saved.score,
                    saved.mood_words_json,
                    saved.factors_json,
                    saved.content,
                    str(saved.occurred_at),
                    str(saved.created_at),
                    str(saved.updated_at),
                    str(saved.updated_by),
                    str(saved.deleted_at) if saved.deleted_at is not None else None,
                    str(saved.received_from_peer) if saved.received_from_peer is not None else None,
                    saved.sync_seq,
                ),
            )
            return saved

    def get_word(self, word_id: str) -> MoodWord | None:
        with self._db.read() as conn:
            row = conn.execute(
                "SELECT * FROM mood_words WHERE id = ?",
                (word_id,),
            ).fetchone()
        return self._row_to_word(row) if row is not None else None

    def list_words(self, *, include_deleted: bool = False) -> list[MoodWord]:
        with self._db.read() as conn:
            rows = conn.execute(
                """
                SELECT * FROM mood_words
                WHERE (? = 1 OR deleted_at IS NULL)
                ORDER BY sort_order ASC, created_at ASC, id ASC
                """,
                (int(include_deleted),),
            ).fetchall()
        return [self._row_to_word(r) for r in rows]

    def count_all_words(self) -> int:
        with self._db.read() as conn:
            row = conn.execute("SELECT COUNT(*) AS cnt FROM mood_words").fetchone()
        return int(row["cnt"]) if row is not None else 0

    def save_word(self, word: MoodWord) -> MoodWord:
        with self._db.transaction() as conn:
            seq = self._db.next_sync_seq()
            saved = replace(word, sync_seq=seq)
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
                    updated_at = excluded.updated_at,
                    updated_by = excluded.updated_by,
                    deleted_at = excluded.deleted_at,
                    received_from_peer = excluded.received_from_peer,
                    sync_seq = excluded.sync_seq
                """,
                (
                    saved.id,
                    saved.name,
                    saved.icon,
                    saved.color,
                    saved.suggested_score,
                    saved.sort_order,
                    str(saved.created_at),
                    str(saved.updated_at),
                    str(saved.updated_by),
                    str(saved.deleted_at) if saved.deleted_at is not None else None,
                    str(saved.received_from_peer) if saved.received_from_peer is not None else None,
                    saved.sync_seq,
                ),
            )
            return saved

    def get_factor(self, factor_id: str) -> MoodFactor | None:
        with self._db.read() as conn:
            row = conn.execute(
                "SELECT * FROM mood_factors WHERE id = ?",
                (factor_id,),
            ).fetchone()
        return self._row_to_factor(row) if row is not None else None

    def list_factors(self, *, include_deleted: bool = False) -> list[MoodFactor]:
        with self._db.read() as conn:
            rows = conn.execute(
                """
                SELECT * FROM mood_factors
                WHERE (? = 1 OR deleted_at IS NULL)
                ORDER BY sort_order ASC, created_at ASC, id ASC
                """,
                (int(include_deleted),),
            ).fetchall()
        return [self._row_to_factor(r) for r in rows]

    def count_all_factors(self) -> int:
        with self._db.read() as conn:
            row = conn.execute("SELECT COUNT(*) AS cnt FROM mood_factors").fetchone()
        return int(row["cnt"]) if row is not None else 0

    def save_factor(self, factor: MoodFactor) -> MoodFactor:
        with self._db.transaction() as conn:
            seq = self._db.next_sync_seq()
            saved = replace(factor, sync_seq=seq)
            conn.execute(
                """
                INSERT INTO mood_factors(
                    id, name, sort_order,
                    created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    name = excluded.name,
                    sort_order = excluded.sort_order,
                    updated_at = excluded.updated_at,
                    updated_by = excluded.updated_by,
                    deleted_at = excluded.deleted_at,
                    received_from_peer = excluded.received_from_peer,
                    sync_seq = excluded.sync_seq
                """,
                (
                    saved.id,
                    saved.name,
                    saved.sort_order,
                    str(saved.created_at),
                    str(saved.updated_at),
                    str(saved.updated_by),
                    str(saved.deleted_at) if saved.deleted_at is not None else None,
                    str(saved.received_from_peer) if saved.received_from_peer is not None else None,
                    saved.sync_seq,
                ),
            )
            return saved

    def get_seed_flag(self, key: str) -> str | None:
        with self._db.read() as conn:
            row = conn.execute("SELECT value FROM local_meta WHERE key = ?", (key,)).fetchone()
        return str(row["value"]) if row is not None else None

    def set_seed_flag(self, key: str, value: str) -> None:
        with self._db.transaction() as conn:
            conn.execute(
                """
                INSERT INTO local_meta(key, value) VALUES (?, ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value
                """,
                (key, value),
            )
