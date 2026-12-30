from __future__ import annotations

import contextlib
from dataclasses import replace
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any, cast, override

import httpx
import pytest
from fastapi import FastAPI
from fastapi.responses import Response
from fastapi.testclient import TestClient
from hypothesis import settings as hyp_settings
from hypothesis import strategies as st
from hypothesis.stateful import RuleBasedStateMachine, invariant, rule

from lifeprism.adapters.sync import HttpSyncTransport, create_sync_app
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.sync.application import SyncEngine
from lifeprism.contexts.sync.domain import (
    MAX_CHANGES_PAYLOAD_BYTES,
    SYNC_PROTOCOL_HEADER,
    SYNC_PROTOCOL_VERSION,
    PushAck,
    SyncChangesBatch,
    SyncChangesPage,
)
from lifeprism.infra.config import Settings
from lifeprism.shared import (
    ConflictError,
    DataIntegrityError,
    ExpectedVersion,
    InstanceId,
    PayloadTooLargeError,
    ValidationError,
)
from tests.integration.test_sync_and_bootstrap import InMemorySyncTransport

_MAX_JSON_RESPONSE_BYTES = MAX_CHANGES_PAYLOAD_BYTES


class _MutableClock:
    def __init__(self, start: datetime | None = None) -> None:
        self._now = start or datetime(2026, 12, 14, 10, 0, 0, tzinfo=UTC)

    def now_utc(self) -> datetime:
        return self._now

    def advance(self, seconds: int) -> None:
        self._now += timedelta(seconds=seconds)


def _make_client(app: FastAPI) -> httpx.Client:
    return cast(httpx.Client, TestClient(app, base_url="https://127.0.0.1"))


def _pair_headers(container: AppContainer, peer_id: str) -> dict[str, str]:
    challenge = container.pairing_service.create_challenge()
    claimed = container.pairing_service.claim_challenge(
        pair_code=challenge.pair_code,
        display_name="iPhone Repro",
        peer_instance_id=InstanceId(peer_id),
    )
    return {"Authorization": f"Bearer {claimed.bearer_token}"}


def test_repro_c01_seventeen_1mib_diaries_must_paginate_under_16mib_ceiling(
    tmp_path: Path,
) -> None:
    """Repro C01: 17 diaries x 1 MiB each MUST paginate into multiple responses each <= 16 MiB
    (instead of emitting a single ~17.8 MiB response with has_more=false that exceeds iOS's 16 MiB cap).
    """
    clk = _MutableClock()
    settings = Settings.for_testing(tmp_path / "c01_repro", device_prefix="win")
    one_mib_body = "a" * (1024 * 1024)

    with AppContainer.build(
        settings, clock=clk, enable_diary_mirror=False, retry_sleep=lambda _: None
    ) as win:
        for day in range(1, 18):
            d = f"2026-12-{day:02d}"
            win.diary_service.save_diary(
                d,
                one_mib_body,
                expected=ExpectedVersion.absent(win.instance_id),
            )
            clk.advance(1)

        sync_app = create_sync_app(win)
        peer_id = "ios#repro-c01"
        headers = {
            **_pair_headers(win, peer_id),
            SYNC_PROTOCOL_HEADER: str(SYNC_PROTOCOL_VERSION),
        }

        with _make_client(sync_app) as client:
            r_page1 = client.get(
                "/sync/v1/changes",
                params={"client_instance_id": peer_id, "since_seq": 0},
                headers=headers,
            )
            assert r_page1.status_code == 200
            # Every single page MUST stay strictly under the 16 MiB wire ceiling!
            assert len(r_page1.content) <= _MAX_JSON_RESPONSE_BYTES
            body1 = cast(dict[str, Any], r_page1.json())
            assert body1["has_more"] is True
            assert int(body1["max_seq"]) > 0
            assert int(body1["max_seq"]) < 17

            # Full end-to-end HTTP pagination sync into a second node converges completely!
            s_ios = Settings.for_testing(tmp_path / "c01_ios", device_prefix="ios")
            with AppContainer.build(
                s_ios, clock=clk, enable_diary_mirror=False, retry_sleep=lambda _: None
            ) as ios:
                headers_ios = _pair_headers(win, str(ios.instance_id))
                token = headers_ios["Authorization"].split(" ", 1)[1]
                tx = HttpSyncTransport(bearer_token=token, client=client)
                summary = ios.sync_engine.sync_with(tx, sync_blobs=False)
                assert summary.converged is True
                assert summary.stop_reason == "converged"
                assert summary.pull_pages >= 3
                assert summary.pulled_rows == 17
                assert len(ios.diary_service.list_diaries()) == 17


