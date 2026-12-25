from __future__ import annotations

import asyncio
import secrets
from collections.abc import Sequence
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any

import pytest
from fastapi.testclient import TestClient

from lifeprism.adapters.http import create_http_app
from lifeprism.adapters.sync import create_sync_app
from lifeprism.bootstrap import AppContainer
from lifeprism.infra.config import Settings
from lifeprism.runtime import BackendRuntime, RuntimeConfig
from lifeprism.shared import InstanceId


class _MutableClock:
    def __init__(self, start: datetime | None = None) -> None:
        self._now = start or datetime(2026, 12, 25, 10, 0, 0, tzinfo=UTC)

    def now_utc(self) -> datetime:
        return self._now

    def advance(self, seconds: int) -> None:
        self._now += timedelta(seconds=seconds)


class _FakeAsyncZeroconf:
    def __init__(self, interfaces: Sequence[str], log: list[tuple[str, tuple[str, ...]]]) -> None:
        self._interfaces = tuple(interfaces)
        self._log = log

    async def async_register_service(self, info: Any) -> None:
        self._log.append(("register", tuple(info.parsed_addresses())))

    async def async_update_service(self, info: Any) -> None:
        self._log.append(("update", tuple(info.parsed_addresses())))

    async def async_unregister_service(self, info: Any) -> None:
        self._log.append(("unregister", tuple(info.parsed_addresses())))

    async def async_close(self) -> None:
        self._log.append(("close", self._interfaces))


def test_peer_live_activity_tracks_unthrottled_hello_sync_and_clears_on_revoke(
    tmp_path: Path,
) -> None:
    clock = _MutableClock()
    settings = Settings.for_testing(tmp_path / "win-node", device_prefix="win")
    with AppContainer.build(settings, clock=clock, enable_diary_mirror=False) as container:
        sync_app = create_sync_app(container)
        admin_token = secrets.token_urlsafe(16)
        http_app = create_http_app(container, local_api_token=admin_token)
        challenge = container.pairing_service.create_challenge()

        with (
            TestClient(sync_app) as sync_client,
            TestClient(http_app, base_url="http://127.0.0.1") as http_client,
        ):
            claim_resp = sync_client.post(
                "/sync/v1/pair/claim",
                json={
                    "pair_code": challenge.pair_code,
                    "display_name": "iPhone Live",
                    "client_instance_id": "ios#peerlive0001",
                },
            )
            assert claim_resp.status_code == 201
            token = claim_resp.json()["bearer_token"]
            peer_id = claim_resp.json()["peer_id"]
            headers = {"Authorization": f"Bearer {token}"}
            admin_headers = {"X-LifePrism-Token": admin_token}

            # Advance only 3 seconds (< 60s SQLite throttle) and call /sync/v1/hello.
            clock.advance(3)
            hello_resp = sync_client.get("/sync/v1/hello", headers=headers)
            assert hello_resp.status_code == 200

            peers_resp = http_client.get("/api/v1/sync/pairing/peers", headers=admin_headers)
            assert peers_resp.status_code == 200
            peers = peers_resp.json()
            assert len(peers) == 1
            p0 = peers[0]
            assert p0["peer_id"] == peer_id
            assert p0["last_hello_at"] == "2026-12-25T10:00:03.000000Z"
            assert p0["last_activity_at"] == "2026-12-25T10:00:03.000000Z"
            assert p0["last_sync_at"] is None
            assert p0["last_remote_ip"] is not None

            # Advance another 2 seconds and execute a real pull on /sync/v1/changes.
            clock.advance(2)
            pull_resp = sync_client.get(
                "/sync/v1/changes",
                params={"client_instance_id": "ios#peerlive0001", "since_seq": 0},
                headers={**headers, "X-LifePrism-Sync-Protocol": "2"},
            )
            assert pull_resp.status_code == 200

            peers_after_sync = http_client.get(
                "/api/v1/sync/pairing/peers", headers=admin_headers
            ).json()
            assert peers_after_sync[0]["last_sync_at"] == "2026-12-25T10:00:05.000000Z"
            assert peers_after_sync[0]["last_hello_at"] == "2026-12-25T10:00:03.000000Z"
            assert peers_after_sync[0]["last_activity_at"] == "2026-12-25T10:00:05.000000Z"

            # Revoking peer clears its live activity snapshot cleanly.
            revoke_resp = http_client.delete(
                f"/api/v1/sync/pairing/peers/{peer_id}", headers=admin_headers
            )
            assert revoke_resp.status_code == 200
            revoked_activity = container.pairing_service.get_peer_activity(peer_id)
            assert revoked_activity.last_activity_at is None
            assert revoked_activity.last_hello_at is None
            assert revoked_activity.last_sync_at is None


def test_backend_runtime_auto_refreshes_mdns_when_lan_ip_changes(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import lifeprism.runtime as runtime_mod

    current_ips: list[tuple[str, ...]] = [("192.168.10.2",)]
    mdns_events: list[tuple[str, tuple[str, ...]]] = []

    monkeypatch.setattr(
        runtime_mod,
        "select_lan_ipv4_addresses",
        lambda: current_ips[0],
    )
    import lifeprism.adapters.sync.mdns as mdns_mod

    monkeypatch.setattr(
        mdns_mod,
        "select_lan_ipv4_addresses",
        lambda: current_ips[0],
    )

    async def _run() -> None:
        settings = Settings.for_testing(tmp_path / "win-watch", device_prefix="win")
        cfg = RuntimeConfig(
            settings=settings,
            local_port=0,
            sync_port=0,
            sync_enabled=True,
            mdns_enabled=True,
            mdns_addresses=None,
            enable_diary_mirror=False,
            mirror_retry_interval_s=0.0,
            sync_network_watch_interval_s=0.05,
        )
        runtime = BackendRuntime(
            cfg,
            async_zeroconf_factory=lambda ifaces: _FakeAsyncZeroconf(ifaces, mdns_events),
        )
        endpoints = await runtime.start()
        try:
            assert endpoints.lan_addresses == ("192.168.10.2",)
            assert ("register", ("192.168.10.2",)) in mdns_events

            # Simulate Windows switching Wi-Fi / DHCP address while running.
            current_ips[0] = ("192.168.20.8",)
            for _ in range(40):
                if runtime.endpoints is not None and runtime.endpoints.lan_addresses == (
                    "192.168.20.8",
                ):
                    break
                await asyncio.sleep(0.05)

            assert runtime.endpoints is not None
            assert runtime.endpoints.lan_addresses == ("192.168.20.8",)
            assert ("register", ("192.168.20.8",)) in mdns_events
        finally:
            await runtime.stop()

    asyncio.run(_run())
    assert InstanceId("win#123456789012")
