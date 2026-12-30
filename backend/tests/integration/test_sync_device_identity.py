from __future__ import annotations

import json
from pathlib import Path

from fastapi.testclient import TestClient

from lifeprism.adapters.http.app import create_http_app
from lifeprism.adapters.sync.host import create_sync_app
from lifeprism.adapters.sync.wire import SyncHelloWire
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.sync.domain import (
    KnownDevice,
    format_device_label,
    validate_device_name,
)
from lifeprism.infra.config import Settings
from lifeprism.shared import ExpectedVersion, InstanceId, UtcTimestamp


def test_device_name_validation_and_duplicate_disambiguation() -> None:
    assert validate_device_name("  家用台式机  ") == "家用台式机"
    assert len(validate_device_name("测" * 64)) == 64

    for bad in ("", "   ", "bad\x00name", "bad\nname", "a" * 65):
        try:
            validate_device_name(bad)
        except ValueError:
            pass
        else:
            raise AssertionError(f"Expected ValueError for {bad!r}")

    ts = UtcTimestamp("2026-12-30T00:00:00.000000Z")
    known = [
        KnownDevice(
            scope="local",
            instance_id=InstanceId("win#111111aaaaaa"),
            display_name="My Device",
            platform="windows",
            updated_at=ts,
        ),
        KnownDevice(
            scope="lan",
            instance_id=InstanceId("ios#222222bbbbbb"),
            display_name="my device",
            platform="ios",
            updated_at=ts,
        ),
        KnownDevice(
            scope="lan",
            instance_id=InstanceId("ios#333333cccccc"),
            display_name="主力 iPhone",
            platform="ios",
            updated_at=ts,
        ),
    ]
    assert format_device_label("win#111111aaaaaa", known) == "My Device (111111)"
    assert format_device_label("ios#222222bbbbbb", known) == "my device (222222)"
    assert format_device_label("ios#333333cccccc", known) == "主力 iPhone"
    assert format_device_label("ios#unknown000000", known) == "ios#unknown000000"


def test_local_device_rename_preserves_instance_id_and_sync_seq(tmp_path: Path) -> None:
    settings = Settings.for_testing(tmp_path)
    with AppContainer.build(settings) as app:
        initial_id = str(app.instance_id)
        initial_seq = app.sync_store.current_sync_seq()
        with TestClient(
            create_http_app(app, allow_insecure_no_auth=True, allowed_hosts=("testserver",))
        ) as client:
            res = client.get("/api/v1/sync/device")
            assert res.status_code == 200
            body = res.json()
            assert body["instance_id"] == initial_id
            assert body["platform"] == "windows"
            assert body["device_name"]

            updated = client.put("/api/v1/sync/device", json={"device_name": "  家里主力电脑  "})
            assert updated.status_code == 200
            ubody = updated.json()
            assert ubody["instance_id"] == initial_id
            assert ubody["device_name"] == "家里主力电脑"

            # Renaming local device must never bump sync_seq or mutate instance_id.
            assert str(app.instance_id) == initial_id
            assert app.sync_store.current_sync_seq() == initial_seq

            # Reject overly long or blank device names.
            assert client.put("/api/v1/sync/device", json={"device_name": "   "}).status_code == 400
            assert (
                client.put("/api/v1/sync/device", json={"device_name": "x" * 65}).status_code == 422
            )