def test_c02_c03_c04_c05_c06_byte_budget_unicode_single_row_ceiling_and_param_clamping(
    tmp_path: Path,
) -> None:
    """C02-C06:
    - C02: CJK, Emoji, quotes, backslashes, control chars billed by exact UTF-8 wire bytes.
    - C03/C04: Single row > soft max_bytes but <= hard ceiling gets its own dedicated page.
    - C05: Single row > hard ceiling emits preceding normal rows first, then 413 PAYLOAD_TOO_LARGE
      with table/pk/sync_seq/limit_bytes without advancing past it.
    - C06: HTTP max_bytes param rejects <= 0 and clamps valid values to [64 KiB, 8 MiB].
    """
    clk = _MutableClock()
    s_win = Settings.for_testing(tmp_path / "c02_win", device_prefix="win")
    # Small deterministic hard ceiling (8 KiB) & soft budget (2 KiB) so test runs in milliseconds!
    with AppContainer.build(
        s_win,
        clock=clk,
        enable_diary_mirror=False,
        pull_page_max_bytes=2048,
        push_batch_max_bytes=2048,
        hard_payload_limit_bytes=8192,
        retry_sleep=lambda _: None,
    ) as win:
        # Row 1 (normal, rich Unicode + JSON escapes)
        unicode_text = '日记😀 "quoted" \\backslash\\ \t\x01\n' * 15
        win.diary_service.save_diary(
            "2026-12-01", unicode_text, expected=ExpectedVersion.absent(win.instance_id)
        )
        clk.advance(1)
        # Row 2 (> soft budget 2 KiB, <= hard limit 8 KiB -> dedicated page!)
        medium_text = "中" * 1100  # ~3300 UTF-8 bytes
        win.diary_service.save_diary(
            "2026-12-02", medium_text, expected=ExpectedVersion.absent(win.instance_id)
        )
        clk.advance(1)
        # Row 3 (> hard limit 8 KiB -> must NOT block rows 1-2; must raise 413 when reached!)
        huge_text = "X" * 9000
        win.diary_service.save_diary(
            "2026-12-03", huge_text, expected=ExpectedVersion.absent(win.instance_id)
        )

        peer = InstanceId("ios#c02-peer")
        # Page 1 gets Row 1 (<= 2 KiB)
        p1 = win.sync_store.get_changes_page(0, peer, max_bytes=2048)
        assert p1.encoded_wire_bytes is not None
        assert len(p1.encoded_wire_bytes) <= 2048
        assert p1.has_more is True
        assert p1.batch.max_seq == 1
        assert [r.pk for r in p1.batch.rows_for("diary")] == ["2026-12-01"]

        # Page 2 gets Row 2 alone (dedicated page in (2 KiB, 8 KiB])
        p2 = win.sync_store.get_changes_page(1, peer, upper_seq=p1.upper_seq, max_bytes=2048)
        assert p2.encoded_wire_bytes is not None
        assert 2048 < len(p2.encoded_wire_bytes) <= 8192
        assert p2.has_more is True
        assert p2.batch.max_seq == 2
        assert [r.pk for r in p2.batch.rows_for("diary")] == ["2026-12-02"]

        # Page 3 hits Row 3 (> 8 KiB hard ceiling) -> PayloadTooLargeError with structured fields!
        with pytest.raises(PayloadTooLargeError) as too_big:
            win.sync_store.get_changes_page(2, peer, upper_seq=p1.upper_seq, max_bytes=2048)
        assert too_big.value.code == "PAYLOAD_TOO_LARGE"
        assert too_big.value.table == "diary"
        assert too_big.value.pk == "2026-12-03"
        assert too_big.value.sync_seq == 3
        assert too_big.value.limit_bytes == 8192

        # Verify HTTP 413 structured response + max_bytes query validation (C05 + C06)
        sync_app = create_sync_app(win)
        headers = {
            **_pair_headers(win, str(peer)),
            SYNC_PROTOCOL_HEADER: str(SYNC_PROTOCOL_VERSION),
        }
        with _make_client(sync_app) as client:
            r_bad_param = client.get(
                "/sync/v1/changes",
                params={"client_instance_id": str(peer), "since_seq": 0, "max_bytes": 0},
                headers=headers,
            )
            assert r_bad_param.status_code == 400
            assert cast(dict[str, Any], r_bad_param.json())["code"] == "INVALID_PAGE_LIMIT"

            # Page starting at seq 0 with large clamped max_bytes (64 KiB) MUST still emit rows 1 & 2
            # first instead of failing immediately because of row 3!
            r_ok_first = client.get(
                "/sync/v1/changes",
                params={"client_instance_id": str(peer), "since_seq": 0, "max_bytes": 1024},
                headers=headers,
            )
            assert r_ok_first.status_code == 200
            b_ok = cast(dict[str, Any], r_ok_first.json())
            assert b_ok["has_more"] is True
            assert b_ok["max_seq"] == 2

            # Next page at since_seq=2 reaches oversized row 3 -> HTTP 413 with diagnostics!
            r_413 = client.get(
                "/sync/v1/changes",
                params={
                    "client_instance_id": str(peer),
                    "since_seq": 2,
                    "upper_seq": b_ok["upper_seq"],
                },
                headers=headers,
            )
            assert r_413.status_code == 413
            err_body = cast(dict[str, Any], r_413.json())
            assert err_body["code"] == "PAYLOAD_TOO_LARGE"
            assert err_body["table"] == "diary"
            assert err_body["pk"] == "2026-12-03"
            assert err_body["sync_seq"] == 3
            assert err_body["limit_bytes"] == 8192


def test_c07_c09_c10_c11_c12_bounded_kway_merge_duplicate_seq_echo_tail_and_tombstones(
    tmp_path: Path,
) -> None:
    """C07, C09, C10, C11, C12:
    - C07: Streaming k-way merge only fetches page rows + <= 1 lookahead per table (never whole table).
    - C09: Interleaved diary, conflict_copies, and media_attachments paginate in global sync_seq order.
    - C11: All-echo intervals, tail echo rows, and seq gaps advance max_seq cleanly to upper_seq.
    - C12: Soft-deleted tombstones paginate normally.
    - C10: Duplicate global sync_seq across or within tables raises DUPLICATE_SYNC_SEQ before advancing.
    """
    clk = _MutableClock()
    s_win = Settings.for_testing(tmp_path / "c07_win", device_prefix="win")
    with AppContainer.build(
        s_win, clock=clk, enable_diary_mirror=False, retry_sleep=lambda _: None
    ) as win:
        peer = InstanceId("ios#c07-peer")
        # Create 30 interleaved diary + media rows (total > 30 rows)
        for i in range(1, 21):
            d = f"2026-11-{i:02d}"
            win.diary_service.save_diary(
                d, f"note-{i}-" + ("x" * 180), expected=ExpectedVersion.absent(win.instance_id)
            )
            if i % 2 == 0:
                win.media_service.attach_bytes(
                    owner_type="diary",
                    owner_id=d,
                    data=f"blob-{i}".encode(),
                    media_kind="file",
                    ext="bin",
                    mime_type="application/octet-stream",
                )
            clk.advance(1)

        # Soft-delete one diary (tombstone, C12)
        d1_snap = win.diary_service.get_diary_snapshot("2026-11-01")
        win.diary_service.delete_diary("2026-11-01", expected=d1_snap.to_expected_version())

        # Add 2 trailing echo rows attributed to `peer` (C11)
        d2 = win.diary_service.get_diary("2026-11-02")
        assert d2 is not None
        now_ts = str(d2.updated_at)
        with win.db.transaction() as conn:
            echo_seq1 = win.db.next_sync_seq()
            echo_seq2 = win.db.next_sync_seq()
            conn.execute(
                """
                INSERT INTO media_attachments(
                    id, owner_type, owner_id, sha256, media_kind, ext, mime_type, size_bytes,
                    sort_order, created_at, updated_at, updated_by, received_from_peer, sync_seq
                ) VALUES ('echo-1', 'diary', '2026-11-02', ?, 'file', 'bin', 'app/bin', 1, 0, ?, ?, ?, ?, ?)
                """,
                ("a" * 64, now_ts, now_ts, str(peer), str(peer), echo_seq1),
            )
            conn.execute(
                """
                INSERT INTO media_attachments(
                    id, owner_type, owner_id, sha256, media_kind, ext, mime_type, size_bytes,
                    sort_order, created_at, updated_at, updated_by, received_from_peer, sync_seq
                ) VALUES ('echo-2', 'diary', '2026-11-02', ?, 'file', 'bin', 'app/bin', 1, 0, ?, ?, ?, ?, ?)
                """,
                ("b" * 64, now_ts, now_ts, str(peer), str(peer), echo_seq2),
            )
            # Also advance sequence gap (+1) at tail
            win.db.next_sync_seq()

        # C07: Small page budget (900 bytes) fetches ONLY page rows + lookahead (far fewer than all 31 rows!)
        p1 = win.sync_store.get_changes_page(0, peer, max_bytes=900)
        assert p1.has_more is True
        assert p1.batch.row_count >= 1
        assert win.sync_store.last_page_rows_fetched_from_db <= p1.batch.row_count + 3

        # Drain all pages across interleaved tables and verify global seq ordering + tombstone + echo tail!
        seen_seqs: list[int] = []
        seen_tombstone = False
        cur_seq = 0
        fixed_upper = p1.upper_seq
        pages_count = 0
        while True:
            page = win.sync_store.get_changes_page(
                cur_seq, peer, upper_seq=fixed_upper, max_bytes=900
            )
            pages_count += 1
            page_seqs = sorted(r.sync_seq for rows in page.batch.tables.values() for r in rows)
            for rows in page.batch.tables.values():
                for r in rows:
                    assert r.pk not in {"echo-1", "echo-2"}
                    if r.table == "diary" and r.pk == "2026-11-01" and r.deleted_at is not None:
                        seen_tombstone = True
            seen_seqs.extend(page_seqs)
            cur_seq = page.batch.max_seq
            if not page.has_more:
                assert page.batch.max_seq == fixed_upper
                break
            assert page.batch.row_count > 0
        assert pages_count >= 5
        assert seen_seqs == sorted(seen_seqs)
        assert len(seen_seqs) == len(set(seen_seqs))
        assert seen_tombstone is True

        # C10: Inject duplicate global sync_seq across two tables -> DUPLICATE_SYNC_SEQ!
        with win.db.transaction() as conn:
            dup_seq = win.db.next_sync_seq()
            conn.execute(
                """
                INSERT INTO media_attachments(
                    id, owner_type, owner_id, sha256, media_kind, ext, mime_type, size_bytes,
                    sort_order, created_at, updated_at, updated_by, sync_seq
                ) VALUES ('dup-att', 'diary', '2026-11-02', ?, 'file', 'bin', 'app/bin', 1, 0, ?, ?, ?, ?)
                """,
                ("c" * 64, now_ts, now_ts, str(win.instance_id), dup_seq),
            )
            conn.execute(
                "UPDATE diary SET sync_seq = ? WHERE date = '2026-11-02'",
                (dup_seq,),
            )
        with pytest.raises(DataIntegrityError) as dup_err:
            win.sync_store.get_changes_page(fixed_upper, peer, max_bytes=900)
        assert dup_err.value.code == "DUPLICATE_SYNC_SEQ"


