from __future__ import annotations

import json
import threading
import time
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any, cast

import httpx
import pytest
from fastapi.testclient import TestClient

from lifeprism.adapters.sync import HttpSyncTransport, claim_pairing_code, create_sync_app
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.sync.application import SyncCoordinator
from lifeprism.contexts.sync.domain import (
    SYNC_LEASE_GEN_HEADER,
    SYNC_PROTOCOL_HEADER,
    SYNC_PROTOCOL_VERSION,
    SYNC_SESSION_HEADER,
)
from lifeprism.infra.config import Settings
from lifeprism.shared import ConflictError, ExpectedVersion, InstanceId, format_utc_us, sha256_bytes


class _MutableClock:
    def __init__(self, start: datetime | None = None) -> None:
        self._now = start or datetime(2026, 12, 30, 10, 0, 0, tzinfo=UTC)

    def now_utc(self) -> datetime:
        return self._now

    def advance(self, seconds: int) -> None:
        self._now += timedelta(seconds=seconds)


def _open_node(tmp_path: Path, name: str, prefix: str, clk: _MutableClock) -> AppContainer:
    settings = Settings.for_testing(tmp_path / name, device_prefix=prefix)
    return AppContainer.build(settings, clock=clk, enable_diary_mirror=False)


def _save_diary(app: AppContainer, date: str, text: str) -> None:
    snap = app.diary_service.get_diary_snapshot(date)
    expected = (
        ExpectedVersion.absent(app.instance_id)
        if snap.resource_state == "absent"
        else ExpectedVersion.from_snapshot(snap.to_version_snapshot())
    )
    app.diary_service.save_diary(date, text, expected=expected)


def test_coordinator_state_machine_s3_takeover_drain_and_cancellation() -> None:
    """Verify 4-state SyncCoordinator contention, single-drainer wait, and atomic zero-count reset."""
    clk = _MutableClock()
    coord = SyncCoordinator(clock=clk, s3_enabled=True)
    peer_a = InstanceId("ios#peer-a")
    peer_b = InstanceId("ios#peer-b")

    # 1. Peer A acquires LAN session; different peer rejected while active; same peer re-acquires.
    lease_a = coord.acquire_lan_session(peer_a, ttl_seconds=60)
    assert lease_a.lease_generation == 1
    with pytest.raises(ConflictError) as exc_b:
        coord.acquire_lan_session(peer_b, ttl_seconds=60)
    assert exc_b.value.code == "SYNC_CHANNEL_BUSY"

    # Non-expired LAN session blocks S3 immediately with SYNC_CHANNEL_BUSY.
    with (
        pytest.raises(ConflictError) as exc_s3_busy,
        coord.s3_lease("s3-blocked", drain_timeout_s=0.1),
    ):
        pass
    assert exc_s3_busy.value.code == "SYNC_CHANNEL_BUSY"

    # Same peer re-acquire increments lease_generation cleanly.
    lease_a2 = coord.acquire_lan_session(peer_a, ttl_seconds=60)
    assert lease_a2.lease_generation == 2

    # 2. Hold an active commit permit, then expire the LAN session -> S3 takeover enters DRAINING,
    #    blocks competing S3/LAN callers, and acquires S3_ACTIVE once commit permit finishes!
    permit_entered = threading.Event()
    release_permit = threading.Event()
    s3_entered = threading.Event()
    s3_done = threading.Event()

    def _lan_commit_worker() -> None:
        with coord.lan_commit_permit(lease_a2.session_id, peer_a, lease_a2.lease_generation):
            permit_entered.set()
            release_permit.wait(timeout=3.0)

    def _s3_worker() -> None:
        with coord.s3_lease("s3-sync-1", drain_timeout_s=5.0):
            s3_entered.set()
            s3_done.wait(timeout=3.0)

    t_lan = threading.Thread(target=_lan_commit_worker)
    t_lan.start()
    assert permit_entered.wait(timeout=2.0)

    # Expire the LAN session while commit permit is still in flight.
    clk.advance(61)

    t_s3 = threading.Thread(target=_s3_worker)
    t_s3.start()
    deadline = time.monotonic() + 2.0
    while coord.snapshot_state()["state"] != "DRAINING" and time.monotonic() < deadline:
        time.sleep(0.01)
    assert coord.snapshot_state()["state"] == "DRAINING"
    assert not s3_entered.is_set()

    # Competing S3 & LAN callers fail fast during DRAINING (single-drainer invariant).
    with pytest.raises(ConflictError) as exc_s3_dup, coord.s3_lease("s3-dup", drain_timeout_s=0.1):
        pass
    assert exc_s3_dup.value.code == "SYNC_CHANNEL_BUSY"
    with pytest.raises(ConflictError) as exc_lan_dup:
        coord.acquire_lan_session(peer_b, ttl_seconds=60)
    assert exc_lan_dup.value.code == "SYNC_CHANNEL_BUSY"

    # Exiting commit permit wakes the single S3 drainer -> transitions to S3_ACTIVE!
    release_permit.set()
    t_lan.join(timeout=2.0)
    assert s3_entered.wait(timeout=2.0)
    assert coord.snapshot_state()["state"] == "S3_ACTIVE"

    with pytest.raises(ConflictError) as exc_active:
        coord.acquire_lan_session(peer_a, ttl_seconds=60)
    assert exc_active.value.code == "SYNC_CHANNEL_BUSY"

    s3_done.set()
    t_s3.join(timeout=2.0)
    assert coord.snapshot_state()["state"] == "IDLE"

    # 3. Drain timeout / cancellation safety: does NOT zero active counters and hands cleanup
    #    to the last exiting permit, returning cleanly to IDLE once permit exits!
    lease_a3 = coord.acquire_lan_session(peer_a, ttl_seconds=60)
    permit2_entered = threading.Event()
    release_permit2 = threading.Event()

    def _lan_commit_worker2() -> None:
        with coord.lan_commit_permit(lease_a3.session_id, peer_a, lease_a3.lease_generation):
            permit2_entered.set()
            release_permit2.wait(timeout=3.0)

    t_lan2 = threading.Thread(target=_lan_commit_worker2)
    t_lan2.start()
    assert permit2_entered.wait(timeout=2.0)
    clk.advance(61)

    with pytest.raises(ConflictError) as exc_to, coord.s3_lease("s3-timeout", drain_timeout_s=0.05):
        pass
    assert exc_to.value.code == "SYNC_CHANNEL_DRAIN_TIMEOUT"
    snap = coord.snapshot_state()
    assert snap["state"] == "DRAINING"
    assert snap["commit_permits_active"] == 1

    # Once the in-flight permit finishes, DRAINING resets atomically to IDLE!
    release_permit2.set()
    t_lan2.join(timeout=2.0)
    assert coord.snapshot_state()["state"] == "IDLE"
    assert coord.snapshot_state()["commit_permits_active"] == 0


