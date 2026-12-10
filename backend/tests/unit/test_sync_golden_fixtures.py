from __future__ import annotations

import json
from pathlib import Path
from typing import Any, cast

from lifeprism.contexts.diary.domain import DiaryEntry, diary_conflict_extra_rank, merge_diary
from lifeprism.contexts.diary.infra import DiarySyncAdapter
from lifeprism.shared import (
    InstanceId,
    LocalDate,
    SyncRow,
    SyncScalar,
    UtcTimestamp,
    lww_rank,
    merge_lww_row,
)

_FIXTURE_PATH = (
    Path(__file__).resolve().parents[3] / "contracts" / "fixtures" / "sync_canonical_v1.json"
)


def _row_from_fixture(raw: dict[str, Any]) -> SyncRow:
    payload = cast(dict[str, SyncScalar], raw["payload"])
    deleted = raw["deleted_at"]
    return SyncRow(
        table=str(raw["table"]),
        pk=str(raw["pk"]),
        payload=payload,
        created_at=UtcTimestamp(str(raw["created_at"])),
        updated_at=UtcTimestamp(str(raw["updated_at"])),
        updated_by=InstanceId(str(raw["updated_by"])),
        deleted_at=UtcTimestamp(str(deleted)) if deleted is not None else None,
    )


def _diary_from_fixture(raw: dict[str, Any]) -> DiaryEntry:
    deleted = raw["deleted_at"]
    return DiaryEntry(
        date=LocalDate(str(raw["date"])),
        content_md=str(raw["content_md"]),
        content_hash=str(raw["content_hash"]),
        word_count=int(raw["word_count"]),
        dot_actor=str(raw["dot_actor"]),
        dot_seq=int(raw["dot_seq"]),
        vv={str(k): int(v) for k, v in cast(dict[str, int], raw["vv"]).items()},
        created_at=UtcTimestamp(str(raw["created_at"])),
        updated_at=UtcTimestamp(str(raw["updated_at"])),
        updated_by=InstanceId(str(raw["updated_by"])),
        deleted_at=UtcTimestamp(str(deleted)) if deleted is not None else None,
    )