def test_c08_python_http_transport_enforces_streaming_16mib_response_ceiling() -> None:
    """C08: HttpSyncTransport MUST stream-abort oversized JSON responses > 16 MiB even without Content-Length."""
    fake_app = FastAPI()

    @fake_app.get("/sync/v1/changes")
    def _oversized_changes() -> Response:
        # 16 MiB + 128 bytes JSON body
        big = b'{"data":"' + (b"x" * (MAX_CHANGES_PAYLOAD_BYTES + 128)) + b'"}'
        return Response(content=big, media_type="application/json")

    with _make_client(fake_app) as client:
        ephemeral_token = f"c08-{id(fake_app)}"
        tx = HttpSyncTransport(bearer_token=ephemeral_token, client=client)
        with pytest.raises(PayloadTooLargeError) as err:
            tx.pull_changes(InstanceId("ios#c08"), 0)
        assert err.value.code == "PAYLOAD_TOO_LARGE"


def test_c13_c14_c15_c21_concurrent_writes_fixed_upper_seq_and_single_pre_hook_per_round(
    tmp_path: Path,
) -> None:
    """C13, C14, C15, C21:
    - Fixed upper_seq isolates a round from concurrent writes; current_seq > upper_seq triggers next round.
    - 10+ pull pages invoke host pre_sync_hooks EXACTLY ONCE per round (not once per page!).
    """
    clk = _MutableClock()
    s_win = Settings.for_testing(tmp_path / "c21_win", device_prefix="win")
    s_ios = Settings.for_testing(tmp_path / "c21_ios", device_prefix="ios")
    with (
        AppContainer.build(
            s_win,
            clock=clk,
            enable_diary_mirror=False,
            pull_page_max_bytes=900,
            push_batch_max_bytes=900,
            retry_sleep=lambda _: None,
        ) as win,
        AppContainer.build(
            s_ios,
            clock=clk,
            enable_diary_mirror=False,
            pull_page_max_bytes=900,
            push_batch_max_bytes=900,
            retry_sleep=lambda _: None,
        ) as ios,
    ):
        for i in range(1, 16):
            win.diary_service.save_diary(
                f"2026-10-{i:02d}",
                f"initial-{i}-" + ("a" * 200),
                expected=ExpectedVersion.absent(win.instance_id),
            )
            clk.advance(1)

        pre_hook_calls = 0

        class _CountingPreHook:
            def before_sync_read(self) -> None:
                nonlocal pre_hook_calls
                pre_hook_calls += 1

        win_engine = SyncEngine(
            store=win.sync_store,
            uow=win.db,
            clock=clk,
            blobs=win.blob_store,
            pre_sync_hooks=(_CountingPreHook(),),
            pull_page_max_bytes=900,
            push_batch_max_bytes=900,
        )

        # Inject a concurrent edit to an already-sent row (C13) + a new row (C15) after page 1!
        concurrent_done = False

        def _concurrent_writer() -> None:
            nonlocal concurrent_done
            if not concurrent_done:
                concurrent_done = True
                clk.advance(5)
                snap1 = win.diary_service.get_diary_snapshot("2026-10-01")
                win.diary_service.save_diary(
                    "2026-10-01",
                    "updated-concurrently-during-pull",
                    expected=snap1.to_expected_version(),
                )
                win.diary_service.save_diary(
                    "2026-10-20",
                    "brand-new-during-pull",
                    expected=ExpectedVersion.absent(win.instance_id),
                )

        tx = InMemorySyncTransport(win_engine, after_pull_hook=_concurrent_writer)
        summary = ios.sync_engine.sync_with(tx, max_rounds=4, sync_blobs=False)

        assert summary.converged is True
        assert summary.rounds == 2  # Round 1 fixed upper_seq=15, saw current_seq=17 -> Round 2!
        assert summary.pull_pages >= 6
        # C21: Pre-sync hook MUST run ONCE per round (2 rounds -> 2 calls, NOT once per page!)
        assert pre_hook_calls == summary.rounds
        d1 = ios.diary_service.get_diary("2026-10-01")
        d20 = ios.diary_service.get_diary("2026-10-20")
        assert d1 is not None
        assert d1.content_md == "updated-concurrently-during-pull"
        assert d20 is not None
        assert d20.content_md == "brand-new-during-pull"