def test_lan_device_profile_exchange_auth_and_conflict_labels(tmp_path: Path) -> None:
    settings = Settings.for_testing(tmp_path)
    with AppContainer.build(settings) as app:
        app.device_identity.rename_local_device("书房 Windows")
        challenge = app.pairing_service.create_challenge(ttl_seconds=300)

        lan_client = TestClient(create_sync_app(app))
        local_client = TestClient(
            create_http_app(app, allow_insecure_no_auth=True, allowed_hosts=("testserver",))
        )

        # Pair a phone
        claim = lan_client.post(
            "/sync/v1/pair/claim",
            json={
                "pair_code": challenge.pair_code,
                "display_name": "旧名字 iPhone",
                "client_instance_id": "ios#aaaa11112222",
            },
        )
        assert claim.status_code == 201
        token = claim.json()["bearer_token"]
        peer_id = claim.json()["peer_id"]
        headers = {"Authorization": f"Bearer {token}"}

        # SyncHelloWire stays strictly closed (extra="forbid") to preserve wire parity.
        hello_resp = lan_client.get("/sync/v1/hello", headers=headers)
        assert hello_resp.status_code == 200
        SyncHelloWire.model_validate(hello_resp.json())
        assert "device_name" not in hello_resp.json()

        # Unauthenticated request rejected.
        assert (
            lan_client.post(
                "/sync/v1/device-profile",
                json={
                    "instance_id": "ios#aaaa11112222",
                    "device_name": "我的新手机",
                    "platform": "ios",
                },
            ).status_code
            == 401
        )

        # Spoofing another instance_id must fail with 403 PEER_INSTANCE_MISMATCH.
        spoof = lan_client.post(
            "/sync/v1/device-profile",
            headers=headers,
            json={
                "instance_id": "ios#ffff99998888",
                "device_name": "冒充设备",
                "platform": "ios",
            },
        )
        assert spoof.status_code == 403
        assert spoof.json()["code"] == "PEER_INSTANCE_MISMATCH"

        # Oversized body (> 4 KiB) rejected by ASGI limit middleware.
        oversized = lan_client.post(
            "/sync/v1/device-profile",
            headers=headers,
            content=b'{"instance_id":"ios#aaaa11112222","device_name":"'
            + (b"a" * 5000)
            + b'","platform":"ios"}',
        )
        assert oversized.status_code == 413

        # Valid bidirectional exchange updates paired peer display_name & known_devices.
        ex = lan_client.post(
            "/sync/v1/device-profile",
            headers=headers,
            json={
                "instance_id": "ios#aaaa11112222",
                "device_name": "主力 iPhone 16",
                "platform": "ios",
            },
        )
        assert ex.status_code == 200
        assert ex.json() == {
            "instance_id": str(app.instance_id),
            "device_name": "书房 Windows",
            "platform": "windows",
        }

        # Existing pairing & token remain valid and show the updated name.
        peers = local_client.get("/api/v1/sync/pairing/peers").json()
        assert len(peers) == 1
        assert peers[0]["peer_id"] == peer_id
        assert peers[0]["display_name"] == "主力 iPhone 16"

        # Authenticated hello still works after rename.
        assert lan_client.get("/sync/v1/hello", headers=headers).status_code == 200

        # Diary conflict copies resolve source_device_label via known devices.
        app.diary_service.save_diary(
            "2026-12-30",
            "本地版本",
            expected=ExpectedVersion.absent(app.instance_id),
        )
        from lifeprism.contexts.diary.domain import DiaryConflictCopy, deterministic_conflict_id
        from lifeprism.contexts.diary.infra import SqliteDiaryConflictRepository
        from lifeprism.shared import LocalDate, sha256_text

        conflict_hash = str(sha256_text("对端版本"))
        conflict_ts = UtcTimestamp("2026-12-30T01:00:00.000000Z")
        with app.db.transaction():
            conflict = DiaryConflictCopy(
                id=deterministic_conflict_id(
                    diary_date=LocalDate("2026-12-30"),
                    content_hash=conflict_hash,
                    source_device="ios#aaaa11112222",
                    source_updated_at=conflict_ts,
                ),
                diary_date=LocalDate("2026-12-30"),
                content_md="对端版本",
                content_hash=conflict_hash,
                source_device=InstanceId("ios#aaaa11112222"),
                source_updated_at=conflict_ts,
                resolved_at=None,
                created_at=conflict_ts,
                updated_at=conflict_ts,
                updated_by=InstanceId("ios#aaaa11112222"),
                deleted_at=None,
                received_from_peer=InstanceId("ios#aaaa11112222"),
                sync_seq=app.db.next_sync_seq(),
            )
            SqliteDiaryConflictRepository(app.db).save(conflict)

        conflicts = local_client.get("/api/v1/diaries/conflicts").json()
        assert len(conflicts) == 1
        assert conflicts[0]["source_device"] == "ios#aaaa11112222"
        assert conflicts[0]["source_device_label"] == "主力 iPhone 16"


def test_sync_history_v1_to_v2_compatibility_and_name_resolution(tmp_path: Path) -> None:
    settings = Settings.for_testing(tmp_path)
    with AppContainer.build(settings) as app:
        # Seed legacy sync_history.v1 without device_id or channel.
        legacy_payload = json.dumps(
            {
                "events": [
                    {
                        "at": "2026-12-20T10:00:00.000000Z",
                        "device": "老手机名称",
                        "operation": "pull",
                        "status": 200,
                    }
                ]
            }
        )
        app.preferences.write("sync_history.v1", legacy_payload)

        # Reading legacy v1 preserves snapshot and NEVER guesses device_id.
        loaded = app.preferences.history()
        assert len(loaded.events) == 1
        assert loaded.events[0].device == "老手机名称"
        assert loaded.events[0].device_id is None
        assert loaded.events[0].device_name_snapshot == "老手机名称"
        assert loaded.events[0].channel == "lan"

        # Pair and record a v2 event with device_id.
        challenge = app.pairing_service.create_challenge(ttl_seconds=300)
        lan_client = TestClient(create_sync_app(app))
        claim = lan_client.post(
            "/sync/v1/pair/claim",
            json={
                "pair_code": challenge.pair_code,
                "display_name": "手机A",
                "client_instance_id": "ios#555566667777",
            },
        )
        token = claim.json()["bearer_token"]
        headers = {"Authorization": f"Bearer {token}", "X-LifePrism-Sync-Protocol": "3"}
        pull = lan_client.get(
            "/sync/v1/changes",
            params={"client_instance_id": "ios#555566667777", "since_seq": 0},
            headers=headers,
        )
        assert pull.status_code == 200

        # Now rename phone via /sync/v1/device-profile.
        ex = lan_client.post(
            "/sync/v1/device-profile",
            headers={"Authorization": f"Bearer {token}"},
            json={
                "instance_id": "ios#555566667777",
                "device_name": "手机A改名后",
                "platform": "ios",
            },
        )
        assert ex.status_code == 200

        local_client = TestClient(
            create_http_app(app, allow_insecure_no_auth=True, allowed_hosts=("testserver",))
        )
        hist = local_client.get("/api/v1/settings/history").json()["events"]
        assert len(hist) == 2
        # New v2 event dynamically resolves latest device name while keeping original snapshot.
        assert hist[0]["device_id"] == "ios#555566667777"
        assert hist[0]["device"] == "手机A改名后"
        assert hist[0]["device_name_snapshot"] == "手机A"
        assert hist[0]["channel"] == "lan"
        # Legacy v1 event remains intact with device_id=None.
        assert hist[1]["device_id"] is None
        assert hist[1]["device"] == "老手机名称"
        assert hist[1]["device_name_snapshot"] == "老手机名称"
        assert hist[1]["channel"] == "lan"
