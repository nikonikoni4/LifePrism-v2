from __future__ import annotations

import asyncio
import secrets
import sqlite3
from datetime import UTC, datetime, timedelta
from pathlib import Path
from types import SimpleNamespace

import pytest
from fastapi.testclient import TestClient

from lifeprism.adapters.http import SyncHostRuntimeInfo, create_http_app
from lifeprism.adapters.sync import create_sync_app
from lifeprism.bootstrap import AppContainer
from lifeprism.infra import sync_requests
from lifeprism.infra.config import Settings


class _MutableClock:
    def __init__(self, start: datetime | None = None) -> None:
        self._now = start or datetime(2026, 12, 25, 12, 0, 0, tzinfo=UTC)

    def now_utc(self) -> datetime:
        return self._now

    def advance(self, seconds: int) -> None:
        self._now += timedelta(seconds=seconds)


@pytest.fixture
def request_clock(monkeypatch: pytest.MonkeyPatch) -> _MutableClock:
    clock = _MutableClock()
    # Advance the coordinator's monotonic deadlines without touching asyncio's own clock.
    timer = SimpleNamespace(monotonic=lambda: clock.now_utc().timestamp())
    monkeypatch.setattr(sync_requests, "time", timer)
    return clock


def _pair(host: AppContainer, lan: TestClient, instance: str) -> dict[str, str]:
    challenge = host.pairing_service.create_challenge()
    response = lan.post(
        "/sync/v1/pair/claim",
        json={
            "pair_code": challenge.pair_code,
            "display_name": instance,
            "client_instance_id": instance,
        },
    )
    assert response.status_code == 201
    return {
        "Authorization": "Bearer " + response.json()["bearer_token"],
        "X-LifePrism-Sync-Protocol": "2",
    }


def test_only_claimant_can_complete_request_and_late_receipts_cannot_replace_new_request(
    tmp_path: Path,
    request_clock: _MutableClock,
) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path), clock=request_clock) as host,
        TestClient(create_sync_app(host)) as lan,
    ):
        a = _pair(host, lan, "ios#aaaaaaaaaaaa")
        b = _pair(host, lan, "ios#bbbbbbbbbbbb")
        requests = host.sync_requests
        complete = "/sync/v1/sync-requests/complete"
        wait = "/sync/v1/sync-requests/wait?timeout=0"
        receipt = {
            "request_id": requests.create_request().request_id,
            "status": "completed",
            "converged": False,
        }
        assert lan.post(complete, headers=a, json=receipt).status_code == 409
        request_clock.advance(31)
        assert lan.post(complete, headers=a, json=receipt).status_code == 409
        assert lan.get(wait, headers=a).json()["request"] is None

        receipt["request_id"] = requests.create_request().request_id
        assert lan.get(wait, headers=a).json()["request"]["request_id"] == receipt["request_id"]
        assert lan.post(complete, headers=b, json=receipt).status_code == 409
        request_clock.advance(121)
        expired = requests.current_status()
        assert expired is not None
        assert expired.state == "expired"
        assert lan.post(complete, headers=b, json=receipt).status_code == 409
        late = lan.post(complete, headers=a, json=receipt).json()
        assert late["state"] == "completed"
        assert late["summary"]["converged"] is False
        assert lan.post(complete, headers=a, json={**receipt, "status": "failed"}).json() == late
        fresh = requests.create_request()
        assert lan.post(complete, headers=a, json=receipt).status_code == 404
        assert lan.get(wait, headers=a).json()["request"]["request_id"] == fresh.request_id
        requests.cancel_request()
        receipt["request_id"] = fresh.request_id
        assert lan.post(complete, headers=a, json=receipt).json()["state"] == "cancelled"


def test_another_devices_push_cannot_renew_or_finish_legacy_pull(
    tmp_path: Path,
    request_clock: _MutableClock,
) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path), clock=request_clock) as host,
        TestClient(create_sync_app(host)) as lan,
    ):
        a = _pair(host, lan, "ios#aaaaaaaaaaaa")
        b = _pair(host, lan, "ios#bbbbbbbbbbbb")
        created = host.sync_requests.create_request()
        changes: dict[str, object] = {
            "from_instance_id": "ios#bbbbbbbbbbbb",
            "max_seq": 0,
            "tables": {},
        }
        assert lan.post("/sync/v1/changes", headers=b, json=changes).status_code == 200
        assert host.sync_requests.current_status() == created
        assert (
            lan.get(
                "/sync/v1/changes",
                headers=a,
                params={
                    "client_instance_id": "ios#aaaaaaaaaaaa",
                    "since_seq": 0,
                },
            ).status_code
            == 200
        )
        request_clock.advance(90)
        before = host.sync_requests.current_status()
        assert before is not None
        assert before.state == "syncing"
        assert lan.post("/sync/v1/changes", headers=b, json=changes).status_code == 200
        assert host.sync_requests.current_status() == before
        request_clock.advance(31)
        expired = host.sync_requests.current_status()
        assert expired is not None
        assert expired.state == "expired"


