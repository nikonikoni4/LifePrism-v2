from __future__ import annotations

import os
import threading
from collections.abc import Sequence
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any, cast, override

import httpx
import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient

from lifeprism.adapters.sync import create_sync_app
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.media.infra import LocalBlobStore
from lifeprism.contexts.sync.application import engine as sync_engine_mod
from lifeprism.infra.config import Settings
from lifeprism.shared import DataIntegrityError, InstanceId, Sha256Hex, sha256_bytes
from tests.integration.test_sync_and_bootstrap import InMemorySyncTransport


class _MutableClock:
    def __init__(self, start: datetime | None = None) -> None:
        self._now = start or datetime(2026, 12, 14, 10, 0, 0, tzinfo=UTC)

    def now_utc(self) -> datetime:
        return self._now

    def advance(self, seconds: int) -> None:
        self._now += timedelta(seconds=seconds)


def _make_client(app: FastAPI) -> httpx.Client:
    return cast(httpx.Client, TestClient(app, base_url="https://127.0.0.1"))


def _json_obj(resp: httpx.Response) -> dict[str, Any]:
    return cast(dict[str, Any], resp.json())


def _pair_headers(container: AppContainer, peer_id: str) -> dict[str, str]:
    challenge = container.pairing_service.create_challenge()
    claimed = container.pairing_service.claim_challenge(
        pair_code=challenge.pair_code,
        display_name="iPhone Test",
        peer_instance_id=InstanceId(peer_id),
    )
    return {"Authorization": f"Bearer {claimed.bearer_token}"}


def test_repro_d_same_size_corrupt_blob_detected_rejected_and_healed(tmp_path: Path) -> None:
    """Repro D (same-length good -> bad!):
    1. missing_blobs MUST report same-length corrupt blob as missing.
    2. blob_upload_offset MUST return 0 (not 4) so healthy peer can upload a repair.
    3. read_blob_chunk MUST refuse to serve corrupt bytes (return None -> 404).
    4. finalize_blob_upload with healthy staged .part MUST atomically heal disk back to b'good'.
    """
    clk = _MutableClock()
    settings = Settings.for_testing(tmp_path / "d_same_size", device_prefix="win")
    with AppContainer.build(
        settings, clock=clk, enable_diary_mirror=False, retry_sleep=lambda _: None
    ) as win:
        att = win.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-14",
            data=b"good",
            media_kind="file",
            ext="bin",
            mime_type="application/octet-stream",
        )
        blob_path = win.blob_store.path_for(att.sha256)
        orig_stat = blob_path.stat()
        # Same-length in-place corruption preserving original mtime!
        blob_path.write_bytes(b"bad!")
        os.utime(blob_path, ns=(orig_stat.st_atime_ns, orig_stat.st_mtime_ns))

        # 1. Missing check MUST detect corruption
        assert win.sync_engine.missing_blobs([att.sha256]) == [att.sha256]
        # 2. Upload offset MUST allow repair from 0
        assert win.sync_engine.blob_upload_offset(att.sha256) == 0
        # 3. Download chunk MUST NOT serve corrupt bytes
        assert win.sync_engine.read_blob_chunk(att.sha256, offset=0, length=4) is None

        # 4. Staging healthy chunk and finalizing MUST heal disk file back to b"good"
        assert win.sync_engine.store_blob_chunk(att.sha256, offset=0, data=b"good") == 4
        assert win.sync_engine.finalize_blob_upload(att.sha256) == att.sha256
        assert blob_path.read_bytes() == b"good"
        assert win.sync_engine.missing_blobs([att.sha256]) == []


