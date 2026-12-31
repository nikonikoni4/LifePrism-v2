"""Two isolated SQLite inboxes. All peers, object keys and bytes are synthetic."""

from collections.abc import Generator
from contextlib import contextmanager
from dataclasses import replace
from pathlib import Path
from unittest.mock import patch

import pytest

from lifeprism.adapters.sync.transfer_lan import PairedDelivery
from lifeprism.adapters.sync.transfer_relay import S3TransferRelay
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.transfer.application.mailbox import (
    LIFETIME,
    MAX_BYTES,
    Cleanup,
    Envelope,
    Kind,
    Mailbox,
    TransferError,
)
from lifeprism.contexts.transfer.infra.sqlite_mailbox import SqliteMailbox
from lifeprism.infra.config import Settings
from lifeprism.shared import InstanceId
from tests.integration.test_transfer_relay import make_relays

PC = "a" * 32
PHONE = "b" * 32
NOW = 1788000000


@contextmanager
def local_pair(root: Path) -> Generator[tuple[Mailbox, Mailbox, PairedDelivery]]:
    with AppContainer.build(Settings.for_testing(root / "synthetic-host")) as host:
        pair = host.pairing_service
        claim = pair.claim_challenge(
            pair_code=pair.create_challenge().pair_code,
            display_name="Synthetic phone",
            peer_instance_id=InstanceId("ios#synthetic"),
        )
        pc = Mailbox(SqliteMailbox(root, PC, PHONE))
        phone = Mailbox(SqliteMailbox(root, PHONE, PC))
        try:
            direct = PairedDelivery(
                pair,
                claim.peer.peer_id,
                claim.peer.peer_instance_id,
                PC,
                PHONE,
                lambda: claim.bearer_token,
                phone.receive,
            )
            pc.direct = direct
            phone.direct = replace(direct, sender=PHONE, recipient=PC, accept=pc.receive)
            yield pc, phone, direct
        finally:
            pc.store.close()
            phone.store.close()


def test_paired_delivery_in_both_directions_and_revocation(tmp_path: Path) -> None:
    with local_pair(tmp_path) as (pc, phone, direct):
        pc.relay, phone.relay = make_relays(PC, PHONE)
        with patch.object(S3TransferRelay, "publish", side_effect=AssertionError("unexpected PUT")):
            text = pc.send("text", "", "周六 07:30".encode(), NOW)
            png = phone.send("image", "湖.png", b"\x89PNG\r\n\x1a\nfixture", NOW)
            assert pc.store.ids(NOW) == phone.store.ids(NOW) == [text, png]
            for key in (text, png):
                assert pc.store.get(key, NOW) == phone.store.get(key, NOW)
                assert pc.store.get(key, NOW)[1] == "delivered"
            pc.direct = replace(direct, instance_id=InstanceId("ios#different"))
            blocked = pc.send("file", "private.txt", b"sample", NOW)
            assert pc.store.get(blocked, NOW)[1] == "failed"
            pc.direct = direct
            pc.retry(blocked, NOW)
            assert phone.store.get(blocked, NOW)[0].payload == b"sample"
            direct.pairing.revoke_peer(direct.peer_id)
            stale = phone.send("text", "", b"do not forward", NOW)
            assert phone.store.get(stale, NOW)[1] == "failed"
            assert stale not in pc.store.ids(NOW)


def test_failed_recipient_write_leaves_one_retryable_message(tmp_path: Path) -> None:
    with local_pair(tmp_path) as (pc, phone, _):
        phone.store.close()
        key = pc.send("text", "", b"persist before success", NOW)
        assert pc.store.get(key, NOW)[1] == "failed"
        phone.store = SqliteMailbox(tmp_path, PHONE, PC)
        pc.retry(key, NOW + 1)
        assert pc.store.ids(NOW) == phone.store.ids(NOW) == [key]
        assert pc.store.get(key, NOW)[1] == "delivered"