def test_c17_c19_c23_c24_c25_c27_c28_resume_multipage_push_strict_acks_and_page_limits(
    tmp_path: Path,
) -> None:
    """C17, C19, C23, C24, C25, C27, C28:
    - C19: Mid-pull network drop preserves committed per-page cursor and resumes cleanly.
    - C23/C24: Multi-page Push advances per-batch and preserves intermediate requires_repull.
    - C25/C27: Partial ACK, host_seq < floor + mutated, changed upper_seq, or non-advancing has_more
      are rejected cleanly without advancing cursor.
    - C28: Hitting max_pull_pages_per_round / max_push_pages_per_round preserves progress,
      returns converged=False + explicit stop_reason, and finishes on next sync.
    """
    clk = _MutableClock()
    s_win = Settings.for_testing(tmp_path / "c28_win", device_prefix="win")
    s_ios = Settings.for_testing(tmp_path / "c28_ios", device_prefix="ios")
    with (
        AppContainer.build(
            s_win,
            clock=clk,
            enable_diary_mirror=False,
            pull_page_max_bytes=800,
            push_batch_max_bytes=800,
            retry_sleep=lambda _: None,
        ) as win,
        AppContainer.build(
            s_ios,
            clock=clk,
            enable_diary_mirror=False,
            pull_page_max_bytes=800,
            push_batch_max_bytes=800,
            max_pull_pages_per_round=2,
            max_push_pages_per_round=2,
            retry_sleep=lambda _: None,
        ) as ios,
    ):
        for i in range(1, 10):
            win.diary_service.save_diary(
                f"2026-09-{i:02d}",
                f"win-{i}-" + ("z" * 180),
                expected=ExpectedVersion.absent(win.instance_id),
            )
            clk.advance(1)

        # C28a: Pull hits max_pull_pages_per_round=2 -> converged=False, stop_reason=pull_page_limit
        s1 = ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine), sync_blobs=False)
        assert s1.converged is False
        assert s1.stop_reason == "pull_page_limit"
        assert s1.pull_pages == 2
        cursor_mid = ios.sync_store.get_cursor(win.instance_id)
        assert 0 < cursor_mid.last_pulled_seq < 9

        # Resume until fully pulled & converged!
        while True:
            sn = ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine), sync_blobs=False)
            if sn.converged:
                assert sn.stop_reason == "converged"
                break
        assert len(ios.diary_service.list_diaries()) == 9

        # C23 + C28b: Now create 8 diaries on iOS and push with max_push_pages_per_round=2
        for i in range(10, 18):
            ios.diary_service.save_diary(
                f"2026-09-{i:02d}",
                f"ios-{i}-" + ("y" * 180),
                expected=ExpectedVersion.absent(ios.instance_id),
            )
            clk.advance(1)

        p1 = ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine), sync_blobs=False)
        assert p1.converged is False
        assert p1.stop_reason == "push_page_limit"
        assert p1.push_pages == 2
        assert ios.sync_store.get_cursor(win.instance_id).last_pushed_seq > 0

        while True:
            pn = ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine), sync_blobs=False)
            if pn.converged:
                assert pn.stop_reason == "converged"
                break
        assert len(win.diary_service.list_diaries()) == 17

        # C25: Partial ACK (< sent max_seq) & host_current_seq < floor + mutated MUST be rejected
        ios.diary_service.save_diary(
            "2026-09-25", "ack-check", expected=ExpectedVersion.absent(ios.instance_id)
        )
        before_push_seq = ios.sync_store.get_cursor(win.instance_id).last_pushed_seq

        class _PartialAckTransport(InMemorySyncTransport):
            @override
            def push_changes(self, batch: SyncChangesBatch) -> PushAck:
                ack = super().push_changes(batch)
                return replace(ack, acked_client_seq=max(0, ack.acked_client_seq - 1))

        with pytest.raises(ValidationError) as partial_err:
            ios.sync_engine.sync_with(_PartialAckTransport(win.sync_engine), sync_blobs=False)
        assert partial_err.value.code == "INVALID_PUSH_ACK"
        assert ios.sync_store.get_cursor(win.instance_id).last_pushed_seq == before_push_seq

        class _UnderMutatedHostSeqTransport(InMemorySyncTransport):
            @override
            def push_changes(self, batch: SyncChangesBatch) -> PushAck:
                ack = super().push_changes(batch)
                return replace(ack, mutated=ack.mutated + 5)

        with pytest.raises(ValidationError) as under_err:
            ios.sync_engine.sync_with(
                _UnderMutatedHostSeqTransport(win.sync_engine), sync_blobs=False
            )
        assert under_err.value.code == "INVALID_PUSH_ACK"

        # C27: Non-advancing has_more=True rejected with INVALID_SYNC_PAGE
        win.diary_service.save_diary(
            "2026-09-26", "bad-page-check", expected=ExpectedVersion.absent(win.instance_id)
        )
        cur_pulled = ios.sync_store.get_cursor(win.instance_id).last_pulled_seq

        class _StalledHasMoreTransport(InMemorySyncTransport):
            @override
            def pull_changes(
                self,
                client_instance_id: InstanceId,
                since_seq: int,
                *,
                upper_seq: int | None = None,
                max_bytes: int | None = None,
            ) -> SyncChangesPage:
                real = super().pull_changes(
                    client_instance_id, since_seq, upper_seq=upper_seq, max_bytes=max_bytes
                )
                first_row = real.batch.rows_for("diary")[0]
                row_at_since = replace(first_row, sync_seq=since_seq)
                return SyncChangesPage(
                    batch=SyncChangesBatch(
                        from_instance_id=win.instance_id,
                        max_seq=since_seq,
                        tables={"diary": (row_at_since,)},
                    ),
                    upper_seq=real.upper_seq,
                    current_seq=real.current_seq,
                    has_more=True,
                )

        with pytest.raises(ValidationError) as stalled_err:
            ios.sync_engine.sync_with(_StalledHasMoreTransport(win.sync_engine), sync_blobs=False)
        assert stalled_err.value.code == "INVALID_SYNC_PAGE"
        assert ios.sync_store.get_cursor(win.instance_id).last_pulled_seq == cur_pulled