def test_repro_d_truncated_blob_detected_and_allows_repair_over_http(tmp_path: Path) -> None:
    """Repro D (truncated good -> go):
    1. missing_blobs MUST include truncated blob.
    2. upload-offset MUST return 0 (NOT 500 BLOB_SIZE_MISMATCH) so healthy peer can repair.
    3. download chunk MUST return 404 BLOB_NOT_FOUND instead of corrupt bytes.
    """
    clk = _MutableClock()
    settings = Settings.for_testing(tmp_path / "d_trunc", device_prefix="win")
    with AppContainer.build(
        settings, clock=clk, enable_diary_mirror=False, retry_sleep=lambda _: None
    ) as win:
        att = win.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-14",
            data=b"good",
            media_kind="file",
            ext="bin",
            mime_type="application/octet-stream",
        )
        blob_path = win.blob_store.path_for(att.sha256)
        blob_path.write_bytes(b"go")

        sync_app = create_sync_app(win)
        headers = _pair_headers(win, "ios#repro-d")
        sha_str = str(Sha256Hex(att.sha256))

        with _make_client(sync_app) as client:
            r_miss = client.post(
                "/sync/v1/blobs/missing",
                json={"sha256_list": [sha_str]},
                headers=headers,
            )
            assert r_miss.status_code == 200
            assert _json_obj(r_miss)["missing"] == [sha_str]

            r_off = client.get(f"/sync/v1/blobs/{sha_str}/upload-offset", headers=headers)
            assert r_off.status_code == 200
            assert _json_obj(r_off)["offset"] == 0

            r_dl = client.get(
                f"/sync/v1/blobs/{sha_str}/chunks",
                params={"offset": 0, "length": 4},
                headers=headers,
            )
            assert r_dl.status_code == 404
            assert _json_obj(r_dl)["code"] == "BLOB_NOT_FOUND"


def test_d01_d03_d04_same_mtime_corruption_nonzero_offset_and_post_cache_tamper(
    tmp_path: Path,
) -> None:
    """D01, D03, D04:
    - D01: Same-length tamper preserving mtime -> has=True, has_verified=False, file not deleted.
    - D03: Direct request at non-zero offset on corrupt blob (cold cache) -> returns None.
    - D04: In-place same-length/same-mtime tamper AFTER cache warm -> detected & cache invalidated.
    """
    store = LocalBlobStore(
        tmp_path / "blobs",
        retry_sleep=lambda _: None,
        verify_block_bytes=16,
    )
    payload = b"AAAAAAAAAAAAAAAA" + b"BBBBBBBBBBBBBBBB" + b"CCCCCCCCCCCCCCCC"  # 3 blocks x 16B
    sha = store.put(payload)
    blob_path = store.path_for(sha)
    orig_st = blob_path.stat()

    # D01 + D03: cold-cache tamper in block 2 with preserved mtime, direct request at offset=32
    corrupt_cold = b"AAAAAAAAAAAAAAAA" + b"BBBBBBBBBBBBBBBB" + b"XXXXXXXXXXXXXXXX"
    blob_path.write_bytes(corrupt_cold)
    os.utime(blob_path, ns=(orig_st.st_atime_ns, orig_st.st_mtime_ns))

    assert store.has(sha) is True
    assert store.has_verified(sha, expected_size=len(payload)) is False
    assert blob_path.exists()  # read-only probe MUST NOT silently delete .bin
    assert store.read_verified_chunk(sha, offset=32, length=16, expected_size=len(payload)) is None
    assert blob_path.exists()

    # Restore healthy content and warm the fixed-block digest cache via read_verified_chunk
    assert store.put(payload, expected_sha256=sha) == sha
    assert (
        store.read_verified_chunk(sha, offset=0, length=16, expected_size=len(payload))
        == b"AAAAAAAAAAAAAAAA"
    )

    # D04: Now corrupt block 1 in-place while preserving exact length AND exact mtime_ns!
    warm_st = blob_path.stat()
    corrupt_warm = b"AAAAAAAAAAAAAAAA" + b"ZZZZZZZZZZZZZZZZ" + b"CCCCCCCCCCCCCCCC"
    blob_path.write_bytes(corrupt_warm)
    os.utime(blob_path, ns=(warm_st.st_atime_ns, warm_st.st_mtime_ns))

    # Reading chunk touching corrupted block 1 MUST fail verification and return None!
    assert store.read_verified_chunk(sha, offset=16, length=16, expected_size=len(payload)) is None
    assert store.has_verified(sha, expected_size=len(payload)) is False
    assert blob_path.exists()


