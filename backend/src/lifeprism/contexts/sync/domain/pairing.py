from __future__ import annotations

from dataclasses import dataclass
from typing import Protocol

from lifeprism.shared import (
    InstanceId,
    Sha256Hex,
    UtcTimestamp,
    parse_utc_us,
    require_identifier,
    require_sqlite_non_neg_int,
    require_valid_utf8,
    validate_sha256,
)

DEFAULT_PAIRING_TTL_SECONDS = 300
MIN_PAIRING_TTL_SECONDS = 10
MAX_PAIRING_TTL_SECONDS = 900
MAX_PENDING_CHALLENGES = 16
MAX_DISPLAY_NAME_LENGTH = 128


def validate_display_name(raw: str) -> str:
    """Validate and trim a human-readable paired device label (rejects control characters)."""
    require_valid_utf8(raw, "display_name")
    cleaned = raw.strip()
    if not cleaned:
        raise ValueError("display_name must not be empty or whitespace-only")
    if len(cleaned) > MAX_DISPLAY_NAME_LENGTH:
        raise ValueError(
            f"display_name length {len(cleaned)} exceeds maximum {MAX_DISPLAY_NAME_LENGTH}"
        )
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in cleaned):
        raise ValueError("display_name must not contain control characters")
    return cleaned


@dataclass(frozen=True, slots=True)
class PairedPeer:
    """Local-only trusted device credential record bound to one peer_instance_id."""

    peer_id: str
    peer_instance_id: InstanceId
    display_name: str
    token_hash: Sha256Hex
    created_at: UtcTimestamp
    last_seen_at: UtcTimestamp | None = None
    revoked_at: UtcTimestamp | None = None

    def __post_init__(self) -> None:
        require_identifier(self.peer_id, "PairedPeer peer_id")
        require_identifier(str(self.peer_instance_id), "PairedPeer peer_instance_id")
        cleaned = validate_display_name(self.display_name)
        if cleaned != self.display_name:
            raise ValueError("PairedPeer display_name must be trimmed")
        validate_sha256(str(self.token_hash))
        parse_utc_us(self.created_at)
        if self.last_seen_at is not None:
            parse_utc_us(self.last_seen_at)
        if self.revoked_at is not None:
            parse_utc_us(self.revoked_at)

    @property
    def is_revoked(self) -> bool:
        return self.revoked_at is not None


@dataclass(frozen=True, slots=True)
class PairingChallenge:
    """Short-lived single-use pairing code payload rendered as a QR code on Windows."""

    pair_code: str
    host_instance_id: InstanceId
    protocol_version: int
    expires_at: UtcTimestamp
    cert_fingerprint: Sha256Hex | None = None

    def __post_init__(self) -> None:
        require_identifier(self.pair_code, "PairingChallenge pair_code")
        require_identifier(str(self.host_instance_id), "PairingChallenge host_instance_id")
        ver = require_sqlite_non_neg_int(self.protocol_version, "protocol_version")
        if ver < 1:
            raise ValueError(f"protocol_version must be >= 1, got {self.protocol_version!r}")
        parse_utc_us(self.expires_at)
        if self.cert_fingerprint is not None:
            validate_sha256(str(self.cert_fingerprint))


@dataclass(frozen=True, slots=True)
class ClaimedPairing:
    """One-time result returned when a peer successfully claims a pairing challenge."""

    peer: PairedPeer
    bearer_token: str
    host_instance_id: InstanceId
    protocol_version: int

    def __post_init__(self) -> None:
        require_identifier(self.bearer_token, "ClaimedPairing bearer_token")
        require_identifier(str(self.host_instance_id), "ClaimedPairing host_instance_id")
        ver = require_sqlite_non_neg_int(self.protocol_version, "protocol_version")
        if ver < 1:
            raise ValueError(f"protocol_version must be >= 1, got {self.protocol_version!r}")


class PairedPeerRepository(Protocol):
    """Outbound persistence port for local-only paired peer credentials."""

    def get(self, peer_id: str) -> PairedPeer | None: ...

    def get_by_token_hash(self, token_hash: Sha256Hex) -> PairedPeer | None: ...

    def get_active_by_instance_id(self, peer_instance_id: InstanceId) -> PairedPeer | None: ...

    def list_all(self, *, include_revoked: bool = False) -> list[PairedPeer]: ...

    def save(self, peer: PairedPeer) -> PairedPeer: ...

    def touch_last_seen(self, peer_id: str, seen_at: UtcTimestamp) -> bool: ...
