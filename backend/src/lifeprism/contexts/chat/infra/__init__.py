from __future__ import annotations

import sqlite3

from lifeprism.contexts.chat.application import DEFAULT_SESSION, State, Turn
from lifeprism.contexts.chat.infra.settings import LocalChatSettingsStore
from lifeprism.infra.db import Database
from lifeprism.shared import ConflictError, ValidationError, format_utc_us, new_uuid7

__all__ = ["LocalChatSettingsStore", "SqliteChatHistory"]

_SELECT = """SELECT t.seq, r.id, t.created_at, t.question, t.reference, r.state, r.answer, r.error
             FROM chat_turns t JOIN chat_runs r ON r.turn_seq=t.seq WHERE t.session_id=?"""


def _find(conn: sqlite3.Connection, sid: str, run: str) -> Turn | None:
    row = conn.execute(_SELECT + " AND r.id=?", (sid, run)).fetchone()
    return Turn(*row) if row else None


class SqliteChatHistory:
    def __init__(self, db: Database):
        self.db = db
        # Constructed once, after the application has acquired the data directory lock.
        with db.transaction() as conn:
            conn.execute("UPDATE chat_runs SET state='interrupted' WHERE state='running'")

    def create(self, name: str) -> str:
        sid = new_uuid7()
        with self.db.transaction() as conn:
            conn.execute("INSERT INTO chat_sessions VALUES (?,?)", (sid, name))
        return sid

    def sessions(self) -> dict[str, str]:
        with self.db.read() as conn:
            return {row[0]: row[1] for row in conn.execute("SELECT id,name FROM chat_sessions")}

    def history(self, sid: str, *, before: int | None = None, limit: int = 30) -> list[Turn]:
        with self.db.read() as conn:
            rows = conn.execute(
                _SELECT
                + """ AND r.id=t.current_run AND t.seq < ?
                ORDER BY t.seq DESC LIMIT ?""",
                (sid, before if before is not None else 2**63 - 1, limit),
            )
            return [Turn(*row) for row in rows][::-1]

    def get(self, sid: str, run_id: str) -> Turn | None:
        with self.db.read() as conn:
            return _find(conn, sid, run_id)

    def begin(
        self, sid: str, run_id: str, question: str, reference: str | None, retry_of: str | None
    ) -> tuple[Turn, bool]:
        with self.db.transaction() as conn:
            if sid == DEFAULT_SESSION:
                conn.execute("INSERT OR IGNORE INTO chat_sessions VALUES (?,?)", (sid, "默认会话"))
            elif not conn.execute("SELECT 1 FROM chat_sessions WHERE id=?", (sid,)).fetchone():
                raise ValidationError("会话不存在")
            existing = conn.execute(
                "SELECT retry_of FROM chat_runs WHERE id=?", (run_id,)
            ).fetchone()
            if existing:
                previous = _find(conn, sid, run_id)
                if (
                    previous is None
                    or previous.question != question
                    or previous.reference != reference
                    or existing[0] != retry_of
                ):
                    raise ConflictError("发送标识已被使用")
                return previous, False
            last = conn.execute(
                _SELECT + " AND r.id=t.current_run ORDER BY t.seq DESC LIMIT 1", (sid,)
            ).fetchone()
            latest = Turn(*last) if last else None
            if latest and latest.state == "running":
                raise ConflictError("请等待当前回复完成")
            if retry_of is not None:
                if (
                    not latest
                    or latest.run_id != retry_of
                    or latest.state == "completed"
                    or latest.question != question
                    or latest.reference != reference
                ):
                    raise ConflictError("只能重试最后一条未完成的消息")
                seq = latest.seq
                conn.execute("UPDATE chat_turns SET current_run=? WHERE seq=?", (run_id, seq))
            else:
                stamp = format_utc_us(self.db.clock.now_utc())
                seq = conn.execute(
                    """INSERT INTO chat_turns(session_id,created_at,question,reference,current_run)
                    VALUES (?,?,?,?,?) RETURNING seq""",
                    (sid, stamp, question, reference, run_id),
                ).fetchone()[0]
            conn.execute(
                "INSERT INTO chat_runs(id,turn_seq,state,retry_of) VALUES (?,?,'running',?)",
                (run_id, seq, retry_of),
            )
            turn = _find(conn, sid, run_id)
            if not turn:
                raise RuntimeError("Missing inserted turn")
            return turn, True

    def finish(
        self,
        sid: str,
        run_id: str,
        state: State,
        *,
        answer: str = "",
        error: str = "",
        input_tokens: int | None = None,
        output_tokens: int | None = None,
    ) -> Turn:
        if state == "running" or (state == "completed") != bool(answer.strip()):
            raise ValidationError("回复状态无效")
        with self.db.transaction() as conn:
            turn = _find(conn, sid, run_id)
            if turn is None:
                raise ValidationError("找不到这条消息")
            if turn.state != "running":
                return turn
            conn.execute(
                "UPDATE chat_runs SET state=?,answer=?,error=?,input_tokens=?,output_tokens=? WHERE id=?",
                (state, answer, error, input_tokens, output_tokens, run_id),
            )
            return Turn(
                turn.seq,
                run_id,
                turn.created_at,
                turn.question,
                turn.reference,
                state,
                answer,
                error,
            )
