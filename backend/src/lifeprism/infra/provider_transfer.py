"""One-use provider offers. The ordinary sync journal never sees an offer or a key."""

from __future__ import annotations

import ipaddress
import math
import re
import secrets
import socket
import threading
import time
from collections.abc import Callable
from dataclasses import dataclass
from datetime import datetime, timedelta
from typing import Literal
from urllib.parse import urlsplit

from pydantic import Field

from lifeprism.infra.preferences import Id, LocalModel, ModelSnapshot, ProviderConfig
from lifeprism.shared import ClockPort, ConflictError, NotFoundError, ValidationError, format_utc_us

_TTL = 120
# Allow offline pairing for built-in public services. Resolve a user-defined hostname
# only when expressly selected for a transfer, never while browsing local settings.
_PUBLIC = frozenset({"api.openai.com", "api.deepseek.com", "api.anthropic.com"})


def _public_service(url: str) -> bool:
    parsed = urlsplit(url)
    name = parsed.hostname or ""
    if (
        parsed.scheme != "https"
        or not re.fullmatch(r"(?:[a-z0-9-]+\.)+[a-z]{2,63}", name)
        or name.endswith(
            (
                ".lan",
                ".internal",
                ".home",
                ".local",
                ".localhost",
                ".home.arpa",
                ".invalid",
                ".test",
                ".onion",
            )
        )
    ):
        return False
    if name in _PUBLIC and parsed.port in (None, 443):
        return True
    try:
        addresses = socket.getaddrinfo(name, parsed.port or 443, type=socket.SOCK_STREAM)
        ips = [ipaddress.ip_address(str(entry[4][0])) for entry in addresses]
        return bool(ips) and all(addr.is_global and not addr.is_multicast for addr in ips)
    except (OSError, ValueError):
        return False


class AuthorizeProviders(LocalModel):
    peer_id: Id
    instance_id: str
    revision: int = Field(ge=0)
    provider_ids: list[Id] = Field(min_length=1, max_length=32)
    include_keys: bool


class GrantRef(LocalModel):
    grant_id: Id


class CancelGrant(GrantRef):
    peer_id: Id


class TransferProvider(LocalModel):
    id: Id
    name: str
    capability: Literal["llm"] = "llm"
    adapter: Literal["openai", "anthropic", "custom"]
    base_url: str
    models: list[str]
    includes_key: bool


class ProviderOffer(GrantRef):
    peer_id: Id
    host_instance_id: str
    expires_at: str
    include_keys: bool
    providers: list[TransferProvider]


class ProviderDelivery(LocalModel):
    offer: ProviderOffer
    keys: dict[Id, str] = Field(repr=False)


type State = Literal[
    "pending", "expired", "revoked", "declined", "claimed", "imported", "changed", "failed"
]


class TransferStatus(GrantRef):
    state: State
    remaining_seconds: int


@dataclass
class _Grant:
    offer: ProviderOffer
    revision: int
    expires: datetime
    deadline: float
    state: State = "pending"


