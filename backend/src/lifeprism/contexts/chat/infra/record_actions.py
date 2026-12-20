"""Device-local UI references and write receipts. Only pending actions need a payload."""

from __future__ import annotations

import json
from dataclasses import asdict, dataclass, replace

from lifeprism.contexts.chat.application import RecordAction, RecordTarget, Turn
from lifeprism.infra.db import Database
from lifeprism.shared import ConflictError, new_uuid7


@dataclass(frozen=True)
class StoredAction:
    id: str
    name: str
    status: str
    pending: str | None
    result: str | None


class RecordActions:
    def __init__(self, db: Database) -> None:
        self.db = db

    def require_running(self, turn: Turn) -> None:
        with self.db.read() as conn:
            active = conn.execute(
                """SELECT 1 FROM chat_turns t JOIN chat_runs r ON r.id=t.current_run
                WHERE t.seq=? AND r.id=? AND r.state='running' AND r.archived=0""",
                (turn.seq, turn.run_id),
            ).fetchone()
        if not active:
            raise ConflictError("这次回复已结束。无法继续写入")

    def recent_decisions(self, turn: Turn) -> list[tuple[str, str]]:
        """Return local decisions for pending tool calls on this session only."""
        with self.db.read() as conn:
            rows = conn.execute(
                """SELECT a.name,a.result FROM chat_record_actions a
                JOIN chat_runs r ON r.id=a.run_id
                JOIN chat_turns t ON t.seq=a.turn_seq
                WHERE t.session_id=(SELECT session_id FROM chat_turns WHERE seq=?)
                AND r.archived=0 AND a.result IS NOT NULL
                AND json_extract(a.result,'$.action_id') IS NOT NULL
                ORDER BY a.rowid DESC LIMIT 8""",
                (turn.seq,),
            ).fetchall()
        return [(name, result) for name, result in rows]

    def add(
        self,
        turn: Turn,
        name: str,
        status: str,
        targets: list[RecordTarget],
        *,
        fingerprint: str | None = None,
        pending: str | None = None,
        result: str | None = None,
    ) -> str:
        key = new_uuid7()
        with self.db.transaction() as conn:
            conn.execute(
                """INSERT INTO chat_record_actions
                (id,run_id,turn_seq,fingerprint,name,status,targets,pending,result)
                VALUES(?,?,?,?,?,?,?,?,?)""",
                (
                    key,
                    turn.run_id,
                    turn.seq,
                    fingerprint,
                    name,
                    status,
                    json.dumps([asdict(t) for t in targets], ensure_ascii=False),
                    pending,
                    result,
                ),
            )
        return key

    def lookup(
        self, turn: Turn, *, key: str | None = None, fingerprint: str | None = None
    ) -> StoredAction | None:
        with self.db.read() as conn:
            row = conn.execute(
                """SELECT a.id,a.name,a.status,a.pending,a.result
                FROM chat_record_actions a JOIN chat_turns t ON t.seq=a.turn_seq
                JOIN chat_runs r ON r.id=a.run_id
                WHERE t.seq=? AND t.current_run=? AND r.archived=0
                AND (a.id=? OR a.fingerprint=?)""",
                (turn.seq, turn.run_id, key, fingerprint),
            ).fetchone()
        return StoredAction(*row) if row else None

    def resolve(self, key: str, status: str, targets: list[RecordTarget], result: str) -> None:
        with self.db.transaction() as conn:
            n = conn.execute(
                """UPDATE chat_record_actions SET status=?,targets=?,pending=NULL,result=?
                WHERE id=? AND status='pending'""",
                (status, json.dumps([asdict(t) for t in targets], ensure_ascii=False), result, key),
            ).rowcount
            if not n:
                raise ConflictError("该操作已处理")

    def enrich(self, turn: Turn) -> Turn:
        with self.db.read() as conn:
            rows = conn.execute(
                """SELECT a.id,a.name,a.status,a.targets,a.pending
                FROM chat_record_actions a JOIN chat_runs r ON r.id=a.run_id
                WHERE a.turn_seq=? AND r.archived=0 AND (a.run_id=? OR a.fingerprint IS NOT NULL)
                ORDER BY a.rowid""",
                (turn.seq, turn.run_id),
            ).fetchall()
        actions = [
            RecordAction(
                key,
                name,
                status,
                [RecordTarget(**t) for t in json.loads(targets)],
                json.loads(pending)["preview"] if pending else "",
            )
            for key, name, status, targets, pending in rows
        ]
        return replace(turn, actions=actions)
