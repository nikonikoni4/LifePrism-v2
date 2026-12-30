"""Replicate only the user's AGENTS.md, with content-addressed copies for concurrent edits."""

from __future__ import annotations

import logging
import sqlite3
from collections.abc import Callable, Iterator, Mapping
from dataclasses import replace

from lifeprism.contexts.chat.infra.settings import (
    InvalidAgentDocumentContent,
    LocalChatSettingsStore,
    validate_agents_md,
)
from lifeprism.infra.db import BaseSqliteSyncTableAdapter, Database
from lifeprism.shared import (
    InstanceId,
    SyncRow,
    TableApplyOutcome,
    ValidationError,
    dumps_vv,
    hlc_next,
    loads_vv,
    merge_lww_row,
    require_identifier,
    require_sqlite_non_neg_int,
    sha256_text,
    vv_inc,
    vv_leq,
    vv_merge,
)

TABLE = "agent_documents"
ACTIVE = "AGENTS.md"


def _row(r: sqlite3.Row) -> SyncRow:
    return SyncRow(
        table=TABLE,
        pk=r["id"],
        payload={"content_md": r["content_md"], "version_json": r["version_json"]},
        created_at=r["created_at"],
        updated_at=r["updated_at"],
        updated_by=r["updated_by"],
        deleted_at=None,
        received_from_peer=r["received_from_peer"],
        sync_seq=r["sync_seq"],
    )


def _get(conn: sqlite3.Connection, key: str) -> SyncRow | None:
    row = conn.execute("SELECT * FROM agent_documents WHERE id=?", (key,)).fetchone()
    return _row(row) if row else None


def _put(conn: sqlite3.Connection, row: SyncRow) -> None:
    conn.execute(
        """INSERT INTO agent_documents
        (id,content_md,version_json,created_at,updated_at,updated_by,received_from_peer,sync_seq)
        VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET
        content_md=excluded.content_md, version_json=excluded.version_json,
        created_at=excluded.created_at, updated_at=excluded.updated_at, updated_by=excluded.updated_by,
        received_from_peer=excluded.received_from_peer, sync_seq=excluded.sync_seq""",
        (
            row.pk,
            row.payload["content_md"],
            row.payload["version_json"],
            row.created_at,
            row.updated_at,
            row.updated_by,
            row.received_from_peer,
            row.sync_seq,
        ),
    )


def _archive(conn: sqlite3.Connection, row: SyncRow, next_seq: Callable[[], int]) -> str | None:
    key = str(sha256_text(str(row.payload["content_md"])))
    if _get(conn, key) is not None:
        return None
    _put(conn, replace(row, pk=key, sync_seq=next_seq(), received_from_peer=None))
    return key