def test_cross_language_sync_golden_fixtures_match_byte_for_byte() -> None:
    """Lock Python <-> Swift RFC 8785 wire & merge semantics against sync_canonical_v1.json."""
    assert _FIXTURE_PATH.is_file(), f"Missing golden fixture: {_FIXTURE_PATH}"
    data = cast(dict[str, Any], json.loads(_FIXTURE_PATH.read_text(encoding="utf-8")))
    assert data["protocol_version"] == 1

    # 1. RFC 8785 (JCS) Canonical JSON + SHA-256 vectors
    seen_hashes: dict[str, str] = {}
    for case in cast(list[dict[str, Any]], data["canonical_row_cases"]):
        row = _row_from_fixture(cast(dict[str, Any], case["row"]))
        assert row.canonical_json() == case["expected_canonical_json"], case["name"]
        assert str(row.canonical_hash()) == case["expected_canonical_hash"], case["name"]
        seen_hashes[str(case["name"])] = str(row.canonical_hash())

    assert (
        seen_hashes["media_mime_slash_and_null_transcript"]
        != seen_hashes["media_empty_string_transcript_distinct_from_null"]
    )
    assert (
        seen_hashes["unicode_nfc_precomposed"]
        != seen_hashes["unicode_nfd_decomposed_distinct_from_nfc"]
    )

    # int(0) == float(0.0) == float(-0.0) and int(1) == float(1.0) under RFC 8785 (prevents
    # Python SQLite REAL vs Swift JSONEncoder round-trip ping-pong), while bool True != int 1.
    ts = UtcTimestamp("2026-12-08T10:00:00.000000Z")
    win = InstanceId("win#0001")
    r_int_zero = SyncRow(
        table="m", pk="1", payload={"v": 0}, created_at=ts, updated_at=ts, updated_by=win
    )
    r_flt_zero = SyncRow(
        table="m", pk="1", payload={"v": 0.0}, created_at=ts, updated_at=ts, updated_by=win
    )
    r_neg_zero = SyncRow(
        table="m", pk="1", payload={"v": -0.0}, created_at=ts, updated_at=ts, updated_by=win
    )
    r_bool_true = SyncRow(
        table="m", pk="1", payload={"v": True}, created_at=ts, updated_at=ts, updated_by=win
    )
    r_int_one = SyncRow(
        table="m", pk="1", payload={"v": 1}, created_at=ts, updated_at=ts, updated_by=win
    )
    assert r_int_zero.canonical_json() == r_flt_zero.canonical_json() == r_neg_zero.canonical_json()
    assert r_bool_true.canonical_json() != r_int_one.canonical_json()

    # 2. Symmetric LWW merge vectors (both (a, b) and (b, a) must converge identically)
    peer = InstanceId("peer#0001")
    for case in cast(list[dict[str, Any]], data["lww_merge_cases"]):
        row_a = _row_from_fixture(cast(dict[str, Any], case["a"]))
        row_b = _row_from_fixture(cast(dict[str, Any], case["b"]))
        expected = row_a if case["expected_winner"] == "a" else row_b

        merged_ab, _ = merge_lww_row(row_a, row_b, peer)
        merged_ba, _ = merge_lww_row(row_b, row_a, peer)
        assert merged_ab.canonical_json() == expected.canonical_json(), case["name"]
        assert merged_ba.canonical_json() == expected.canonical_json(), case["name"]
        assert str(merged_ab.created_at) == case["expected_created_at"], case["name"]
        assert str(merged_ba.created_at) == case["expected_created_at"], case["name"]
        assert lww_rank(row_a) != lww_rank(row_b), case["name"]

    # 3. Conflict copy extra_rank vectors (deleted > resolved > active on exact tie)
    for case in cast(list[dict[str, Any]], data["conflict_extra_rank_cases"]):
        row_a = _row_from_fixture(cast(dict[str, Any], case["a"]))
        row_b = _row_from_fixture(cast(dict[str, Any], case["b"]))
        expected = row_a if case["expected_winner"] == "a" else row_b
        merged_ab, _ = merge_lww_row(row_a, row_b, peer, extra_rank=diary_conflict_extra_rank)
        merged_ba, _ = merge_lww_row(row_b, row_a, peer, extra_rank=diary_conflict_extra_rank)
        assert merged_ab.canonical_json() == expected.canonical_json(), case["name"]
        assert merged_ba.canonical_json() == expected.canonical_json(), case["name"]

    # 4. Symmetric Diary DVV merge vectors (both directions identical)
    for case in cast(list[dict[str, Any]], data["diary_dvv_merge_cases"]):
        entry_a = _diary_from_fixture(cast(dict[str, Any], case["a"]))
        entry_b = _diary_from_fixture(cast(dict[str, Any], case["b"]))
        out_ab = merge_diary(entry_a, entry_b, peer)
        out_ba = merge_diary(entry_b, entry_a, peer)

        for out in (out_ab, out_ba):
            assert out.row.content_md == case["expected_winner_content"], case["name"]
            assert dict(out.row.vv) == case["expected_merged_vv"], case["name"]
            if case["expected_conflict_id"] is None:
                assert out.conflict_copy is None, case["name"]
            else:
                assert out.conflict_copy is not None, case["name"]
                assert out.conflict_copy.id == case["expected_conflict_id"], case["name"]
                assert out.conflict_copy.content_md == case["expected_conflict_content"], case[
                    "name"
                ]

    # 5. Cross-platform compound Emoji diary row with Swift grapheme word_count MUST NOT stall sync
    emoji_case = cast(dict[str, Any], data["diary_emoji_word_count_wire_case"])
    swift_diary_row = SyncRow(
        table="diary",
        pk=str(emoji_case["date"]),
        payload={
            "content_md": str(emoji_case["content_md"]),
            "content_hash": str(emoji_case["content_hash"]),
            "word_count": int(emoji_case["swift_grapheme_word_count"]),
            "dot_actor": "ios#0001",
            "dot_seq": 1,
            "version_json": '{"ios#0001":1}',
        },
        created_at=ts,
        updated_at=ts,
        updated_by=InstanceId("ios#0001"),
    )
    DiarySyncAdapter().validate_row(swift_diary_row)
