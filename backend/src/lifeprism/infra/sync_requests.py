"""In-memory host-coordinated LAN sync requests and active peer long-poll wakeup."""

from __future__ import annotations

import asyncio
import math
import secrets
import threading
import time
from collections.abc import Callable
from dataclasses import dataclass
from datetime import datetime, timedelta
from typing import Literal

from pydantic import BaseModel, ConfigDict, Field, StrictBool, StrictInt, StrictStr

from lifeprism.shared import (
    ClockPort,
    ConflictError,
    NotFoundError,
    ValidationError,
    format_utc_us,
)

DEFAULT_SYNC_REQUEST_TTL_SECONDS = 30
MAX_WAIT_SECONDS = 25.0
_SYNCING_INACTIVITY_TIMEOUT_SECONDS = 120.0
_STRICT_CONFIG = ConfigDict(extra="forbid", allow_inf_nan=False)

SyncRequestState = Literal["pending", "syncing", "completed", "failed", "expired", "cancelled"]


class SyncRequestSummary(BaseModel):
    model_config = _STRICT_CONFIG

    pulled_rows: StrictInt = Field(default=0, ge=0)
    pushed_rows: StrictInt = Field(default=0, ge=0)
    blobs_downloaded: StrictInt = Field(default=0, ge=0)
    blobs_uploaded: StrictInt = Field(default=0, ge=0)
    converged: StrictBool = True


class SyncRequestOffer(BaseModel):
    model_config = _STRICT_CONFIG

    request_id: StrictStr = Field(pattern=r"^[a-zA-Z0-9_-]{1,64}$")
    requested_at: StrictStr
    expires_at: StrictStr


class SyncRequestWaitResponse(BaseModel):
    model_config = _STRICT_CONFIG

    request: SyncRequestOffer | None = None


class SyncRequestCompleteRequest(BaseModel):
    model_config = _STRICT_CONFIG

    request_id: StrictStr = Field(pattern=r"^[a-zA-Z0-9_-]{1,64}$")
    status: Literal["completed", "failed"]
    pulled_rows: StrictInt = Field(default=0, ge=0)
    pushed_rows: StrictInt = Field(default=0, ge=0)
    blobs_downloaded: StrictInt = Field(default=0, ge=0)
    blobs_uploaded: StrictInt = Field(default=0, ge=0)
    converged: StrictBool = True
    error_detail: StrictStr | None = Field(default=None, max_length=500)


class SyncRequestStatus(BaseModel):
    model_config = _STRICT_CONFIG

    request_id: StrictStr
    state: SyncRequestState
    requested_at: StrictStr
    expires_at: StrictStr
    remaining_seconds: StrictInt = Field(ge=0)
    peer_id: StrictStr | None = None
    peer_name: StrictStr | None = None
    peer_ip: StrictStr | None = None
    completed_at: StrictStr | None = None
    summary: SyncRequestSummary | None = None
    error_detail: StrictStr | None = None
    host_sync_seq: StrictInt = Field(default=0, ge=0)


@dataclass
class _ActiveRequest:
    request_id: str
    requested_at: datetime
    expires_at: datetime
    deadline_mono: float
    state: SyncRequestState = "pending"
    peer_id: str | None = None
    peer_name: str | None = None
    peer_ip: str | None = None
    completed_at: datetime | None = None
    summary: SyncRequestSummary | None = None
    error_detail: str | None = None
    claimed_via_watcher: bool = False
    host_sync_seq: int = 0


@dataclass(frozen=True, slots=True)
class _Waiter:
    peer_id: str
    loop: asyncio.AbstractEventLoop
    event: asyncio.Event


