from __future__ import annotations

import hmac
import secrets
import threading
from dataclasses import dataclass, replace
from datetime import datetime, timedelta
from typing import Literal

from lifeprism.contexts.sync.domain import (
    DEFAULT_PAIRING_TTL_SECONDS,
    MAX_PAIRING_TTL_SECONDS,
    MAX_PENDING_CHALLENGES,
    MIN_PAIRING_TTL_SECONDS,
    SYNC_PROTOCOL_VERSION,
    ClaimedPairing,
    PairedPeer,
    PairedPeerRepository,
    PairingChallenge,
    validate_display_name,
)
from lifeprism.shared import (
    ClockPort,
    ConflictError,
    InstanceId,
    NotFoundError,
    Sha256Hex,
    UnitOfWork,
    UtcTimestamp,
    ValidationError,
    format_utc_us,
    new_uuid7,
    require_identifier,
    require_sqlite_non_neg_int,
    require_valid_utf8,
    sha256_text,
    utc_abs_diff_exceeds,
    validate_sha256,
)

_LAST_SEEN_TOUCH_INTERVAL_SECONDS = 60


@dataclass(frozen=True, slots=True)
class _PendingChallenge:
    expires_at: datetime


@dataclass(frozen=True, slots=True)
class PeerLiveActivity:
    """In-memory per-peer live connectivity timestamps (unthrottled, never persisted to sync rows)."""

    last_hello_at: UtcTimestamp | None = None
    last_sync_at: UtcTimestamp | None = None
    last_activity_at: UtcTimestamp | None = None
    last_remote_ip: str | None = None


