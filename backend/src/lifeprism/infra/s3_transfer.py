"""One short-lived, peer-bound offer per paired phone. Only local UI can authorize."""

from __future__ import annotations

import base64
import json
import secrets
import threading
import time
from collections.abc import Callable
from dataclasses import dataclass
from typing import Literal

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
from pydantic import BaseModel, ConfigDict, Field

from lifeprism.shared import ValidationError


class TransferBody(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    grant_id: str = Field(min_length=32, max_length=64)


class MobileProof(TransferBody):
    public_key: str = Field(max_length=44)
    signature: str = Field(max_length=88)


class S3Offer(BaseModel):
    grant_id: str
    peer_id: str
    host_id: str
    mobile_id: str
    vault_id: str
    config_revision: int
    endpoint: str
    region: str
    bucket: str
    prefix: str
    credentials: bool
    decryption: bool
    # A decryption grant can be read-only when the primary has lost its
    # recovery key. Writable grants still require the recovery-key path.
    write: bool = False

    def challenge(self) -> bytes:
        return (
            b"LP2-S3-IMPORT|"
            + json.dumps(
                self.model_dump(), ensure_ascii=False, sort_keys=True, separators=(",", ":")
            ).encode()
        )


class S3Delivery(BaseModel):
    grant_id: str
    access_key_id: str | None = Field(default=None, repr=False)
    secret_access_key: str | None = Field(default=None, repr=False)
    slot_id: str | None = None
    rdk: str | None = Field(default=None, repr=False)
    admin_public_key: str | None = None


@dataclass(repr=False)
class _Grant:
    offer: S3Offer
    expires: float
    deliver: Callable[[bytes], S3Delivery] | None


def denied() -> ValidationError:
    return ValidationError("Invalid or expired transfer", code="INVALID_S3_TRANSFER")


class S3Transfers:
    def __init__(self, clock: Callable[[], float] = time.monotonic) -> None:
        self.clock = clock
        self._lock = threading.RLock()
        self._grants: dict[str, _Grant] = {}

    def expire(self) -> None:
        with self._lock:
            for key, g in list(self._grants.items()):
                if self.clock() >= g.expires:
                    del self._grants[key]

    def forget(self, peer: str) -> None:
        with self._lock:
            self._grants.pop(peer, None)

    def authorize(self, offer: S3Offer, deliver: Callable[[bytes], S3Delivery]) -> None:
        if len(offer.model_dump_json().encode()) > 4096:
            raise denied()
        with self._lock:
            self._grants[offer.peer_id] = _Grant(offer, self.clock() + 120, deliver)

    def pending_offers(self) -> list[tuple[S3Offer, float]]:
        """Only unclaimed grants can still be withdrawn."""
        with self._lock:
            self.expire()
            now = self.clock()
            return [
                (g.offer, g.expires - now)
                for g in self._grants.values()
                if g.deliver and g.expires > now
            ]

    def pending(self, peer: str) -> S3Offer | None:
        with self._lock:
            self.expire()
            g = self._grants.get(peer)
            return g.offer if g and g.deliver else None

    def _get(self, peer: str, body: TransferBody) -> _Grant:
        self.expire()
        g = self._grants.get(peer)
        if not g or not secrets.compare_digest(g.offer.grant_id.encode(), body.grant_id.encode()):
            raise denied()
        return g

    def claim(self, peer: str, body: MobileProof) -> S3Delivery:
        with self._lock:
            g = self._get(peer, body)
            if g.deliver is None:
                raise denied()
            try:
                key = base64.b64decode(body.public_key, validate=True)
                Ed25519PublicKey.from_public_bytes(key).verify(
                    base64.b64decode(body.signature, validate=True), g.offer.challenge()
                )
            except (InvalidSignature, ValueError):
                raise denied() from None
            deliver, g.deliver = g.deliver, None
        result = deliver(key)
        with self._lock:
            if (
                self._get(peer, body) is not g
                or result.grant_id != body.grant_id
                or len(result.model_dump_json().encode()) > 4096
            ):
                raise denied()
            if not g.offer.credentials and (result.access_key_id or result.secret_access_key):
                raise denied()
            if not g.offer.decryption and (result.rdk or result.slot_id or result.admin_public_key):
                raise denied()
            return result

    def finish(self, peer: str, body: TransferBody, action: Literal["confirm", "decline"]) -> None:
        with self._lock:
            g = self._get(peer, body)
            if (g.deliver is None) != (action == "confirm"):
                raise denied()
            self.forget(peer)