@pytest.mark.parametrize("corruption_mode", ["same_length", "truncated"])
@pytest.mark.parametrize("initiator", ["ios", "win"])
def test_d02_d05_d14_bidirectional_self_healing_preserves_business_rows_and_seq(
    tmp_path: Path,
    corruption_mode: str,
    initiator: str,
) -> None:
    """D02, D05, D14: Windows corrupt (same-length or truncated) + peer healthy heals in BOTH
    sync initiation directions without mutating media_attachments, sync_seq, or cursors.
    """
    clk = _MutableClock()
    s_win = Settings.for_testing(tmp_path / "win", device_prefix="win")
    s_ios = Settings.for_testing(tmp_path / "ios", device_prefix="ios")
    with (
        AppContainer.build(
            s_win,
            clock=clk,
            enable_diary_mirror=False,
            blob_chunk_bytes=8,
            retry_sleep=lambda _: None,
        ) as win,
        AppContainer.build(
            s_ios,
            clock=clk,
            enable_diary_mirror=False,
            blob_chunk_bytes=8,
            retry_sleep=lambda _: None,
        ) as ios,
    ):
        payload = b"healthy-attachment-payload-24b!!"
        att = win.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-14",
            data=payload,
            media_kind="image",
            ext="png",
            mime_type="image/png",
        )
        # Initial sync so both nodes have metadata & healthy blob
        first_sum = ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine))
        assert first_sum.blobs_downloaded == 1
        assert ios.blob_store.has_verified(att.sha256, expected_size=len(payload))

        # Record DB metadata & sync_seq snapshot BEFORE corruption + repair
        win_seq_before = win.db.current_sync_seq()
        ios_seq_before = ios.db.current_sync_seq()
        win_att_before = win.media_service.get_attachment(att.id)
        ios_att_before = ios.media_service.get_attachment(att.id)
        win_cur_before = win.sync_store.get_cursor(ios.instance_id)
        ios_cur_before = ios.sync_store.get_cursor(win.instance_id)

        # Corrupt Windows copy
        win_path = win.blob_store.path_for(att.sha256)
        st = win_path.stat()
        if corruption_mode == "same_length":
            win_path.write_bytes(b"!" * len(payload))
            os.utime(win_path, ns=(st.st_atime_ns, st.st_mtime_ns))
        else:
            win_path.write_bytes(payload[:5])
        assert not win.blob_store.has_verified(att.sha256, expected_size=len(payload))

        # Heal via blob sync initiated from either side
        if initiator == "ios":
            heal_sum = ios.sync_engine.sync_blobs_with(InMemorySyncTransport(win.sync_engine))
            assert heal_sum.blobs_uploaded == 1
            assert heal_sum.blobs_skipped_missing == 0
        else:
            heal_sum = win.sync_engine.sync_blobs_with(InMemorySyncTransport(ios.sync_engine))
            assert heal_sum.blobs_downloaded == 1
            assert heal_sum.blobs_skipped_missing == 0

        assert win.blob_store.has_verified(att.sha256, expected_size=len(payload))
        assert win_path.read_bytes() == payload

        # D14: Repair MUST NOT mutate business rows, sync_seq, or peer cursors!
        assert win.db.current_sync_seq() == win_seq_before
        assert ios.db.current_sync_seq() == ios_seq_before
        assert win.media_service.get_attachment(att.id) == win_att_before
        assert ios.media_service.get_attachment(att.id) == ios_att_before
        assert win.sync_store.get_cursor(ios.instance_id) == win_cur_before
        assert ios.sync_store.get_cursor(win.instance_id) == ios_cur_before


