"""Read the portable JSONL envelope. Never serialize chat rows back into a session."""

from __future__ import annotations

import json
import re
import sqlite3
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, cast

from lifeprism.contexts.chat.application import DEFAULT_SESSION
from lifeprism.contexts.chat.infra.sync_adapter import check_id
from lifeprism.shared.time import parse_utc_us

_EVENTS = frozenset(
    {
        "turn/start",
        "step/start",
        "request/header",
        "user/message",
        "assistant/message",
        "text-chunk",
        "tool/call",
        "tool/result",
        "step/end",
        "turn/end",
        "llm/retry",
        "agent/grant",
        "agent/error-handle",
        "compaction/start",
        "compaction/summary",
        "compaction/end",
    }
)


@dataclass(frozen=True)
class Run:
    run_id: str
    retry_of: str | None
    created_at: str
    question: str
    reference: str | None
    state: str
    answer: str
    error: str
    incoming: int | None
    outgoing: int | None
    image_ids: tuple[str, ...] = ()
    image_scope: str = ""


@dataclass
class Projection:
    sid: str
    trace_id: str
    name: str
    runs: list[Run] = field(default_factory=list[Run])


def _require(valid: bool) -> None:
    if not valid:
        raise ValueError("Invalid or incomplete session file")


def _tokens(value: Any) -> int | None:
    if value is None:
        return None
    if type(value) is not int or not 0 <= value < 2**63:
        raise ValueError("Invalid usage")
    return value


def read_projection(path: Path) -> Projection:
    with path.open("rb") as stream:
        meta = json.loads(stream.readline())
        _require(meta["type"] == "meta_data" and meta["format_version"] == 1)
        extension = meta.get("extra", {}).get("lifeprism", {})
        _require(extension.get("version", 1) == 1)
        sid = extension.get("session_id", DEFAULT_SESSION)
        if sid != DEFAULT_SESSION:
            check_id(sid)
        _require(isinstance(meta["name"], str))
        result = Projection(sid, check_id(meta["session_id"]), meta["name"])
        expected = 1
        ids: set[str] = set()
        start: dict[str, Any] | None = None
        prompt = answer = ""
        for raw in stream:
            _require(raw.endswith(b"\n"))
            row = json.loads(raw)
            kind = row["type"]
            data = row["data"]
            _require(kind in _EVENTS and row["seq"] == expected)
            parse_utc_us(row["timestamp"])
            width = 1
            if kind == "text-chunk":
                seqs = row["source_event_seqs"]
                width = len(seqs)
                _require(
                    width > 0
                    and len(data["dt"]) == width
                    and all(seq == expected + i for i, seq in enumerate(seqs))
                )
            else:
                check_id(row["uuid"])
            expected += width
            if kind.startswith("compaction/"):
                _require(start is None)
                continue
            _require(row["turn"] == len(result.runs) + 1)
            if kind == "turn/start":
                _require(start is None)
                start = row
                prompt = answer = ""
                continue
            if start is None:
                raise ValueError("Event outside turn")
            if kind == "user/message":
                prompt = data["message"]["content"]
                _require(isinstance(prompt, str))
            elif kind == "assistant/message":
                answer = data["message"]["content"] or ""
                _require(isinstance(answer, str))
            elif kind == "turn/end":
                before = start["data"].get("extra", {}).get("lifeprism", {})
                after = data.get("extra", {}).get("lifeprism", {})
                run_id = before.get("run_id", start["uuid"])
                _require(bool(re.fullmatch(r"[a-zA-Z0-9_-]{1,64}", run_id)) and run_id not in ids)
                ids.add(run_id)
                question = before.get("question", prompt)
                ref = before.get("reference")
                images = cast(list[str], before.get("image_ids", []))
                scope = before.get("image_scope", "")
                _require(type(images) is list and len(images) <= 4)
                _require(all(check_id(i) == i for i in images))
                _require(len(set(images)) == len(images))
                _require(
                    isinstance(scope, str)
                    and (bool(re.fullmatch("[a-f0-9]{64}", scope)) if images else not scope)
                )
                stamp = before.get("created_at", start["timestamp"])
                parse_utc_us(stamp)
                _require(isinstance(question, str) and (ref is None or isinstance(ref, str)))
                retry = before.get("retry_of")
                if retry is not None:
                    _require(bool(result.runs))
                    prev = result.runs[-1]
                    _require(
                        prev.run_id == retry
                        and prev.state != "completed"
                        and (prev.question, prev.reference) == (question, ref)
                        and (prev.image_ids, prev.image_scope) == (tuple(images), scope)
                    )
                reason = data["reason_type"]
                states = {"success": "completed", "error": "failed", "interrupted": "interrupted"}
                state = after.get("state", states[reason])
                _require(
                    state == states[reason]
                    or (reason == "interrupted" and state in {"cancelled", "failed"})
                )
                if state == "completed":
                    _require(bool(answer.strip()))
                error = after.get("error", "")
                _require(isinstance(error, str))
                result.runs.append(
                    Run(
                        run_id,
                        retry,
                        stamp,
                        question,
                        ref,
                        state,
                        answer if state == "completed" else "",
                        error,
                        _tokens(after.get("input_tokens")),
                        _tokens(after.get("output_tokens")),
                        tuple(images),
                        scope,
                    )
                )
                start = None
        _require(start is None and bool(result.runs))
        return result


