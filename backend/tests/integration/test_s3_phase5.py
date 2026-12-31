from __future__ import annotations

import base64
import os
from pathlib import Path
from unittest.mock import patch

import pytest
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from fastapi.testclient import TestClient

from lifeprism.adapters.sync import create_sync_app
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.media.infra import LocalBlobStore
from lifeprism.contexts.sync.application.auto_scheduler import AutoSyncScheduler
from lifeprism.contexts.sync.infra.s3_state_store import LocalS3FileStaging
from lifeprism.infra.config import Settings
from lifeprism.infra.s3_transfer import S3Delivery, S3Offer, S3Transfers
from lifeprism.s3_service import S3Input, S3Service
from lifeprism.shared import InstanceId, ValidationError


def test_wal_staging_does_not_extend_segment_path(tmp_path: Path) -> None:
    staging = LocalS3FileStaging(tmp_path)
    rel = "seg-0000-01a2c85f-449e-77f3-81f6-43815bd6721e.lpe"
    with patch(
        "lifeprism.contexts.sync.infra.s3_state_store.os.replace", wraps=os.replace
    ) as rename:
        staging.write_frozen_file(rel, b"segment")
    source, target = rename.call_args.args
    assert source.parent == target.parent
    assert len(source.name) <= len(target.name)
    assert staging.read_frozen_file(rel) == b"segment"


def test_deep_rebuild_blob_path(tmp_path: Path) -> None:
    root = tmp_path / ("x" * max(1, 190 - len(str(tmp_path)))) / "staged" / "media"
    store = LocalBlobStore(root)
    digest = store.put(b"isolated restore")
    assert len(str(store.path_for(digest))) >= 260
    assert store.get(digest) == b"isolated restore"
    store.path_for(digest).unlink()


def test_scheduler() -> None:
    now = 0
    scheduler = AutoSyncScheduler(lambda: now)
    pushes: list[int] = []
    pulls: list[int] = []

    def tick(push: bool) -> None:
        (pushes if push else pulls).append(now)

    for now in range(3601):
        scheduler.tick(0, now + 1, tick)
    assert 3 <= len(pushes) <= 4
    assert pulls[0] == 3
    assert pulls[1] == 603
    for now in range(3601, 3610):
        scheduler.tick(now, 0, tick)
    now = 3628
    scheduler.tick(3609, 0, tick)
    assert pushes[-1] < 3601
    now += 1
    scheduler.tick(3609, 0, tick)
    assert pushes[-1] == 3629
    for delay in (30, 120, 300, 900, 900):
        scheduler.failed(TimeoutError())
        assert scheduler.retry_at == now + delay
        now += delay
    scheduler.failed(ValidationError("denied"))
    assert scheduler.paused


def test_backup_restore_isolated(tmp_path: Path) -> None:
    with AppContainer.build(Settings.for_testing(tmp_path)) as app:
        root = app.settings.paths.data_dir
        chat = root / "session/chat/test.jsonl"
        diary = root / "diary/2026/12/day.md"
        for file in (chat, diary):
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text("before")
        receipt = app.safety_backup.create()
        assert receipt.blob_count == 0
        chat.write_text("after")
        restored = tmp_path / "restored"
        app.safety_backup.restore(receipt, restored)
        assert (restored / chat.relative_to(root)).read_text() == "before"
        (app.safety_backup.root / receipt.backup_id / diary.relative_to(root)).write_text("damaged")
        with pytest.raises(ValidationError):
            app.safety_backup.restore(receipt, tmp_path / "other")
        assert not (tmp_path / "other").exists()


def test_pinned_grant(tmp_path: Path) -> None:
    now = 0
    with AppContainer.build(Settings.for_testing(tmp_path)) as app:
        app.s3_transfers = S3Transfers(lambda: now)
        pair = app.pairing_service
        claim = pair.claim_challenge(
            pair_code=pair.create_challenge().pair_code,
            display_name="Phone",
            peer_instance_id=InstanceId("ios#test"),
        )
        peer = claim.peer.peer_id
        headers = {"Authorization": "Bearer " + claim.bearer_token}
        offer = S3Offer(
            grant_id="f" * 48,
            peer_id=peer,
            host_id=app.instance_id,
            mobile_id="ios#test",
            vault_id="fixture",
            config_revision=1,
            endpoint="https://example.org",
            region="us-west-1",
            bucket="test",
            prefix="",
            credentials=True,
            decryption=False,
        )
        key = Ed25519PrivateKey.generate()

        sample = "sample"

        def deliver(pub: bytes) -> S3Delivery:
            assert pub == key.public_key().public_bytes_raw()
            return S3Delivery(
                grant_id=offer.grant_id, access_key_id="temporary", secret_access_key=sample
            )

        app.s3_transfers.authorize(offer, deliver)
        service = S3Service(app)
        pending = service.status().pending_transfers
        assert len(pending) == 1
        assert pending[0].peer_id == peer
        assert pending[0].credentials
        assert not pending[0].decryption
        assert offer.grant_id not in service.status().model_dump_json()
        route = "/sync/v1/s3-config-transfers/"
        with TestClient(
            create_sync_app(app), base_url="https://testserver", headers=headers
        ) as phone:
            assert phone.get("http://testserver" + route + "pending").status_code == 403
            assert phone.post(route + "claim", content=b"x" * 4097).status_code == 413
            preview = phone.get(route + "pending")
            assert preview.json() == offer.model_dump()
            assert "sample" not in preview.text
            assert phone.post(route + "create").json() == preview.json()
            bad = phone.post(route + "claim", json={"recovery_key": "sentinel"})
            assert bad.status_code == 422
            assert "sentinel" not in bad.text
            body = {
                "grant_id": offer.grant_id,
                "public_key": base64.b64encode(key.public_key().public_bytes_raw()).decode(),
                "signature": base64.b64encode(key.sign(b"wrong")).decode(),
            }
            assert phone.post(route + "claim", json=body).status_code == 400
            body["signature"] = base64.b64encode(key.sign(offer.challenge())).decode()
            response = phone.post(route + "claim", json=body)
            assert not service.status().pending_transfers
            assert response.json()["secret_access_key"] == sample
            assert response.json()["rdk"] is None
            assert response.headers["cache-control"] == "no-store"
            assert phone.post(route + "claim", json=body).status_code == 400
            assert (
                phone.post(route + "confirm", json={"grant_id": offer.grant_id}).status_code == 200
            )
            app.s3_transfers.authorize(offer, deliver)
            assert (
                phone.post(route + "decline", json={"grant_id": offer.grant_id}).status_code == 200
            )
            app.s3_transfers.authorize(offer, deliver)
            now = 120
            assert not service.status().pending_transfers
            assert phone.get(route + "pending").json() is None


def test_saved_location_is_visible_without_credentials(tmp_path: Path) -> None:
    with AppContainer.build(Settings.for_testing(tmp_path)) as app:
        service = S3Service(app)
        assert service.status().location is None
        public = dict(
            endpoint="https://example.org", region="us-east-1", bucket="example", prefix="data"
        )
        with (
            patch("lifeprism.s3_service.protect_connection", side_effect=bytes),
            patch("lifeprism.s3_service.unprotect_connection", side_effect=bytes),
        ):
            service.execute(
                "config",
                S3Input.model_validate(
                    {**public, "access_key": "private-id", "secret_key": "private-secret"}
                ),
            )
            result = S3Service(app).status()
            assert result.model_dump()["location"] == public
            assert "private-" not in result.model_dump_json()