def test_coordinator_60s_expiry_blocks_lan_commit_permit_and_rolls_back_sqlite(
    tmp_path: Path,
) -> None:
    """Verify an expired LAN session lease is rejected at SQLite COMMIT via lan_commit_permit."""
    clk = _MutableClock()
    with _open_node(tmp_path, "win", "win", clk) as app:
        peer = InstanceId("ios#phone-1")
        lease = app.sync_coordinator.acquire_lan_session(peer, ttl_seconds=60)
        # Advance clock past 60s expiry BEFORE SQLite COMMIT!
        clk.advance(61)

        with (
            pytest.raises(ConflictError) as exc_exp,
            app.db.transaction(
                before_commit=lambda: app.sync_coordinator.lan_commit_permit(
                    lease.session_id, peer, lease.lease_generation
                )
            ) as conn,
        ):
            conn.execute(
                "INSERT OR REPLACE INTO local_meta(key, value) VALUES ('expired_probe', '1')"
            )
        assert exc_exp.value.code == "LAN_SESSION_EXPIRED"

        # Confirm SQLite rolled back atomically!
        with app.db.read() as conn:
            row = conn.execute(
                "SELECT value FROM local_meta WHERE key = 'expired_probe'"
            ).fetchone()
            assert row is None


def test_lan_http_sessions_legacy_compatibility_and_s3_enforcement(tmp_path: Path) -> None:
    """Verify /sync/v1/sessions/* routes, 4 KiB cap, no-store, legacy drain & 409 LAN_SESSION_REQUIRED."""
    clk = _MutableClock()
    with (
        _open_node(tmp_path, "win", "win", clk) as win,
        _open_node(tmp_path, "ios", "ios", clk) as ios,
    ):
        sync_app = create_sync_app(win)
        client = cast(httpx.Client, TestClient(sync_app, base_url="http://127.0.0.1"))

        ch = win.pairing_service.create_challenge()
        claimed = claim_pairing_code(
            client=client,
            pair_code=ch.pair_code,
            client_instance_id=ios.instance_id,
            display_name="My iPhone",
        )
        auth_headers = {
            "Authorization": f"Bearer {claimed.bearer_token}",
            SYNC_PROTOCOL_HEADER: str(SYNC_PROTOCOL_VERSION),
        }

        # 1. Oversized (> 4 KiB) session request rejected with 413.
        oversized = client.post(
            "/sync/v1/sessions/acquire",
            headers={**auth_headers, "Content-Type": "application/json"},
            content=b'{"pad":"' + b"x" * 5000 + b'"}',
        )
        assert oversized.status_code == 413

        # 2. Acquire / Heartbeat / Release succeed with Cache-Control: no-store.
        acq = client.post(
            "/sync/v1/sessions/acquire",
            headers=auth_headers,
            json={"ttl_seconds": 60},
        )
        assert acq.status_code == 200
        assert "no-store" in acq.headers.get("cache-control", "").lower()
        body = cast(dict[str, Any], acq.json())
        sid = str(body["session_id"])
        gen = int(body["lease_generation"])

        hb = client.post(
            "/sync/v1/sessions/heartbeat",
            headers=auth_headers,
            json={"session_id": sid, "lease_generation": gen, "ttl_seconds": 60},
        )
        assert hb.status_code == 200
        assert "no-store" in hb.headers.get("cache-control", "").lower()

        rel = client.post(
            "/sync/v1/sessions/release",
            headers=auth_headers,
            json={"session_id": sid, "lease_generation": gen},
        )
        assert rel.status_code == 200

        # 3. When S3 is NOT enabled, legacy sessionless GET /changes still works cleanly.
        assert not win.sync_coordinator.s3_enabled
        changes_params = {"since_seq": "0", "client_instance_id": str(ios.instance_id)}
        legacy_ok = client.get("/sync/v1/changes", params=changes_params, headers=auth_headers)
        assert legacy_ok.status_code == 200

        # 4. When S3 IS enabled, sessionless GET /changes is rejected with 409 LAN_SESSION_REQUIRED!
        win.sync_coordinator.set_s3_enabled(True)
        rejected = client.get("/sync/v1/changes", params=changes_params, headers=auth_headers)
        assert rejected.status_code == 409
        assert cast(dict[str, Any], rejected.json())["code"] == "LAN_SESSION_REQUIRED"

        # 5. Full HttpSyncTransport bidirectional sync automatically acquires/releases LAN session!
        _save_diary(win, "2026-12-30", "Hello over explicit LAN session")
        transport = HttpSyncTransport(client=client, bearer_token=claimed.bearer_token)
        summary = ios.sync_engine.sync_with(transport)
        assert summary.pulled_rows >= 1
        assert win.sync_coordinator.snapshot_state()["state"] == "IDLE"
        diary = ios.diary_service.get_diary("2026-12-30")
        assert diary is not None
        assert diary.content_md == "Hello over explicit LAN session"

        # 6. Verify blob finalize with expired session header returns 409 and does NOT finalize.
        acq2 = client.post(
            "/sync/v1/sessions/acquire",
            headers=auth_headers,
            json={"ttl_seconds": 60},
        )
        b2 = cast(dict[str, Any], acq2.json())
        sid2 = str(b2["session_id"])
        gen2 = int(b2["lease_generation"])
        blob_bytes = b"media-payload-expire"
        sha = str(sha256_bytes(blob_bytes))
        now = str(format_utc_us(clk.now_utc()))
        with win.db.transaction() as conn:
            seq = win.db.next_sync_seq()
            conn.execute(
                """INSERT INTO media_attachments (
                       id, owner_type, owner_id, sha256, media_kind, ext, mime_type,
                       size_bytes, sort_order, created_at, updated_at, updated_by,
                       deleted_at, received_from_peer, sync_seq
                   ) VALUES ('att-exp-1', 'diary', '2026-12-30', ?, 'image', 'png', 'image/png',
                             ?, 0, ?, ?, ?, NULL, ?, ?)""",
                (sha, len(blob_bytes), now, now, str(ios.instance_id), str(ios.instance_id), seq),
            )
        sess_headers = {
            **auth_headers,
            SYNC_SESSION_HEADER: sid2,
            SYNC_LEASE_GEN_HEADER: str(gen2),
        }
        put_chunk = client.put(
            f"/sync/v1/blobs/{sha}/chunks?offset=0",
            headers=sess_headers,
            content=blob_bytes,
        )
        assert put_chunk.status_code == 200
        clk.advance(61)
        fin = client.post(
            f"/sync/v1/blobs/{sha}/finalize",
            headers=sess_headers,
        )
        assert fin.status_code == 409
        assert not win.blob_store.has_verified(
            sha256_bytes(blob_bytes), expected_size=len(blob_bytes)
        )