def rebuild(conn: sqlite3.Connection, p: Projection, digest: str) -> None:
    """Keep common run IDs and their device-local diagnostics intact."""
    conn.execute(
        """INSERT INTO chat_sessions(id,name,trace_id,installed_sha,generation)
        VALUES(?,?,?,?,1) ON CONFLICT(id) DO UPDATE SET
        name=excluded.name,trace_id=excluded.trace_id,installed_sha=excluded.installed_sha,
        generation=chat_sessions.generation+1""",
        (p.sid, p.name, p.trace_id, digest),
    )
    old = {
        r["id"]: r["turn_seq"]
        for r in conn.execute(
            """SELECT r.id,r.turn_seq FROM chat_runs r
        JOIN chat_turns t ON t.seq=r.turn_seq WHERE t.session_id=? AND (r.trace_turn IS NOT NULL OR r.archived=1)""",
            (p.sid,),
        )
    }
    seq = None
    for num, run in enumerate(p.runs, 1):
        if run.retry_of is None:
            seq = old.get(run.run_id)
            if seq is None:
                seq = conn.execute(
                    """INSERT INTO chat_turns(session_id,created_at,question,reference,current_run)
                  VALUES (?,?,?,?,?) RETURNING seq""",
                    (p.sid, run.created_at, run.question, run.reference, run.run_id),
                ).fetchone()[0]
            else:
                conn.execute(
                    "UPDATE chat_turns SET created_at=?,question=?,reference=? WHERE seq=?",
                    (run.created_at, run.question, run.reference, seq),
                )
        conn.execute(
            "UPDATE chat_turns SET current_run=?,image_ids=?,image_scope=? WHERE seq=?",
            (run.run_id, ",".join(run.image_ids), run.image_scope, seq),
        )
        if run.run_id in old:
            del old[run.run_id]
        elif conn.execute("SELECT 1 FROM chat_runs WHERE id=?", (run.run_id,)).fetchone():
            raise ValueError("Cross-session run collision")
        conn.execute(
            """INSERT INTO chat_runs(id,turn_seq,state,retry_of,answer,error,input_tokens,output_tokens,trace_turn)
           VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET
           turn_seq=excluded.turn_seq,state=excluded.state,retry_of=excluded.retry_of,
           answer=excluded.answer,error=excluded.error,input_tokens=excluded.input_tokens,
           output_tokens=excluded.output_tokens,trace_turn=excluded.trace_turn,archived=0""",
            (
                run.run_id,
                seq,
                run.state,
                run.retry_of,
                run.answer,
                run.error,
                run.incoming,
                run.outgoing,
                num,
            ),
        )
    # Local diagnostics reference the execution by foreign key. Detach them
    # from the live branch without leaving a second copy of the losing text.
    conn.executemany(
        """UPDATE chat_runs SET archived=1,trace_turn=NULL,answer='',error=''
        WHERE id=? AND EXISTS (SELECT 1 FROM chat_diagnostics WHERE run_id=chat_runs.id)""",
        [(rid,) for rid in old],
    )
    conn.executemany("DELETE FROM chat_runs WHERE id=? AND archived=0", [(rid,) for rid in old])
    conn.execute(
        """UPDATE chat_turns SET question='',reference=NULL
        WHERE session_id=? AND NOT EXISTS
        (SELECT 1 FROM chat_runs WHERE turn_seq=chat_turns.seq AND archived=0)""",
        (p.sid,),
    )
    conn.execute(
        """DELETE FROM chat_turns WHERE session_id=? AND NOT EXISTS
        (SELECT 1 FROM chat_runs WHERE turn_seq=chat_turns.seq)""",
        (p.sid,),
    )
