"""The real loopback/LAN applications, isolated credentials and a synthetic phone."""

import base64
import hashlib
import secrets
import threading
import time
from contextlib import nullcontext
from pathlib import Path
from unittest.mock import patch

import pytest
from fastapi.testclient import TestClient

from lifeprism.adapters.http.app import create_http_app
from lifeprism.adapters.sync.host import create_sync_app
from lifeprism.adapters.sync.s3_crypto import CryptographySyncCryptoAdapter
from lifeprism.adapters.sync.transfer_relay import S3TransferRelay
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.sync.domain.s3_models import DEVICE_ROSTER_REL_KEY
from lifeprism.contexts.transfer.application.mailbox import LIFETIME, Envelope, TransferError
from lifeprism.infra.config import Settings
from lifeprism.personal_transfer import CHUNK, current_peer
from lifeprism.s3_service import S3Service
from lifeprism.shared import InstanceId
from tests.integration.test_s3_object_sync_engine import (
    _MutableClock,  # pyright: ignore[reportPrivateUsage]
    _setup_win_and_ios_vault,  # pyright: ignore[reportPrivateUsage]
)
from tests.integration.test_transfer_relay import _Store  # pyright: ignore[reportPrivateUsage]

LOCAL = "/api/v1/personal-transfer"
LAN = "/sync/v1/personal-transfer"


def test_endpoints_permissions_chunks_and_persistent_receipts(tmp_path: Path) -> None:
    with AppContainer.build(Settings.for_testing(tmp_path / "demo-host")) as app:
        pair = app.pairing_service
        claim = pair.claim_challenge(
            pair_code=pair.create_challenge().pair_code,
            display_name="Synthetic phone",
            peer_instance_id=InstanceId("ios#synthetic"),
        )
        token = secrets.token_hex()
        desktop = TestClient(
            create_http_app(app, local_api_token=token, allowed_hosts=["testserver"])
        )
        phone = TestClient(create_sync_app(app), base_url="https://testserver")
        assert desktop.post(LOCAL, json={"op": "enable"}).status_code == 401
        assert phone.post(LAN, json={"op": "pending"}).status_code == 401
        desktop.headers["X-LifePrism-Token"] = token
        phone.headers["Authorization"] = "Bearer " + claim.bearer_token
        assert phone.post("http://testserver" + LAN, json={"op": "pending"}).status_code == 403
        assert desktop.post(LOCAL, json={"op": "list"}).status_code == 409
        assert phone.post(LAN, json={"op": "pending"}).status_code == 409
        assert desktop.post(LOCAL, json={"op": "enable"}).status_code == 200
        try:
            for op in ("list", "retry", "disable", "enable"):
                assert phone.post(LAN, json={"op": op}).status_code == 409
            assert desktop.post(LOCAL, json={"op": "ack"}).status_code == 409
            thread = desktop.post(LOCAL, json={"op": "list"}).json()["thread"]
            assert len(thread) == 64
            assert desktop.post(LOCAL, json={"op": "sync", "thread": "f" * 64}).status_code == 409
            sync = {"op": "sync", "thread": thread}
            assert phone.post(LAN, json=sync).status_code in (400, 422)
            with patch("lifeprism.personal_transfer.LAN_WAIT_SECONDS", 0.01):
                assert desktop.post(LOCAL, json=sync).json() == {"result": "waiting"}
            # The Windows request must not hold the LAN lock while waiting for iOS.
            ping = threading.Timer(0.2, lambda: phone.post(LAN, json={"op": "pending"}))
            ping.start()
            try:
                assert desktop.post(LOCAL, json=sync).json() == {"result": "lan"}
            finally:
                ping.join()
            with patch("lifeprism.personal_transfer.LAN_WAIT_SECONDS", 0.01):
                assert desktop.post(LOCAL, json=sync).json() == {"result": "waiting"}

            payload = b"\x89PNG\r\n\x1a\n" + bytes(range(256)) * 1600
            created = int(time.time())
            meta = dict(
                op="push",
                id="7" * 32,
                name="合成.png",
                kind="image",
                total=len(payload),
                digest=hashlib.sha256(payload).hexdigest(),
                created=created,
            )
            first = dict(meta, offset=0, data=base64.b64encode(payload[:CHUNK]).decode())
            last = dict(meta, offset=CHUNK, data=base64.b64encode(payload[CHUNK:]).decode())
            assert desktop.post(LOCAL, json=first).status_code == 409
            assert desktop.post(LOCAL, json=dict(first, thread=thread)).json()["offset"] == CHUNK
            assert phone.post(LAN, json={"op": "pending"}).json()["ids"] == []
            assert desktop.post(LOCAL, json=dict(last, thread=thread)).json()["offset"] == len(
                payload
            )
            assert phone.post(LAN, json={"op": "pending"}).json()["ids"] == [meta["id"]]
            got = bytearray()
            for offset in (0, CHUNK):
                data = phone.post(LAN, json=dict(op="read", id=meta["id"], offset=offset))
                assert data.headers["Cache-Control"] == "no-store"
                assert data.json()["offset"] == offset
                got.extend(base64.b64decode(data.json()["data"]))
            assert got == payload
            ack = dict(op="ack", id=meta["id"], digest="0" * 64)
            assert phone.post(LAN, json=ack).status_code == 409
            assert (
                desktop.post(LOCAL, json={"op": "list"}).json()["items"][0]["status"] == "pending"
            )
            ack["digest"] = meta["digest"]
            assert phone.post(LAN, json=ack).status_code == 200
            assert phone.post(LAN, json={"op": "pending"}).json()["ids"] == []

            text = "准备出发".encode()
            incoming = dict(
                op="push",
                id="8" * 32,
                name="",
                kind="text",
                created=created,
                digest=hashlib.sha256(text).hexdigest(),
                offset=0,
                total=len(text),
                data=base64.b64encode(text).decode(),
            )
            assert phone.post(LAN, json=last).status_code == 409
            assert phone.post(LAN, json=dict(incoming, digest="0" * 64)).status_code == 409
            assert (
                phone.post(LAN, json=dict(incoming, created=created - LIFETIME)).status_code == 409
            )
            for _ in range(2):
                assert phone.post(LAN, json=incoming).json()["offset"] == len(text)
            assert phone.post(LAN, json=dict(op="read", id=incoming["id"])).status_code == 409
            assert desktop.post(LOCAL, json={"op": "disable"}).status_code == 200
            assert desktop.post(LOCAL, json=sync).status_code == 409
            assert phone.post(LAN, json={"op": "pending"}).status_code == 409
            assert desktop.post(LOCAL, json={"op": "enable"}).status_code == 200
            rows = desktop.post(LOCAL, json={"op": "list"}).json()["items"]
            assert len(rows) == 2
            assert rows[0]["mine"]
            assert rows[0]["status"] == "delivered"
            assert not rows[1]["mine"]
            assert rows[1]["text"] == text.decode()
            assert rows[1]["expiresAt"] == created + LIFETIME

            pair.revoke_peer(claim.peer.peer_id)
            assert phone.post(LAN, json={"op": "pending"}).status_code == 401
            assert desktop.post(LOCAL, json={"op": "list"}).status_code == 409
            pair.claim_challenge(
                pair_code=pair.create_challenge().pair_code,
                display_name="Replacement",
                peer_instance_id=InstanceId("ios#other"),
            )
            assert desktop.post(LOCAL, json={"op": "list"}).json()["items"] == []
            assert desktop.post(LOCAL, json=dict(incoming, thread=thread)).status_code == 409
            for client, path in ((desktop, LOCAL), (phone, LAN)):
                response = client.post(path, json={"op": "list", "data": ["private-content"]})
                assert "private-content" not in response.text
        finally:
            app.personal_transfers.stop()
            desktop.close()
            phone.close()