def test_continuous_chat_snapshot_commit_permit_rejects_expired_lease(tmp_path: Path) -> None:
    """Verify finalize_partial for a chat snapshot checks permit across snapshot+live replace+COMMIT."""
    clk = _MutableClock()
    with _open_node(tmp_path, "win", "win", clk) as app:
        now = str(format_utc_us(clk.now_utc()))
        sid = "019a0000-0000-7000-8000-000000000001"
        tid = "019a0000-0000-7000-8000-000000000002"
        lines = [
            {
                "type": "meta_data",
                "format_version": 1,
                "session_id": tid,
                "name": "Test",
                "extra": {"lifeprism": {"version": 1, "session_id": sid}},
            },
            {
                "type": "turn/start",
                "seq": 1,
                "turn": 1,
                "uuid": "019a0000-0000-7000-8000-0000000000a1",
                "timestamp": now,
                "data": {
                    "extra": {
                        "lifeprism": {
                            "run_id": "run-1",
                            "created_at": now,
                            "question": "hi",
                            "reference": None,
                        }
                    }
                },
            },
            {
                "type": "user/message",
                "seq": 2,
                "turn": 1,
                "uuid": "019a0000-0000-7000-8000-0000000000a2",
                "timestamp": now,
                "data": {"message": {"content": "hi"}},
            },
            {
                "type": "assistant/message",
                "seq": 3,
                "turn": 1,
                "uuid": "019a0000-0000-7000-8000-0000000000a3",
                "timestamp": now,
                "data": {"message": {"content": "hello"}},
            },
            {
                "type": "turn/end",
                "seq": 4,
                "turn": 1,
                "uuid": "019a0000-0000-7000-8000-0000000000a4",
                "timestamp": now,
                "data": {
                    "reason_type": "success",
                    "extra": {
                        "lifeprism": {
                            "state": "completed",
                            "error": "",
                            "input_tokens": 1,
                            "output_tokens": 1,
                        }
                    },
                },
            },
        ]
        jsonl = ("".join(json.dumps(row, separators=(",", ":")) + "\n" for row in lines)).encode(
            "utf-8"
        )
        sha = sha256_bytes(jsonl)

        with app.db.transaction() as conn:
            seq = app.db.next_sync_seq()
            conn.execute(
                """INSERT INTO chat_session_files (
                       id, trace_id, sha256, size_bytes, format_version, created_at, updated_at,
                       updated_by, deleted_at, received_from_peer, sync_seq
                   ) VALUES (?, ?, ?, ?, 1, ?, ?, 'ios#1', NULL, 'ios#1', ?)""",
                (sid, tid, str(sha), len(jsonl), now, now, seq),
            )

        peer = InstanceId("ios#1")
        lease = app.sync_coordinator.acquire_lan_session(peer, ttl_seconds=60)
        app.sync_blobs.write_chunk(sha, offset=0, data=jsonl, expected_total_size=len(jsonl))
        clk.advance(65)

        with pytest.raises(ConflictError) as exc_exp:
            app.sync_blobs.finalize_partial(
                sha,
                expected_total_size=len(jsonl),
                commit_permit_factory=lambda: app.sync_coordinator.lan_commit_permit(
                    lease.session_id, peer, lease.lease_generation
                ),
            )
        assert exc_exp.value.code == "LAN_SESSION_EXPIRED"
        # Snapshot must NOT have been finalized or installed!
        assert not app.sync_blobs.has_verified_in_partition(
            "session_snapshot", sha, expected_size=len(jsonl)
        )