class PairingService:
    """Transport-agnostic device pairing & Bearer credential service for sync hosts.

    - Pairing codes are short-lived, stored hashed in memory, and strictly single-use.
    - Issued Bearer tokens are stored strictly as SHA-256 hashes in local SQLite.
    - Shared cleanly between Electron admin UI (adapters/http/) and LAN sync host (adapters/sync/).
    """

    def __init__(
        self,
        *,
        repo: PairedPeerRepository,
        uow: UnitOfWork,
        clock: ClockPort,
        host_instance_id: InstanceId,
        default_cert_fingerprint: Sha256Hex | None = None,
    ) -> None:
        self._repo = repo
        self._uow = uow
        self._clock = clock
        self._host_instance_id = host_instance_id
        self._lock = threading.Lock()
        self._pending: dict[Sha256Hex, _PendingChallenge] = {}
        self._live_activity: dict[str, PeerLiveActivity] = {}
        self._default_cert_fingerprint: Sha256Hex | None = (
            validate_sha256(str(default_cert_fingerprint))
            if default_cert_fingerprint is not None
            else None
        )

    @property
    def default_cert_fingerprint(self) -> Sha256Hex | None:
        with self._lock:
            return self._default_cert_fingerprint

    def set_default_cert_fingerprint(self, fingerprint: str | None) -> None:
        """Bind or clear the active TLS leaf certificate fingerprint advertised in challenges."""
        checked: Sha256Hex | None = None
        if fingerprint is not None:
            try:
                checked = validate_sha256(fingerprint)
            except ValueError as exc:
                raise ValidationError(str(exc), code="INVALID_CERT_FINGERPRINT") from exc
        with self._lock:
            self._default_cert_fingerprint = checked

    def _evict_expired_locked(self, now_dt: datetime) -> None:
        expired = [k for k, entry in self._pending.items() if entry.expires_at <= now_dt]
        for k in expired:
            del self._pending[k]

    def create_challenge(
        self,
        *,
        ttl_seconds: int = DEFAULT_PAIRING_TTL_SECONDS,
        cert_fingerprint: str | None = None,
    ) -> PairingChallenge:
        try:
            checked_ttl = require_sqlite_non_neg_int(ttl_seconds, "ttl_seconds")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_PAIRING_TTL") from exc
        if checked_ttl < MIN_PAIRING_TTL_SECONDS or checked_ttl > MAX_PAIRING_TTL_SECONDS:
            raise ValidationError(
                f"ttl_seconds must be in [{MIN_PAIRING_TTL_SECONDS}, {MAX_PAIRING_TTL_SECONDS}], "
                f"got {checked_ttl}",
                code="INVALID_PAIRING_TTL",
            )

        checked_fp: Sha256Hex | None = None
        if cert_fingerprint is not None:
            try:
                checked_fp = validate_sha256(cert_fingerprint)
            except ValueError as exc:
                raise ValidationError(str(exc), code="INVALID_CERT_FINGERPRINT") from exc

        now_dt = self._clock.now_utc()
        expires_dt = now_dt + timedelta(seconds=checked_ttl)
        pair_code = secrets.token_urlsafe(24)
        code_hash = sha256_text(pair_code)

        with self._lock:
            active_fp = self._default_cert_fingerprint
            if active_fp is not None:
                if checked_fp is not None and not hmac.compare_digest(
                    str(checked_fp), str(active_fp)
                ):
                    raise ValidationError(
                        "Requested cert_fingerprint does not match the active Sync Host TLS identity",
                        code="CERT_FINGERPRINT_MISMATCH",
                    )
                effective_fp: Sha256Hex | None = active_fp
            else:
                effective_fp = checked_fp

            self._evict_expired_locked(now_dt)
            while len(self._pending) >= MAX_PENDING_CHALLENGES:
                oldest_key = next(iter(self._pending))
                del self._pending[oldest_key]
            self._pending[code_hash] = _PendingChallenge(expires_at=expires_dt)

        return PairingChallenge(
            pair_code=pair_code,
            host_instance_id=self._host_instance_id,
            protocol_version=SYNC_PROTOCOL_VERSION,
            expires_at=format_utc_us(expires_dt),
            cert_fingerprint=effective_fp,
        )

    def claim_challenge(
        self,
        *,
        pair_code: str,
        display_name: str,
        peer_instance_id: InstanceId,
    ) -> ClaimedPairing:
        try:
            cleaned_code = require_identifier(pair_code, "pair_code")
            cleaned_name = validate_display_name(display_name)
            cleaned_peer_inst = InstanceId(
                require_identifier(str(peer_instance_id), "peer_instance_id")
            )
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_PAIRING_REQUEST") from exc

        if any(ord(ch) < 33 or ord(ch) > 126 for ch in str(cleaned_peer_inst)):
            raise ValidationError(
                "peer_instance_id must be printable non-whitespace ASCII",
                code="INVALID_PAIRING_REQUEST",
            )
        if cleaned_peer_inst == self._host_instance_id:
            raise ValidationError(
                "Cannot pair a sync host with itself",
                code="SELF_PAIRING_FORBIDDEN",
            )

        now_dt = self._clock.now_utc()
        candidate_hash = str(sha256_text(cleaned_code))

        matched_key: Sha256Hex | None = None
        with self._lock:
            self._evict_expired_locked(now_dt)
            for stored_hash in list(self._pending.keys()):
                if hmac.compare_digest(str(stored_hash), candidate_hash):
                    matched_key = stored_hash
                    break
            if matched_key is not None:
                del self._pending[matched_key]

        if matched_key is None:
            raise ValidationError(
                "Invalid or expired pairing code",
                code="INVALID_PAIRING_CODE",
            )

        now_ts = format_utc_us(now_dt)
        raw_token = secrets.token_urlsafe(32)
        peer = PairedPeer(
            peer_id=new_uuid7(),
            peer_instance_id=cleaned_peer_inst,
            display_name=cleaned_name,
            token_hash=sha256_text(raw_token),
            created_at=now_ts,
            last_seen_at=now_ts,
            revoked_at=None,
        )
        with self._uow.transaction():
            if self._repo.get_active_by_instance_id(cleaned_peer_inst) is not None:
                raise ConflictError(
                    f"Device instance {cleaned_peer_inst} is already actively paired; "
                    f"revoke the existing pairing before re-pairing",
                    code="PEER_ALREADY_PAIRED",
                )
            saved = self._repo.save(peer)

        with self._lock:
            self._live_activity[saved.peer_id] = PeerLiveActivity(last_activity_at=now_ts)

        return ClaimedPairing(
            peer=saved,
            bearer_token=raw_token,
            host_instance_id=self._host_instance_id,
            protocol_version=SYNC_PROTOCOL_VERSION,
        )

    def authenticate_token(self, raw_token: str) -> PairedPeer | None:
        if not raw_token or raw_token != raw_token.strip():
            return None
        try:
            require_valid_utf8(raw_token, "bearer_token")
        except ValueError:
            return None

        token_hash = sha256_text(raw_token)
        peer = self._repo.get_by_token_hash(token_hash)
        if peer is None or peer.is_revoked:
            return None
        if not hmac.compare_digest(str(peer.token_hash), str(token_hash)):
            return None

        now_ts = format_utc_us(self._clock.now_utc())
        should_touch = peer.last_seen_at is None or (
            str(now_ts) > str(peer.last_seen_at)
            and utc_abs_diff_exceeds(now_ts, peer.last_seen_at, _LAST_SEEN_TOUCH_INTERVAL_SECONDS)
        )
        if should_touch:
            with self._uow.transaction():
                still_active = self._repo.touch_last_seen(peer.peer_id, now_ts)
            if not still_active:
                return None
            return replace(peer, last_seen_at=now_ts)
        return peer

    def record_peer_activity(
        self,
        peer_id: str,
        *,
        kind: Literal["hello", "sync", "other"] = "other",
        remote_ip: str | None = None,
    ) -> PeerLiveActivity:
        """Record an unthrottled authenticated LAN request from a paired peer in memory."""
        now_ts = format_utc_us(self._clock.now_utc())
        cleaned_ip = remote_ip.strip() if remote_ip is not None else None
        if cleaned_ip == "":
            cleaned_ip = None
        with self._lock:
            prev = self._live_activity.get(peer_id, PeerLiveActivity())
            updated = PeerLiveActivity(
                last_hello_at=now_ts if kind == "hello" else prev.last_hello_at,
                last_sync_at=now_ts if kind == "sync" else prev.last_sync_at,
                last_activity_at=now_ts,
                last_remote_ip=cleaned_ip if cleaned_ip is not None else prev.last_remote_ip,
            )
            self._live_activity[peer_id] = updated
            return updated

    def get_peer_activity(self, peer_id: str) -> PeerLiveActivity:
        with self._lock:
            return self._live_activity.get(peer_id, PeerLiveActivity())

    def list_peers(self, *, include_revoked: bool = False) -> list[PairedPeer]:
        return self._repo.list_all(include_revoked=include_revoked)

    def revoke_peer(self, peer_id: str) -> PairedPeer:
        try:
            cleaned_id = require_identifier(peer_id, "peer_id")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_PEER_ID") from exc

        with self._lock:
            self._live_activity.pop(cleaned_id, None)

        with self._uow.transaction():
            existing = self._repo.get(cleaned_id)
            if existing is None:
                raise NotFoundError(f"Paired peer not found: {cleaned_id}")
            if existing.is_revoked:
                return existing
            revoked = replace(existing, revoked_at=format_utc_us(self._clock.now_utc()))
            return self._repo.save(revoked)