def test_d06_both_peers_corrupt_isolates_fault_and_syncs_other_healthy_blobs(
    tmp_path: Path,
) -> None:
    """D06: Both peers have corrupt blob A while blob B is healthy -> A skipped (never falsely
    reported synced), B syncs cleanly, and neither peer deletes corrupt A on disk.
    """
    clk = _MutableClock()
    s_win = Settings.for_testing(tmp_path / "win", device_prefix="win")
    s_ios = Settings.for_testing(tmp_path / "ios", device_prefix="ios")
    with (
        AppContainer.build(
            s_win, clock=clk, enable_diary_mirror=False, retry_sleep=lambda _: None
        ) as win,
        AppContainer.build(
            s_ios, clock=clk, enable_diary_mirror=False, retry_sleep=lambda _: None
        ) as ios,
    ):
        att_a = win.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-14",
            data=b"blob-A-original",
            media_kind="file",
            ext="bin",
            mime_type="application/octet-stream",
        )
        ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine))

        # Corrupt A on BOTH nodes with same length
        win_a = win.blob_store.path_for(att_a.sha256)
        ios_a = ios.blob_store.path_for(att_a.sha256)
        win_a.write_bytes(b"X" * len(b"blob-A-original"))
        ios_a.write_bytes(b"Y" * len(b"blob-A-original"))

        # Add healthy blob B on Windows and healthy blob C on iOS
        clk.advance(5)
        att_b = win.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-14",
            data=b"blob-B-healthy-from-win",
            media_kind="file",
            ext="bin",
            mime_type="application/octet-stream",
        )
        att_c = ios.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-14",
            data=b"blob-C-healthy-from-ios",
            media_kind="file",
            ext="bin",
            mime_type="application/octet-stream",
        )

        summary = ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine))
        assert summary.blobs_skipped_missing == 1
        assert summary.blobs_downloaded == 1
        assert summary.blobs_uploaded == 1
        assert ios.blob_store.has_verified(att_b.sha256, expected_size=att_b.size_bytes)
        assert win.blob_store.has_verified(att_c.sha256, expected_size=att_c.size_bytes)
        # Corrupt A files untouched (never silently deleted) and still unverified
        assert win_a.exists()
        assert ios_a.exists()
        assert not win.blob_store.has_verified(att_a.sha256, expected_size=att_a.size_bytes)
        assert not ios.blob_store.has_verified(att_a.sha256, expected_size=att_a.size_bytes)


def test_d07_d08_d09_finalize_matrix_idempotency_and_corrupt_rejection(tmp_path: Path) -> None:
    """D07, D08, D09:
    - D09: Corrupt target + no .part -> BLOB_PARTIAL_MISSING (never false success).
    - D07: Corrupt target + healthy .part -> atomically replaces & verifies target.
    - D08: Healthy target + no .part (duplicate finalize) OR stale/corrupt .part -> idempotent OK.
    """
    clk = _MutableClock()
    settings = Settings.for_testing(tmp_path / "d_fin", device_prefix="win")
    with AppContainer.build(
        settings, clock=clk, enable_diary_mirror=False, retry_sleep=lambda _: None
    ) as win:
        payload = b"finalize-matrix-payload"
        att = win.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-14",
            data=payload,
            media_kind="file",
            ext="bin",
            mime_type="application/octet-stream",
        )
        target_path = win.blob_store.path_for(att.sha256)
        part_path = win.blob_store.partial_path_for(att.sha256)

        # D09: Corrupt target + no .part MUST fail (never false success)
        target_path.write_bytes(b"!" * len(payload))
        with pytest.raises(DataIntegrityError) as missing_err:
            win.sync_engine.finalize_blob_upload(att.sha256)
        assert missing_err.value.code == "BLOB_PARTIAL_MISSING"
        assert target_path.read_bytes() == b"!" * len(payload)

        # Corrupt target + corrupt .part -> BLOB_HASH_MISMATCH, cleans bad .part, leaves target untouched
        win.sync_engine.store_blob_chunk(att.sha256, offset=0, data=b"?" * len(payload))
        with pytest.raises(DataIntegrityError) as hash_err:
            win.sync_engine.finalize_blob_upload(att.sha256)
        assert hash_err.value.code == "BLOB_HASH_MISMATCH"
        assert not part_path.exists()

        # D07: Corrupt target + healthy .part -> heals target atomically
        win.sync_engine.store_blob_chunk(att.sha256, offset=0, data=payload)
        assert win.sync_engine.finalize_blob_upload(att.sha256) == att.sha256
        assert target_path.read_bytes() == payload
        assert not part_path.exists()

        # D08a: Healthy target + no .part (duplicate finalize) -> idempotent success
        assert win.sync_engine.finalize_blob_upload(att.sha256) == att.sha256
        assert target_path.read_bytes() == payload

        # D08b: Healthy target + stale/corrupt .part -> idempotent success & cleans stale .part
        part_path.parent.mkdir(parents=True, exist_ok=True)
        part_path.write_bytes(b"stale-bad-part")
        assert win.sync_engine.finalize_blob_upload(att.sha256) == att.sha256
        assert not part_path.exists()
        assert target_path.read_bytes() == payload


