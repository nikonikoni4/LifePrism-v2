from __future__ import annotations

import json
from pathlib import Path
from typing import Any, cast

import pytest

from lifeprism.adapters.sync.wire import (
    PushAckWire,
    SyncChangesPageWire,
    wire_to_ack,
    wire_to_page,
)
from lifeprism.contexts.diary.domain import DiaryEntry, diary_conflict_extra_rank, merge_diary
from lifeprism.contexts.diary.infra import DiarySyncAdapter
from lifeprism.contexts.sync.application import (
    validate_pull_page_in_context,
    validate_push_ack,
)
from lifeprism.contexts.sync.domain import (
    DEFAULT_CHANGES_PAGE_BYTES,
    MAX_CHANGES_PAGE_BYTES,
    MAX_CHANGES_PAYLOAD_BYTES,
    MAX_PULL_PAGES_PER_ROUND,
    MAX_PUSH_PAGES_PER_ROUND,
    MIN_CHANGES_PAGE_BYTES,
    SYNC_PROTOCOL_HEADER,
    SYNC_PROTOCOL_VERSION,
)
from lifeprism.shared import (
    InstanceId,
    LocalDate,
    MobileTypeCreationProof,
    RecordTypeDependencyHint,
    Sha256Hex,
    SyncRow,
    SyncScalar,
    UtcTimestamp,
    ValidationError,
    compute_mobile_type_creation_digest,
    lww_rank,
    lww_type_version_reached,
    merge_lww_row,
)

_FIXTURES_DIR = Path(__file__).resolve().parents[3] / "contracts" / "fixtures"
_FIXTURE_V1_PATH = _FIXTURES_DIR / "sync_canonical_v1.json"
_FIXTURE_V2_PATH = _FIXTURES_DIR / "sync_canonical_v2.json"
_PAGINATION_V2_PATH = _FIXTURES_DIR / "sync_pagination_v2.json"
_PROTOCOL_V3_PATH = _FIXTURES_DIR / "sync_protocol_v3.json"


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


def _assert_canonical_fixture(fixture_path: Path, *, expected_protocol_version: int) -> None:
    assert fixture_path.is_file(), f"Missing golden fixture: {fixture_path}"
    data = cast(dict[str, Any], json.loads(fixture_path.read_text(encoding="utf-8")))
    assert data["protocol_version"] == expected_protocol_version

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


def test_cross_language_sync_golden_fixtures_match_byte_for_byte() -> None:
    """Lock Python <-> Swift RFC 8785 wire & merge semantics against frozen v1 and frozen v2."""
    _assert_canonical_fixture(_FIXTURE_V1_PATH, expected_protocol_version=1)
    _assert_canonical_fixture(_FIXTURE_V2_PATH, expected_protocol_version=2)


