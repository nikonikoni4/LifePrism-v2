"""Small temporary transfers between two pre-authorized slots, outside business sync."""

from __future__ import annotations

import re
from collections.abc import Callable, Generator, Iterator
from contextlib import contextmanager
from dataclasses import dataclass, field
from typing import Protocol

from lifeprism.contexts.sync.domain.s3_models import (
    LPE2_SIGNER_DEVICE,
    S3PreconditionFailedError,
    S3ResponseTooLargeError,
    parse_strict_control_json,
    require_hex32,
)
from lifeprism.contexts.sync.domain.s3_ports import AppendOnlyObjectStorePort, SyncCryptoPort
from lifeprism.contexts.transfer.application.mailbox import (
    MAX_BYTES,
    Cleanup,
    Envelope,
    TransferError,
)
from lifeprism.shared import DataIntegrityError, ValidationError, canonical_json_value


class _Store(AppendOnlyObjectStorePort, Protocol):
    def delete_if_unchanged(self, rel_key: str, etag: str) -> None: ...


@contextmanager
def _guard() -> Generator[None]:
    try:
        yield
    except TransferError:
        raise
    except Exception:
        raise TransferError("中转操作失败。请检查网络和临时目录权限。") from None


def _encode(item: Envelope) -> bytes:
    # The authenticated object key already binds both slots, the vault and transfer ID.
    header = canonical_json_value(
        {"created_at": item.created_at, "kind": item.kind, "name": item.name}
    )
    return header.encode() + b"\n" + item.payload


def _decode(raw: bytes, sender: str, recipient: str, transfer_id: str) -> Envelope:
    split = raw.find(b"\n", 0, 1024)
    if split < 0:
        raise TransferError("中转信息不完整。")
    header = parse_strict_control_json(raw[:split])
    created, kind, name = header.get("created_at"), header.get("kind"), header.get("name")
    if (
        type(created) is not int
        or kind not in ("text", "file", "image")
        or not isinstance(name, str)
    ):
        raise TransferError("中转信息无效。")
    item = Envelope(transfer_id, sender, recipient, created, kind, name, raw[split + 1 :])
    if _encode(item) != raw:
        raise TransferError("中转信息格式不一致。")
    return item