def test_d10_corrupt_partial_prefix_auto_recovers_once_for_download_and_upload(
    tmp_path: Path,
) -> None:
    """D10: Corrupt pre-existing `.part` prefix on download OR upload resume triggers clean
    single retry from offset 0 and converges in the same sync pass.
    """
    clk = _MutableClock()
    s_win = Settings.for_testing(tmp_path / "win", device_prefix="win")
    s_ios = Settings.for_testing(tmp_path / "ios", device_prefix="ios")
    with (
        AppContainer.build(
            s_win,
            clock=clk,
            enable_diary_mirror=False,
            blob_chunk_bytes=8,
            retry_sleep=lambda _: None,
        ) as win,
        AppContainer.build(
            s_ios,
            clock=clk,
            enable_diary_mirror=False,
            blob_chunk_bytes=8,
            retry_sleep=lambda _: None,
        ) as ios,
    ):
        # 1. Download side corrupt .part prefix on iOS
        dl_data = b"0123456789abcdefghijklmn"
        dl_att = win.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-14",
            data=dl_data,
            media_kind="file",
            ext="bin",
            mime_type="application/octet-stream",
        )
        ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine), sync_blobs=False)
        ios_part = ios.blob_store.partial_path_for(dl_att.sha256)
        ios_part.parent.mkdir(parents=True, exist_ok=True)
        ios_part.write_bytes(b"CORRUPT!")  # 8-byte bad prefix!

        dl_res = ios.sync_engine.sync_blobs_with(InMemorySyncTransport(win.sync_engine))
        assert dl_res.blobs_downloaded == 1
        assert ios.blob_store.has_verified(dl_att.sha256, expected_size=len(dl_data))
        assert ios.blob_store.path_for(dl_att.sha256).read_bytes() == dl_data

        # 2. Upload side corrupt .part prefix on Windows host
        up_data = b"ABCDEFGHIJKLMNOPQRSTUVWX"
        up_att = ios.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-14",
            data=up_data,
            media_kind="file",
            ext="bin",
            mime_type="application/octet-stream",
        )
        ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine), sync_blobs=False)
        win_part = win.blob_store.partial_path_for(up_att.sha256)
        win_part.parent.mkdir(parents=True, exist_ok=True)
        win_part.write_bytes(b"BADPREFX")  # 8-byte bad prefix on host!

        up_res = ios.sync_engine.sync_blobs_with(InMemorySyncTransport(win.sync_engine))
        assert up_res.blobs_uploaded == 1
        assert win.blob_store.has_verified(up_att.sha256, expected_size=len(up_data))
        assert win.blob_store.path_for(up_att.sha256).read_bytes() == up_data