def test_cross_language_sync_pagination_v2_golden_fixture() -> None:
    """Lock frozen Sync Protocol v2 pagination constants, wire validation, and ACK rules."""
    assert _PAGINATION_V2_PATH.is_file(), f"Missing pagination fixture: {_PAGINATION_V2_PATH}"
    data = cast(dict[str, Any], json.loads(_PAGINATION_V2_PATH.read_text(encoding="utf-8")))
    assert data["protocol_version"] == 2

    consts = cast(dict[str, Any], data["constants"])
    assert consts["default_changes_page_bytes"] == DEFAULT_CHANGES_PAGE_BYTES
    assert consts["min_changes_page_bytes"] == MIN_CHANGES_PAGE_BYTES
    assert consts["max_changes_page_bytes"] == MAX_CHANGES_PAGE_BYTES
    assert consts["max_changes_payload_bytes"] == MAX_CHANGES_PAYLOAD_BYTES
    assert consts["max_pull_pages_per_round"] == MAX_PULL_PAGES_PER_ROUND
    assert consts["max_push_pages_per_round"] == MAX_PUSH_PAGES_PER_ROUND
    assert consts["protocol_header_name"] == SYNC_PROTOCOL_HEADER

    for case in cast(list[dict[str, Any]], data["pull_page_wire_cases"]):
        wire = SyncChangesPageWire.model_validate(case["wire"])
        if case["expect_valid"]:
            page = wire_to_page(wire)
            settled_upper = validate_pull_page_in_context(
                page,
                peer_id=page.batch.from_instance_id,
                since_seq=int(case["since_seq"]),
                expected_upper_seq=(
                    int(case["expected_upper_seq"])
                    if case.get("expected_upper_seq") is not None
                    else None
                ),
                observed_host_seq_floor=0,
            )
            assert settled_upper == case["expected_upper_seq_out"], case["name"]
            assert page.batch.row_count == case["expected_row_count"], case["name"]
            assert page.has_more is case["expected_has_more"], case["name"]
            assert page.batch.max_seq == case["expected_max_seq"], case["name"]
            assert page.upper_seq == case["expected_upper_seq_out"], case["name"]
            assert page.current_seq == case["expected_current_seq_out"], case["name"]
        else:
            with pytest.raises(ValidationError) as exc_info:
                wire_to_page(wire)
            assert exc_info.value.code == case["expected_error_code"], case["name"]

    for case in cast(list[dict[str, Any]], data["push_ack_validation_cases"]):
        ack = wire_to_ack(PushAckWire.model_validate(case["ack"]))
        prev_pushed = int(case["prev_pushed_seq"])
        sent_max = int(case["sent_max_seq"])
        floor = int(case["host_seq_floor"])
        if case["expect_valid"]:
            need_repull = validate_push_ack(
                ack,
                peer_id=ack.host_instance_id,
                prev_pushed_seq=prev_pushed,
                sent_max_seq=sent_max,
                host_seq_floor=floor,
            )
            assert need_repull is bool(case["expected_need_repull"]), case["name"]
        else:
            with pytest.raises(ValidationError) as ack_err:
                validate_push_ack(
                    ack,
                    peer_id=ack.host_instance_id,
                    prev_pushed_seq=prev_pushed,
                    sent_max_seq=sent_max,
                    host_seq_floor=floor,
                )
            assert ack_err.value.code == case["expected_error_code"], case["name"]


def test_cross_language_sync_protocol_v3_golden_fixture() -> None:
    """Lock active Sync Protocol v3 version, creation proof digest, and LWW dependency hints."""
    assert _PROTOCOL_V3_PATH.is_file(), f"Missing v3 protocol fixture: {_PROTOCOL_V3_PATH}"
    data = cast(dict[str, Any], json.loads(_PROTOCOL_V3_PATH.read_text(encoding="utf-8")))
    assert data["protocol_version"] == SYNC_PROTOCOL_VERSION == 3

    proof_case = cast(dict[str, Any], data["mobile_type_creation_proof_case"])
    type_row = _row_from_fixture(cast(dict[str, Any], proof_case["row"]))
    digest = compute_mobile_type_creation_digest(type_row)
    assert str(digest) == proof_case["expected_event_digest"]
    proof = MobileTypeCreationProof.for_row(type_row)
    assert proof.type_pk == type_row.pk
    assert str(proof.creator_instance_id) == str(type_row.updated_by)
    assert str(proof.event_digest) == proof_case["expected_event_digest"]

    for case in cast(list[dict[str, Any]], data["dependency_hint_version_cases"]):
        local_type = _row_from_fixture(cast(dict[str, Any], case["local_type_row"]))
        raw_hint = cast(dict[str, Any], case["hint"])
        hint = RecordTypeDependencyHint(
            table=str(raw_hint["table"]),
            pk=str(raw_hint["pk"]),
            depends_on_table=str(raw_hint["depends_on_table"]),
            depends_on_pk=str(raw_hint["depends_on_pk"]),
            type_updated_at=UtcTimestamp(str(raw_hint["type_updated_at"])),
            type_deleted_at=(
                UtcTimestamp(str(raw_hint["type_deleted_at"]))
                if raw_hint["type_deleted_at"] is not None
                else None
            ),
            type_updated_by=InstanceId(str(raw_hint["type_updated_by"])),
            type_schema_digest=Sha256Hex(str(raw_hint["type_schema_digest"])),
        )
        assert lww_type_version_reached(local_type, hint) is bool(case["expected_reached"]), case[
            "name"
        ]