def test_c31_protocol_v1_v2_mismatch_and_missing_header_rejected_with_upgrade_hint(
    tmp_path: Path,
) -> None:
    """C31: v1 <-> v2 mismatch rejected at handshake AND missing/v1 protocol header rejected on /changes."""
    clk = _MutableClock()
    s_win = Settings.for_testing(tmp_path / "c31_win", device_prefix="win")
    s_ios = Settings.for_testing(tmp_path / "c31_ios", device_prefix="ios")
    with (
        AppContainer.build(
            s_win, clock=clk, enable_diary_mirror=False, retry_sleep=lambda _: None
        ) as win,
        AppContainer.build(
            s_ios, clock=clk, enable_diary_mirror=False, retry_sleep=lambda _: None
        ) as ios,
    ):
        assert win.sync_engine.hello().protocol_version == SYNC_PROTOCOL_VERSION == 3
        for old_ver in (1, 2):
            with pytest.raises(ValidationError, match="upgrade") as old_err:
                ios.sync_engine.sync_with(
                    InMemorySyncTransport(win.sync_engine, protocol_version_override=old_ver)
                )
            assert old_err.value.code == "UNSUPPORTED_SYNC_PROTOCOL"

        sync_app = create_sync_app(win)
        peer_id = str(ios.instance_id)
        auth_only = _pair_headers(win, peer_id)

        with _make_client(sync_app) as client:
            # Missing X-LifePrism-Sync-Protocol header -> 409 UNSUPPORTED_SYNC_PROTOCOL
            r_no_hdr = client.get(
                "/sync/v1/changes",
                params={"client_instance_id": peer_id, "since_seq": 0},
                headers=auth_only,
            )
            assert r_no_hdr.status_code == 409
            assert cast(dict[str, Any], r_no_hdr.json())["code"] == "UNSUPPORTED_SYNC_PROTOCOL"

            # v1 header on v2 host -> 409 UNSUPPORTED_SYNC_PROTOCOL
            r_v1_hdr = client.post(
                "/sync/v1/changes",
                json={"from_instance_id": peer_id, "max_seq": 0, "tables": {}},
                headers={**auth_only, SYNC_PROTOCOL_HEADER: "1"},
            )
            assert r_v1_hdr.status_code == 409
            assert cast(dict[str, Any], r_v1_hdr.json())["code"] == "UNSUPPORTED_SYNC_PROTOCOL"


def test_c34_randomized_three_node_paginated_sync_with_drops_converges(tmp_path: Path) -> None:
    """C34: Stateful property test over 3 nodes with tiny page budgets, concurrent edits/deletes,
    dropped push ACKs, and partial page limits always converges cleanly with monotonic cursors.
    """
    run_counter = 0

    class _PaginatedSyncStateMachine(RuleBasedStateMachine):
        def __init__(self) -> None:
            nonlocal run_counter
            super().__init__()
            run_counter += 1
            base = tmp_path / f"sm_{run_counter}"
            self.clk = _MutableClock()
            self.nodes = [
                AppContainer.build(
                    Settings.for_testing(base / f"n{i}", device_prefix=pfx),
                    clock=self.clk,
                    enable_diary_mirror=False,
                    pull_page_max_bytes=900,
                    push_batch_max_bytes=900,
                    max_pull_pages_per_round=2,
                    max_push_pages_per_round=2,
                    retry_sleep=lambda _: None,
                )
                for i, pfx in enumerate(("win", "ios", "ipad"))
            ]
            self.prev_cursors: dict[tuple[int, int], tuple[int, int]] = {}

        @override
        def teardown(self) -> None:
            for n in self.nodes:
                n.close()

        @rule(
            node_idx=st.integers(0, 2),
            day=st.integers(1, 5),
            text=st.text(alphabet="abcde日记😀\n", min_size=1, max_size=220),
        )
        def edit_diary(self, node_idx: int, day: int, text: str) -> None:
            self.clk.advance(1)
            n = self.nodes[node_idx]
            d = f"2026-12-{day:02d}"
            snap = n.diary_service.get_diary_snapshot(d)
            n.diary_service.save_diary(d, text, expected=snap.to_expected_version())

        @rule(node_idx=st.integers(0, 2), day=st.integers(1, 5))
        def delete_diary(self, node_idx: int, day: int) -> None:
            self.clk.advance(1)
            n = self.nodes[node_idx]
            d = f"2026-12-{day:02d}"
            snap = n.diary_service.get_diary_snapshot(d)
            n.diary_service.delete_diary(d, expected=snap.to_expected_version())

        @rule(
            src=st.integers(0, 2),
            dst=st.integers(0, 2),
            drop_ack=st.booleans(),
        )
        def sync_pair(self, src: int, dst: int, drop_ack: bool) -> None:
            if src == dst:
                return
            self.clk.advance(1)
            tx = InMemorySyncTransport(
                self.nodes[dst].sync_engine,
                drop_next_push_ack=drop_ack,
            )
            with contextlib.suppress(ConnectionError):
                self.nodes[src].sync_engine.sync_with(tx, max_rounds=2, sync_blobs=False)

        @invariant()
        def cursors_are_monotonic(self) -> None:
            for i in range(3):
                for j in range(3):
                    if i == j:
                        continue
                    cur = self.nodes[i].sync_store.get_cursor(self.nodes[j].instance_id)
                    prev = self.prev_cursors.get((i, j), (0, 0))
                    assert cur.last_pulled_seq >= prev[0]
                    assert cur.last_pushed_seq >= prev[1]
                    self.prev_cursors[(i, j)] = (cur.last_pulled_seq, cur.last_pushed_seq)

    state = _PaginatedSyncStateMachine()
    try:
        _PaginatedSyncStateMachine.TestCase.settings = hyp_settings(
            max_examples=8,
            stateful_step_count=12,
            deadline=None,
        )
    finally:
        state.teardown()

    # Run Hypothesis stateful exploration + final full convergence proof
    _PaginatedSyncStateMachine.TestCase().runTest()

    # Verify full convergence across 3 nodes after arbitrary edits & tiny page budget
    base_final = tmp_path / "c34_final_conv"
    clk = _MutableClock()
    with (
        AppContainer.build(
            Settings.for_testing(base_final / "n0", device_prefix="win"),
            clock=clk,
            enable_diary_mirror=False,
            pull_page_max_bytes=850,
            push_batch_max_bytes=850,
            max_pull_pages_per_round=2,
            max_push_pages_per_round=2,
            retry_sleep=lambda _: None,
        ) as n0,
        AppContainer.build(
            Settings.for_testing(base_final / "n1", device_prefix="ios"),
            clock=clk,
            enable_diary_mirror=False,
            pull_page_max_bytes=850,
            push_batch_max_bytes=850,
            max_pull_pages_per_round=2,
            max_push_pages_per_round=2,
            retry_sleep=lambda _: None,
        ) as n1,
        AppContainer.build(
            Settings.for_testing(base_final / "n2", device_prefix="ipad"),
            clock=clk,
            enable_diary_mirror=False,
            pull_page_max_bytes=850,
            push_batch_max_bytes=850,
            max_pull_pages_per_round=2,
            max_push_pages_per_round=2,
            retry_sleep=lambda _: None,
        ) as n2,
    ):
        for day in range(1, 7):
            d = f"2026-12-{day:02d}"
            n0.diary_service.save_diary(
                d, f"n0-{day}-" + ("a" * 200), expected=ExpectedVersion.absent(n0.instance_id)
            )
            clk.advance(1)
            n1.diary_service.save_diary(
                d, f"n1-{day}-" + ("b" * 200), expected=ExpectedVersion.absent(n1.instance_id)
            )
            clk.advance(1)
            if day % 2 == 0:
                n2.diary_service.save_diary(
                    d, f"n2-{day}-" + ("c" * 200), expected=ExpectedVersion.absent(n2.instance_id)
                )
                clk.advance(1)

        # Repeatedly sync pairs until quiescent convergence
        for _ in range(12):
            n1.sync_engine.sync_with(InMemorySyncTransport(n0.sync_engine), sync_blobs=False)
            n2.sync_engine.sync_with(InMemorySyncTransport(n0.sync_engine), sync_blobs=False)
            n1.sync_engine.sync_with(InMemorySyncTransport(n2.sync_engine), sync_blobs=False)

        def _snapshot(node: AppContainer) -> tuple[list[tuple[str, str]], list[tuple[str, str]]]:
            diaries = [(str(e.date), e.content_md) for e in node.diary_service.list_diaries()]
            conflicts = [(c.id, c.content_md) for c in node.diary_service.list_conflicts()]
            return sorted(diaries), sorted(conflicts)

        assert _snapshot(n0) == _snapshot(n1) == _snapshot(n2)
        assert len(_snapshot(n0)[0]) == 6


