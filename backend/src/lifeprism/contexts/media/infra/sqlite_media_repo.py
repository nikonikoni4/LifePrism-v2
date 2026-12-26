from __future__ import annotations

import sqlite3
from dataclasses import replace
from typing import cast

from lifeprism.contexts.media.domain import VALID_MEDIA_KINDS, MediaAttachment, MediaKind
from lifeprism.infra.db import Database
from lifeprism.shared import InstanceId, Sha256Hex, UtcTimestamp, validate_sha256


class SqliteMediaRepository:
    """Explicit-SQL SQLite repository for the shared media_attachments table."""

    def __init__(self, db: Database) -> None:
        self._db = db
        # The backend owns one connection for all editors. TEMP rows participate in
        # the record's transaction and disappear on close/crash, including after a
        # failed upload response. Shared immutable files are never unlinked here.
        with db.transaction() as conn:
            conn.execute(
                """CREATE TEMP TABLE IF NOT EXISTS staged_record_media (
                    id TEXT PRIMARY KEY NOT NULL, owner_type TEXT NOT NULL, owner_id TEXT NOT NULL,
                    sha256 TEXT NOT NULL, media_kind TEXT NOT NULL, ext TEXT NOT NULL,
                    mime_type TEXT NOT NULL, size_bytes INTEGER NOT NULL, sort_order INTEGER NOT NULL,
                    transcript_text TEXT, created_at TEXT NOT NULL, updated_by TEXT NOT NULL
                )"""
            )

    def stage(self, attachment: MediaAttachment) -> None:
        with self._db.transaction() as conn:
            conn.execute(
                """INSERT INTO temp.staged_record_media (
                    id, owner_type, owner_id, sha256, media_kind, ext, mime_type,
                    size_bytes, sort_order, transcript_text, created_at, updated_by
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
                (
                    attachment.id,
                    attachment.owner_type,
                    attachment.owner_id,
                    attachment.sha256,
                    attachment.media_kind,
                    attachment.ext,
                    attachment.mime_type,
                    attachment.size_bytes,
                    attachment.sort_order,
                    attachment.transcript_text,
                    attachment.created_at,
                    attachment.updated_by,
                ),
            )

    def get_staged(self, attachment_id: str) -> MediaAttachment | None:
        with self._db.read() as conn:
            row = conn.execute(
                """SELECT *, created_at AS updated_at, NULL AS deleted_at,
                          NULL AS received_from_peer, 0 AS sync_seq
                   FROM temp.staged_record_media WHERE id = ?""",
                (attachment_id,),
            ).fetchone()
        return self._row_to_entity(row) if row is not None else None

    def discard_staged(self, attachment_id: str) -> bool:
        with self._db.transaction() as conn:
            return (
                conn.execute(
                    "DELETE FROM temp.staged_record_media WHERE id = ?", (attachment_id,)
                ).rowcount
                == 1
            )

    @staticmethod
    def _row_to_entity(row: sqlite3.Row) -> MediaAttachment:
        raw_kind = str(row["media_kind"])
        if raw_kind not in VALID_MEDIA_KINDS:
            raise ValueError(f"Invalid media_kind in SQLite row: {raw_kind!r}")
        return MediaAttachment(
            id=str(row["id"]),
            owner_type=str(row["owner_type"]),
            owner_id=str(row["owner_id"]),
            sha256=validate_sha256(str(row["sha256"])),
            media_kind=cast(MediaKind, raw_kind),
            ext=str(row["ext"]),
            mime_type=str(row["mime_type"]),
            size_bytes=int(row["size_bytes"]),
            sort_order=int(row["sort_order"]),
            transcript_text=(
                str(row["transcript_text"]) if row["transcript_text"] is not None else None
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

    def get(self, attachment_id: str) -> MediaAttachment | None:
        with self._db.read() as conn:
            row = conn.execute(
                "SELECT * FROM media_attachments WHERE id = ?",
                (attachment_id,),
            ).fetchone()
        return self._row_to_entity(row) if row is not None else None

    def list_by_owner(
        self,
        owner_type: str,
        owner_id: str,
        *,
        include_deleted: bool = False,
    ) -> list[MediaAttachment]:
        with self._db.read() as conn:
            rows = conn.execute(
                """
                SELECT * FROM media_attachments
                WHERE owner_type = ?
                  AND owner_id = ?
                  AND (? = 1 OR deleted_at IS NULL)
                ORDER BY sort_order ASC, created_at ASC, id ASC
                """,
                (owner_type, owner_id, int(include_deleted)),
            ).fetchall()
        return [self._row_to_entity(r) for r in rows]

    def list_by_owner_type(
        self,
        owner_type: str,
        *,
        include_deleted: bool = False,
    ) -> list[MediaAttachment]:
        with self._db.read() as conn:
            rows = conn.execute(
                """
                SELECT * FROM media_attachments
                WHERE owner_type = ?
                  AND (? = 1 OR deleted_at IS NULL)
                ORDER BY owner_id ASC, sort_order ASC, created_at ASC, id ASC
                """,
                (owner_type, int(include_deleted)),
            ).fetchall()
        return [self._row_to_entity(r) for r in rows]

    def active_blob_hashes(self) -> list[Sha256Hex]:
        with self._db.read() as conn:
            rows = conn.execute(
                """
                SELECT DISTINCT sha256
                FROM media_attachments
                WHERE deleted_at IS NULL
                ORDER BY sha256 ASC
                """
            ).fetchall()
        return [validate_sha256(str(r["sha256"])) for r in rows]

    def save(self, attachment: MediaAttachment) -> MediaAttachment:
        with self._db.transaction() as conn:
            seq = self._db.next_sync_seq()
            saved = replace(attachment, sync_seq=seq)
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
                    updated_at = excluded.updated_at,
                    updated_by = excluded.updated_by,
                    deleted_at = excluded.deleted_at,
                    received_from_peer = excluded.received_from_peer,
                    sync_seq = excluded.sync_seq
                """,
                (
                    saved.id,
                    saved.owner_type,
                    saved.owner_id,
                    str(saved.sha256),
                    saved.media_kind,
                    saved.ext,
                    saved.mime_type,
                    saved.size_bytes,
                    saved.sort_order,
                    saved.transcript_text,
                    str(saved.created_at),
                    str(saved.updated_at),
                    str(saved.updated_by),
                    str(saved.deleted_at) if saved.deleted_at is not None else None,
                    str(saved.received_from_peer) if saved.received_from_peer is not None else None,
                    saved.sync_seq,
                ),
            )
            return saved
