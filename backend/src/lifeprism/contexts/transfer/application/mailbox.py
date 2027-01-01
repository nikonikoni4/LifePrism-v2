"""One private thread. A call to publish is never a delivery acknowledgement."""

from __future__ import annotations

import re
from collections.abc import Iterable, Iterator
from dataclasses import dataclass, field
from typing import Literal, Protocol
from uuid import uuid4

MAX_BYTES = 8 * 1024 * 1024
LIFETIME = 7 * 86400
Kind = Literal["text", "image", "file"]
Status = Literal["pending", "sent", "delivered", "failed"]


class TransferError(Exception):
    """A transfer was rejected or could not be completed."""


def _check_id(value: str) -> None:
    if type(value) is not str or not re.fullmatch("[0-9a-f]{32}", value):
        raise TransferError("Invalid transfer identity")


def validate_pair(sender: str, recipient: str) -> None:
    _check_id(sender)
    _check_id(recipient)
    if sender == recipient:
        raise TransferError("Sender and recipient must differ")


@dataclass(frozen=True, slots=True)
class Cleanup:
    """The only information retained locally if remote cleanup needs another attempt."""

    transfer_id: str
    sender: str
    recipient: str
    created_at: int

    def __post_init__(self) -> None:
        _check_id(self.transfer_id)
        validate_pair(self.sender, self.recipient)
        if type(self.created_at) is not int or not 1 <= self.created_at <= 253402300799 - LIFETIME:
            raise TransferError("Invalid transfer time")

    @property
    def expires_at(self) -> int:
        return self.created_at + LIFETIME


@dataclass(frozen=True, slots=True)
class Envelope(Cleanup):
    kind: Kind
    name: str
    payload: bytes = field(repr=False)

    def __post_init__(self) -> None:
        Cleanup.__post_init__(self)
        if type(self.payload) is not bytes or not 1 <= len(self.payload) <= MAX_BYTES:
            raise TransferError("Invalid payload size")
        if type(self.name) is not str or self.kind not in ("text", "image", "file"):
            raise TransferError("Invalid content type")
        try:
            if self.kind == "text":
                if self.name or len(self.payload) > 65536 or not self.payload.decode().strip():
                    raise TransferError("Invalid text")
                return
            # A display label only. Never resolve a sender-provided string as a storage path.
            if (
                not self.name.strip()
                or self.name != self.name.strip()
                or len(self.name.encode()) > 255
                or not self.name.isprintable()
                or self.name.endswith(".")
                or re.search(r'[/\\:*?"<>|]', self.name)
                or re.fullmatch(r"(?i)(con|prn|aux|nul|com[1-9]|lpt[1-9])", self.name.split(".")[0])
            ):
                raise TransferError("Invalid attachment name")
        except UnicodeError as exc:
            raise TransferError("Invalid encoding") from exc
        if self.kind == "image" and not (
            self.payload.startswith((b"\x89PNG\r\n\x1a\n", b"\xff\xd8\xff", b"GIF87a", b"GIF89a"))
            or (self.payload.startswith(b"RIFF") and self.payload[8:12] == b"WEBP")
        ):
            raise TransferError("Invalid image signature")


class Relay(Protocol):
    def publish(self, item: Envelope) -> None: ...
    def inbox(self, now: int) -> Iterable[Envelope]: ...
    def acknowledge(self, item: Envelope) -> None: ...
    def acknowledged(self, item: Envelope) -> bool: ...
    def collect(self, item: Cleanup, now: int) -> None: ...


class Direct(Protocol):
    def deliver(self, item: Envelope, now: int) -> bool:
        """True only after acceptance. False means unreachable. Authorization errors must raise."""
        ...


class Store(Protocol):
    local: str
    peer: str

    def close(self) -> None: ...
    def add(self, item: Envelope, status: Status) -> None: ...
    def get(self, transfer_id: str, now: int) -> tuple[Envelope, Status]: ...
    def ids(self, now: int, status: Status | None = None) -> list[str]: ...
    def awaiting_receipts(self, now: int) -> list[str]: ...
    def mark(self, transfer_id: str, status: Status, *, via_relay: bool = False) -> None: ...
    def expire(self, now: int) -> None: ...
    def pending_cleanup(self) -> Iterable[Cleanup]: ...
    def cleaned(self, item: Cleanup) -> None: ...


@dataclass
class Mailbox:
    """Single serialized owner. Channels are injected by trusted, paired-device adapters."""

    store: Store
    direct: Direct | None = None
    relay: Relay | None = None

    def messages(self, now: int) -> Iterator[tuple[Envelope, Status]]:
        for key in self.store.ids(now):
            yield self.store.get(key, now)

    def send(self, kind: Kind, name: str, payload: bytes, now: int) -> str:
        item = Envelope(uuid4().hex, self.store.local, self.store.peer, now, kind, name, payload)
        self.store.add(item, "pending")
        self._dispatch(item, now)
        return item.transfer_id

    def retry(self, transfer_id: str, now: int) -> None:
        item, status = self.store.get(transfer_id, now)
        if item.sender != self.store.local or status not in ("failed", "pending"):
            raise TransferError("Message is not retryable")
        self._dispatch(item, now)

    def _dispatch(self, item: Envelope, now: int) -> None:
        key = item.transfer_id
        try:
            if self.direct is not None and self.direct.deliver(item, now):
                self.store.mark(key, "delivered")
            elif self.relay is not None:
                # Persist the cleanup obligation *before* a PUT whose outcome may be ambiguous.
                self.store.mark(key, "pending", via_relay=True)
                self.relay.publish(item)
                self.store.mark(key, "sent")
            else:
                self.store.mark(key, "pending")
        except TransferError:
            self.store.mark(key, "failed")

    def receive(self, item: Envelope, now: int) -> None:
        if (item.sender, item.recipient) != (self.store.peer, self.store.local):
            raise TransferError("Unexpected transfer peer")
        if item.expires_at <= now or item.created_at > now + 300:
            raise TransferError("Expired or future transfer")
        self.store.add(item, "delivered")

    def sync(self, now: int, *, dispatch_before: int | None = None) -> None:
        """Run on activation, reconnect and periodic maintenance. Retry cleanup even when idle."""
        self.store.expire(now)
        for key in self.store.ids(now, "pending"):
            if (
                dispatch_before is not None
                and self.store.get(key, now)[0].created_at > dispatch_before
            ):
                continue
            self.retry(key, now)
        if self.relay is None:
            return
        incomplete = False
        for expired in self.store.pending_cleanup():
            try:
                self.relay.collect(expired, now)
                self.store.cleaned(expired)
            except TransferError:
                incomplete = True
        # Known receipt keys are readable independently of permission to list the inbox.
        # Even a failed PUT may have reached storage before the connection dropped.
        for key in self.store.awaiting_receipts(now):
            item, _ = self.store.get(key, now)
            try:
                if self.relay.acknowledged(item):
                    self.store.mark(key, "delivered")
            except TransferError:
                incomplete = True
        for item in self.relay.inbox(now):
            try:
                self.receive(item, now)
                self.relay.acknowledge(item)
            except TransferError:
                incomplete = True
        if incomplete:
            raise TransferError("Some relay operations are still pending")
