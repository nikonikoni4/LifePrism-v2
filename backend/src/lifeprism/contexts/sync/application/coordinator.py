from __future__ import annotations

import threading
from collections.abc import Generator
from contextlib import contextmanager
from datetime import datetime, timedelta
from typing import Literal

from lifeprism.contexts.sync.domain import (
    DEFAULT_LAN_SESSION_TTL_SECONDS,
    MAX_LAN_SESSION_TTL_SECONDS,
    MIN_LAN_SESSION_TTL_SECONDS,
    LanSyncSessionLease,
    S3LeaseToken,
)
from lifeprism.shared import (
    ClockPort,
    ConflictError,
    InstanceId,
    ValidationError,
    format_utc_us,
    new_uuid7,
    require_identifier,
)

_ChannelState = Literal["IDLE", "S3_ACTIVE", "LAN_ACTIVE", "DRAINING"]
_LanMode = Literal["session", "legacy", "client"]
_DrainTarget = Literal["idle", "s3", "lan_session", "lan_client"]


class SyncCoordinator:
    """Single-channel mutual exclusion & generation-fenced LAN session lease coordinator.

    Enforces strict 4-state mutual exclusion across S3 sync, LAN host sessions, legacy
    sessionless LAN requests (when S3 is disabled), and local initiator LAN sync:
      - `IDLE`
      - `S3_ACTIVE`
      - `LAN_ACTIVE` (`session` | `legacy` | `client`)
      - `DRAINING` (strict single drainer — competing callers fail fast with 409 SYNC_CHANNEL_BUSY)

    Lock ordering invariant:
      - `DB lock -> Coordinator short state lock`.
      - `_lock` is held ONLY for O(1) in-memory state transitions and NEVER invokes DB or I/O.
      - `lan_commit_permit()` acquires `_lock` briefly to validate & increment `commit_permits_active`,
        releases `_lock` before yielding, and decrements on exit — allowing a single continuous
        permit across irreversible file replace + SQLite COMMIT with zero lock inversion.
    """

    def __init__(self, *, clock: ClockPort, s3_enabled: bool = False) -> None:
        self._clock = clock
        self._lock = threading.Lock()
        self._cond = threading.Condition(self._lock)

        self._s3_enabled: bool = bool(s3_enabled)
        self._state: _ChannelState = "IDLE"
        self._next_generation: int = 0

        # Active S3 / LAN fields.
        self._owner_id: str | None = None
        self._generation: int = 0
        self._lan_mode: _LanMode | None = None
        self._lan_session_id: str | None = None
        self._lan_peer_id: InstanceId | None = None
        self._lan_expires_at: datetime | None = None
        self._lan_ttl_seconds: float = DEFAULT_LAN_SESSION_TTL_SECONDS

        # Active counters (never forcibly zeroed on drain timeout/cancellation!).
        self._in_flight_count: int = 0
        self._commit_permits_active: int = 0

        # Single-drainer takeover fields when `_state == "DRAINING"`.
        self._drain_target: _DrainTarget = "idle"
        self._drain_owner_id: str | None = None
        self._drain_generation: int = 0

    @property
    def s3_enabled(self) -> bool:
        with self._lock:
            return self._s3_enabled

    def snapshot_state(self) -> dict[str, object]:
        """Diagnostic snapshot for unit tests & status views."""
        with self._lock:
            return {
                "state": self._state,
                "s3_enabled": self._s3_enabled,
                "generation": self._generation,
                "owner_id": self._owner_id,
                "lan_mode": self._lan_mode,
                "lan_session_id": self._lan_session_id,
                "lan_peer_id": str(self._lan_peer_id) if self._lan_peer_id is not None else None,
                "in_flight_count": self._in_flight_count,
                "commit_permits_active": self._commit_permits_active,
                "drain_target": self._drain_target if self._state == "DRAINING" else None,
            }

    def _alloc_generation_locked(self) -> int:
        self._next_generation += 1
        return self._next_generation

    def _is_lan_session_expired_locked(self, now: datetime) -> bool:
        return (
            self._state == "LAN_ACTIVE"
            and self._lan_mode == "session"
            and self._lan_expires_at is not None
            and now >= self._lan_expires_at
        )

    def _reset_to_idle_locked(self) -> None:
        self._state = "IDLE"
        self._owner_id = None
        self._lan_mode = None
        self._lan_session_id = None
        self._lan_peer_id = None
        self._lan_expires_at = None
        self._drain_target = "idle"
        self._drain_owner_id = None
        self._drain_generation = 0
        self._cond.notify_all()

    def _maybe_finish_idle_drain_locked(self) -> None:
        if (
            self._state == "DRAINING"
            and self._in_flight_count == 0
            and self._commit_permits_active == 0
        ):
            if self._drain_target == "idle":
                self._reset_to_idle_locked()
            else:
                self._cond.notify_all()

    def _wait_for_drain_locked(
        self,
        *,
        expected_owner: str,
        expected_generation: int,
        drain_timeout_s: float,
    ) -> None:
        """Wait for both in-flight ops and commit permits to drain to 0 for a single drainer."""
        if drain_timeout_s < 0:
            raise ValidationError("drain_timeout_s must be >= 0", code="INVALID_TIMEOUT")
        deadline = self._clock.now_utc() + timedelta(seconds=drain_timeout_s)
        try:
            while (
                self._state == "DRAINING"
                and self._drain_owner_id == expected_owner
                and self._drain_generation == expected_generation
                and (self._in_flight_count > 0 or self._commit_permits_active > 0)
            ):
                remaining = (deadline - self._clock.now_utc()).total_seconds()
                if remaining <= 0:
                    raise ConflictError(
                        "Timed out draining in-flight LAN sync operations",
                        code="SYNC_CHANNEL_DRAIN_TIMEOUT",
                    )
                notified = self._cond.wait(timeout=remaining)
                if not notified and (self._in_flight_count > 0 or self._commit_permits_active > 0):
                    raise ConflictError(
                        "Timed out draining in-flight LAN sync operations",
                        code="SYNC_CHANNEL_DRAIN_TIMEOUT",
                    )
        except BaseException:
            # Cancellation/timeout safety: NEVER zero counts; atomically switch to IDLE if
            # counts already hit 0, otherwise hand off cleanup to the last exiting operation.
            if (
                self._state == "DRAINING"
                and self._drain_owner_id == expected_owner
                and self._drain_generation == expected_generation
            ):
                if self._in_flight_count == 0 and self._commit_permits_active == 0:
                    self._reset_to_idle_locked()
                else:
                    self._drain_target = "idle"
                    self._drain_owner_id = None
                    self._drain_generation = 0
                    self._cond.notify_all()
            raise

        if not (
            self._state == "DRAINING"
            and self._drain_owner_id == expected_owner
            and self._drain_generation == expected_generation
            and self._in_flight_count == 0
            and self._commit_permits_active == 0
        ):
            raise ConflictError(
                "Sync channel drain state changed unexpectedly",
                code="SYNC_CHANNEL_BUSY",
            )

    def set_s3_enabled(self, enabled: bool, *, drain_timeout_s: float = 5.0) -> None:
        """Toggle dual-channel S3 mode; enabling drains any active legacy sessionless LAN ops."""
        with self._cond:
            self._s3_enabled = bool(enabled)
            if not self._s3_enabled:
                return
            if self._state == "LAN_ACTIVE" and self._lan_mode == "legacy":
                if self._in_flight_count == 0 and self._commit_permits_active == 0:
                    self._reset_to_idle_locked()
                    return
                gen = self._alloc_generation_locked()
                owner = f"enable-s3-{gen}"
                self._state = "DRAINING"
                self._drain_target = "idle"
                self._drain_owner_id = owner
                self._drain_generation = gen
                self._wait_for_drain_locked(
                    expected_owner=owner,
                    expected_generation=gen,
                    drain_timeout_s=drain_timeout_s,
                )
                self._reset_to_idle_locked()

    # ---- S3 Exclusive Channel Lease ----

    def acquire_s3(self, owner_id: str, *, drain_timeout_s: float = 5.0) -> S3LeaseToken:
        checked_owner = require_identifier(owner_id, "owner_id")
        with self._cond:
            now = self._clock.now_utc()
            if self._state == "IDLE":
                gen = self._alloc_generation_locked()
                self._state = "S3_ACTIVE"
                self._owner_id = checked_owner
                self._generation = gen
                return S3LeaseToken(owner_id=checked_owner, lease_generation=gen)

            if self._state == "DRAINING" or self._state == "S3_ACTIVE":
                raise ConflictError(
                    "Sync channel is busy with another operation",
                    code="SYNC_CHANNEL_BUSY",
                )

            # LAN_ACTIVE: can only preempt expired LAN sessions or legacy ops when S3 enabled.
            can_preempt = self._is_lan_session_expired_locked(now) or (
                self._lan_mode == "legacy" and self._s3_enabled
            )
            if not can_preempt:
                raise ConflictError(
                    "An active LAN sync session currently holds the sync channel",
                    code="SYNC_CHANNEL_BUSY",
                )

            gen = self._alloc_generation_locked()
            self._state = "DRAINING"
            self._drain_target = "s3"
            self._drain_owner_id = checked_owner
            self._drain_generation = gen
            self._cond.notify_all()

            if self._in_flight_count > 0 or self._commit_permits_active > 0:
                self._wait_for_drain_locked(
                    expected_owner=checked_owner,
                    expected_generation=gen,
                    drain_timeout_s=drain_timeout_s,
                )

            self._state = "S3_ACTIVE"
            self._owner_id = checked_owner
            self._generation = gen
            self._lan_mode = None
            self._lan_session_id = None
            self._lan_peer_id = None
            self._lan_expires_at = None
            self._drain_target = "idle"
            self._drain_owner_id = None
            self._drain_generation = 0
            return S3LeaseToken(owner_id=checked_owner, lease_generation=gen)

    def release_s3(self, token: S3LeaseToken) -> None:
        with self._cond:
            if (
                self._state == "S3_ACTIVE"
                and self._owner_id == token.owner_id
                and self._generation == token.lease_generation
            ):
                self._reset_to_idle_locked()

    @contextmanager
    def s3_lease(self, owner_id: str, *, drain_timeout_s: float = 5.0) -> Generator[S3LeaseToken]:
        token = self.acquire_s3(owner_id, drain_timeout_s=drain_timeout_s)
        try:
            yield token
        finally:
            self.release_s3(token)

    # ---- Initiator-side Local LAN Client Lease ----

    def acquire_lan_client(self, owner_id: str, *, drain_timeout_s: float = 5.0) -> int:
        checked_owner = require_identifier(owner_id, "owner_id")
        with self._cond:
            now = self._clock.now_utc()
            if self._state == "IDLE":
                gen = self._alloc_generation_locked()
                self._state = "LAN_ACTIVE"
                self._lan_mode = "client"
                self._owner_id = checked_owner
                self._generation = gen
                return gen

            if self._is_lan_session_expired_locked(now):
                gen = self._alloc_generation_locked()
                self._state = "DRAINING"
                self._drain_target = "lan_client"
                self._drain_owner_id = checked_owner
                self._drain_generation = gen
                self._cond.notify_all()
                if self._in_flight_count > 0 or self._commit_permits_active > 0:
                    self._wait_for_drain_locked(
                        expected_owner=checked_owner,
                        expected_generation=gen,
                        drain_timeout_s=drain_timeout_s,
                    )
                self._state = "LAN_ACTIVE"
                self._lan_mode = "client"
                self._owner_id = checked_owner
                self._generation = gen
                self._lan_session_id = None
                self._lan_peer_id = None
                self._lan_expires_at = None
                self._drain_target = "idle"
                self._drain_owner_id = None
                self._drain_generation = 0
                return gen

            raise ConflictError(
                "Sync channel is busy with another operation",
                code="SYNC_CHANNEL_BUSY",
            )

    def release_lan_client(self, owner_id: str, lease_generation: int) -> None:
        with self._cond:
            if (
                self._state == "LAN_ACTIVE"
                and self._lan_mode == "client"
                and self._owner_id == owner_id
                and self._generation == lease_generation
            ):
                self._reset_to_idle_locked()

    @contextmanager
    def lan_client_lease(self, owner_id: str, *, drain_timeout_s: float = 5.0) -> Generator[int]:
        gen = self.acquire_lan_client(owner_id, drain_timeout_s=drain_timeout_s)
        try:
            yield gen
        finally:
            self.release_lan_client(owner_id, gen)

    # ---- Host-side Explicit LAN Session Lease ----

    def acquire_lan_session(
        self,
        peer_instance_id: InstanceId,
        *,
        ttl_seconds: float = DEFAULT_LAN_SESSION_TTL_SECONDS,
        drain_timeout_s: float = 5.0,
    ) -> LanSyncSessionLease:
        checked_peer = InstanceId(require_identifier(str(peer_instance_id), "peer_instance_id"))
        if (
            isinstance(ttl_seconds, bool)
            or ttl_seconds < MIN_LAN_SESSION_TTL_SECONDS
            or ttl_seconds > MAX_LAN_SESSION_TTL_SECONDS
        ):
            raise ValidationError(
                f"ttl_seconds must be within [{MIN_LAN_SESSION_TTL_SECONDS}, {MAX_LAN_SESSION_TTL_SECONDS}]",
                code="INVALID_SESSION_TTL",
            )
        with self._cond:
            now = self._clock.now_utc()
            if self._state == "IDLE":
                return self._grant_lan_session_locked(checked_peer, ttl_seconds, now)

            if self._state in ("S3_ACTIVE", "DRAINING"):
                raise ConflictError(
                    "Sync channel is busy with another operation",
                    code="SYNC_CHANNEL_BUSY",
                )

            # LAN_ACTIVE: allow single-drainer takeover if expired OR same-peer re-acquire.
            same_peer_session = self._lan_mode == "session" and self._lan_peer_id == checked_peer
            expired = self._is_lan_session_expired_locked(now)
            if not (same_peer_session or expired):
                raise ConflictError(
                    "Sync channel is currently held by another LAN sync operation",
                    code="SYNC_CHANNEL_BUSY",
                )

            gen = self._alloc_generation_locked()
            owner = f"lan-peer:{checked_peer}"
            self._state = "DRAINING"
            self._drain_target = "lan_session"
            self._drain_owner_id = owner
            self._drain_generation = gen
            self._cond.notify_all()

            if self._in_flight_count > 0 or self._commit_permits_active > 0:
                self._wait_for_drain_locked(
                    expected_owner=owner,
                    expected_generation=gen,
                    drain_timeout_s=drain_timeout_s,
                )

            fresh_now = self._clock.now_utc()
            return self._grant_lan_session_locked(
                checked_peer,
                ttl_seconds,
                fresh_now,
                preallocated_generation=gen,
            )

    def _grant_lan_session_locked(
        self,
        peer: InstanceId,
        ttl_seconds: float,
        now: datetime,
        *,
        preallocated_generation: int | None = None,
    ) -> LanSyncSessionLease:
        gen = (
            preallocated_generation
            if preallocated_generation is not None
            else self._alloc_generation_locked()
        )
        session_id = new_uuid7()
        expires = now + timedelta(seconds=ttl_seconds)
        self._state = "LAN_ACTIVE"
        self._lan_mode = "session"
        self._owner_id = f"lan-peer:{peer}"
        self._generation = gen
        self._lan_session_id = session_id
        self._lan_peer_id = peer
        self._lan_expires_at = expires
        self._lan_ttl_seconds = float(ttl_seconds)
        self._drain_target = "idle"
        self._drain_owner_id = None
        self._drain_generation = 0
        return LanSyncSessionLease(
            session_id=session_id,
            peer_instance_id=peer,
            lease_generation=gen,
            expires_at=format_utc_us(expires),
            ttl_seconds=float(ttl_seconds),
        )

    def heartbeat_lan_session(
        self,
        session_id: str,
        peer_instance_id: InstanceId,
        lease_generation: int,
        *,
        ttl_seconds: float | None = None,
    ) -> LanSyncSessionLease:
        with self._cond:
            now = self._clock.now_utc()
            if (
                self._state != "LAN_ACTIVE"
                or self._lan_mode != "session"
                or self._lan_session_id != session_id
                or self._lan_peer_id != peer_instance_id
                or self._generation != lease_generation
                or self._lan_expires_at is None
                or now >= self._lan_expires_at
            ):
                raise ConflictError(
                    "LAN sync session has expired or been superseded",
                    code="LAN_SESSION_EXPIRED",
                )
            effective_ttl = self._lan_ttl_seconds if ttl_seconds is None else float(ttl_seconds)
            if (
                effective_ttl < MIN_LAN_SESSION_TTL_SECONDS
                or effective_ttl > MAX_LAN_SESSION_TTL_SECONDS
            ):
                raise ValidationError(
                    f"ttl_seconds must be within [{MIN_LAN_SESSION_TTL_SECONDS}, {MAX_LAN_SESSION_TTL_SECONDS}]",
                    code="INVALID_SESSION_TTL",
                )
            expires = now + timedelta(seconds=effective_ttl)
            self._lan_expires_at = expires
            self._lan_ttl_seconds = effective_ttl
            return LanSyncSessionLease(
                session_id=session_id,
                peer_instance_id=peer_instance_id,
                lease_generation=lease_generation,
                expires_at=format_utc_us(expires),
                ttl_seconds=effective_ttl,
            )

    def release_lan_session(
        self,
        session_id: str,
        peer_instance_id: InstanceId,
        lease_generation: int,
        *,
        drain_timeout_s: float = 5.0,
    ) -> None:
        with self._cond:
            if (
                self._state != "LAN_ACTIVE"
                or self._lan_mode != "session"
                or self._lan_session_id != session_id
                or self._lan_peer_id != peer_instance_id
                or self._generation != lease_generation
            ):
                # Idempotent release: already expired, superseded, or released.
                return

            if self._in_flight_count == 0 and self._commit_permits_active == 0:
                self._reset_to_idle_locked()
                return

            gen = self._alloc_generation_locked()
            owner = f"release:{session_id}"
            self._state = "DRAINING"
            self._drain_target = "idle"
            self._drain_owner_id = owner
            self._drain_generation = gen
            self._cond.notify_all()
            self._wait_for_drain_locked(
                expected_owner=owner,
                expected_generation=gen,
                drain_timeout_s=drain_timeout_s,
            )
            self._reset_to_idle_locked()

    # ---- Per-Request Admission & Irreversible Commit Permit ----

    @contextmanager
    def lan_operation(
        self,
        session_id: str,
        peer_instance_id: InstanceId,
        lease_generation: int,
    ) -> Generator[None]:
        with self._cond:
            now = self._clock.now_utc()
            if (
                self._state != "LAN_ACTIVE"
                or self._lan_mode != "session"
                or self._lan_session_id != session_id
                or self._lan_peer_id != peer_instance_id
                or self._generation != lease_generation
                or self._lan_expires_at is None
                or now >= self._lan_expires_at
            ):
                raise ConflictError(
                    "LAN sync session has expired or is not active",
                    code="LAN_SESSION_EXPIRED",
                )
            self._in_flight_count += 1
        try:
            yield
        finally:
            with self._cond:
                self._in_flight_count -= 1
                self._maybe_finish_idle_drain_locked()

    @contextmanager
    def legacy_lan_operation(self) -> Generator[None]:
        """Track sessionless legacy LAN requests when S3 is disabled; reject when S3 enabled."""
        with self._cond:
            if self._s3_enabled:
                raise ConflictError(
                    "Explicit LAN sync session headers are required when object storage sync is enabled",
                    code="LAN_SESSION_REQUIRED",
                )
            if self._state == "IDLE":
                self._state = "LAN_ACTIVE"
                self._lan_mode = "legacy"
                self._owner_id = "legacy-lan"
                self._generation = self._alloc_generation_locked()
            elif not (self._state == "LAN_ACTIVE" and self._lan_mode == "legacy"):
                raise ConflictError(
                    "Sync channel is busy with another operation",
                    code="SYNC_CHANNEL_BUSY",
                )
            self._in_flight_count += 1
        try:
            yield
        finally:
            with self._cond:
                self._in_flight_count -= 1
                if (
                    self._state == "LAN_ACTIVE"
                    and self._lan_mode == "legacy"
                    and self._in_flight_count == 0
                    and self._commit_permits_active == 0
                ):
                    self._reset_to_idle_locked()
                else:
                    self._maybe_finish_idle_drain_locked()

    @contextmanager
    def lan_commit_permit(
        self,
        session_id: str,
        peer_instance_id: InstanceId,
        lease_generation: int,
    ) -> Generator[None]:
        """Short-lived non-revocable commit permit held across SQLite COMMIT / file replace.

        Lock order: `DB lock -> Coordinator short state lock`. `_lock` is released immediately
        after incrementing `commit_permits_active`, preventing any lock inversion while blocking
        drainers until the irreversible mutation completes.
        """
        with self._cond:
            now = self._clock.now_utc()
            if (
                self._state != "LAN_ACTIVE"
                or self._lan_mode != "session"
                or self._lan_session_id != session_id
                or self._lan_peer_id != peer_instance_id
                or self._generation != lease_generation
                or self._lan_expires_at is None
                or now >= self._lan_expires_at
            ):
                raise ConflictError(
                    "LAN sync session expired before irreversible commit",
                    code="LAN_SESSION_EXPIRED",
                )
            self._commit_permits_active += 1
        try:
            yield
        finally:
            with self._cond:
                self._commit_permits_active -= 1
                self._maybe_finish_idle_drain_locked()
