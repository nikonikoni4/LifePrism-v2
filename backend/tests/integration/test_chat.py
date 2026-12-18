from pathlib import Path

import pytest

from lifeprism.contexts.chat.application import DEFAULT_SESSION, recent_pairs
from lifeprism.contexts.chat.infra import SqliteChatHistory
from lifeprism.infra.db import Database
from lifeprism.shared import ConflictError, ValidationError


def test_sessions_isolated_and_durable(tmp_path: Path) -> None:
    path = tmp_path / "test.db"
    a = DEFAULT_SESSION
    with Database(path) as db:
        chat = SqliteChatHistory(db)
        b = chat.create("other")
        first, fresh = chat.begin(a, "a1", "first", "ref", None)
        assert fresh
        assert chat.begin(a, "a1", "first", "ref", None) == (first, False)
        chat.begin(b, "b1", "other", None, None)
        assert chat.get(b, "a1") is None
        with pytest.raises(ValidationError):
            chat.finish(b, "a1", "cancelled")
        with pytest.raises(ConflictError):
            chat.begin(a, "a2", "busy", None, None)
        cancelled = chat.finish(a, "a1", "cancelled")
        assert chat.finish(a, "a1", "completed", answer="late") == cancelled
        retry, _ = chat.begin(a, "a2", "first", "ref", "a1")
        assert first.seq == retry.seq
        assert chat.get(a, "a1") == cancelled
        chat.finish(a, "a2", "completed", answer="a")
        chat.begin(a, "a3", "next", None, None)
        chat.finish(a, "a3", "completed", answer="b")
        assert len(chat.history(a)) == 2
        assert recent_pairs(chat.history(a), 40) == [("next", "b")]
    with Database(path) as db:
        chat = SqliteChatHistory(db)
        assert set(chat.sessions()) == {a, b}
        assert chat.history(b)[0].state == "interrupted"
        assert recent_pairs(chat.history(b), 1000) == []
        assert chat.history(a, limit=1)[0].answer == "b"
        assert chat.history(a, before=chat.history(a)[-1].seq)[0].reference == "ref"
        with pytest.raises(ConflictError):
            chat.begin(a, "a4", "other", None, "b1")
        chat.begin(b, "b2", "other", None, "b1")
        chat.finish(b, "b2", "completed", answer="B")
        assert recent_pairs(chat.history(b), 1000) == [("other", "B")]
        assert recent_pairs(chat.history(a), 1000) == [(first.prompt(), "a"), ("next", "b")]