class AgentDocuments(BaseSqliteSyncTableAdapter):
    table_name = TABLE
    apply_order = 61

    def __init__(self, db: Database, settings: LocalChatSettingsStore) -> None:
        self.db = db
        self.settings = settings

    def _read_mirror(self) -> str | None:
        try:
            return self.settings.read_agents_md()
        except InvalidAgentDocumentContent:
            # None suspends both capture and installation. An empty string means deletion.
            logging.getLogger(__name__).warning("本机 AGENTS.md 内容无效。保留原文件等待修复")
            return None

    def _capture(self, conn: sqlite3.Connection) -> tuple[bool, str | None]:
        """Check the file again just before applying a push, even without a preceding pull."""
        text = self._read_mirror()
        if text is None:
            return False, None
        digest = sha256_text(text)
        marker = conn.execute(
            "SELECT value FROM local_meta WHERE key='agents_md.mirror'"
        ).fetchone()
        baseline = marker[0] if marker else sha256_text("")
        if digest == baseline:
            return False, text
        current = _get(conn, ACTIVE)
        changed = current is None or current.payload["content_md"] != text
        if changed:
            if current and sha256_text(str(current.payload["content_md"])) != baseline:
                # External edit during installation or recovery. Retain the other version.
                _archive(conn, current, self.db.next_sync_seq)
            stamp = hlc_next(self.db.clock.now_utc(), current.updated_at if current else None)
            vv = loads_vv(str(current.payload["version_json"])) if current else {}
            version = dumps_vv(vv_inc(vv, self.db.instance_id))
            _put(
                conn,
                SyncRow(
                    table=TABLE,
                    pk=ACTIVE,
                    payload={"content_md": text, "version_json": version},
                    created_at=current.created_at if current else stamp,
                    updated_at=stamp,
                    updated_by=self.db.instance_id,
                    sync_seq=self.db.next_sync_seq(),
                ),
            )
        self._mark(conn, text)
        return changed, text

    @staticmethod
    def _mark(conn: sqlite3.Connection, text: str) -> None:
        conn.execute(
            "INSERT OR REPLACE INTO local_meta(key,value) VALUES('agents_md.mirror',?)",
            (sha256_text(text),),
        )

    def reconcile(self) -> bool:
        with self.db.transaction() as conn:
            changed, disk = self._capture(conn)
            if disk is None:
                return False
            current = _get(conn, ACTIVE)
            if current and disk != current.payload["content_md"]:
                content = str(current.payload["content_md"])
                latest = self._read_mirror()
                if latest is None:
                    return changed
                if latest != disk:
                    return self._capture(conn)[0]
                self.settings.write_document(content)
                self._mark(conn, content)
            return changed

    def before_sync_read(self) -> None:
        self.reconcile()

    def on_sync_applied(self, changed_keys_by_table: Mapping[str, frozenset[str]]) -> bool:
        return ACTIVE in changed_keys_by_table.get(TABLE, ()) and self.reconcile()

    def extract_changes(
        self, conn: sqlite3.Connection, since_seq: int, target_peer_id: InstanceId
    ) -> tuple[SyncRow, ...]:
        return tuple(
            self.iter_changes(
                conn, since_seq=since_seq, upper_seq=2**63 - 1, target_peer_id=target_peer_id
            )
        )

    def iter_changes(
        self,
        conn: sqlite3.Connection,
        *,
        since_seq: int,
        upper_seq: int,
        target_peer_id: InstanceId,
    ) -> Iterator[SyncRow]:
        cursor = conn.execute(
            """SELECT * FROM agent_documents WHERE sync_seq>? AND sync_seq<=?
            AND (received_from_peer IS NULL OR received_from_peer!=?) ORDER BY sync_seq""",
            (
                require_sqlite_non_neg_int(since_seq, "since_seq"),
                require_sqlite_non_neg_int(upper_seq, "upper_seq"),
                require_identifier(target_peer_id, "target_peer_id"),
            ),
        )
        try:
            for row in cursor:
                yield _row(row)
        finally:
            cursor.close()

    def iter_snapshot_rows(self, conn: sqlite3.Connection) -> Iterator[SyncRow]:
        cursor = conn.execute("SELECT * FROM agent_documents ORDER BY id ASC")
        try:
            for row in cursor:
                yield _row(row)
        finally:
            cursor.close()

    def validate_row(self, row: SyncRow) -> None:
        try:
            if (
                row.table != TABLE
                or row.deleted_at
                or set(row.payload) != {"content_md", "version_json"}
            ):
                raise ValueError
            text, raw = row.payload["content_md"], row.payload["version_json"]
            if (
                not isinstance(text, str)
                or not isinstance(raw, str)
                or validate_agents_md(text) != text
            ):
                raise ValueError
            if row.pk not in (ACTIVE, sha256_text(text)):
                raise ValueError
            version = loads_vv(raw)
            if not version.get(row.updated_by) or dumps_vv(version) != raw:
                raise ValueError
        except (ValueError, ValidationError) as exc:
            raise ValidationError("Invalid agent document", code="INVALID_SYNC_ROW") from exc

    def apply_row(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        peer_instance_id: InstanceId,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        self.validate_row(row)
        captured = row.pk == ACTIVE and self._capture(conn)[0]
        local = _get(conn, row.pk)
        winner, changed = merge_lww_row(local, row, peer_instance_id)
        keys: set[str] = {ACTIVE} if captured else set()
        merges = int(captured)
        if local and row.pk == ACTIVE:
            a = loads_vv(str(local.payload["version_json"]))
            b = loads_vv(str(row.payload["version_json"]))
            if (
                not vv_leq(a, b)
                and not vv_leq(b, a)
                and local.payload["content_md"] != row.payload["content_md"]
            ):
                loser = local if winner.payload == row.payload else row
                key = _archive(conn, loser, next_sync_seq)
                if key:
                    keys.add(key)
                    merges += 1
            joined = dumps_vv(vv_merge(a, b))
            if joined != winner.payload["version_json"]:
                winner = replace(
                    winner,
                    payload={**winner.payload, "version_json": joined},
                    received_from_peer=None,
                )
                changed = True
        if changed:
            _put(conn, replace(winner, sync_seq=next_sync_seq()))
            keys.add(row.pk)
            merges += int(winner.received_from_peer is None)
        if not keys:
            return TableApplyOutcome(0, 0)
        return TableApplyOutcome(len(keys), min(len(keys), merges), {TABLE: frozenset(keys)})
