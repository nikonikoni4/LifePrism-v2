from __future__ import annotations

import logging
import sqlite3
from pathlib import Path

from lifeprism.contexts.chat.application import DEFAULT_SESSION, State, Turn
from lifeprism.contexts.chat.infra.session_files import SessionFiles
from lifeprism.contexts.chat.infra.settings import LocalChatSettingsStore
from lifeprism.infra.db import Database
from lifeprism.shared import ConflictError, ValidationError, format_utc_us, new_uuid7

__all__ = ["LocalChatSettingsStore", "SqliteChatHistory"]

_SELECT = """SELECT t.seq, r.id, t.created_at, t.question, t.reference, r.state, r.answer, r.error,
             t.image_ids, t.image_scope
             FROM chat_turns t JOIN chat_runs r ON r.turn_seq=t.seq WHERE t.session_id=? AND r.archived=0"""


def _turn(row: sqlite3.Row) -> Turn:
    return Turn(*row[:8], image_ids=row[8].split(",") if row[8] else [], image_scope=row[9])


def _find(conn: sqlite3.Connection, sid: str, run: str) -> Turn | None:
    row = conn.execute(_SELECT + " AND r.id=?", (sid, run)).fetchone()
    return _turn(row) if row else None


class SqliteChatHistory:
    def __init__(self, db: Database, files: SessionFiles | None = None):
        self.db = db
        self.files = files
        # Constructed once, after the application has acquired the data directory lock.
        with db.transaction() as conn:
            conn.execute("UPDATE chat_runs SET state='interrupted' WHERE state='running'")
        if files:
            files.recover()

    def trace_generation(self, sid: str) -> int:
        with self.db.read() as conn:
            row = conn.execute("SELECT generation FROM chat_sessions WHERE id=?", (sid,)).fetchone()
            return int(row[0]) if row else 0

    @property
    def trace_dir(self) -> str | None:
        if self.db.db_path == ":memory:":
            return None
        return str(Path(self.db.db_path).parent / "session" / "chat")

    def trace_id(self, sid: str) -> str | None:
        with self.db.read() as conn:
            row = conn.execute("SELECT trace_id FROM chat_sessions WHERE id=?", (sid,)).fetchone()
            return row[0] if row else None

    def bind_trace(self, sid: str, trace_id: str, imported: list[str]) -> None:
        with self.db.transaction() as conn:
            if (
                conn.execute(
                    "UPDATE chat_sessions SET trace_id=? WHERE id=? AND trace_id IS NULL",
                    (trace_id, sid),
                ).rowcount
                != 1
            ):
                raise ConflictError("会话已关联执行记录")
            conn.executemany("UPDATE chat_runs SET trace_turn=? WHERE id=?", enumerate(imported, 1))

    def index_turn(self, run_id: str, number: int) -> None:
        with self.db.transaction() as conn:
            conn.execute("UPDATE chat_runs SET trace_turn=? WHERE id=?", (number, run_id))

    def create(self, name: str) -> str:
        sid = new_uuid7()
        with self.db.transaction() as conn:
            conn.execute("INSERT INTO chat_sessions(id,name) VALUES (?,?)", (sid, name))
        return sid

    def synced_sessions(self) -> dict[str, str]:
        """Only surface conversations with a locally installed portable snapshot."""
        with self.db.read() as conn:
            return {
                row[0]: row[1]
                for row in conn.execute(
                    """SELECT s.id,s.name FROM chat_sessions s JOIN chat_session_files f ON f.id=s.id
                   WHERE f.deleted_at IS NULL AND s.installed_sha IS NOT NULL
                   ORDER BY (SELECT MAX(created_at) FROM chat_turns WHERE session_id=s.id) DESC"""
                )
            }

    def sessions(self) -> dict[str, str]:
        with self.db.read() as conn:
            return {row[0]: row[1] for row in conn.execute("SELECT id,name FROM chat_sessions")}

    def history(self, sid: str, *, before: int | None = None, limit: int = 30) -> list[Turn]:
        return self.history_page(sid, before=before, limit=limit)[1]

    def history_page(self, sid: str, *, before: int | None, limit: int) -> tuple[int, list[Turn]]:
        with self.db.read() as conn:
            version = conn.execute(
                "SELECT generation FROM chat_sessions WHERE id=?", (sid,)
            ).fetchone()
            rows = conn.execute(
                _SELECT
                + """ AND r.id=t.current_run AND t.seq < ?
                ORDER BY t.seq DESC LIMIT ?""",
                (sid, before if before is not None else 2**63 - 1, limit),
            )
            return int(version[0]) if version else 0, [_turn(row) for row in rows][::-1]

    def get(self, sid: str, run_id: str) -> Turn | None:
        with self.db.read() as conn:
            return _find(conn, sid, run_id)

    def begin(
        self,
        sid: str,
        run_id: str,
        question: str,
        reference: str | None,
        retry_of: str | None,
        *,
        image_ids: tuple[str, ...] = (),
        image_scope: str = "",
    ) -> tuple[Turn, bool]:
        with self.db.transaction() as conn:
            if sid == DEFAULT_SESSION:
                conn.execute(
                    "INSERT OR IGNORE INTO chat_sessions(id,name) VALUES (?,?)", (sid, "默认会话")
                )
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
                    or (retry_of is None and tuple(previous.image_ids) != image_ids)
                ):
                    raise ConflictError("发送标识已被使用")
                return previous, False
            last = conn.execute(
                _SELECT + " AND r.id=t.current_run ORDER BY t.seq DESC LIMIT 1", (sid,)
            ).fetchone()
            latest = _turn(last) if last else None
            if latest and latest.state == "running":
                raise ConflictError("请等待当前回复完成")
            if retry_of is not None:
                if (
                    not latest
                    or latest.run_id != retry_of
                    or latest.state == "completed"
                    or latest.question != question
                    or latest.reference != reference
                    or image_ids
                ):
                    raise ConflictError("只能重试最后一条未完成的消息")
                seq = latest.seq
                conn.execute("UPDATE chat_turns SET current_run=? WHERE seq=?", (run_id, seq))
            else:
                stamp = format_utc_us(self.db.clock.now_utc())
                seq = conn.execute(
                    """INSERT INTO chat_turns(session_id,created_at,question,reference,current_run,image_ids,image_scope)
                    VALUES (?,?,?,?,?,?,?) RETURNING seq""",
                    (sid, stamp, question, reference, run_id, ",".join(image_ids), image_scope),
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
            if self.files:
                trace = conn.execute(
                    """SELECT s.trace_id FROM chat_sessions s
                    JOIN chat_turns t ON t.session_id=s.id JOIN chat_runs r ON r.turn_seq=t.seq
                    WHERE r.id=? AND r.trace_turn IS NOT NULL""",
                    (run_id,),
                ).fetchone()
                if trace:
                    try:
                        self.files.publish(conn, sid, trace[0])
                    except (OSError, ValidationError):
                        logging.getLogger(__name__).warning("Session snapshot pending recovery")
            return Turn(
                turn.seq,
                run_id,
                turn.created_at,
                turn.question,
                turn.reference,
                state,
                answer,
                error,
                image_ids=turn.image_ids,
                image_scope=turn.image_scope,
            )