class SyncRequests:
    """Coordinates Windows-initiated sync requests with live authenticated iOS long-poll listeners."""

    def __init__(
        self,
        *,
        clock: ClockPort,
        has_active_peers: Callable[[], bool],
        current_sync_seq: Callable[[], int],
    ) -> None:
        self._clock = clock
        self._has_active_peers = has_active_peers
        self._current_sync_seq = current_sync_seq
        self._lock = threading.Lock()
        self._current: _ActiveRequest | None = None
        self._waiters: dict[str, _Waiter] = {}
        self._revoked_peers: set[str] = set()
        self._closed = False

    def _wake_waiters(self, waiters: list[_Waiter]) -> None:
        for waiter in waiters:
            if waiter.loop.is_closed():
                continue
            try:
                waiter.loop.call_soon_threadsafe(waiter.event.set)
            except RuntimeError:
                continue

    def _evaluate_locked(self, req: _ActiveRequest) -> SyncRequestStatus:
        now_dt = self._clock.now_utc()
        now_mono = time.monotonic()
        if req.state == "pending":
            remaining = min(
                (req.expires_at - now_dt).total_seconds(),
                req.deadline_mono - now_mono,
            )
            if remaining <= 0:
                req.state = "expired"
                remaining_int = 0
            else:
                remaining_int = max(0, math.ceil(remaining))
        elif req.state == "syncing":
            remaining_sync = req.deadline_mono - now_mono
            if remaining_sync <= 0:
                req.state = "expired"
                req.error_detail = req.error_detail or "等待手机完成同步超时。请确认网络后重试"
                remaining_int = 0
            else:
                remaining_int = max(0, math.ceil(remaining_sync))
        else:
            remaining_int = 0

        return SyncRequestStatus(
            request_id=req.request_id,
            state=req.state,
            requested_at=format_utc_us(req.requested_at),
            expires_at=format_utc_us(req.expires_at),
            remaining_seconds=remaining_int,
            peer_id=req.peer_id,
            peer_name=req.peer_name,
            peer_ip=req.peer_ip,
            completed_at=format_utc_us(req.completed_at) if req.completed_at is not None else None,
            summary=req.summary,
            error_detail=req.error_detail,
            host_sync_seq=req.host_sync_seq,
        )

    def _claim_pending_locked(
        self,
        *,
        peer_id: str,
        peer_name: str,
        remote_ip: str | None,
        via_watcher: bool,
    ) -> SyncRequestOffer | None:
        req = self._current
        if req is None:
            return None
        status = self._evaluate_locked(req)
        if status.state != "pending":
            return None
        req.state = "syncing"
        req.peer_id = peer_id
        req.peer_name = peer_name
        req.peer_ip = remote_ip
        req.claimed_via_watcher = via_watcher
        req.deadline_mono = max(
            req.deadline_mono,
            time.monotonic() + _SYNCING_INACTIVITY_TIMEOUT_SECONDS,
        )
        return SyncRequestOffer(
            request_id=req.request_id,
            requested_at=format_utc_us(req.requested_at),
            expires_at=format_utc_us(req.expires_at),
        )

    def is_peer_online(self, peer_id: str) -> bool:
        with self._lock:
            if self._closed or peer_id in self._revoked_peers:
                return False
            return any(waiter.peer_id == peer_id for waiter in self._waiters.values())

    def online_peer_ids(self) -> frozenset[str]:
        with self._lock:
            if self._closed:
                return frozenset()
            return frozenset(
                waiter.peer_id
                for waiter in self._waiters.values()
                if waiter.peer_id not in self._revoked_peers
            )

    def create_request(
        self,
        *,
        ttl_seconds: int = DEFAULT_SYNC_REQUEST_TTL_SECONDS,
    ) -> SyncRequestStatus:
        if ttl_seconds < 5 or ttl_seconds > 120:
            raise ValidationError(
                f"ttl_seconds must be in [5, 120], got {ttl_seconds}",
                code="INVALID_SYNC_REQUEST_TTL",
            )
        if not self._has_active_peers():
            raise ConflictError(
                "暂无已配对设备。请先扫码配对 iPhone",
                code="NO_PAIRED_PEERS",
            )

        now_seq = self._current_sync_seq()
        waiters_to_wake: list[_Waiter] = []
        with self._lock:
            if self._closed:
                raise ConflictError("同步服务正在停止。请稍后重试", code="SYNC_HOST_STOPPING")
            if self._current is not None:
                existing = self._evaluate_locked(self._current)
                if existing.state in {"pending", "syncing"}:
                    return existing

            now_dt = self._clock.now_utc()
            expires_dt = now_dt + timedelta(seconds=ttl_seconds)
            req = _ActiveRequest(
                request_id=secrets.token_urlsafe(18),
                requested_at=now_dt,
                expires_at=expires_dt,
                deadline_mono=time.monotonic() + ttl_seconds,
                host_sync_seq=now_seq,
            )
            self._current = req
            status = self._evaluate_locked(req)
            waiters_to_wake = list(self._waiters.values())

        self._wake_waiters(waiters_to_wake)
        return status

    def current_status(self) -> SyncRequestStatus | None:
        now_seq = self._current_sync_seq()
        with self._lock:
            if self._current is None:
                return None
            if self._current.state in {"pending", "syncing"}:
                self._current.host_sync_seq = now_seq
            return self._evaluate_locked(self._current)

    def cancel_request(self) -> SyncRequestStatus | None:
        now_seq = self._current_sync_seq()
        with self._lock:
            if self._current is None:
                return None
            current = self._evaluate_locked(self._current)
            if current.state in {"pending", "syncing"}:
                self._current.state = "cancelled"
                self._current.completed_at = self._clock.now_utc()
                self._current.host_sync_seq = now_seq
                return self._evaluate_locked(self._current)
            return current

    async def wait_for_request(
        self,
        *,
        peer_id: str,
        peer_name: str,
        remote_ip: str | None,
        timeout_seconds: float = 20.0,
    ) -> SyncRequestOffer | None:
        clamped = max(0.0, min(float(timeout_seconds), MAX_WAIT_SECONDS))
        loop = asyncio.get_running_loop()
        event = asyncio.Event()
        waiter_id = secrets.token_urlsafe(12)

        with self._lock:
            self._revoked_peers.discard(peer_id)
            if self._closed:
                return None
            offer = self._claim_pending_locked(
                peer_id=peer_id,
                peer_name=peer_name,
                remote_ip=remote_ip,
                via_watcher=True,
            )
            if offer is not None:
                return offer
            if clamped <= 0.0:
                return None
            self._waiters[waiter_id] = _Waiter(peer_id=peer_id, loop=loop, event=event)

        try:
            try:
                await asyncio.wait_for(event.wait(), timeout=clamped)
            except TimeoutError:
                return None

            with self._lock:
                if self._closed or peer_id in self._revoked_peers:
                    return None
                return self._claim_pending_locked(
                    peer_id=peer_id,
                    peer_name=peer_name,
                    remote_ip=remote_ip,
                    via_watcher=True,
                )
        finally:
            with self._lock:
                self._waiters.pop(waiter_id, None)

    def complete_request(
        self,
        *,
        peer_id: str,
        peer_name: str,
        remote_ip: str | None,
        payload: SyncRequestCompleteRequest,
    ) -> SyncRequestStatus:
        now_seq = self._current_sync_seq()
        with self._lock:
            req = self._current
            if req is None or req.request_id != payload.request_id:
                raise NotFoundError("未找到对应的同步请求。", code="SYNC_REQUEST_NOT_FOUND")
            # Only the watcher that received the offer can acknowledge it. A timed-out
            # watcher may still report its outcome until a newer request supersedes it.
            if req.peer_id != peer_id or not req.claimed_via_watcher:
                raise ConflictError("该设备未领取此同步请求。", code="SYNC_REQUEST_NOT_CLAIMANT")
            current = self._evaluate_locked(req)
            if current.state in {"completed", "failed", "cancelled"}:
                return current

            req.peer_name = peer_name
            if remote_ip is not None:
                req.peer_ip = remote_ip
            req.completed_at = self._clock.now_utc()
            req.host_sync_seq = now_seq
            if payload.status == "completed":
                req.state = "completed"
                req.summary = SyncRequestSummary(
                    pulled_rows=payload.pulled_rows,
                    pushed_rows=payload.pushed_rows,
                    blobs_downloaded=payload.blobs_downloaded,
                    blobs_uploaded=payload.blobs_uploaded,
                    converged=payload.converged,
                )
                req.error_detail = None
            else:
                req.state = "failed"
                req.error_detail = payload.error_detail or "手机端同步失败。请稍后重试"
            return self._evaluate_locked(req)

    def observe_blob_activity(self, peer_id: str) -> None:
        """Verified file transfers keep an existing request alive but never claim one."""
        with self._lock:
            req = self._current
            if req is not None and req.peer_id == peer_id and req.state == "syncing":
                now = time.monotonic()
                if now < req.deadline_mono:
                    req.deadline_mono = now + _SYNCING_INACTIVITY_TIMEOUT_SECONDS

    def observe_sync_traffic(
        self,
        *,
        peer_id: str,
        peer_name: str,
        remote_ip: str | None,
        operation: Literal["pull", "push"],
    ) -> None:
        """Keep syncing liveness fresh and support older iOS clients without the watcher route."""
        now_seq = self._current_sync_seq()
        with self._lock:
            req = self._current
            if req is None:
                return
            current = self._evaluate_locked(req)
            if current.state == "pending" and operation == "pull":
                self._claim_pending_locked(
                    peer_id=peer_id,
                    peer_name=peer_name,
                    remote_ip=remote_ip,
                    via_watcher=False,
                )
                req.host_sync_seq = now_seq
            elif current.state == "syncing" and req.peer_id == peer_id:
                req.deadline_mono = max(
                    req.deadline_mono,
                    time.monotonic() + _SYNCING_INACTIVITY_TIMEOUT_SECONDS,
                )
                req.host_sync_seq = now_seq
                if remote_ip is not None:
                    req.peer_ip = remote_ip
                if not req.claimed_via_watcher and operation == "push":
                    req.state = "completed"
                    req.completed_at = self._clock.now_utc()
                    req.peer_name = peer_name

    def forget_peer(self, peer_id: str) -> None:
        waiters_to_wake: list[_Waiter] = []
        with self._lock:
            self._revoked_peers.add(peer_id)
            waiters_to_wake = [w for w in self._waiters.values() if w.peer_id == peer_id]
        self._wake_waiters(waiters_to_wake)

    def close(self) -> None:
        waiters_to_wake: list[_Waiter] = []
        with self._lock:
            self._closed = True
            waiters_to_wake = list(self._waiters.values())
        self._wake_waiters(waiters_to_wake)