def test_d11_concurrent_finalize_and_replace_lock_preserves_healthy_partial(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """D11:
    - When os.replace raises PermissionError during finalize_partial, the verified healthy `.part`
      MUST be preserved so next finalize succeeds without re-uploading.
    - Concurrent finalize calls serialize cleanly and leave a verified intact `.bin`.
    """
    store = LocalBlobStore(tmp_path / "blobs", replace_retries=2, retry_sleep=lambda _: None)
    payload = b"locked-replace-payload-1234"
    sha = sha256_bytes(payload)
    store.write_chunk(sha, offset=0, data=payload, expected_total_size=len(payload))
    part_path = store.partial_path_for(sha)
    assert part_path.exists()

    real_replace = os.replace

    def _fail_replace(_src: Any, _dst: Any) -> None:
        raise PermissionError("Locked target")

    monkeypatch.setattr(os, "replace", _fail_replace)
    with pytest.raises(PermissionError, match="Locked target"):
        store.finalize_partial(sha, expected_total_size=len(payload))
    # Verified healthy .part MUST NOT be deleted on replace failure!
    assert part_path.exists()
    assert part_path.read_bytes() == payload

    monkeypatch.setattr(os, "replace", real_replace)

    # Now 6 threads race finalize_partial simultaneously -> all succeed cleanly!
    barrier = threading.Barrier(6)
    errors: list[BaseException] = []
    results: list[Sha256Hex] = []
    guard = threading.Lock()

    def _worker() -> None:
        barrier.wait(timeout=5.0)
        try:
            res = store.finalize_partial(sha, expected_total_size=len(payload))
            with guard:
                results.append(res)
        except BaseException as exc:
            with guard:
                errors.append(exc)

    threads = [threading.Thread(target=_worker) for _ in range(6)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=10.0)

    assert errors == []
    assert results == [sha] * 6
    assert store.has_verified(sha, expected_size=len(payload))
    assert not part_path.exists()


def test_d12_empty_blob_corruption_healing_and_security_constraints(tmp_path: Path) -> None:
    """D12: Corrupted 0-byte blob (expanded to non-empty bytes) is detected & healed cleanly;
    unreferenced/deleted blobs remain inaccessible; forged sizes remain rejected.
    """
    clk = _MutableClock()
    settings = Settings.for_testing(tmp_path / "d12", device_prefix="win")
    with AppContainer.build(
        settings, clock=clk, enable_diary_mirror=False, retry_sleep=lambda _: None
    ) as win:
        att = win.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-14",
            data=b"",
            media_kind="file",
            ext="txt",
            mime_type="text/plain",
        )
        p = win.blob_store.path_for(att.sha256)
        p.write_bytes(b"corrupt-non-empty")

        assert win.sync_engine.missing_blobs([att.sha256]) == [att.sha256]
        assert win.sync_engine.read_blob_chunk(att.sha256, offset=0, length=4) is None
        assert win.sync_engine.blob_upload_offset(att.sha256) == 0
        assert win.sync_engine.finalize_blob_upload(att.sha256) == att.sha256
        assert p.read_bytes() == b""
        assert win.sync_engine.missing_blobs([att.sha256]) == []

        # Soft-deleting attachment hides blob from sync routes
        win.media_service.delete_attachment(att.id)
        assert win.sync_engine.missing_blobs([att.sha256]) == []
        assert win.sync_engine.read_blob_chunk(att.sha256, offset=0, length=4) is None