def test_real_roster_encrypted_fallback_and_halt_on_changed_authorization(tmp_path: Path) -> None:
    bucket = _Store()
    crypto = CryptographySyncCryptoAdapter()
    win, engine, keys, ios, _, mobile_keys, _, win_slot, ios_slot = _setup_win_and_ios_vault(
        tmp_path, _MutableClock(), bucket, crypto
    )
    with win, ios:
        engine.pull_remote_changes()
        win.s3_key_store = keys
        peer = current_peer(win)
        assert peer == ios.instance_id
        mobile = ios.s3_state_store.get_state()
        assert mobile
        assert mobile.key_ref
        assert mobile.vault_id
        ios_key = mobile_keys.load(mobile.key_ref)
        assert ios_key
        assert ios_key.device_seed_32b
        service = win.personal_transfers
        s3 = S3Service(win)
        stop = threading.Event()
        now = int(time.time())
        with patch.object(s3, "client", side_effect=lambda: nullcontext(bucket)):
            store = service.open_mailbox(win, peer)
            try:
                item = Envelope(
                    "a" * 32, store.local, store.peer, now, "text", "", b"synthetic only"
                )
                store.add(item, "pending")
                service.relay_once(win, s3, peer, store, now, stop)
                assert store.get(item.transfer_id, now)[1] == "pending"
                # Manual check sends immediately, without waiting for the normal relay window.
                with patch("lifeprism.personal_transfer.threading.Thread.start"):
                    service.enable(win, s3)
                try:
                    assert service.sync_now(win, s3, store.local + store.peer) == {
                        "result": "cloud"
                    }
                finally:
                    service.stop()
                assert store.get(item.transfer_id, now)[1] == "sent"
                checkpoint = win.s3_state_store.get_roster_checkpoint(mobile.vault_id)
                assert checkpoint
                primary = checkpoint[0].verified_roster.device_by_slot(win_slot)
                assert primary
                relay = S3TransferRelay(
                    bucket,
                    crypto,
                    mobile.vault_id,
                    ios_slot,
                    win_slot,
                    ios_key.device_seed_32b,
                    base64.b64decode(primary.device_pubkey_b64),
                    ios_key.rdk_32b,
                    local_id=store.peer,
                    peer_id=store.local,
                )
                assert list(relay.inbox(now)) == [item]
                relay.acknowledge(item)
                reply = Envelope(
                    "b" * 32, store.peer, store.local, now, "file", "sample.bin", b"sample"
                )
                relay.publish(reply)
                service.relay_once(win, s3, peer, store, now + 30, stop)
                assert store.get(item.transfer_id, now)[1] == "delivered"
                assert store.get(reply.transfer_id, now)[0] == reply
                assert relay.acknowledged(reply)
                bucket.put_object(DEVICE_ROSTER_REL_KEY, b"changed")
                with pytest.raises(TransferError):
                    service.relay_once(win, s3, peer, store, now + 41, stop)
            finally:
                store.close()