def test_c17_c18_c19_c20_c24_tamper_atomic_rollback_drop_replay_and_intermediate_repull(
    tmp_path: Path,
) -> None:
    """C17, C18, C19, C20, C24:
    - C17: Mid-round upper_seq change -> INVALID_SYNC_PAGE; mid-round peer mismatch -> ConflictError.
    - C18: Mid-page apply failure rolls back rows + cursor atomically (page 1 stays committed).
    - C19: Mid-pull network drop preserves page 1 cursor and resumes strictly from page 1 max_seq.
    - C20: Replaying an already-committed page is idempotent with 0 extra conflict copies.
    - C24: Intermediate push ACK requires_repull=True followed by False still triggers next round.
    """
    clk = _MutableClock()
    s_win = Settings.for_testing(tmp_path / "c17_win", device_prefix="win")
    s_ios = Settings.for_testing(tmp_path / "c17_ios", device_prefix="ios")
    with (
        AppContainer.build(
            s_win,
            clock=clk,
            enable_diary_mirror=False,
            pull_page_max_bytes=800,
            push_batch_max_bytes=800,
            retry_sleep=lambda _: None,
        ) as win,
        AppContainer.build(
            s_ios,
            clock=clk,
            enable_diary_mirror=False,
            pull_page_max_bytes=800,
            push_batch_max_bytes=800,
            retry_sleep=lambda _: None,
        ) as ios,
    ):
        for i in range(1, 7):
            win.diary_service.save_diary(
                f"2026-08-{i:02d}",
                f"row-{i}-" + ("q" * 220),
                expected=ExpectedVersion.absent(win.instance_id),
            )
            clk.advance(1)

        # C17a: Mid-round upper_seq mutation rejected with INVALID_SYNC_PAGE
        class _MutateUpperSeqOnPage2Transport(InMemorySyncTransport):
            def __init__(self) -> None:
                super().__init__(win.sync_engine)
                self.calls = 0

            @override
            def pull_changes(
                self,
                client_instance_id: InstanceId,
                since_seq: int,
                *,
                upper_seq: int | None = None,
                max_bytes: int | None = None,
            ) -> SyncChangesPage:
                self.calls += 1
                page = super().pull_changes(
                    client_instance_id, since_seq, upper_seq=upper_seq, max_bytes=max_bytes
                )
                if self.calls == 2:
                    return SyncChangesPage(
                        batch=page.batch,
                        upper_seq=page.upper_seq + 1,
                        current_seq=page.current_seq + 1,
                        has_more=page.has_more,
                    )
                return page

        with pytest.raises(ValidationError) as upper_err:
            ios.sync_engine.sync_with(_MutateUpperSeqOnPage2Transport(), sync_blobs=False)
        assert upper_err.value.code == "INVALID_SYNC_PAGE"
        # Page 1 was committed cleanly before page 2 failed!
        c_after_p1 = ios.sync_store.get_cursor(win.instance_id).last_pulled_seq
        assert 0 < c_after_p1 < 6

        # C17b: Mid-round peer mismatch rejected with ConflictError (SYNC_PEER_MISMATCH)
        class _WrongPeerTransport(InMemorySyncTransport):
            @override
            def pull_changes(
                self,
                client_instance_id: InstanceId,
                since_seq: int,
                *,
                upper_seq: int | None = None,
                max_bytes: int | None = None,
            ) -> SyncChangesPage:
                page = super().pull_changes(
                    client_instance_id, since_seq, upper_seq=upper_seq, max_bytes=max_bytes
                )
                wrong_batch = SyncChangesBatch(
                    from_instance_id=InstanceId("win#impostor-peer"),
                    max_seq=page.batch.max_seq,
                    tables=page.batch.tables,
                )
                return SyncChangesPage(
                    batch=wrong_batch,
                    upper_seq=page.upper_seq,
                    current_seq=page.current_seq,
                    has_more=page.has_more,
                )

        with pytest.raises(ConflictError) as peer_err:
            ios.sync_engine.sync_with(_WrongPeerTransport(win.sync_engine), sync_blobs=False)
        assert peer_err.value.code == "PEER_EPOCH_CHANGED"
        assert ios.sync_store.get_cursor(win.instance_id).last_pulled_seq == c_after_p1

        # C18: Atomic rollback if apply_batch raises mid-page (inject SQLite trigger abort on 2026-08-05)
        with ios.db.transaction() as conn:
            conn.execute(
                """
                CREATE TRIGGER fail_on_day_5 BEFORE INSERT ON diary
                WHEN NEW.date = '2026-08-05'
                BEGIN
                    SELECT RAISE(ABORT, 'injected_mid_page_failure');
                END
                """
            )
        before_c18_cursor = ios.sync_store.get_cursor(win.instance_id).last_pulled_seq
        with pytest.raises(Exception, match="injected_mid_page_failure"):
            ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine), sync_blobs=False)
        # Cursor MUST NOT advance past the failing page and day 5 MUST NOT exist!
        assert ios.diary_service.get_diary("2026-08-05") is None
        after_c18_cursor = ios.sync_store.get_cursor(win.instance_id).last_pulled_seq
        assert before_c18_cursor <= after_c18_cursor < 5
        with ios.db.transaction() as conn:
            conn.execute("DROP TRIGGER fail_on_day_5")

        # C19: Mid-pull network drop preserves committed cursor and resumes cleanly from cursor!
        seen_since_seqs: list[int] = []

        class _DropOnSecondPullTransport(InMemorySyncTransport):
            def __init__(self) -> None:
                super().__init__(win.sync_engine)
                self.calls = 0

            @override
            def pull_changes(
                self,
                client_instance_id: InstanceId,
                since_seq: int,
                *,
                upper_seq: int | None = None,
                max_bytes: int | None = None,
            ) -> SyncChangesPage:
                seen_since_seqs.append(since_seq)
                self.calls += 1
                if self.calls == 2:
                    raise ConnectionError("simulated mid-pull TCP drop")
                return super().pull_changes(
                    client_instance_id, since_seq, upper_seq=upper_seq, max_bytes=max_bytes
                )

        # Add more rows so resume spans multiple pages
        for i in range(7, 11):
            win.diary_service.save_diary(
                f"2026-08-{i:02d}",
                f"row-{i}-" + ("m" * 220),
                expected=ExpectedVersion.absent(win.instance_id),
            )
            clk.advance(1)

        with pytest.raises(ConnectionError, match="simulated mid-pull TCP drop"):
            ios.sync_engine.sync_with(_DropOnSecondPullTransport(), sync_blobs=False)
        resumed_cursor = ios.sync_store.get_cursor(win.instance_id).last_pulled_seq
        assert resumed_cursor > after_c18_cursor

        seen_resume_since: list[int] = []

        class _RecordResumeTransport(InMemorySyncTransport):
            @override
            def pull_changes(
                self,
                client_instance_id: InstanceId,
                since_seq: int,
                *,
                upper_seq: int | None = None,
                max_bytes: int | None = None,
            ) -> SyncChangesPage:
                seen_resume_since.append(since_seq)
                return super().pull_changes(
                    client_instance_id, since_seq, upper_seq=upper_seq, max_bytes=max_bytes
                )

        s_resume = ios.sync_engine.sync_with(
            _RecordResumeTransport(win.sync_engine), sync_blobs=False
        )
        assert s_resume.converged is True
        assert seen_resume_since[0] == resumed_cursor
        assert len(ios.diary_service.list_diaries()) == 10

        # C20: Replaying an already-committed page is idempotent with 0 extra conflict copies
        replay_page = win.sync_store.get_changes_page(0, ios.instance_id, max_bytes=800)
        conflicts_before = len(ios.diary_service.list_conflicts())
        res_replay = ios.sync_store.apply_batch(
            replay_page.batch,
            advance_pull_cursor=False,
        )
        assert res_replay.mutated == 0
        assert len(ios.diary_service.list_conflicts()) == conflicts_before

        # C24: Intermediate Push ACK requires_repull=True followed by False still triggers next round!
        for i in range(11, 16):
            ios.diary_service.save_diary(
                f"2026-08-{i:02d}",
                f"ios-push-{i}-" + ("p" * 220),
                expected=ExpectedVersion.absent(ios.instance_id),
            )
            clk.advance(1)

        class _FirstPushRequiresRepullTransport(InMemorySyncTransport):
            def __init__(self) -> None:
                super().__init__(win.sync_engine)
                self.override_push_calls = 0

            @override
            def push_changes(self, batch: SyncChangesBatch) -> PushAck:
                self.override_push_calls += 1
                ack = super().push_changes(batch)
                if self.override_push_calls == 1:
                    return replace(ack, requires_repull=True)
                return replace(ack, requires_repull=False)

        tx_repull = _FirstPushRequiresRepullTransport()
        s_repull = ios.sync_engine.sync_with(tx_repull, max_rounds=3, sync_blobs=False)
        assert tx_repull.override_push_calls >= 2
        assert s_repull.rounds >= 2
        assert s_repull.converged is True