def test_no_route_pending_survives_restart_and_upload_is_not_delivery(tmp_path: Path) -> None:
    with local_pair(tmp_path) as (pc, phone, _):
        pc.direct = None
        key = pc.send("file", "route.pdf", b"%PDF-1.4 sample", NOW)
        assert pc.store.get(key, NOW)[1] == "pending"
        pc.store.close()
        pc.store = SqliteMailbox(tmp_path, PC, PHONE)
        pc.relay, phone.relay = make_relays(PC, PHONE)
        pc.sync(NOW + 1)
        assert pc.store.get(key, NOW)[1] == "sent"
        assert not phone.store.ids(NOW)
        phone.sync(NOW + 2)
        pc.sync(NOW + 3)
        assert pc.store.get(key, NOW)[1] == "delivered"
        assert phone.store.get(key, NOW)[0] == pc.store.get(key, NOW)[0]
        with pytest.raises(TransferError, match="retryable"):
            pc.retry(key, NOW)


def test_lost_lan_response_cloud_fallback_is_idempotent(tmp_path: Path) -> None:
    with local_pair(tmp_path) as (pc, phone, direct):

        def lose_response(item: Envelope, now: int) -> None:
            phone.receive(item, now)
            raise TimeoutError

        pc.direct = replace(direct, accept=lose_response)
        pc.relay, phone.relay = make_relays(PC, PHONE)
        key = pc.send("text", "", b"one copy", NOW)
        assert phone.store.ids(NOW) == [key]
        assert pc.store.get(key, NOW)[1] == "sent"
        for _ in range(2):
            phone.sync(NOW)
            pc.sync(NOW)
        item, status = pc.store.get(key, NOW)
        assert status == "delivered"
        assert phone.store.ids(NOW) == [key]
        with pytest.raises(TransferError, match="Conflicting"):
            phone.receive(replace(item, payload=b"altered"), NOW)
        assert phone.store.get(key, NOW)[0] == item


def test_lost_put_response_reconciles_without_sending_again(tmp_path: Path) -> None:
    with local_pair(tmp_path) as (pc, phone, _):
        pc.direct = None
        pc.relay, phone.relay = make_relays(PC, PHONE)
        publish = pc.relay.publish

        def lose_success(item: Envelope) -> None:
            publish(item)
            raise TransferError("timed out after upload")

        with patch.object(S3TransferRelay, "publish", side_effect=lose_success):
            key = pc.send("text", "", b"confirmation lost", NOW)
        assert pc.store.get(key, NOW)[1] == "failed"
        phone.sync(NOW + 1)
        with patch.object(S3TransferRelay, "publish", side_effect=AssertionError("duplicate PUT")):
            pc.sync(NOW + 2)
        assert pc.store.get(key, NOW)[1] == "delivered"
        assert phone.store.ids(NOW) == [key]


def test_list_permission_error_does_not_hide_an_authenticated_receipt(tmp_path: Path) -> None:
    with local_pair(tmp_path) as (pc, phone, _):
        pc.direct = None
        pc.relay, phone.relay = make_relays(PC, PHONE)
        key = pc.send("text", "", b"read known key", NOW)
        phone.sync(NOW + 1)
        with (
            patch.object(S3TransferRelay, "inbox", side_effect=TransferError),
            pytest.raises(TransferError),
        ):
            pc.sync(NOW + 2)
        assert pc.store.get(key, NOW)[1] == "delivered"


def test_persist_before_receipt_and_retry_failed_upload(tmp_path: Path) -> None:
    with local_pair(tmp_path) as (pc, phone, _):
        phone.direct = None
        pc.relay, phone.relay = make_relays(PC, PHONE)
        with patch.object(S3TransferRelay, "publish", side_effect=TransferError):
            key = phone.send("file", "note.txt", b"test", NOW)
        assert phone.store.get(key, NOW)[1] == "failed"
        phone.retry(key, NOW + 10)
        with (
            patch.object(SqliteMailbox, "add", side_effect=TransferError),
            pytest.raises(TransferError, match="pending"),
        ):
            pc.sync(NOW + 11)
        phone.sync(NOW + 12)
        assert phone.store.get(key, NOW)[1] == "sent"
        pc.sync(NOW + 13)
        phone.sync(NOW + 14)
        assert phone.store.get(key, NOW)[1] == "delivered"
        assert pc.store.ids(NOW) == [key]