@dataclass(frozen=True, slots=True, repr=False)
class S3TransferRelay:
    _store: _Store
    _crypto: SyncCryptoPort
    _vault: str
    _local: str
    _peer: str
    _seed: bytes
    _peer_public: bytes
    _rdk: bytes
    local_id: str | None = None
    peer_id: str | None = None
    active: Callable[[], bool] | None = None
    verified_receipts: dict[str, tuple[str, str]] = field(
        default_factory=dict[str, tuple[str, str]], compare=False
    )

    def _check_active(self) -> None:
        if self.active and not self.active():
            raise TransferError("已暂停中转。")

    def __post_init__(self) -> None:
        with _guard():
            for value in (self._vault, self._local, self._peer):
                require_hex32(value, "slot_or_vault")
            if self._local == self._peer or any(
                len(k) != 32 for k in (self._seed, self._peer_public, self._rdk)
            ):
                raise TransferError("中转设备授权无效。")

    def _prefix(self, sender: str, recipient: str) -> str:
        return f"transfers/v1/{self._vault}/{recipient}/{sender}/"

    def _key(self, item: Cleanup, *, receiving: bool = False) -> str:
        pair = (self._peer, self._local) if receiving else (self._local, self._peer)
        logical = (self.local_id or self._local, self.peer_id or self._peer)
        if (item.sender, item.recipient) != (logical[::-1] if receiving else logical):
            raise TransferError("无权操作此传输。")
        require_hex32(item.transfer_id, "transfer_id", allow_all_zero=True)
        return self._prefix(*pair) + item.transfer_id + ".lpe"

    def _read(self, key: str, signer: str) -> tuple[bytes, str] | None:
        self._check_active()
        limit = 512 if key.endswith(".ack") else MAX_BYTES + 2048
        obj = self._store.get_object(key, max_bytes=limit)
        if obj is None:
            return None
        pub = (
            self._peer_public
            if signer == self._peer
            else self._crypto.ed25519_pubkey_from_seed(self._seed)
        )
        try:
            _, raw = self._crypto.open_lpe2(
                obj.body,
                vault_id=self._vault,
                rel_key=key,
                expected_signer_kind=LPE2_SIGNER_DEVICE,
                expected_signer_slot_id_hex=signer,
                signer_pubkey_32b=pub,
                rdk=self._rdk,
            )
        except (DataIntegrityError, ValidationError):
            raise TransferError("中转内容或签名无效。") from None
        if not obj.etag or len(raw) > limit:
            raise TransferError("无法核实中转内容。")
        return raw, obj.etag

    def _match(self, key: str, signer: str, expected: bytes) -> str | None:
        obj = self._read(key, signer)
        if obj is None:
            return None
        if obj[0] != expected:
            raise TransferError("中转内容与本次传输不符。")
        return obj[1]

    def _write_once(self, key: str, raw: bytes) -> None:
        if self._match(key, self._local, raw):
            return
        sealed = self._crypto.seal_lpe2(
            raw,
            vault_id=self._vault,
            rel_key=key,
            signer_kind=LPE2_SIGNER_DEVICE,
            signer_slot_id_hex=self._local,
            signing_seed_32b=self._seed,
            rdk=self._rdk,
            compress=False,
        )
        try:
            self._check_active()
            self._store.put_object(key, sealed, if_none_match="*")
        except S3PreconditionFailedError:
            if not self._match(key, self._local, raw):
                raise TransferError("中转对象已变化。请重试。") from None

    def _digest(self, data: bytes) -> bytes:
        return self._crypto.sha256_hex(data).encode()

    def _receipt(self, raw: bytes, etag: str) -> bytes:
        # Bind both the canonical message and the listed object version. The receiver can
        # skip an already-accepted file without downloading the body on every refresh.
        return self._digest(raw) + self._digest(etag.encode())

    def _already_received(self, key: str, etag: str, receipt_etag: str) -> bool:
        # LIST alone never confirms delivery. Reuse a verified signature only for
        # the very same message and receipt versions in this active session.
        if etag and receipt_etag and self.verified_receipts.get(key) == (etag, receipt_etag):
            return True
        try:
            ack = self._read(key + ".ack", self._local)
        except (TransferError, S3ResponseTooLargeError):
            return False
        if not ack or ack[0][64:] != self._digest(etag.encode()):
            return False
        if len(self.verified_receipts) >= 2048:
            self.verified_receipts.clear()
        self.verified_receipts[key] = (etag, ack[1])
        return True

    def publish(self, item: Envelope) -> None:
        with _guard():
            self._write_once(self._key(item), _encode(item))

    def inbox(self, now: int) -> Iterator[Envelope]:
        prefix = self._prefix(self._peer, self._local)
        token = None
        seen: set[str] = set()
        with _guard():
            while True:
                self._check_active()
                page = self._store.list_objects(prefix, continuation_token=token)
                listed = {entry.rel_key: entry.etag for entry in page.objects}
                for entry in page.objects:
                    key = entry.rel_key
                    suffix = key.removeprefix(prefix)
                    if key == suffix or not re.fullmatch(r"[0-9a-f]{32}\.lpe", suffix):
                        continue
                    tag = listed.get(key + ".ack")
                    if tag and self._already_received(key, entry.etag, tag):
                        continue
                    try:
                        obj = self._read(key, self._peer)
                    except (TransferError, S3ResponseTooLargeError):
                        continue
                    if not obj:
                        continue
                    try:
                        item = _decode(
                            obj[0],
                            self.peer_id or self._peer,
                            self.local_id or self._local,
                            suffix[:-4],
                        )
                    except (TransferError, ValidationError):
                        continue
                    if now < item.expires_at:
                        yield item
                if not page.is_truncated:
                    return
                token = page.next_continuation_token
                if not token or token in seen:
                    raise TransferError("中转目录分页异常。")
                seen.add(token)

    def acknowledge(self, item: Envelope) -> None:
        with _guard():
            key = self._key(item, receiving=True)
            raw = _encode(item)
            tag = self._match(key, self._peer, raw)
            if not tag:
                raise TransferError("中转内容已不存在。")
            self._write_once(key + ".ack", self._receipt(raw, tag))

    def acknowledged(self, item: Envelope) -> bool:
        with _guard():
            key = self._key(item)
            ack = self._read(key + ".ack", self._peer)
            if ack is None:
                return False
            head = self._store.head_object(key)
            if not head or self._receipt(_encode(item), head.etag) != ack[0]:
                raise TransferError("中转回执与本次传输不符。")
            return True

    def collect(self, item: Cleanup, now: int) -> None:
        with _guard():
            key = self._key(item)
            if now < item.expires_at:
                raise TransferError("中转内容尚未到期。")
            obj = self._read(key, self._local)
            if not obj:
                return
            raw, tag = obj
            saved = _decode(
                raw, self.local_id or self._local, self.peer_id or self._peer, item.transfer_id
            )
            if saved.created_at != item.created_at or now < saved.expires_at:
                raise TransferError("中转内容的到期时间不符。")
            if isinstance(item, Envelope) and saved != item:
                raise TransferError("中转内容与本次传输不符。")
            ack = key + ".ack"
            ack_tag = self._match(ack, self._peer, self._receipt(raw, tag))
            if ack_tag:
                self._check_active()
                self._store.delete_if_unchanged(ack, ack_tag)
            self._check_active()
            self._store.delete_if_unchanged(key, tag)