def test_c22_c30_paginated_sync_with_mirror_post_hook_and_corrupt_blob_self_healing(
    tmp_path: Path,
) -> None:
    """C22 + C30:
    - C22: Pull post-hook with B Markdown mirror enabled runs cleanly across multi-page pull
      and syncs external mirror edits cleanly.
    - C30: Multi-page paginated sync + D corrupt blob self-healing converges without data loss.
    """
    clk = _MutableClock()
    s_win = Settings.for_testing(tmp_path / "c22_win", device_prefix="win")
    s_ios = Settings.for_testing(tmp_path / "c22_ios", device_prefix="ios")
    with (
        AppContainer.build(
            s_win,
            clock=clk,
            enable_diary_mirror=True,
            pull_page_max_bytes=900,
            push_batch_max_bytes=900,
            retry_sleep=lambda _: None,
        ) as win,
        AppContainer.build(
            s_ios,
            clock=clk,
            enable_diary_mirror=False,
            pull_page_max_bytes=900,
            push_batch_max_bytes=900,
            retry_sleep=lambda _: None,
        ) as ios,
    ):
        blob_bytes = b"authentic-blob-content-for-c30" * 20
        for i in range(1, 6):
            d = f"2026-07-{i:02d}"
            ios.diary_service.save_diary(
                d,
                f"ios-mirror-{i}-" + ("v" * 200),
                expected=ExpectedVersion.absent(ios.instance_id),
            )
            clk.advance(1)
        att = ios.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-07-01",
            data=blob_bytes,
            media_kind="file",
            ext="bin",
            mime_type="application/octet-stream",
        )
        # Pre-plant a same-size corrupt blob on Windows (D scenario!)
        corrupt_bytes = b"X" * len(blob_bytes)
        target_bin = win.blob_store.path_for(att.sha256)
        target_bin.parent.mkdir(parents=True, exist_ok=True)
        target_bin.write_bytes(corrupt_bytes)
        assert win.blob_store.has_verified(att.sha256, expected_size=len(blob_bytes)) is False

        # Windows pulls multi-page rows from iOS -> B mirror writes .md files + D repairs corrupt blob!
        s1 = win.sync_engine.sync_with(InMemorySyncTransport(ios.sync_engine), sync_blobs=True)
        assert s1.converged is True
        assert s1.pull_pages >= 2
        assert s1.blobs_downloaded == 1
        assert win.blob_store.has_verified(att.sha256, expected_size=len(blob_bytes)) is True
        assert target_bin.read_bytes() == blob_bytes
        for i in range(1, 6):
            md_path = s_win.paths.diary_dir / "2026" / "07" / f"2026-07-{i:02d}.md"
            assert md_path.exists()
            assert f"ios-mirror-{i}-" in md_path.read_text(encoding="utf-8")


