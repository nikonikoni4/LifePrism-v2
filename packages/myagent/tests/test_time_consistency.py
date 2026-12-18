"""myagent 时间处理与 UTC 一致性回归测试。"""

import asyncio
import datetime
import json
import re

import pytest

from myagent.agent.core.provider import StreamChunk
from myagent.agent.core.session.persistence import SessionPresist
from myagent.agent.core.session.store import SessionStore
from myagent.agent.core.session.types import (
    AssistantChunkData,
    SessionMetaData,
    SessionRecordData,
)
from myagent.utils.time import now

_CANONICAL_UTC_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z$")


def test_utils_now_returns_canonical_utc_z() -> None:
    ts = now()
    assert _CANONICAL_UTC_RE.match(ts), f"Expected 27-char canonical UTC Z, got {ts!r}"
    dt = datetime.datetime.fromisoformat(ts)
    assert dt.tzinfo == datetime.UTC


@pytest.mark.asyncio
async def test_meta_inplace_update_succeeds_even_when_initial_microsecond_is_zero(
    tmp_path,
) -> None:
    """首次落盘时间恰好整秒（microsecond == 0）时，二次写入仍必须能原位刷新 updated_at。"""
    path = tmp_path / "whole_sec.jsonl"
    whole_sec = datetime.datetime(2026, 6, 1, 12, 0, 0, 0, tzinfo=datetime.UTC)
    meta = SessionMetaData(cwd=".", created_at=whole_sec, updated_at=whole_sec)
    comp = SessionPresist(path, meta)
    try:
        comp.cache_data(
            SessionRecordData(
                type="assistant/chunk",
                seq=1,
                data=AssistantChunkData(StreamChunk(content="a")),
                timestamp=whole_sec,
            )
        )
        comp.presist()

        first_meta = json.loads(path.read_text(encoding="utf-8").splitlines()[0])
        assert _CANONICAL_UTC_RE.match(first_meta["created_at"])
        assert _CANONICAL_UTC_RE.match(first_meta["updated_at"])

        later = datetime.datetime(2026, 6, 1, 12, 0, 1, 123456, tzinfo=datetime.UTC)
        comp.cache_data(
            SessionRecordData(
                type="assistant/chunk",
                seq=2,
                data=AssistantChunkData(StreamChunk(content="b")),
                timestamp=later,
            )
        )
        comp.presist()

        refreshed_meta = json.loads(path.read_text(encoding="utf-8").splitlines()[0])
        assert _CANONICAL_UTC_RE.match(refreshed_meta["updated_at"])
        assert refreshed_meta["updated_at"] > first_meta["updated_at"]
    finally:
        comp._presist_loop.cancel()
        await asyncio.gather(comp._presist_loop, return_exceptions=True)


@pytest.mark.asyncio
async def test_merge_chunks_dt_are_non_negative_ints(tmp_path) -> None:
    """TextChunkData.dt 应为非负整数毫秒，时钟回拨也不得产生负间隔。"""
    comp = SessionPresist(tmp_path / "chunks.jsonl", SessionMetaData(cwd="."))
    try:
        t0 = datetime.datetime(2026, 6, 1, 12, 0, 1, 500000, tzinfo=datetime.UTC)
        t1 = datetime.datetime(2026, 6, 1, 12, 0, 1, 505400, tzinfo=datetime.UTC)
        t2 = datetime.datetime(2026, 6, 1, 12, 0, 1, 490000, tzinfo=datetime.UTC)  # 时钟回拨

        records = [
            SessionRecordData(
                type="assistant/chunk",
                seq=1,
                timestamp=t0,
                data=AssistantChunkData(StreamChunk(content="a")),
            ),
            SessionRecordData(
                type="assistant/chunk",
                seq=2,
                timestamp=t1,
                data=AssistantChunkData(StreamChunk(content="b")),
            ),
            SessionRecordData(
                type="assistant/chunk",
                seq=3,
                timestamp=t2,
                data=AssistantChunkData(StreamChunk(content="c")),
            ),
        ]
        merged = comp._merge_chunks(records)
        assert len(merged) == 1
        dts = merged[0].data.dt
        assert all(type(v) is int and v >= 0 for v in dts), (
            f"Expected non-negative ints, got {dts!r}"
        )
        assert dts == [0, 5, 0]
    finally:
        comp._presist_loop.cancel()
        await asyncio.gather(comp._presist_loop, return_exceptions=True)


def test_session_store_load_normalizes_offset_and_rejects_naive(tmp_path) -> None:
    session_dir = tmp_path / "sessions"
    session_dir.mkdir()
    store = SessionStore(session_dir, flat=True)

    # 1. Offset timestamp (+08:00) normalizes to UTC
    offset_meta = {
        "type": "meta_data",
        "format_version": 1,
        "session_id": "offset",
        "cwd": "",
        "name": "offset",
        "created_at": "2026-06-01T20:00:00+08:00",
        "updated_at": "2026-06-01T20:05:00+08:00",
        "parent_session_id": None,
        "extra": {},
    }
    (session_dir / "offset.jsonl").write_text(
        json.dumps(offset_meta, ensure_ascii=False) + "\n", encoding="utf-8"
    )
    loaded = store.load("offset", tmp_path / "proj")
    assert loaded is not None
    assert loaded.meta_data.created_at == datetime.datetime(
        2026, 6, 1, 12, 0, 0, tzinfo=datetime.UTC
    )
    assert loaded.meta_data.created_at.tzinfo == datetime.UTC
    assert loaded.meta_data.updated_at == datetime.datetime(
        2026, 6, 1, 12, 5, 0, tzinfo=datetime.UTC
    )

    # 2. Naive timestamp without timezone offset must raise ValueError
    naive_meta = {**offset_meta, "session_id": "naive", "created_at": "2026-06-01T20:00:00"}
    (session_dir / "naive.jsonl").write_text(
        json.dumps(naive_meta, ensure_ascii=False) + "\n", encoding="utf-8"
    )
    with pytest.raises(ValueError, match="timezone"):
        store.load("naive", tmp_path / "proj")
