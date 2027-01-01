"""Isolated E2EE transfer checks. No network, OS credentials or persistent storage."""

import secrets
from dataclasses import replace
from unittest.mock import patch

import pytest

from lifeprism.adapters.sync.s3_crypto import CryptographySyncCryptoAdapter
from lifeprism.adapters.sync.transfer_relay import S3TransferRelay
from lifeprism.contexts.sync.domain.s3_models import (
    S3ListPage,
    S3PreconditionFailedError,
)
from lifeprism.contexts.transfer.application.mailbox import (
    MAX_BYTES,
    Cleanup,
    Envelope,
    TransferError,
)
from tests.integration.test_s3_object_sync_engine import FakeS3ObjectStore

_A, _B = "a" * 32, "b" * 32
_ITEM = Envelope("1" * 32, _A, _B, 123456, "file", "示例.txt", b"private file contents")


class _Store(FakeS3ObjectStore):
    def delete_if_unchanged(self, rel_key: str, etag: str) -> None:
        head = self.head_object(rel_key)
        if not head or head.etag != etag:
            raise S3PreconditionFailedError("changed")
        self.delete_object(rel_key)


def _pair(a: str, b: str, store: _Store) -> tuple[S3TransferRelay, S3TransferRelay]:
    crypto = CryptographySyncCryptoAdapter()
    vault, key = secrets.token_hex(16), secrets.token_bytes(32)
    a_seed, a_pub = crypto.generate_ed25519_keypair()
    b_seed, b_pub = crypto.generate_ed25519_keypair()
    return (
        S3TransferRelay(store, crypto, vault, a, b, a_seed, b_pub, key),
        S3TransferRelay(store, crypto, vault, b, a, b_seed, a_pub, key),
    )


def make_relays(a: str, b: str) -> tuple[S3TransferRelay, S3TransferRelay]:
    """Create a fresh synthetic vault with two authorized slots."""
    return _pair(a, b, _Store())


def test_encrypted_retry_and_bound_receipt() -> None:
    store = _Store()
    sender, receiver = _pair(_A, _B, store)
    sender.publish(_ITEM)
    sender.publish(_ITEM)
    assert len(store.objects) == 1
    key, obj = next(iter(store.objects.items()))
    assert key.startswith("transfers/v1/")
    assert _ITEM.name not in key
    assert _ITEM.name.encode() not in obj.body
    assert _ITEM.payload not in obj.body
    assert list(receiver.inbox(_ITEM.created_at)) == [_ITEM]
    assert not sender.acknowledged(_ITEM)
    receiver.acknowledge(_ITEM)
    receiver.acknowledge(_ITEM)
    assert sender.acknowledged(_ITEM)
    assert len(store.objects) == 2
    store.get_calls.clear()
    assert not list(receiver.inbox(_ITEM.created_at + 1))
    assert all(call[0] != key for call in store.get_calls)
    store.get_calls.clear()
    assert not list(receiver.inbox(_ITEM.created_at + 2))
    assert not store.get_calls
    impostor = replace(_ITEM, payload=b"reused id")
    with pytest.raises(TransferError):
        sender.publish(impostor)
    with pytest.raises(TransferError):
        receiver.acknowledge(impostor)
    with pytest.raises(TransferError):
        sender.acknowledged(impostor)


def test_corruption_isolated_and_forged_receipt_rejected() -> None:
    store = _Store()
    sender, receiver = _pair(_A, _B, store)
    sender.publish(_ITEM)
    key = next(iter(store.objects))
    second = replace(_ITEM, transfer_id="2" * 32)
    sender.publish(second)
    receiver.acknowledge(second)
    receipt = store.put_calls[-1][0]
    # Move authentic ciphertext across keys, and corrupt the original.
    store.put_object(receipt, store.objects[key].body)
    store.put_object(key, b"corrupt")
    assert list(receiver.inbox(_ITEM.created_at)) == [second]
    with pytest.raises(TransferError):
        sender.acknowledged(second)
    with pytest.raises(TransferError):
        sender.collect(_ITEM, _ITEM.expires_at)
    assert not store.delete_calls


def test_authority_and_conditional_collection_only_at_expiry() -> None:
    store = _Store()
    sender, receiver = _pair(_A, _B, store)
    sender.publish(_ITEM)
    receiver.acknowledge(_ITEM)
    targets = set(store.objects)
    unrelated = {"blobs/keep.lpb", "vault.json", "transfers/v1/unrelated"}
    for key in unrelated:
        store.put_object(key, b"untouched")
    assert not list(receiver.inbox(_ITEM.expires_at))
    with pytest.raises(TransferError):
        receiver.publish(_ITEM)
    with pytest.raises(TransferError):
        sender.acknowledge(_ITEM)
    with pytest.raises(TransferError):
        receiver.collect(_ITEM, _ITEM.expires_at)
    with pytest.raises(TransferError):
        sender.collect(_ITEM, _ITEM.expires_at - 1)
    with pytest.raises(TransferError):
        sender.collect(replace(_ITEM, created_at=1), _ITEM.expires_at)
    with (
        patch.object(
            store, "delete_if_unchanged", side_effect=S3PreconditionFailedError("changed")
        ),
        pytest.raises(TransferError),
    ):
        sender.collect(_ITEM, _ITEM.expires_at)
    assert not store.delete_calls
    pending = Cleanup(_ITEM.transfer_id, _A, _B, _ITEM.created_at)
    sender.collect(pending, pending.expires_at)
    sender.collect(pending, pending.expires_at)
    assert set(store.delete_calls) == targets
    assert store.delete_calls[0].endswith(".ack")
    assert set(store.objects) == unrelated


def test_retry_with_local_payload_gone_after_partial_cleanup() -> None:
    store = _Store()
    sender, receiver = _pair(_A, _B, store)
    sender.publish(_ITEM)
    assert not list(receiver.inbox(_ITEM.expires_at))
    receiver.acknowledge(_ITEM)
    pending = Cleanup(_ITEM.transfer_id, _A, _B, _ITEM.created_at)
    delete = store.delete_if_unchanged

    def fail_on_original(key: str, etag: str) -> None:
        if key.endswith(".lpe"):
            raise PermissionError
        delete(key, etag)

    with (
        patch.object(store, "delete_if_unchanged", side_effect=fail_on_original),
        pytest.raises(TransferError),
    ):
        sender.collect(pending, pending.expires_at)
    assert len(store.objects) == 1
    sender.collect(pending, pending.expires_at + 1)
    assert not store.objects


def test_inbox_pages_and_list_permission() -> None:
    store = _Store()
    sender, receiver = _pair(_A, _B, store)
    sender.publish(_ITEM)
    page = store.list_objects()
    first = S3ListPage((), True, "next")
    with patch.object(store, "list_objects", side_effect=[first, page]):
        assert list(receiver.inbox(_ITEM.created_at)) == [_ITEM]
    with patch.object(store, "list_objects", return_value=first), pytest.raises(TransferError):
        list(receiver.inbox(_ITEM.created_at))
    with (
        patch.object(store, "list_objects", side_effect=PermissionError),
        pytest.raises(TransferError),
    ):
        list(receiver.inbox(_ITEM.created_at))


def test_reverse_max_size() -> None:
    sender, receiver = make_relays(_A, _B)
    item = replace(_ITEM, sender=_B, recipient=_A, payload=b"x" * MAX_BYTES)
    receiver.publish(item)
    assert list(sender.inbox(item.expires_at - 1)) == [item]
