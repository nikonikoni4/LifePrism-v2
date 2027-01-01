"""Temporary transfers live outside the business database, backups and media store."""

from __future__ import annotations

import sqlite3
from collections.abc import Generator
from contextlib import contextmanager
from pathlib import Path

from lifeprism.contexts.transfer.application.mailbox import (
    LIFETIME,
    Cleanup,
    Envelope,
    Status,
    TransferError,
    validate_pair,
)
from lifeprism.infra.config import Settings, guard_not_real_user_data


class SqliteMailbox:
    @classmethod
    def for_app(cls, settings: Settings, local: str, peer: str) -> SqliteMailbox:
        folder = settings.paths.data_dir / "personal-transfers"
        if folder.resolve().parent != settings.paths.data_dir.resolve() or folder.is_symlink():
            raise TransferError("传输目录无效")
        folder.mkdir(exist_ok=True)
        return cls(folder, local, peer, settings=settings)

    def __init__(
        self, directory: Path, local: str, peer: str, *, settings: Settings | None = None
    ) -> None:
        validate_pair(local, peer)
        self.local = local
        self.peer = peer
        path = directory / f"transfer-{local}-{peer}.sqlite3"
        if path.is_symlink() or path.resolve().parent != directory.resolve():
            raise TransferError("传输文件无效")
        if (
            not settings
            or not settings.allow_real_user_data
            or directory != settings.paths.data_dir / "personal-transfers"
        ):
            path = guard_not_real_user_data(path)
        self._db = sqlite3.connect(path)
        # Configure before the first table. Expiring temporary files must reclaim disk space.
        self._db.execute("PRAGMA auto_vacuum=FULL")
        self._db.execute("PRAGMA secure_delete=ON")
        self._db.executescript("""
            CREATE TABLE IF NOT EXISTS messages (
                id TEXT PRIMARY KEY, sender TEXT NOT NULL, created INTEGER NOT NULL,
                kind TEXT NOT NULL, name TEXT NOT NULL, payload BLOB NOT NULL,
                status TEXT NOT NULL, relayed INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS cleanup (
                id TEXT PRIMARY KEY, created INTEGER NOT NULL
            );
        """)

    def close(self) -> None:
        self._db.close()

    def summaries(self, now: int) -> list[dict[str, object]]:
        rows = self._db.execute(
            """SELECT id,sender,created,kind,name,length(payload),status,
        CASE WHEN kind='text' THEN CAST(payload AS TEXT) ELSE '' END FROM messages
        WHERE created>? ORDER BY created,rowid""",
            (now - LIFETIME,),
        )
        return [
            dict(
                id=k,
                mine=sender == self.local,
                kind=kind,
                name=name,
                text=text,
                size=size,
                status=status,
                createdAt=created,
                expiresAt=created + LIFETIME,
            )
            for k, sender, created, kind, name, size, status, text in rows
        ]

    def outgoing(self, now: int) -> list[str]:
        return [
            row[0]
            for row in self._db.execute(
                """SELECT id FROM messages WHERE
        sender=? AND created>? AND status IN ('pending','sent','failed') ORDER BY created,rowid""",
                (self.local, now - LIFETIME),
            )
        ]

    @contextmanager
    def _write(self) -> Generator[None]:
        try:
            with self._db:
                yield
        except sqlite3.Error as exc:
            raise TransferError("Could not save the transfer locally") from exc

    def add(self, item: Envelope, status: Status) -> None:
        if {item.sender, item.recipient} != {self.local, self.peer}:
            raise TransferError("Unexpected thread")
        key = item.transfer_id
        with self._write():
            inserted = self._db.execute(
                """INSERT INTO messages(id,sender,created,kind,name,payload,status)
                   VALUES(?,?,?,?,?,?,?) ON CONFLICT(id) DO NOTHING""",
                (key, item.sender, item.created_at, item.kind, item.name, item.payload, status),
            )
            if not inserted.rowcount and self.get(key, item.created_at)[0] != item:
                raise TransferError("Conflicting transfer ID")

    def get(self, transfer_id: str, now: int) -> tuple[Envelope, Status]:
        row = self._db.execute(
            """SELECT sender,created,kind,name,payload,status FROM messages
               WHERE id=? AND created>?""",
            (transfer_id, now - LIFETIME),
        ).fetchone()
        if row is None:
            raise TransferError("Message is missing or expired")
        sender, created, kind, name, payload, status = row
        recipient = self.peer if sender == self.local else self.local
        return Envelope(transfer_id, sender, recipient, created, kind, name, payload), status

    def ids(self, now: int, status: Status | None = None) -> list[str]:
        rows = self._db.execute(
            """SELECT id FROM messages WHERE created>? AND (? IS NULL OR status=?)
               ORDER BY created, rowid""",
            (now - LIFETIME, status, status),
        )
        return [row[0] for row in rows]

    def awaiting_receipts(self, now: int) -> list[str]:
        rows = self._db.execute(
            """SELECT id FROM messages WHERE created>? AND sender=? AND relayed=1
               AND status!='delivered'""",
            (now - LIFETIME, self.local),
        )
        return [row[0] for row in rows]

    def mark(self, transfer_id: str, status: Status, *, via_relay: bool = False) -> None:
        with self._write():
            self._db.execute(
                """UPDATE messages SET status=?, relayed=max(relayed,?)
                   WHERE id=? AND sender=? AND status!='delivered'""",
                (status, via_relay, transfer_id, self.local),
            )

    def expire(self, now: int) -> None:
        cutoff = now - LIFETIME
        with self._write():
            self._db.execute(
                """INSERT OR IGNORE INTO cleanup SELECT id,created FROM messages
                   WHERE sender=? AND relayed=1 AND created<=?""",
                (self.local, cutoff),
            )
            self._db.execute("DELETE FROM messages WHERE created<=?", (cutoff,))

    def pending_cleanup(self) -> list[Cleanup]:
        return [
            Cleanup(key, self.local, self.peer, created)
            for key, created in self._db.execute("SELECT id,created FROM cleanup")
        ]

    def cleaned(self, item: Cleanup) -> None:
        if (item.sender, item.recipient) != (self.local, self.peer):
            raise TransferError("Unexpected cleanup thread")
        with self._write():
            self._db.execute(
                "DELETE FROM cleanup WHERE id=? AND created=?", (item.transfer_id, item.created_at)
            )