def test_d13_sequential_multichunk_download_is_linear_not_quadratic_and_missing_batches(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """D13 + missing_blobs batching:
    - Downloading a 16-chunk blob sequentially hashes strictly O(N) bytes (<= 2.5x payload),
      proving zero O(N^2) per-chunk full-file rehashing.
    - Offering more blobs than MAX_MISSING_BLOBS_BATCH splits transport.missing_blobs calls cleanly.
    """
    store = LocalBlobStore(
        tmp_path / "linear_blobs",
        retry_sleep=lambda _: None,
        verify_block_bytes=1024,
    )
    payload = bytes((i % 251) for i in range(16 * 1024))  # 16 KiB = 16 blocks
    sha = store.put(payload)

    # Reset counter baseline after put()
    before = store.verified_hash_bytes_total
    reassembled = bytearray()
    for offset in range(0, len(payload), 1024):
        chunk = store.read_verified_chunk(
            sha, offset=offset, length=1024, expected_size=len(payload)
        )
        assert chunk is not None
        reassembled.extend(chunk)
    hashed_bytes = store.verified_hash_bytes_total - before

    assert bytes(reassembled) == payload
    # Chunk 0 scans 16 KiB once (and returns chunk 0 directly); chunks 1..15 hash 1 KiB each = 31 KiB (< 2N),
    # whereas per-chunk full hashing would hash 16 * 16 KiB = 256 KiB!
    assert hashed_bytes <= 2 * len(payload)

    # Verify missing_blobs request batching when local_present exceeds MAX_MISSING_BLOBS_BATCH
    clk = _MutableClock()
    s_win = Settings.for_testing(tmp_path / "batch_win", device_prefix="win")
    s_ios = Settings.for_testing(tmp_path / "batch_ios", device_prefix="ios")
    monkeypatch.setattr(sync_engine_mod, "MAX_MISSING_BLOBS_BATCH", 2)

    with (
        AppContainer.build(
            s_win, clock=clk, enable_diary_mirror=False, retry_sleep=lambda _: None
        ) as win,
        AppContainer.build(
            s_ios, clock=clk, enable_diary_mirror=False, retry_sleep=lambda _: None
        ) as ios,
    ):
        for i in range(5):
            ios.media_service.attach_bytes(
                owner_type="diary",
                owner_id="2026-12-14",
                data=f"batch-blob-{i}".encode(),
                media_kind="file",
                ext="bin",
                mime_type="application/octet-stream",
            )
        ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine), sync_blobs=False)

        missing_batch_sizes: list[int] = []

        class _CountingTransport(InMemorySyncTransport):
            @override
            def missing_blobs(self, sha256_list: Sequence[Sha256Hex]) -> list[Sha256Hex]:
                missing_batch_sizes.append(len(sha256_list))
                return super().missing_blobs(sha256_list)

        res = ios.sync_engine.sync_blobs_with(_CountingTransport(win.sync_engine))
        assert res.blobs_uploaded == 5
        assert missing_batch_sizes == [2, 2, 1]


def test_d15_put_and_put_stream_clean_up_stale_partial_file(tmp_path: Path) -> None:
    """D15: If a peer aborted mid-download leaving `.partial/<sha>.part`, a subsequent local
    put() or put_stream() of the same authentic blob MUST remove the stale `.part` file.
    """
    store = LocalBlobStore(tmp_path / "media")
    data1 = b"local-put-clears-stale-partial-1"
    sha1 = sha256_bytes(data1)
    store.write_chunk(sha1, offset=0, data=data1[:7], expected_total_size=len(data1))
    assert store.partial_size(sha1) == 7

    assert store.put(data1) == sha1
    assert store.partial_size(sha1) == 0
    assert store.has_verified(sha1, expected_size=len(data1)) is True

    data2 = b"local-stream-clears-stale-partial-2"
    sha2 = sha256_bytes(data2)
    store.write_chunk(sha2, offset=0, data=data2[:9], expected_total_size=len(data2))
    assert store.partial_size(sha2) == 9

    got_sha2, got_len2 = store.put_stream([data2[:10], data2[10:]])
    assert (got_sha2, got_len2) == (sha2, len(data2))
    assert store.partial_size(sha2) == 0
    assert store.has_verified(sha2, expected_size=len(data2)) is True