def test_only_claimants_successful_blob_reads_renew_sync_wait(
    tmp_path: Path,
    request_clock: _MutableClock,
) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path), clock=request_clock) as host,
        TestClient(create_sync_app(host)) as lan,
    ):
        a = _pair(host, lan, "ios#aaaaaaaaaaaa")
        b = _pair(host, lan, "ios#bbbbbbbbbbbb")
        media = host.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-25",
            data=b"test",
            media_kind="audio",
            ext="m4a",
            mime_type="audio/mp4",
        )
        chunks = f"/sync/v1/blobs/{media.sha256}/chunks?offset=0&length=4"
        requests = host.sync_requests
        created = requests.create_request()
        assert lan.get(chunks, headers=a).content == b"test"
        assert requests.current_status() == created
        offer = lan.get("/sync/v1/sync-requests/wait?timeout=0", headers=a)
        assert offer.json()["request"]["request_id"] == created.request_id
        request_clock.advance(100)
        assert lan.get(chunks, headers=a).content == b"test"
        request_clock.advance(100)
        current = requests.current_status()
        assert current is not None
        assert current.state == "syncing"
        assert lan.get(chunks, headers=b).content == b"test"
        assert lan.get(chunks.replace("length=4", "length=0"), headers=a).is_error
        assert requests.current_status() == current
        request_clock.advance(21)
        assert lan.get(chunks, headers=a).content == b"test"
        expired = requests.current_status()
        assert expired is not None
        assert expired.state == "expired"


def test_sync_revisions_publish_only_committed_rows_and_finalized_media(
    tmp_path: Path,
    request_clock: _MutableClock,
) -> None:
    with (
        AppContainer.build(
            Settings.for_testing(tmp_path / "host"), clock=request_clock, enable_diary_mirror=False
        ) as host,
        AppContainer.build(Settings.for_testing(tmp_path / "phone"), clock=request_clock) as phone,
        TestClient(create_sync_app(host)) as lan,
        TestClient(
            create_http_app(host, allow_insecure_no_auth=True), base_url="http://127.0.0.1"
        ) as local,
    ):
        a = _pair(host, lan, phone.instance_id)
        data = b"test"
        media = phone.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-25",
            data=data,
            media_kind="audio",
            ext="m4a",
            mime_type="audio/mp4",
        )
        day = "2026-12-25"
        phone.diary_service.save_diary(
            day, "test", expected=phone.diary_service.get_diary_snapshot(day).to_expected_version()
        )
        health = "/api/v1/health"
        assert local.get(health).json()["sync_revisions"] == {}
        batch = phone.sync_store.get_changes_page(0, host.instance_id, for_push=True).batch
        with host.db.transaction() as conn:
            conn.execute(
                "CREATE TRIGGER fail_upload BEFORE INSERT ON media_attachments "
                "BEGIN SELECT RAISE(ABORT, 'fixture rollback'); END"
            )
        with pytest.raises(sqlite3.IntegrityError, match="fixture rollback"):
            host.sync_engine.handle_push(batch)
        assert local.get(health).json()["sync_revisions"] == {}
        with host.db.transaction() as conn:
            conn.execute("DROP TRIGGER fail_upload")
        host.sync_engine.handle_push(batch)
        assert local.get(health).json()["sync_revisions"] == {"diary": 1, "media": 1}
        host.sync_engine.handle_push(batch)
        assert local.get(health).json()["sync_revisions"] == {"diary": 1, "media": 1}

        requests = host.sync_requests
        created = requests.create_request()
        url = f"/sync/v1/blobs/{media.sha256}"
        assert lan.get(url + "/upload-offset", headers=a).status_code == 200
        assert requests.current_status() == created
        offer = lan.get("/sync/v1/sync-requests/wait?timeout=0", headers=a)
        assert offer.json()["request"]["request_id"] == created.request_id
        assert lan.post(url + "/finalize", headers=a).is_error
        assert local.get(health).json()["sync_revisions"]["media"] == 1
        request_clock.advance(100)
        assert lan.put(url + "/chunks?offset=0", headers=a, content=data).status_code == 200
        assert local.get(health).json()["sync_revisions"]["media"] == 1
        request_clock.advance(100)
        assert lan.post(url + "/finalize", headers=a).status_code == 200
        assert local.get(health).json()["sync_revisions"] == {"diary": 1, "media": 2}
        request_clock.advance(100)
        current = requests.current_status()
        assert current is not None
        assert current.state == "syncing"


