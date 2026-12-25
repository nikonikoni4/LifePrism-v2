from __future__ import annotations

import asyncio
import secrets
from datetime import UTC, datetime, timedelta
from pathlib import Path

from fastapi.testclient import TestClient

from lifeprism.adapters.http import SyncHostRuntimeInfo, create_http_app
from lifeprism.adapters.sync import create_sync_app
from lifeprism.bootstrap import AppContainer
from lifeprism.infra.config import Settings


class _MutableClock:
    def __init__(self, start: datetime | None = None) -> None:
        self._now = start or datetime(2026, 12, 25, 12, 0, 0, tzinfo=UTC)

    def now_utc(self) -> datetime:
        return self._now

    def advance(self, seconds: int) -> None:
        self._now += timedelta(seconds=seconds)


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
