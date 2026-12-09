from __future__ import annotations

import sqlite3
from dataclasses import replace
from typing import cast

from lifeprism.contexts.sync.domain import (
    VALID_SYNC_MEDIA_KINDS,
    BatchApplyResult,
    DiaryConflictSyncRecord,
    DiarySyncRecord,
    MediaSyncRecord,
    SyncChangesBatch,
    SyncCursor,
    SyncMediaKind,
    merge_conflict_copy,
    merge_diary,
    merge_media,
)
from lifeprism.infra.db import Database
from lifeprism.shared import (
    InstanceId,
    LocalDate,
    Sha256Hex,
    UtcTimestamp,
    dumps_vv,
    format_utc_us,
    loads_vv,
    require_identifier,
    require_sqlite_non_neg_int,
    validate_sha256,
)

# Authoritative registry checked by architecture tests against all non-local SQLite tables.
SYNCED_TABLES: frozenset[str] = frozenset(
    {
        "diary",
        "diary_conflict_copies",
        "media_attachments",
    }
)


def _read_seq_from_conn(conn: sqlite3.Connection) -> int:
    row = conn.execute("SELECT value FROM local_meta WHERE key = 'current_sync_seq'").fetchone()
    return int(row["value"]) if row is not None else 0


class SqliteSyncStore:
    """Explicit-SQL SQLite implementation of SyncStorePort (zero cross-context imports)."""

    def __init__(self, db: Database) -> None:
        self._db = db

    @property
    def instance_id(self) -> InstanceId:
        return self._db.instance_id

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

    # ---- Row Mappers ----

    @staticmethod
    def _row_to_diary(r: sqlite3.Row) -> DiarySyncRecord:
        return DiarySyncRecord(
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
            deleted_at=(
                UtcTimestamp(str(r["deleted_at"])) if r["deleted_at"] is not None else None
            ),
            received_from_peer=(
                InstanceId(str(r["received_from_peer"]))
                if r["received_from_peer"] is not None
                else None
            ),
            sync_seq=int(r["sync_seq"]),
        )

    @staticmethod
    def _row_to_conflict(r: sqlite3.Row) -> DiaryConflictSyncRecord:
        return DiaryConflictSyncRecord(
            id=str(r["id"]),
            diary_date=LocalDate(str(r["diary_date"])),
            content_md=str(r["content_md"]),
            content_hash=str(r["content_hash"]),
            source_device=InstanceId(str(r["source_device"])),
            source_updated_at=UtcTimestamp(str(r["source_updated_at"])),
            resolved_at=(
                UtcTimestamp(str(r["resolved_at"])) if r["resolved_at"] is not None else None
            ),
            created_at=UtcTimestamp(str(r["created_at"])),
            updated_at=UtcTimestamp(str(r["updated_at"])),
            updated_by=InstanceId(str(r["updated_by"])),
            deleted_at=(
                UtcTimestamp(str(r["deleted_at"])) if r["deleted_at"] is not None else None
            ),
            received_from_peer=(
                InstanceId(str(r["received_from_peer"]))
                if r["received_from_peer"] is not None
                else None
            ),
            sync_seq=int(r["sync_seq"]),
        )

    @staticmethod
    def _row_to_media(r: sqlite3.Row) -> MediaSyncRecord:
        raw_kind = str(r["media_kind"])
        if raw_kind not in VALID_SYNC_MEDIA_KINDS:
            raise ValueError(f"Invalid media_kind in SQLite row: {raw_kind!r}")
        return MediaSyncRecord(
            id=str(r["id"]),
            owner_type=str(r["owner_type"]),
            owner_id=str(r["owner_id"]),
            sha256=validate_sha256(str(r["sha256"])),
            media_kind=cast(SyncMediaKind, raw_kind),
            ext=str(r["ext"]),
            mime_type=str(r["mime_type"]),
            size_bytes=int(r["size_bytes"]),
            sort_order=int(r["sort_order"]),
            transcript_text=(
                str(r["transcript_text"]) if r["transcript_text"] is not None else None
            ),
            created_at=UtcTimestamp(str(r["created_at"])),
            updated_at=UtcTimestamp(str(r["updated_at"])),
            updated_by=InstanceId(str(r["updated_by"])),
            deleted_at=(
                UtcTimestamp(str(r["deleted_at"])) if r["deleted_at"] is not None else None
            ),
            received_from_peer=(
                InstanceId(str(r["received_from_peer"]))
                if r["received_from_peer"] is not None
                else None
            ),
            sync_seq=int(r["sync_seq"]),
        )

    @staticmethod
    def _upsert_diary(conn: sqlite3.Connection, row: DiarySyncRecord) -> None:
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

    @staticmethod
    def _upsert_conflict(conn: sqlite3.Connection, row: DiaryConflictSyncRecord) -> None:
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

    @staticmethod
    def _upsert_media(conn: sqlite3.Connection, row: MediaSyncRecord) -> None:
        conn.execute(
            """
            INSERT INTO media_attachments(
                id, owner_type, owner_id, sha256, media_kind, ext, mime_type, size_bytes,
                sort_order, transcript_text, created_at, updated_at, updated_by, deleted_at,
                received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                owner_type = excluded.owner_type,
                owner_id = excluded.owner_id,
                sha256 = excluded.sha256,
                media_kind = excluded.media_kind,
                ext = excluded.ext,
                mime_type = excluded.mime_type,
                size_bytes = excluded.size_bytes,
                sort_order = excluded.sort_order,
                transcript_text = excluded.transcript_text,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            (
                row.id,
                row.owner_type,
                row.owner_id,
                str(row.sha256),
                row.media_kind,
                row.ext,
                row.mime_type,
                row.size_bytes,
                row.sort_order,
                row.transcript_text,
                str(row.created_at),
                str(row.updated_at),
                str(row.updated_by),
                str(row.deleted_at) if row.deleted_at is not None else None,
                str(row.received_from_peer) if row.received_from_peer is not None else None,
                row.sync_seq,
            ),
        )

    # ---- Incremental Extraction & Atomic Symmetric Merge ----

    def get_changes_since(
        self,
        since_seq: int,
        target_peer_id: InstanceId,
    ) -> SyncChangesBatch:
        """Extract all syncable rows > since_seq from a single BEGIN DEFERRED WAL snapshot.

        Suppresses 2-node echo via `received_from_peer != target_peer_id` while preserving
        3-node relay forwarding (rows received from peer B ARE forwarded to peer C).
        """
        checked_since = require_sqlite_non_neg_int(since_seq, "since_seq")
        peer_str = require_identifier(str(target_peer_id), "target_peer_id")
        with self._db.read() as conn:
            max_seq = _read_seq_from_conn(conn)
            diaries = tuple(
                self._row_to_diary(r)
                for r in conn.execute(
                    """
                    SELECT * FROM diary
                    WHERE sync_seq > ?
                      AND (received_from_peer IS NULL OR received_from_peer != ?)
                    ORDER BY sync_seq ASC
                    """,
                    (checked_since, peer_str),
                ).fetchall()
            )
            conflicts = tuple(
                self._row_to_conflict(r)
                for r in conn.execute(
                    """
                    SELECT * FROM diary_conflict_copies
                    WHERE sync_seq > ?
                      AND (received_from_peer IS NULL OR received_from_peer != ?)
                    ORDER BY sync_seq ASC
                    """,
                    (checked_since, peer_str),
                ).fetchall()
            )
            media = tuple(
                self._row_to_media(r)
                for r in conn.execute(
                    """
                    SELECT * FROM media_attachments
                    WHERE sync_seq > ?
                      AND (received_from_peer IS NULL OR received_from_peer != ?)
                    ORDER BY sync_seq ASC
                    """,
                    (checked_since, peer_str),
                ).fetchall()
            )
        return SyncChangesBatch(
            from_instance_id=self._db.instance_id,
            max_seq=max_seq,
            diaries=diaries,
            conflicts=conflicts,
            media=media,
        )

    def apply_batch(
        self,
        batch: SyncChangesBatch,
        *,
        advance_pull_cursor: bool = False,
    ) -> BatchApplyResult:
        """Atomically merge an incoming batch inside one SQLite write transaction."""
        mutated = 0
        generated_local_merges = 0
        changed_diary_dates: set[LocalDate] = set()
        peer = batch.from_instance_id

        with self._db.transaction() as conn:
            for remote_d in batch.diaries:
                row_d = conn.execute(
                    "SELECT * FROM diary WHERE date = ?",
                    (str(remote_d.date),),
                ).fetchone()
                local_d = self._row_to_diary(row_d) if row_d is not None else None
                outcome = merge_diary(local_d, remote_d, peer)
                if outcome.changed:
                    seq = self._db.next_sync_seq()
                    self._upsert_diary(conn, replace(outcome.row, sync_seq=seq))
                    mutated += 1
                    changed_diary_dates.add(remote_d.date)
                    if outcome.row.received_from_peer is None:
                        generated_local_merges += 1
                if outcome.conflict_copy is not None:
                    existing_c = conn.execute(
                        "SELECT 1 FROM diary_conflict_copies WHERE id = ?",
                        (outcome.conflict_copy.id,),
                    ).fetchone()
                    if existing_c is None:
                        cseq = self._db.next_sync_seq()
                        self._upsert_conflict(
                            conn,
                            replace(
                                outcome.conflict_copy,
                                received_from_peer=None,
                                sync_seq=cseq,
                            ),
                        )
                        mutated += 1
                        generated_local_merges += 1

            for remote_c in batch.conflicts:
                row_c = conn.execute(
                    "SELECT * FROM diary_conflict_copies WHERE id = ?",
                    (remote_c.id,),
                ).fetchone()
                local_c = self._row_to_conflict(row_c) if row_c is not None else None
                merged_c, changed = merge_conflict_copy(local_c, remote_c, peer)
                if changed:
                    seq = self._db.next_sync_seq()
                    self._upsert_conflict(conn, replace(merged_c, sync_seq=seq))
                    mutated += 1
                    if merged_c.received_from_peer is None:
                        generated_local_merges += 1

            for remote_m in batch.media:
                row_m = conn.execute(
                    "SELECT * FROM media_attachments WHERE id = ?",
                    (remote_m.id,),
                ).fetchone()
                local_m = self._row_to_media(row_m) if row_m is not None else None
                merged_m, changed = merge_media(local_m, remote_m, peer)
                if changed:
                    seq = self._db.next_sync_seq()
                    self._upsert_media(conn, replace(merged_m, sync_seq=seq))
                    mutated += 1
                    if merged_m.received_from_peer is None:
                        generated_local_merges += 1

            if advance_pull_cursor:
                self._advance_pulled_seq_in_tx(conn, peer, batch.max_seq)

            local_seq = _read_seq_from_conn(conn)

        return BatchApplyResult(
            mutated=mutated,
            generated_local_merges=generated_local_merges,
            changed_diary_dates=frozenset(changed_diary_dates),
            local_sync_seq=local_seq,
        )

    def active_blob_hashes(self) -> list[Sha256Hex]:
        return sorted(self.active_blob_sizes().keys())

    def active_blob_sizes(self) -> dict[Sha256Hex, frozenset[int]]:
        with self._db.read() as conn:
            rows = conn.execute(
                """
                SELECT DISTINCT sha256, size_bytes
                FROM media_attachments
                WHERE deleted_at IS NULL
                ORDER BY sha256 ASC, size_bytes ASC
                """
            ).fetchall()
        grouped: dict[Sha256Hex, set[int]] = {}
        for r in rows:
            sha = validate_sha256(str(r["sha256"]))
            grouped.setdefault(sha, set()).add(int(r["size_bytes"]))
        return {sha: frozenset(sizes) for sha, sizes in grouped.items()}