def test_sync_request_requires_enabled_host_and_paired_peers(tmp_path: Path) -> None:
    clock = _MutableClock()
    settings = Settings.for_testing(tmp_path / "win-req-guard", device_prefix="win")
    with AppContainer.build(settings, clock=clock, enable_diary_mirror=False) as container:
        admin_token = secrets.token_urlsafe(16)
        headers = {"X-LifePrism-Token": admin_token}

        disabled_app = create_http_app(
            container,
            local_api_token=admin_token,
            sync_host_info=SyncHostRuntimeInfo(enabled=False),
        )
        with TestClient(disabled_app, base_url="http://127.0.0.1") as client:
            resp = client.post("/api/v1/sync/requests", headers=headers)
            assert resp.status_code == 409
            assert resp.json()["code"] == "SYNC_HOST_DISABLED"

        enabled_app = create_http_app(
            container,
            local_api_token=admin_token,
            sync_host_info=SyncHostRuntimeInfo(enabled=True, port=64306),
        )
        with TestClient(enabled_app, base_url="http://127.0.0.1") as client:
            resp = client.post("/api/v1/sync/requests", headers=headers)
            assert resp.status_code == 409
            assert resp.json()["code"] == "NO_PAIRED_PEERS"
            assert client.get("/api/v1/sync/requests/current", headers=headers).json() is None


def test_sync_request_long_poll_wakeup_complete_and_online_status(tmp_path: Path) -> None:
    clock = _MutableClock()
    settings = Settings.for_testing(tmp_path / "win-req-wake", device_prefix="win")
    with AppContainer.build(settings, clock=clock, enable_diary_mirror=False) as container:
        sync_app = create_sync_app(container)
        admin_token = secrets.token_urlsafe(16)
        http_app = create_http_app(
            container,
            local_api_token=admin_token,
            sync_host_info=SyncHostRuntimeInfo(enabled=True, port=64306),
        )
        challenge = container.pairing_service.create_challenge()

        with (
            TestClient(sync_app) as sync_client,
            TestClient(http_app, base_url="http://127.0.0.1") as http_client,
        ):
            claim = sync_client.post(
                "/sync/v1/pair/claim",
                json={
                    "pair_code": challenge.pair_code,
                    "display_name": "iPhone Wake",
                    "client_instance_id": "ios#wake00000001",
                },
            )
            assert claim.status_code == 201
            peer_id = claim.json()["peer_id"]
            token = claim.json()["bearer_token"]
            sync_headers = {"Authorization": f"Bearer {token}"}
            admin_headers = {"X-LifePrism-Token": admin_token}

            # Initially offline until watcher connects.
            peers_before = http_client.get(
                "/api/v1/sync/pairing/peers", headers=admin_headers
            ).json()
            assert peers_before[0]["is_online"] is False

            # Run an async waiter concurrently with create_request() to verify instant wakeup & is_online.
            async def _wait_and_wake() -> None:
                wait_task = asyncio.create_task(
                    container.sync_requests.wait_for_request(
                        peer_id=peer_id,
                        peer_name="iPhone Wake",
                        remote_ip="192.168.1.42",
                        timeout_seconds=10.0,
                    )
                )
                for _ in range(30):
                    if container.sync_requests.is_peer_online(peer_id):
                        break
                    await asyncio.sleep(0.01)
                assert container.sync_requests.is_peer_online(peer_id) is True

                created = container.sync_requests.create_request()
                assert created.state == "pending"
                # Idempotent second create returns the same active request.
                created_again = container.sync_requests.create_request()
                assert created_again.request_id == created.request_id

                offer = await asyncio.wait_for(wait_task, timeout=2.0)
                assert offer is not None
                assert offer.request_id == created.request_id
                assert container.sync_requests.is_peer_online(peer_id) is False

                in_flight = container.sync_requests.current_status()
                assert in_flight is not None
                assert in_flight.state == "syncing"
                assert in_flight.peer_name == "iPhone Wake"
                assert in_flight.peer_ip == "192.168.1.42"

            asyncio.run(_wait_and_wake())

            current_id = http_client.get(
                "/api/v1/sync/requests/current", headers=admin_headers
            ).json()["request_id"]

            # iOS posts completion summary back over /sync/v1/sync-requests/complete.
            complete_resp = sync_client.post(
                "/sync/v1/sync-requests/complete",
                headers=sync_headers,
                json={
                    "request_id": current_id,
                    "status": "completed",
                    "pulled_rows": 4,
                    "pushed_rows": 2,
                    "blobs_downloaded": 1,
                    "blobs_uploaded": 0,
                    "converged": True,
                },
            )
            assert complete_resp.status_code == 200
            done = complete_resp.json()
            assert done["state"] == "completed"
            assert done["summary"] == {
                "pulled_rows": 4,
                "pushed_rows": 2,
                "blobs_downloaded": 1,
                "blobs_uploaded": 0,
                "converged": True,
            }

            current_after = http_client.get(
                "/api/v1/sync/requests/current", headers=admin_headers
            ).json()
            assert current_after["state"] == "completed"
            assert current_after["summary"]["pulled_rows"] == 4
            assert current_after["completed_at"] is not None

            # Wait route with timeout=0 returns null cleanly when nothing pending.
            idle_wait = sync_client.get(
                "/sync/v1/sync-requests/wait",
                params={"timeout": 0},
                headers=sync_headers,
            )
            assert idle_wait.status_code == 200
            assert idle_wait.json() == {"request": None}


