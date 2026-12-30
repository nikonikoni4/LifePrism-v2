from __future__ import annotations

import sqlite3
from collections.abc import Callable, Iterable, Iterator
from dataclasses import replace
from typing import cast

from lifeprism.contexts.media.domain import VALID_MEDIA_KINDS, MediaAttachment, MediaKind
from lifeprism.infra.db import (
    ActiveBlobRef,
    BaseSqliteSyncTableAdapter,
    BlobPartition,
    make_blob_ref_version,
)
from lifeprism.shared import (
    InstanceId,
    Sha256Hex,
    SyncRow,
    TableApplyOutcome,
    UtcTimestamp,
    ValidationError,
    merge_lww_row,
    require_identifier,
    require_sqlite_non_neg_int,
    validate_sha256,
)

_MEDIA_PAYLOAD_KEYS = frozenset(
    {
        "owner_type",
        "owner_id",
        "sha256",
        "media_kind",
        "ext",
        "mime_type",
        "size_bytes",
        "sort_order",
        "transcript_text",
    }
)


def _require_str(row: SyncRow, key: str) -> str:
    val = row.payload.get(key)
    if not isinstance(val, str):
        raise ValidationError(
            f"media_attachments.{key} must be str, got {type(val).__name__}",
            code="INVALID_SYNC_ROW",
        )
    return val


def _require_opt_str(row: SyncRow, key: str) -> str | None:
    val = row.payload.get(key)
    if val is not None and not isinstance(val, str):
        raise ValidationError(
            f"media_attachments.{key} must be str|None, got {type(val).__name__}",
            code="INVALID_SYNC_ROW",
        )
    return val


def _require_int(row: SyncRow, key: str) -> int:
    val = row.payload.get(key)
    if isinstance(val, bool) or not isinstance(val, int):
        raise ValidationError(
            f"media_attachments.{key} must be int, got {type(val).__name__}",
            code="INVALID_SYNC_ROW",
        )
    return val


def _attachment_to_sync_row(item: MediaAttachment) -> SyncRow:
    return SyncRow(
        table="media_attachments",
        pk=item.id,
        payload={
            "owner_type": item.owner_type,
            "owner_id": item.owner_id,
            "sha256": str(item.sha256),
            "media_kind": item.media_kind,
            "ext": item.ext,
            "mime_type": item.mime_type,
            "size_bytes": item.size_bytes,
            "sort_order": item.sort_order,
            "transcript_text": item.transcript_text,
        },
        created_at=item.created_at,
        updated_at=item.updated_at,
        updated_by=item.updated_by,
        deleted_at=item.deleted_at,
        received_from_peer=item.received_from_peer,
        sync_seq=item.sync_seq,
    )


def _sync_row_to_attachment(row: SyncRow) -> MediaAttachment:
    if row.table != "media_attachments":
        raise ValidationError(
            f"MediaSyncAdapter expected 'media_attachments', got {row.table!r}",
            code="INVALID_SYNC_ROW",
        )
    if frozenset(row.payload.keys()) != _MEDIA_PAYLOAD_KEYS:
        raise ValidationError(
            f"Media SyncRow payload keys mismatch: {sorted(row.payload.keys())}",
            code="INVALID_SYNC_ROW",
        )
    raw_kind = _require_str(row, "media_kind")
    if raw_kind not in VALID_MEDIA_KINDS:
        raise ValidationError(
            f"Unsupported media_kind: {raw_kind!r}",
            code="INVALID_SYNC_ROW",
        )
    try:
        return MediaAttachment(
            id=row.pk,
            owner_type=_require_str(row, "owner_type"),
            owner_id=_require_str(row, "owner_id"),
            sha256=validate_sha256(_require_str(row, "sha256")),
            media_kind=cast(MediaKind, raw_kind),
            ext=_require_str(row, "ext"),
            mime_type=_require_str(row, "mime_type"),
            size_bytes=_require_int(row, "size_bytes"),
            sort_order=_require_int(row, "sort_order"),
            transcript_text=_require_opt_str(row, "transcript_text"),
            created_at=row.created_at,
            updated_at=row.updated_at,
            updated_by=row.updated_by,
            deleted_at=row.deleted_at,
            received_from_peer=row.received_from_peer,
            sync_seq=row.sync_seq,
        )
    except ValueError as exc:
        raise ValidationError(str(exc), code="INVALID_SYNC_ROW") from exc


def _sqlite_row_to_attachment(r: sqlite3.Row) -> MediaAttachment:
    raw_kind = str(r["media_kind"])
    if raw_kind not in VALID_MEDIA_KINDS:
        raise ValueError(f"Invalid media_kind in SQLite row: {raw_kind!r}")
    return MediaAttachment(
        id=str(r["id"]),
        owner_type=str(r["owner_type"]),
        owner_id=str(r["owner_id"]),
        sha256=validate_sha256(str(r["sha256"])),
        media_kind=cast(MediaKind, raw_kind),
        ext=str(r["ext"]),
        mime_type=str(r["mime_type"]),
        size_bytes=int(r["size_bytes"]),
        sort_order=int(r["sort_order"]),
        transcript_text=str(r["transcript_text"]) if r["transcript_text"] is not None else None,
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


def _upsert_media(conn: sqlite3.Connection, item: MediaAttachment) -> None:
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
            item.id,
            item.owner_type,
            item.owner_id,
            str(item.sha256),
            item.media_kind,
            item.ext,
            item.mime_type,
            item.size_bytes,
            item.sort_order,
            item.transcript_text,
            str(item.created_at),
            str(item.updated_at),
            str(item.updated_by),
            str(item.deleted_at) if item.deleted_at is not None else None,
            str(item.received_from_peer) if item.received_from_peer is not None else None,
            item.sync_seq,
        ),
    )