def test_expiry_blocks_reads_and_retries_cleanup_without_retaining_payload(tmp_path: Path) -> None:
    original = tmp_path / "original.txt"
    saved = tmp_path / "export.txt"
    original.write_bytes(b"keep user copy")
    with local_pair(tmp_path) as (pc, phone, _):
        pc.direct = None
        pc.relay, phone.relay = make_relays(PC, PHONE)
        key = pc.send("file", original.name, original.read_bytes(), NOW)
        phone.sync(NOW)
        saved.write_bytes(phone.store.get(key, NOW)[0].payload)
        deadline = NOW + LIFETIME
        second = phone.send("text", "", b"keep", NOW + 1)
        assert pc.store.ids(deadline - 1) == [key, second]
        for box in (pc, phone):
            with pytest.raises(TransferError, match="expired"):
                box.store.get(key, deadline)
        with (
            patch.object(S3TransferRelay, "collect", side_effect=TransferError),
            pytest.raises(TransferError, match="pending"),
        ):
            pc.sync(deadline)
        phone.sync(deadline)
        assert list(pc.store.pending_cleanup()) == [Cleanup(key, PC, PHONE, NOW)]
        assert not list(phone.store.pending_cleanup())
        pc.store.close()
        pc.store = SqliteMailbox(tmp_path, PC, PHONE)
        pc.sync(deadline)
        assert not list(pc.store.pending_cleanup())
        assert pc.store.ids(deadline) == phone.store.ids(deadline) == [second]
        assert original.read_bytes() == saved.read_bytes() == b"keep user copy"


@pytest.mark.parametrize(
    ("kind", "name", "payload"),
    [
        ("text", "", b" "),
        ("text", "", b"x" * 65537),
        ("text", "", b"\xff"),
        ("file", "x", b""),
        ("file", "../media", b"x"),
        ("file", "CON.txt", b"x"),
        ("file", "name:stream", b"x"),
        ("image", "screenshot.png", b"<html>"),
    ],
)
def test_invalid_input(kind: Kind, name: str, payload: bytes) -> None:
    with pytest.raises(TransferError):
        Envelope("1" * 32, PC, PHONE, NOW, kind, name, payload)


def test_cleanup_returns_attachment_space_to_the_os(tmp_path: Path) -> None:
    with local_pair(tmp_path) as (pc, phone, _):
        pc.send("file", "scratch.bin", bytes(1024 * 1024), NOW)
        files = list(tmp_path.glob("transfer-*.sqlite3"))
        assert len(files) == 2
        assert all(path.stat().st_size > 1024 * 1024 for path in files)
        pc.sync(NOW + LIFETIME)
        phone.sync(NOW + LIFETIME)
        assert all(path.stat().st_size < 64 * 1024 for path in files)


def test_limits_and_unexpected_peer(tmp_path: Path) -> None:
    with pytest.raises(TransferError, match="size"):
        Envelope("1" * 32, PC, PHONE, NOW, "file", "large", bytes(MAX_BYTES + 1))
    with local_pair(tmp_path) as (_, phone, _):
        item = Envelope("1" * 32, PC, PHONE, NOW, "text", "", b"x")
        with pytest.raises(TransferError, match="peer"):
            phone.receive(replace(item, sender="d" * 32), NOW)
        for now in (NOW - 301, NOW + LIFETIME):
            with pytest.raises(TransferError, match="future"):
                phone.receive(item, now)
        assert not phone.store.ids(NOW)
