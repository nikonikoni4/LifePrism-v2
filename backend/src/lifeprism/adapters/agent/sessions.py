"""Bind an application conversation to a private, native myagent event log."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any, cast
from uuid import UUID

from myagent.agent.core.provider import Message
from myagent.agent.core.session import (
    AssistantMessageData,
    Session,
    SessionMetaData,
    UserMessageData,
)
from myagent.agent.core.session.store import SessionStore
from myagent.agent.core.session.types import TurnEndData, TurnStartData

from lifeprism.contexts.chat.application import ChatHistory, Turn, user_prompt
from lifeprism.shared.time import parse_utc_us


class SessionError(Exception):
    """An existing trace must never be silently replaced."""


def check_trace(folder: Path, trace_id: str) -> None:
    if str(UUID(trace_id)) != trace_id:
        raise SessionError
    path = folder / f"{trace_id}.jsonl"
    for part in (folder.parent, folder, path):
        if part.is_symlink() or part.is_junction():
            raise SessionError
    if not path.is_file() or path.stat().st_nlink != 1:
        raise SessionError
    try:
        with path.open("rb") as stream:
            raw: object = json.loads(stream.readline())
            if not isinstance(raw, dict):
                raise SessionError
            meta = cast(dict[str, object], raw)
            if meta.get("type") != "meta_data" or meta.get("session_id") != trace_id:
                raise SessionError
            stream.seek(-1, 2)
            if stream.read() != b"\n":
                raise SessionError
    except (OSError, ValueError) as exc:
        raise SessionError from exc


def start_extra(turn: Turn, retry_of: str | None) -> dict[str, object]:
    return {
        "lifeprism": {
            "run_id": turn.run_id,
            "retry_of": retry_of,
            "created_at": turn.created_at,
            "question": turn.question,
            "reference": turn.reference,
            **(
                {"image_ids": turn.image_ids, "image_scope": turn.image_scope}
                if turn.image_ids
                else {}
            ),
        }
    }


def _import(session: Session, turns: list[Turn]) -> list[str]:
    imported: list[str] = []
    append = cast(Any, session).append
    for old in turns:
        if old.state != "completed":
            continue
        imported.append(old.run_id)
        start = len(session.record_list)
        append("turn/start", TurnStartData(start_extra(old, None)))
        append("user/message", UserMessageData(Message("user", old.prompt())), surface_op="append")
        append(
            "assistant/message",
            AssistantMessageData(Message("assistant", old.answer)),
            surface_op="append",
            source_event_seqs=[],
        )
        append("turn/end", TurnEndData("success", "imported", ""))
        for record in session.record_list[start:]:
            record.timestamp = parse_utc_us(old.created_at)
    session.meta_data.extra["imported_turns"] = len(imported)
    return imported


def _restore_legacy_references(session: Session) -> None:
    """Old iOS wrote the reference only in turn/start. Fix the in-memory view, never the log."""
    pending: tuple[int, str, str] | None = None
    for row in session.record_list:
        if isinstance(row.data, TurnStartData) and row.turn is not None:
            pending = None
            meta = cast(Any, row.data).extra.get("lifeprism")
            if not isinstance(meta, dict):
                continue
            fields = cast(dict[str, object], meta)
            question, reference = fields.get("question"), fields.get("reference")
            if isinstance(question, str) and isinstance(reference, str) and reference:
                pending = (row.turn, question, reference)
        elif pending and isinstance(row.data, UserMessageData):
            turn, question, reference = pending
            if row.turn == turn and cast(Any, row.data.message).content == question:
                row.data.message.content = user_prompt(question, reference)
            pending = None


def open_session(history: ChatHistory, sid: str, before: int) -> tuple[Session, list[str] | None]:
    trace_dir = history.trace_dir
    if trace_dir is None:
        session = Session(SessionMetaData(cwd="."))
        session.hide_failed_turns = True
        _import(session, history.history(sid, before=before, limit=2**31 - 1))
        return session, None

    folder = Path(trace_dir)
    root = folder.parent.parent
    store = SessionStore(folder, flat=True)
    trace_id = history.trace_id(sid)
    if trace_id:
        check_trace(folder, trace_id)
        session = store.load(trace_id, root)
        if (
            session is None
            or session.meta_data.session_id != trace_id
            or any(record.seq != seq for seq, record in enumerate(session.record_list, 1))
        ):
            raise SessionError
        session.meta_data.cwd = "."
        session.hide_failed_turns = True
        _restore_legacy_references(session)
        if session.record_list and session.record_list[-1].type != "turn/end":
            # A previous process exited while producing this turn.
            cast(Any, session).append("turn/end", TurnEndData("interrupted", "process stopped", ""))
        return session, None

    for part in (folder.parent, folder):
        if part.is_symlink() or part.is_junction():
            raise SessionError
        part.mkdir(exist_ok=True)
    session = store.create(history.sessions()[sid], root)
    # A synced log must not disclose or depend on a device-specific data path.
    session.meta_data.cwd = "."
    session.meta_data.extra["lifeprism"] = {"session_id": sid, "version": 1}
    session.hide_failed_turns = True
    imported = _import(session, history.history(sid, before=before, limit=2**31 - 1))
    return session, imported


def reserve_trace(folder: Path, session: Session) -> None:
    # Only reserve the file once the cancellable background load has finished.
    with (folder / f"{session.meta_data.session_id}.jsonl").open(
        "x", encoding="utf-8", newline="\n"
    ) as stream:
        stream.write(
            json.dumps(cast(Any, session.meta_data).meta_data(), ensure_ascii=False) + "\n"
        )


def flush(session: Session) -> None:
    if session.presistence is not None:
        try:
            session.presistence.presist()
        except Exception as exc:
            raise SessionError from exc