class MediaSyncAdapter(BaseSqliteSyncTableAdapter):
    """Standard LWW sync adapter & blob reference provider for `media_attachments`.

    Reference template for adding new syncable contexts: explicit SQL + domain validation +
    shared `merge_lww_row` (zero edits to contexts/sync/).
    """

    @property
    def table_name(self) -> str:
        return "media_attachments"

    @property
    def apply_order(self) -> int:
        return 50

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
            SELECT * FROM media_attachments
            WHERE sync_seq > ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            (checked_since, peer_str),
        ).fetchall()
        return tuple(_attachment_to_sync_row(_sqlite_row_to_attachment(r)) for r in rows)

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
            SELECT * FROM media_attachments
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
                yield _attachment_to_sync_row(_sqlite_row_to_attachment(r))
        finally:
            cur.close()

    def iter_snapshot_rows(self, conn: sqlite3.Connection) -> Iterator[SyncRow]:
        cur = conn.execute("SELECT * FROM media_attachments ORDER BY id ASC")
        try:
            while True:
                r = cur.fetchone()
                if r is None:
                    break
                yield _attachment_to_sync_row(_sqlite_row_to_attachment(r))
        finally:
            cur.close()

    def validate_row(self, row: SyncRow) -> None:
        _sync_row_to_attachment(row)

    def apply_row(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        peer_instance_id: InstanceId,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        remote_entity = _sync_row_to_attachment(row)
        remote_row = _attachment_to_sync_row(remote_entity)
        existing = conn.execute(
            "SELECT * FROM media_attachments WHERE id = ?",
            (remote_entity.id,),
        ).fetchone()
        local_row = (
            _attachment_to_sync_row(_sqlite_row_to_attachment(existing))
            if existing is not None
            else None
        )
        merged_row, changed = merge_lww_row(local_row, remote_row, peer_instance_id)
        if not changed:
            return TableApplyOutcome(mutated=0, generated_local_merges=0)

        seq = next_sync_seq()
        merged_entity = replace(_sync_row_to_attachment(merged_row), sync_seq=seq)
        _upsert_media(conn, merged_entity)
        return TableApplyOutcome(
            mutated=1,
            generated_local_merges=1 if merged_entity.received_from_peer is None else 0,
            changed_keys_by_table={"media_attachments": frozenset({merged_entity.id})},
        )

    @property
    def blob_partition(self) -> BlobPartition:
        return "media"

    def active_blob_sizes(
        self,
        conn: sqlite3.Connection,
    ) -> dict[Sha256Hex, frozenset[int]]:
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

    def active_blob_refs(
        self,
        conn: sqlite3.Connection,
    ) -> tuple[ActiveBlobRef, ...]:
        rows = conn.execute(
            """
            SELECT id, sha256, size_bytes, updated_at, updated_by, sync_seq
            FROM media_attachments
            WHERE deleted_at IS NULL
            ORDER BY id ASC
            """
        ).fetchall()
        return tuple(
            ActiveBlobRef(
                partition="media",
                sha256=validate_sha256(str(r["sha256"])),
                size_bytes=int(r["size_bytes"]),
                owner_table="media_attachments",
                owner_pk=str(r["id"]),
                ref_version=make_blob_ref_version(
                    owner_table="media_attachments",
                    owner_pk=str(r["id"]),
                    updated_at=str(r["updated_at"]),
                    updated_by=str(r["updated_by"]),
                    sha256=str(r["sha256"]),
                    size_bytes=int(r["size_bytes"]),
                ),
                local_sync_seq=int(r["sync_seq"]),
            )
            for r in rows
        )

    def active_blob_refs_for_pks(
        self,
        conn: sqlite3.Connection,
        pks: Iterable[str],
    ) -> tuple[ActiveBlobRef, ...]:
        unique = sorted(set(pks))
        if not unique:
            return ()
        placeholders = ",".join("?" for _ in unique)
        rows = conn.execute(
            f"""
            SELECT id, sha256, size_bytes, updated_at, updated_by, sync_seq
            FROM media_attachments
            WHERE deleted_at IS NULL AND id IN ({placeholders})
            ORDER BY id ASC
            """,  # noqa: S608
            unique,
        ).fetchall()
        return tuple(
            ActiveBlobRef(
                partition="media",
                sha256=validate_sha256(str(r["sha256"])),
                size_bytes=int(r["size_bytes"]),
                owner_table="media_attachments",
                owner_pk=str(r["id"]),
                ref_version=make_blob_ref_version(
                    owner_table="media_attachments",
                    owner_pk=str(r["id"]),
                    updated_at=str(r["updated_at"]),
                    updated_by=str(r["updated_by"]),
                    sha256=str(r["sha256"]),
                    size_bytes=int(r["size_bytes"]),
                ),
                local_sync_seq=int(r["sync_seq"]),
            )
            for r in rows
        )

    def extract_blob_refs_from_row(self, row: SyncRow) -> tuple[ActiveBlobRef, ...]:
        if row.table != "media_attachments" or row.is_deleted:
            return ()
        item = _sync_row_to_attachment(row)
        return (
            ActiveBlobRef(
                partition="media",
                sha256=item.sha256,
                size_bytes=item.size_bytes,
                owner_table="media_attachments",
                owner_pk=item.id,
                ref_version=make_blob_ref_version(
                    owner_table="media_attachments",
                    owner_pk=item.id,
                    updated_at=item.updated_at,
                    updated_by=item.updated_by,
                    sha256=item.sha256,
                    size_bytes=item.size_bytes,
                ),
                local_sync_seq=item.sync_seq,
            ),
        )
