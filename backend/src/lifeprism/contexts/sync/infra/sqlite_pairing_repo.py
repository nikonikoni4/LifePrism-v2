from __future__ import annotations

import sqlite3

from lifeprism.contexts.sync.domain import PairedPeer
from lifeprism.infra.db import Database
from lifeprism.shared import InstanceId, Sha256Hex, UtcTimestamp, validate_sha256


def _row_to_peer(row: sqlite3.Row) -> PairedPeer:
    return PairedPeer(
        peer_id=str(row["peer_id"]),
        peer_instance_id=InstanceId(str(row["peer_instance_id"])),
        display_name=str(row["display_name"]),
        token_hash=validate_sha256(str(row["token_hash"])),
        created_at=UtcTimestamp(str(row["created_at"])),
        last_seen_at=(
            UtcTimestamp(str(row["last_seen_at"])) if row["last_seen_at"] is not None else None
        ),
        revoked_at=(
            UtcTimestamp(str(row["revoked_at"])) if row["revoked_at"] is not None else None
        ),
    )


class SqlitePairedPeerRepository:
    """Explicit-SQL local-only repository for `sync_paired_peers`."""

    def __init__(self, db: Database) -> None:
        self._db = db

    def get(self, peer_id: str) -> PairedPeer | None:
        with self._db.read() as conn:
            row = conn.execute(
                """
                SELECT peer_id, peer_instance_id, display_name, token_hash,
                       created_at, last_seen_at, revoked_at
                FROM sync_paired_peers
                WHERE peer_id = ?
                """,
                (peer_id,),
            ).fetchone()
        return _row_to_peer(row) if row is not None else None

    def get_by_token_hash(self, token_hash: Sha256Hex) -> PairedPeer | None:
        checked = validate_sha256(str(token_hash))
        with self._db.read() as conn:
            row = conn.execute(
                """
                SELECT peer_id, peer_instance_id, display_name, token_hash,
                       created_at, last_seen_at, revoked_at
                FROM sync_paired_peers
                WHERE token_hash = ?
                """,
                (str(checked),),
            ).fetchone()
        return _row_to_peer(row) if row is not None else None

    def get_active_by_instance_id(self, peer_instance_id: InstanceId) -> PairedPeer | None:
        with self._db.read() as conn:
            row = conn.execute(
                """
                SELECT peer_id, peer_instance_id, display_name, token_hash,
                       created_at, last_seen_at, revoked_at
                FROM sync_paired_peers
                WHERE peer_instance_id = ? AND revoked_at IS NULL
                """,
                (str(peer_instance_id),),
            ).fetchone()
        return _row_to_peer(row) if row is not None else None

    def list_all(self, *, include_revoked: bool = False) -> list[PairedPeer]:
        sql = (
            """
            SELECT peer_id, peer_instance_id, display_name, token_hash,
                   created_at, last_seen_at, revoked_at
            FROM sync_paired_peers
            ORDER BY created_at DESC, peer_id ASC
            """
            if include_revoked
            else """
            SELECT peer_id, peer_instance_id, display_name, token_hash,
                   created_at, last_seen_at, revoked_at
            FROM sync_paired_peers
            WHERE revoked_at IS NULL
            ORDER BY created_at DESC, peer_id ASC
            """
        )
        with self._db.read() as conn:
            rows = conn.execute(sql).fetchall()
        return [_row_to_peer(r) for r in rows]

    def save(self, peer: PairedPeer) -> PairedPeer:
        with self._db.transaction() as conn:
            conn.execute(
                """
                INSERT INTO sync_paired_peers(
                    peer_id, peer_instance_id, display_name, token_hash,
                    created_at, last_seen_at, revoked_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(peer_id) DO UPDATE SET
                    peer_instance_id = excluded.peer_instance_id,
                    display_name = excluded.display_name,
                    token_hash = excluded.token_hash,
                    last_seen_at = excluded.last_seen_at,
                    revoked_at = excluded.revoked_at
                """,
                (
                    peer.peer_id,
                    str(peer.peer_instance_id),
                    peer.display_name,
                    str(peer.token_hash),
                    str(peer.created_at),
                    str(peer.last_seen_at) if peer.last_seen_at is not None else None,
                    str(peer.revoked_at) if peer.revoked_at is not None else None,
                ),
            )
        return peer

    def touch_last_seen(self, peer_id: str, seen_at: UtcTimestamp) -> bool:
        with self._db.transaction() as conn:
            cur = conn.execute(
                """
                UPDATE sync_paired_peers
                SET last_seen_at = ?
                WHERE peer_id = ? AND revoked_at IS NULL
                """,
                (str(seen_at), peer_id),
            )
            return cur.rowcount > 0