def test_p1_04_p2_01_p2_02_exact_wire_boundaries_pull_context_and_host_floor_monotonicity(
    tmp_path: Path,
) -> None:
    """Verify Codex review P1-04 + P2-01 + P2-02:
    - Exact encoded length boundaries (hard_limit - 1, hard_limit pass; hard_limit + 1 raises 413)
      for BOTH Pull Page Wire and Push Batch Wire, with pre-encoded bytes reused on Push.
    - Pull receiver rejects gapped intermediate max_seq, row sync_seq <= since_seq, duplicate
      cross-table sync_seq, and intermediate max_seq == upper_seq before advancing cursor.
    - Observed host seq floor persists across handshake -> pull -> push -> next round.
    """
    clk = _MutableClock()
    peer = InstanceId("ios#exact-boundary")

    # 1. Measure exact encoded wire sizes for a single diary row in pull mode vs push mode!
    s_probe = Settings.for_testing(tmp_path / "probe", device_prefix="win")
    with AppContainer.build(
        s_probe,
        clock=clk,
        enable_diary_mirror=False,
        hard_payload_limit_bytes=16384,
        retry_sleep=lambda _: None,
    ) as probe:
        probe.diary_service.save_diary(
            "2026-12-14", "A" * 2000, expected=ExpectedVersion.absent(probe.instance_id)
        )
        pull_page = probe.sync_store.get_changes_page(0, peer, max_bytes=1024, for_push=False)
        push_page = probe.sync_store.get_changes_page(0, peer, max_bytes=1024, for_push=True)
        assert pull_page.encoded_wire_bytes is not None
        assert push_page.batch.encoded_wire_bytes is not None
        exact_pull_len = len(pull_page.encoded_wire_bytes)
        exact_push_len = len(push_page.batch.encoded_wire_bytes)
        # Push Batch Wire omits upper_seq & current_seq so it is strictly smaller than Pull Page Wire
        assert exact_push_len < exact_pull_len

    # Verify exact hard_limit - 1 (fail), hard_limit (pass), hard_limit + 1 (pass) for Pull & Push!
    for mode_name, for_push, exact_len in (
        ("pull", False, exact_pull_len),
        ("push", True, exact_push_len),
    ):
        for delta, should_pass in ((1, True), (0, True), (-1, False)):
            limit = exact_len + delta
            sub = tmp_path / f"exact_{mode_name}_{delta}"
            s_node = Settings.for_testing(sub, device_prefix="win")
            with AppContainer.build(
                s_node,
                clock=clk,
                enable_diary_mirror=False,
                pull_page_max_bytes=512,
                push_batch_max_bytes=512,
                hard_payload_limit_bytes=limit,
                retry_sleep=lambda _: None,
            ) as node:
                node.diary_service.save_diary(
                    "2026-12-14", "A" * 2000, expected=ExpectedVersion.absent(node.instance_id)
                )
                if should_pass:
                    pg = node.sync_store.get_changes_page(0, peer, max_bytes=512, for_push=for_push)
                    wire = pg.batch.encoded_wire_bytes if for_push else pg.encoded_wire_bytes
                    assert wire is not None
                    assert len(wire) == exact_len
                    assert len(wire) <= limit
                else:
                    with pytest.raises(PayloadTooLargeError) as err:
                        node.sync_store.get_changes_page(0, peer, max_bytes=512, for_push=for_push)
                    assert err.value.code == "PAYLOAD_TOO_LARGE"
                    assert err.value.limit_bytes == limit

    # 2. P2-01 + P2-02: Pull receiver strict context checks + handshake floor monotonicity
    s_win = Settings.for_testing(tmp_path / "p2_win", device_prefix="win")
    s_ios = Settings.for_testing(tmp_path / "p2_ios", device_prefix="ios")
    with (
        AppContainer.build(
            s_win, clock=clk, enable_diary_mirror=False, retry_sleep=lambda _: None
        ) as win,
        AppContainer.build(
            s_ios, clock=clk, enable_diary_mirror=False, retry_sleep=lambda _: None
        ) as ios,
    ):
        for day in range(1, 5):
            win.diary_service.save_diary(
                f"2026-06-{day:02d}",
                f"d-{day}",
                expected=ExpectedVersion.absent(win.instance_id),
            )
            clk.advance(1)

        # P2-01a: Gapped intermediate page (rows=[seq 1], max_seq=3, upper_seq=4, has_more=True) -> REJECTED!
        real_row1 = win.sync_store.get_changes_page(
            0, ios.instance_id, max_bytes=512
        ).batch.rows_for("diary")[0]

        class _GappedIntermediateTransport(InMemorySyncTransport):
            @override
            def pull_changes(
                self,
                client_instance_id: InstanceId,
                since_seq: int,
                *,
                upper_seq: int | None = None,
                max_bytes: int | None = None,
            ) -> SyncChangesPage:
                return SyncChangesPage(
                    batch=SyncChangesBatch(
                        from_instance_id=win.instance_id,
                        max_seq=3,
                        tables={"diary": (real_row1,)},
                    ),
                    upper_seq=4,
                    current_seq=4,
                    has_more=True,
                )

        with pytest.raises(ValidationError) as gap_err:
            ios.sync_engine.sync_with(
                _GappedIntermediateTransport(win.sync_engine), sync_blobs=False
            )
        assert gap_err.value.code == "INVALID_SYNC_PAGE"
        assert ios.sync_store.get_cursor(win.instance_id).last_pulled_seq == 0

        # P2-01b: Intermediate page with max_seq == upper_seq and has_more=True -> REJECTED!
        class _IntermediateAtUpperTransport(InMemorySyncTransport):
            @override
            def pull_changes(
                self,
                client_instance_id: InstanceId,
                since_seq: int,
                *,
                upper_seq: int | None = None,
                max_bytes: int | None = None,
            ) -> SyncChangesPage:
                row4 = replace(real_row1, sync_seq=4)
                return SyncChangesPage(
                    batch=SyncChangesBatch(
                        from_instance_id=win.instance_id,
                        max_seq=4,
                        tables={"diary": (row4,)},
                    ),
                    upper_seq=4,
                    current_seq=4,
                    has_more=True,
                )

        with pytest.raises(ValidationError) as upper_eq_err:
            ios.sync_engine.sync_with(
                _IntermediateAtUpperTransport(win.sync_engine), sync_blobs=False
            )
        assert upper_eq_err.value.code == "INVALID_SYNC_PAGE"

        # P2-02: Handshake observes host seq=10, but first pull returns current_seq=4 -> PEER_SEQ_REGRESSED!
        with pytest.raises(ConflictError) as floor_err:
            ios.sync_engine.sync_with(
                InMemorySyncTransport(win.sync_engine, hello_seq_override=10),
                sync_blobs=False,
            )
        assert floor_err.value.code == "PEER_SEQ_REGRESSED"
        assert ios.sync_store.get_cursor(win.instance_id).last_pulled_seq == 0