class ProviderTransfers:
    """One active offer per pairing ID. Never queue or cache a vault value."""

    def __init__(
        self,
        *,
        clock: ClockPort,
        active: Callable[[str], bool],
        snapshot: Callable[[], ModelSnapshot],
        read_keys: Callable[[int, list[str]], dict[str, str]],
        api_base: Callable[[ProviderConfig], str],
    ) -> None:
        self._clock = clock
        self._active = active
        self._snapshot = snapshot
        self._read_keys = read_keys
        self._api_base = api_base
        self._grants: dict[str, _Grant] = {}
        self._lock = threading.Lock()

    def _require_active(self, peer: str) -> None:
        if not self._active(peer):
            raise NotFoundError("配对不存在或已撤销", code="INACTIVE_PEER")

    def _status(self, grant: _Grant) -> TransferStatus:
        remaining = min(
            (grant.expires - self._clock.now_utc()).total_seconds(),
            grant.deadline - time.monotonic(),
        )
        if grant.state == "pending":
            if remaining <= 0:
                grant.state = "expired"
            elif self._snapshot().revision != grant.revision:
                grant.state = "changed"
        return TransferStatus(
            grant_id=grant.offer.grant_id,
            state=grant.state,
            remaining_seconds=max(0, math.ceil(remaining)) if grant.state == "pending" else 0,
        )

    def authorize(self, req: AuthorizeProviders) -> TransferStatus:
        self._require_active(req.peer_id)
        snap = self._snapshot()
        if snap.revision != req.revision or snap.instance_id != req.instance_id:
            raise ConflictError("模型配置已更新。请重新选择")
        choices = {p.id: p for p in snap.config.providers}
        if len(set(req.provider_ids)) != len(req.provider_ids):
            raise ValidationError("重复的服务商")
        profiles: list[TransferProvider] = []
        for pid in req.provider_ids:
            provider = choices.get(pid)
            if not provider or not provider.models or not _public_service(provider.base_url):
                raise ValidationError("只能发送已配置模型且可验证为公网 HTTPS 的在线服务")
            profiles.append(
                TransferProvider(
                    id=pid,
                    name=provider.name,
                    adapter=provider.adapter,
                    base_url=self._api_base(provider),
                    models=[m.name for m in provider.models],
                    includes_key=req.include_keys and pid in snap.secured,
                )
            )
        with self._lock:
            self._require_active(req.peer_id)
            if self._snapshot().revision != req.revision:
                raise ConflictError("模型配置已更新。请重新选择")
            expires = self._clock.now_utc() + timedelta(seconds=_TTL)
            offer = ProviderOffer(
                grant_id=secrets.token_urlsafe(24),
                peer_id=req.peer_id,
                host_instance_id=snap.instance_id,
                expires_at=format_utc_us(expires),
                include_keys=any(p.includes_key for p in profiles),
                providers=profiles,
            )
            if len(offer.model_dump_json().encode()) > 512 * 1024:
                raise ValidationError("配置过大。请分批发送")
            grant = _Grant(offer, snap.revision, expires, time.monotonic() + _TTL)
            self._grants[req.peer_id] = grant
            return self._status(grant)

    def status(self, peer: str) -> TransferStatus | None:
        with self._lock:
            grant = self._grants.get(peer)
            return self._status(grant) if grant else None

    def pending(self, peer: str) -> ProviderOffer | None:
        with self._lock:
            grant = self._grants.get(peer)
            return grant.offer if grant and self._status(grant).state == "pending" else None

    def _find(self, peer: str, ref: GrantRef) -> _Grant:
        grant = self._grants.get(peer)
        if not grant:
            raise NotFoundError("未找到此设备的授权", code="NO_TRANSFER")
        if grant.offer.grant_id != ref.grant_id:
            raise ConflictError("授权已更换", code="TRANSFER_REPLACED")
        return grant

    def finish(
        self, peer: str, ref: GrantRef, state: Literal["revoked", "declined", "imported"]
    ) -> TransferStatus:
        with self._lock:
            grant = self._find(peer, ref)
            current = self._status(grant)
            if current.state == state:
                return current
            if current.state != ("claimed" if state == "imported" else "pending"):
                raise ConflictError("授权不可用", code="INACTIVE_TRANSFER")
            grant.state = state
            return self._status(grant)

    def forget(self, peer: str) -> None:
        with self._lock:
            self._grants.pop(peer, None)

    def claim(self, peer: str, ref: GrantRef) -> ProviderDelivery:
        with self._lock:
            grant = self._find(peer, ref)
            self._require_active(peer)
            if self._status(grant).state != "pending":
                raise ConflictError("请在电脑上重新授权", code="INACTIVE_TRANSFER")
            try:
                ids = [p.id for p in grant.offer.providers if p.includes_key]
                keys = self._read_keys(grant.revision, ids) if ids else {}
                self._require_active(peer)
                if self._status(grant).state != "pending":
                    raise ConflictError("请在电脑上重新授权", code="INACTIVE_TRANSFER")
                result = ProviderDelivery(offer=grant.offer, keys=keys)
            except Exception:
                grant.state = "failed"
                raise ConflictError("无法完成传输。请重新授权", code="TRANSFER_FAILED") from None
            grant.state = "claimed"
            return result