def test_sync_request_cancel_expiry_legacy_fallback_and_close(tmp_path: Path) -> None:
    clock = _MutableClock()
    settings = Settings.for_testing(tmp_path / "win-req-edge", device_prefix="win")
    with AppContainer.build(settings, clock=clock, enable_diary_mirror=False) as container:
        sync_app = create_sync_app(container)
        admin_token = secrets.token_urlsafe(16)
        http_app = create_http_app(
            container,
            local_api_token=admin_token,
            sync_host_info=SyncHostRuntimeInfo(enabled=True, port=64306),
        )
        challenge = container.pairing_service.create_challenge()

        with (
            TestClient(sync_app) as sync_client,
            TestClient(http_app, base_url="http://127.0.0.1") as http_client,
        ):
            claim = sync_client.post(
                "/sync/v1/pair/claim",
                json={
                    "pair_code": challenge.pair_code,
                    "display_name": "iPhone Legacy",
                    "client_instance_id": "ios#legacy000001",
                },
            )
            assert claim.status_code == 201
            peer_id = claim.json()["peer_id"]
            token = claim.json()["bearer_token"]
            sync_headers = {
                "Authorization": f"Bearer {token}",
                "X-LifePrism-Sync-Protocol": "2",
            }
            admin_headers = {"X-LifePrism-Token": admin_token}

            # 1. Cancel pending request.
            created = http_client.post("/api/v1/sync/requests", headers=admin_headers)
            assert created.status_code == 201
            cancelled = http_client.post("/api/v1/sync/requests/cancel", headers=admin_headers)
            assert cancelled.status_code == 200
            assert cancelled.json()["state"] == "cancelled"

            # 2. Legacy client (no watcher) manually pulls then pushes -> completes pending request.
            created2 = http_client.post("/api/v1/sync/requests", headers=admin_headers)
            assert created2.status_code == 201
            pull_resp = sync_client.get(
                "/sync/v1/changes",
                params={"client_instance_id": "ios#legacy000001", "since_seq": 0},
                headers=sync_headers,
            )
            assert pull_resp.status_code == 200
            assert (
                http_client.get("/api/v1/sync/requests/current", headers=admin_headers).json()[
                    "state"
                ]
                == "syncing"
            )
            push_resp = sync_client.post(
                "/sync/v1/changes",
                headers=sync_headers,
                json={"from_instance_id": "ios#legacy000001", "max_seq": 0, "tables": {}},
            )
            assert push_resp.status_code == 200
            assert (
                http_client.get("/api/v1/sync/requests/current", headers=admin_headers).json()[
                    "state"
                ]
                == "completed"
            )

            # 3. Expiry after TTL elapsed.
            created3 = http_client.post("/api/v1/sync/requests", headers=admin_headers)
            assert created3.status_code == 201
            clock.advance(35)
            expired = http_client.get("/api/v1/sync/requests/current", headers=admin_headers).json()
            assert expired["state"] == "expired"
            assert expired["remaining_seconds"] == 0

            # 4. Closing wakes any active long-poll waiter immediately (for fast shutdown).
            async def _close_wakes_waiter() -> None:
                task = asyncio.create_task(
                    container.sync_requests.wait_for_request(
                        peer_id=peer_id,
                        peer_name="iPhone Legacy",
                        remote_ip="192.168.1.9",
                        timeout_seconds=20.0,
                    )
                )
                for _ in range(30):
                    if container.sync_requests.is_peer_online(peer_id):
                        break
                    await asyncio.sleep(0.01)
                container.sync_requests.close()
                result = await asyncio.wait_for(task, timeout=1.0)
                assert result is None

            asyncio.run(_close_wakes_waiter())
