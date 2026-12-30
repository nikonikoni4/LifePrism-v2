from __future__ import annotations

import re
from collections.abc import Mapping, Sequence
from dataclasses import dataclass
from typing import Literal

from lifeprism.contexts.sync.domain.s3_models import (
    CERT_VERSION,
    DEVICE_ROSTER_REL_KEY,
    LPE2_ADMIN_SLOT_BYTES,
    LPE2_SIGNER_ADMIN,
    LPE2_SIGNER_DEVICE,
    RETIRE_TICKET_VERSION,
    S3_ROSTER_FORMAT_V2,
    S3_ROSTER_FORMAT_V3,
    S3_SNAPSHOT_META_MAX_ENVELOPE_BYTES,
    S3_SNAPSHOT_PART_MAX_ENVELOPE_BYTES,
    CommitCheckpoint,
    DeviceCert,
    DeviceRetirementTicket,
    DeviceRoster,
    FrozenSlotHead,
    HandoverAuth,
    RosterCheckpoint,
    RosterDeviceEntry,
    S3ObjectKind,
    S3PreconditionFailedError,
    S3TrustError,
    SnapshotAuthorizedRef,
    SnapshotCoveredCheckpoint,
    SnapshotLatestPointer,
    SnapshotMeta,
    SnapshotPartRef,
    compute_registered_tables_hash_input,
    encode_strict_base64,
    parse_strict_control_json,
    require_hex32,
    require_hex64,
    require_strict_int,
    roster_archive_rel_key,
    snapshot_latest_rel_key,
    snapshot_meta_rel_key,
)
from lifeprism.contexts.sync.domain.s3_ports import AppendOnlyObjectStorePort, SyncCryptoPort
from lifeprism.shared import (
    InstanceId,
    Sha256Hex,
    SyncRole,
    canonical_json_value,
    require_identifier,
)

_ROSTER_ARCHIVE_RE = re.compile(r"^rosters/gen-([0-9]{20})\.lpe$")
_DEVICE_MANIFEST_RE = re.compile(r"^devices/([0-9a-f]{32})/manifest\.lpe$")
_DEVICE_SEGMENT_RE = re.compile(r"^devices/([0-9a-f]{32})/segments/([^/]+)\.lpe$")
_SNAPSHOT_LATEST_RE = re.compile(r"^snapshots/terms/([1-9][0-9]*)/latest\.lpe$")
_SNAPSHOT_META_RE = re.compile(r"^snapshots/terms/([1-9][0-9]*)/([^/]+)/meta\.lpe$")
_SNAPSHOT_PART_RE = re.compile(r"^snapshots/terms/([1-9][0-9]*)/([^/]+)/parts/([0-9]{6})\.lpe$")
_ADMIN_SLOT_HEX = LPE2_ADMIN_SLOT_BYTES.hex()


# ---------------------------------------------------------------------------
# Authenticated Trust Outputs (only constructed after cryptographic checks)
# ---------------------------------------------------------------------------


@dataclass(frozen=True, slots=True)
class VerifiedDeviceCert:
    cert: DeviceCert


@dataclass(frozen=True, slots=True)
class VerifiedRoster:
    """Cryptographically verified roster generation + checkpoint ready to persist."""

    roster: DeviceRoster
    roster_digest: Sha256Hex
    checkpoint: RosterCheckpoint
    unchanged: bool = False


@dataclass(frozen=True, slots=True)
class AuthorizedEnvelopePayload:
    """Verified LPE2 payload bound to an authenticated device slot, role, and term."""

    object_kind: S3ObjectKind
    rel_key: str
    plaintext: bytes
    signer_slot_id: str
    signer_instance_id: InstanceId
    trusted_role: SyncRole
    primary_term: int
    envelope_sha256: Sha256Hex


@dataclass(frozen=True, slots=True)
class AuthorizedHistoricalCommit:
    """One verified commit segment from a retired/revoked slot's unbroken hash chain."""

    rel_key: str
    commit_id: str
    commit_digest: Sha256Hex
    from_seq_exclusive: int
    through_seq: int
    prev_commit_id: str | None
    prev_commit_digest: Sha256Hex | None
    signer_slot_id: str
    signer_instance_id: InstanceId
    trusted_role: SyncRole
    payload: Mapping[str, object]
    plaintext: bytes


@dataclass(frozen=True, slots=True)
class VerifiedSnapshotHeader:
    """Verified snapshot header (latest + meta for active/legacy-v2, or immutable ref + meta for historical v3)."""

    term: int
    snapshot_id: str
    signer_slot_id: str
    signer_instance_id: InstanceId
    signer_pubkey_bytes: bytes
    latest: SnapshotLatestPointer | None
    meta: SnapshotMeta
    meta_digest: Sha256Hex
    is_historical: bool


@dataclass(frozen=True, slots=True)
class VerifiedSnapshot:
    """Complete verified snapshot bound from Latest/Ref -> Meta -> All ordered Parts."""

    term: int
    snapshot_id: str
    signer_slot_id: str
    signer_instance_id: InstanceId
    latest: SnapshotLatestPointer | None
    meta: SnapshotMeta
    meta_digest: Sha256Hex
    parts_plaintext: tuple[bytes, ...]


@dataclass(frozen=True, slots=True)
class CheckpointDominanceOutcome:
    """Result of pure domain dominance check for one slot between old and new snapshot checkpoints."""

    slot_id: str
    advanced: bool
    needs_ancestry_proof: bool
    ancestry_from_seq_exclusive: int
    ancestry_stop_checkpoint: CommitCheckpoint | None


# ---------------------------------------------------------------------------
# Issuance Helpers (pure domain + injected SyncCryptoPort)
# ---------------------------------------------------------------------------


def issue_device_cert(
    *,
    vault_id: str,
    slot_id: str,
    instance_id: InstanceId,
    device_pubkey_b64: str,
    role: SyncRole,
    issued_term: int,
    admin_seed_32b: bytes,
    crypto: SyncCryptoPort,
) -> DeviceCert:
    """Sign a new DeviceCert with VaultAdminKey."""
    require_hex32(vault_id, "vault_id")
    require_hex32(slot_id, "slot_id")
    require_identifier(str(instance_id), "instance_id")
    body = {
        "cert_version": CERT_VERSION,
        "device_pubkey_b64": device_pubkey_b64,
        "instance_id": str(instance_id),
        "issued_term": issued_term,
        "role": role,
        "slot_id": slot_id,
        "vault_id": vault_id,
    }
    sig = crypto.ed25519_sign(
        admin_seed_32b, b"LP2-CERT|" + canonical_json_value(body).encode("utf-8")
    )

    return DeviceCert(
        cert_version=CERT_VERSION,
        vault_id=vault_id,
        slot_id=slot_id,
        instance_id=instance_id,
        device_pubkey_b64=device_pubkey_b64,
        role=role,
        issued_term=issued_term,
        signature_b64=encode_strict_base64(sig),
    )


def issue_handover_auth(
    *,
    vault_id: str,
    from_slot_id: str,
    to_slot_id: str,
    from_term: int,
    to_term: int,
    prev_roster_digest: Sha256Hex,
    old_primary_status: Literal["retired", "revoked"],
    old_primary_final_checkpoint: CommitCheckpoint | None,
    old_primary_final_snapshot_digest: Sha256Hex | None,
    admin_seed_32b: bytes,
    crypto: SyncCryptoPort,
) -> HandoverAuth:
    """Sign a primary handover authorization with VaultAdminKey."""
    if old_primary_status not in ("retired", "revoked"):
        raise S3TrustError("old_primary_status must be retired or revoked", code="INVALID_HANDOVER")

    dummy_sig = encode_strict_base64(b"\x00" * 64)
    draft = HandoverAuth(
        vault_id=vault_id,
        from_slot_id=from_slot_id,
        to_slot_id=to_slot_id,
        from_term=from_term,
        to_term=to_term,
        prev_roster_digest=prev_roster_digest,
        old_primary_status=old_primary_status,
        old_primary_final_checkpoint=old_primary_final_checkpoint,
        old_primary_final_snapshot_digest=old_primary_final_snapshot_digest,
        signature_b64=dummy_sig,
    )
    sig = crypto.ed25519_sign(admin_seed_32b, draft.signing_message())
    return HandoverAuth(
        vault_id=draft.vault_id,
        from_slot_id=draft.from_slot_id,
        to_slot_id=draft.to_slot_id,
        from_term=draft.from_term,
        to_term=draft.to_term,
        prev_roster_digest=draft.prev_roster_digest,
        old_primary_status=draft.old_primary_status,
        old_primary_final_checkpoint=draft.old_primary_final_checkpoint,
        old_primary_final_snapshot_digest=draft.old_primary_final_snapshot_digest,
        signature_b64=encode_strict_base64(sig),
    )


def issue_handover_auth_v2(
    *,
    vault_id: str,
    from_slot_id: str,
    to_slot_id: str,
    from_term: int,
    to_term: int,
    prev_roster_digest: Sha256Hex,
    old_primary_status: Literal["retired", "revoked"],
    old_primary_final_head: FrozenSlotHead | None,
    old_primary_final_snapshot_ref: SnapshotAuthorizedRef | None,
    admin_seed_32b: bytes,
    crypto: SyncCryptoPort,
) -> HandoverAuth:
    """Sign a Roster v3 HandoverAuth v2 with VaultAdminKey."""
    dummy_sig = encode_strict_base64(b"\x00" * 64)
    draft = HandoverAuth(
        auth_version=2,
        vault_id=vault_id,
        from_slot_id=from_slot_id,
        to_slot_id=to_slot_id,
        from_term=from_term,
        to_term=to_term,
        prev_roster_digest=prev_roster_digest,
        old_primary_status=old_primary_status,
        old_primary_final_checkpoint=(
            old_primary_final_head.checkpoint if old_primary_final_head is not None else None
        ),
        old_primary_final_snapshot_digest=None,
        old_primary_final_head=old_primary_final_head,
        old_primary_final_snapshot_ref=old_primary_final_snapshot_ref,
        signature_b64=dummy_sig,
    )
    sig = crypto.ed25519_sign(admin_seed_32b, draft.signing_message())
    return HandoverAuth(
        auth_version=2,
        vault_id=draft.vault_id,
        from_slot_id=draft.from_slot_id,
        to_slot_id=draft.to_slot_id,
        from_term=draft.from_term,
        to_term=draft.to_term,
        prev_roster_digest=draft.prev_roster_digest,
        old_primary_status=draft.old_primary_status,
        old_primary_final_checkpoint=draft.old_primary_final_checkpoint,
        old_primary_final_snapshot_digest=None,
        old_primary_final_head=draft.old_primary_final_head,
        old_primary_final_snapshot_ref=draft.old_primary_final_snapshot_ref,
        signature_b64=encode_strict_base64(sig),
    )


def issue_retirement_ticket(
    *,
    vault_id: str,
    slot_id: str,
    instance_id: InstanceId,
    role: SyncRole,
    primary_term: int,
    roster_generation: int,
    roster_digest: Sha256Hex,
    manifest_generation: int,
    manifest_digest: Sha256Hex | None,
    final_checkpoint: CommitCheckpoint,
    final_snapshot_ref: SnapshotAuthorizedRef | None,
    device_name: str,
    device_seed_32b: bytes,
    crypto: SyncCryptoPort,
) -> DeviceRetirementTicket:
    """Sign a DeviceRetirementTicket using the retiring device's Ed25519 private seed."""
    dummy_sig = encode_strict_base64(b"\x00" * 64)
    draft = DeviceRetirementTicket(
        ticket_version=RETIRE_TICKET_VERSION,
        vault_id=vault_id,
        slot_id=slot_id,
        instance_id=instance_id,
        role=role,
        primary_term=primary_term,
        roster_generation=roster_generation,
        roster_digest=roster_digest,
        manifest_generation=manifest_generation,
        manifest_digest=manifest_digest,
        final_checkpoint=final_checkpoint,
        final_snapshot_ref=final_snapshot_ref,
        device_name=device_name,
        signature_b64=dummy_sig,
    )
    sig = crypto.ed25519_sign(device_seed_32b, draft.signing_message())
    return DeviceRetirementTicket(
        ticket_version=draft.ticket_version,
        vault_id=draft.vault_id,
        slot_id=draft.slot_id,
        instance_id=draft.instance_id,
        role=draft.role,
        primary_term=draft.primary_term,
        roster_generation=draft.roster_generation,
        roster_digest=draft.roster_digest,
        manifest_generation=draft.manifest_generation,
        manifest_digest=draft.manifest_digest,
        final_checkpoint=draft.final_checkpoint,
        final_snapshot_ref=draft.final_snapshot_ref,
        device_name=draft.device_name,
        signature_b64=encode_strict_base64(sig),
    )


def verify_retirement_ticket(
    ticket: DeviceRetirementTicket,
    *,
    verified_roster: VerifiedRoster,
    expected_slot_id: str,
    expected_role: SyncRole,
    crypto: SyncCryptoPort,
) -> RosterDeviceEntry:
    """Verify a DeviceRetirementTicket signature and binding against the current verified roster."""
    roster = verified_roster.roster
    if ticket.vault_id != roster.vault_id:
        raise S3TrustError("Retirement ticket vault_id mismatch", code="INVALID_RETIRE_TICKET")
    if ticket.slot_id != expected_slot_id or ticket.role != expected_role:
        raise S3TrustError("Retirement ticket slot_id/role mismatch", code="INVALID_RETIRE_TICKET")
    if (
        ticket.roster_generation != roster.roster_generation
        or ticket.roster_digest != verified_roster.roster_digest
    ):
        raise S3TrustError(
            "Retirement ticket roster generation/digest expired or mismatched",
            code="RETIRE_TICKET_EXPIRED",
        )
    if expected_role == "windows_primary" and ticket.primary_term != roster.primary_term:
        raise S3TrustError("Retirement ticket primary_term mismatch", code="RETIRE_TICKET_EXPIRED")
    entry = roster.device_by_slot(expected_slot_id)
    if entry is None or entry.status != "active" or entry.role != expected_role:
        raise S3TrustError("Retirement ticket target slot is not active", code="SIGNER_NOT_ACTIVE")
    if entry.instance_id != ticket.instance_id:
        raise S3TrustError("Retirement ticket instance_id mismatch", code="INVALID_RETIRE_TICKET")
    if not crypto.ed25519_verify(
        entry.cert.device_pubkey_bytes, ticket.signing_message(), ticket.signature_bytes
    ):
        raise S3TrustError(
            "Retirement ticket Ed25519 signature invalid", code="RETIRE_TICKET_SIGNATURE_INVALID"
        )
    return entry


# ---------------------------------------------------------------------------
# Unified Verification Entry Points (P0-01 & P0-02 closed completely)
# ---------------------------------------------------------------------------


def verify_device_cert(
    cert: DeviceCert,
    *,
    expected_vault_id: str,
    expected_admin_pubkey_bytes: bytes,
    crypto: SyncCryptoPort,
) -> VerifiedDeviceCert:
    """Verify a DeviceCert signature under the pinned/authenticated VaultAdminKey."""
    if cert.vault_id != expected_vault_id:
        raise S3TrustError(
            f"DeviceCert vault_id {cert.vault_id!r} != expected {expected_vault_id!r}",
            code="CERT_VAULT_MISMATCH",
        )
    if not crypto.ed25519_verify(
        expected_admin_pubkey_bytes, cert.signing_message(), cert.signature_bytes
    ):
        raise S3TrustError(
            f"DeviceCert signature invalid for slot {cert.slot_id}",
            code="CERT_SIGNATURE_INVALID",
        )
    return VerifiedDeviceCert(cert=cert)


def _open_and_validate_single_roster(
    envelope_bytes: bytes,
    *,
    rel_key: str,
    expected_vault_id: str,
    expected_admin_pubkey_bytes: bytes,
    expected_protocol_version: int,
    expected_schema_version: int,
    expected_registered_tables_hash: Sha256Hex,
    rdk: bytes,
    crypto: SyncCryptoPort,
) -> tuple[DeviceRoster, Sha256Hex]:
    _, plaintext = crypto.open_lpe2(
        envelope_bytes,
        vault_id=expected_vault_id,
        rel_key=rel_key,
        expected_signer_kind=LPE2_SIGNER_ADMIN,
        expected_signer_slot_id_hex=_ADMIN_SLOT_HEX,
        signer_pubkey_32b=expected_admin_pubkey_bytes,
        rdk=rdk,
    )
    roster = DeviceRoster.from_bytes(plaintext)
    if rel_key != DEVICE_ROSTER_REL_KEY:
        m = _ROSTER_ARCHIVE_RE.fullmatch(rel_key)
        if m is None:
            raise S3TrustError(
                f"Invalid roster archive rel_key: {rel_key!r}", code="INVALID_ROSTER_KEY"
            )
        expected_gen = int(m.group(1))
        if roster.roster_generation != expected_gen:
            raise S3TrustError(
                f"Roster archive path generation {expected_gen} != payload {roster.roster_generation}",
                code="ROSTER_ARCHIVE_MISMATCH",
            )
    if roster.vault_id != expected_vault_id:
        raise S3TrustError("Roster vault_id mismatch", code="ROSTER_VAULT_MISMATCH")
    if roster.protocol_version != expected_protocol_version:
        raise S3TrustError(
            f"Roster protocol_version {roster.protocol_version} != {expected_protocol_version}",
            code="ROSTER_VERSION_MISMATCH",
        )
    if roster.schema_version != expected_schema_version:
        raise S3TrustError(
            f"Roster schema_version {roster.schema_version} != {expected_schema_version}",
            code="ROSTER_VERSION_MISMATCH",
        )
    if roster.registered_tables_hash != expected_registered_tables_hash:
        raise S3TrustError("Roster registered_tables_hash mismatch", code="ROSTER_TABLES_MISMATCH")
    for entry in roster.devices:
        verify_device_cert(
            entry.cert,
            expected_vault_id=expected_vault_id,
            expected_admin_pubkey_bytes=expected_admin_pubkey_bytes,
            crypto=crypto,
        )
    if roster.handover_auth is not None:
        if roster.handover_auth.vault_id != expected_vault_id:
            raise S3TrustError("HandoverAuth vault_id mismatch", code="INVALID_HANDOVER")
        if not crypto.ed25519_verify(
            expected_admin_pubkey_bytes,
            roster.handover_auth.signing_message(),
            roster.handover_auth.signature_bytes,
        ):
            raise S3TrustError("HandoverAuth signature invalid", code="HANDOVER_SIGNATURE_INVALID")
    digest = crypto.sha256_hex(roster.to_canonical_bytes())
    return roster, digest


def _verify_roster_step(
    prev_roster: DeviceRoster,
    prev_digest: Sha256Hex,
    next_roster: DeviceRoster,
    *,
    expected_admin_pubkey_bytes: bytes,
    crypto: SyncCryptoPort,
) -> None:
    if next_roster.roster_generation != prev_roster.roster_generation + 1:
        raise S3TrustError(
            f"Non-contiguous roster step {prev_roster.roster_generation} -> {next_roster.roster_generation}",
            code="ROSTER_CHAIN_BROKEN",
        )
    if next_roster.prev_roster_digest != prev_digest:
        raise S3TrustError(
            "Roster prev_roster_digest does not match authenticated predecessor digest",
            code="ROSTER_CHAIN_BROKEN",
        )
    # Downgrade v3 -> v2 is strictly forbidden.
    if prev_roster.format == S3_ROSTER_FORMAT_V3 and next_roster.format == S3_ROSTER_FORMAT_V2:
        raise S3TrustError(
            "Downgrading roster format from v3 to v2 is forbidden",
            code="ROSTER_FORMAT_DOWNGRADE_FORBIDDEN",
        )

    is_v2_to_v3 = (
        prev_roster.format == S3_ROSTER_FORMAT_V2 and next_roster.format == S3_ROSTER_FORMAT_V3
    )

    # Every existing slot (active, retired, or revoked) is permanently preserved and immutable in identity.
    next_by_slot: dict[str, RosterDeviceEntry] = {d.slot_id: d for d in next_roster.devices}
    prev_by_slot: dict[str, RosterDeviceEntry] = {d.slot_id: d for d in prev_roster.devices}
    for old_entry in prev_roster.devices:
        new_entry = next_by_slot.get(old_entry.slot_id)
        if new_entry is None:
            raise S3TrustError(
                f"Existing roster slot {old_entry.slot_id} cannot be deleted",
                code="ROSTER_SLOT_MUTATION_FORBIDDEN",
            )
        if (
            new_entry.instance_id != old_entry.instance_id
            or new_entry.role != old_entry.role
            or new_entry.device_pubkey_b64 != old_entry.device_pubkey_b64
            or new_entry.cert != old_entry.cert
        ):
            raise S3TrustError(
                f"Immutable identity/cert fields of slot {old_entry.slot_id} cannot be altered",
                code="ROSTER_SLOT_MUTATION_FORBIDDEN",
            )

        if old_entry.status in ("retired", "revoked"):
            err_code = (
                "ROSTER_RETIRED_SLOT_MUTATED"
                if old_entry.status == "retired"
                else "ROSTER_REVOKED_SLOT_MUTATED"
            )
            if new_entry.status != old_entry.status:
                raise S3TrustError(
                    f"Inactive slot {old_entry.slot_id} ({old_entry.status}) is permanently frozen",
                    code=err_code,
                )
            if is_v2_to_v3:
                # Strict v2 -> v3 historical inheritance (P1-03): zero fabricated tickets or guessed generations!
                expected_fh = (
                    FrozenSlotHead(
                        checkpoint=old_entry.final_checkpoint,
                        last_manifest_generation=0,
                        last_manifest_digest=None,
                        device_name=None,
                        proof_kind="legacy_v2",
                        recovery_baseline_ref=None,
                    )
                    if old_entry.final_checkpoint is not None
                    else None
                )
                if (
                    new_entry.final_head != expected_fh
                    or new_entry.final_snapshot_ref is not None
                    or new_entry.legacy_v2_final_snapshot_digest != old_entry.final_snapshot_digest
                ):
                    raise S3TrustError(
                        f"v2 -> v3 upgrade altered frozen slot {old_entry.slot_id}",
                        code=err_code,
                    )
            elif next_roster.format == S3_ROSTER_FORMAT_V3:
                # v3 -> v3: immutable carry-forward (including legacy_v2 entries!).
                if (
                    new_entry.final_head != old_entry.final_head
                    or new_entry.final_snapshot_ref != old_entry.final_snapshot_ref
                    or new_entry.legacy_v2_final_snapshot_digest
                    != old_entry.legacy_v2_final_snapshot_digest
                ):
                    raise S3TrustError(
                        f"Frozen v3 slot {old_entry.slot_id} cannot be mutated",
                        code=err_code,
                    )
            else:
                if (
                    new_entry.final_checkpoint != old_entry.final_checkpoint
                    or new_entry.final_snapshot_digest != old_entry.final_snapshot_digest
                ):
                    raise S3TrustError(
                        f"Frozen v2 slot {old_entry.slot_id} cannot be mutated",
                        code=err_code,
                    )
        else:
            # old_entry was active: in v3, newly transitioning to retired/revoked MUST NOT use legacy_v2!
            if (
                next_roster.format == S3_ROSTER_FORMAT_V3
                and new_entry.status != "active"
                and (
                    new_entry.legacy_v2_final_snapshot_digest is not None
                    or (
                        new_entry.final_head is not None
                        and new_entry.final_head.proof_kind == "legacy_v2"
                    )
                )
            ):
                raise S3TrustError(
                    f"Newly retired/revoked slot {new_entry.slot_id} in v3 must not use legacy_v2",
                    code="INVALID_ROSTER",
                )

    # Any newly added slot in v3 must also not carry legacy_v2.
    if next_roster.format == S3_ROSTER_FORMAT_V3:
        for slot_id, new_entry in next_by_slot.items():
            if slot_id not in prev_by_slot and (
                new_entry.legacy_v2_final_snapshot_digest is not None
                or (
                    new_entry.final_head is not None
                    and new_entry.final_head.proof_kind == "legacy_v2"
                )
            ):
                raise S3TrustError(
                    f"Brand-new slot {slot_id} in v3 must not carry legacy_v2",
                    code="INVALID_ROSTER",
                )

    # Primary term and handover invariants.
    if next_roster.active_primary_slot_id == prev_roster.active_primary_slot_id:
        if next_roster.primary_term != prev_roster.primary_term:
            raise S3TrustError(
                "primary_term must not change without primary slot handover",
                code="PRIMARY_TERM_MISMATCH",
            )
        if next_roster.handover_auth is not None:
            raise S3TrustError(
                "handover_auth must be absent when active_primary_slot_id is unchanged",
                code="UNEXPECTED_HANDOVER_AUTH",
            )
    else:
        if next_roster.primary_term != prev_roster.primary_term + 1:
            raise S3TrustError(
                f"Primary handover requires strict primary_term + 1 "
                f"({prev_roster.primary_term} -> {next_roster.primary_term})",
                code="PRIMARY_TERM_INVALID_HANDOVER",
            )
        ho = next_roster.handover_auth
        if ho is None:
            raise S3TrustError(
                "Primary handover requires admin-signed handover_auth",
                code="HANDOVER_AUTH_REQUIRED",
            )
        if not crypto.ed25519_verify(
            expected_admin_pubkey_bytes, ho.signing_message(), ho.signature_bytes
        ):
            raise S3TrustError("HandoverAuth signature invalid", code="HANDOVER_SIGNATURE_INVALID")
        if (
            ho.vault_id != next_roster.vault_id
            or ho.from_slot_id != prev_roster.active_primary_slot_id
            or ho.to_slot_id != next_roster.active_primary_slot_id
            or ho.from_term != prev_roster.primary_term
            or ho.to_term != next_roster.primary_term
            or ho.prev_roster_digest != prev_digest
        ):
            raise S3TrustError(
                "handover_auth fields do not match roster handover transition",
                code="HANDOVER_AUTH_MISMATCH",
            )
        old_primary = next_by_slot[prev_roster.active_primary_slot_id]
        if next_roster.format == S3_ROSTER_FORMAT_V3:
            if (
                old_primary.status != ho.old_primary_status
                or old_primary.final_head != ho.old_primary_final_head
                or old_primary.final_snapshot_ref != ho.old_primary_final_snapshot_ref
            ):
                raise S3TrustError(
                    "Old primary v3 frozen status/head/snapshot_ref mismatches handover_auth v2",
                    code="HANDOVER_OLD_PRIMARY_MISMATCH",
                )
        else:
            if (
                old_primary.status != ho.old_primary_status
                or old_primary.final_checkpoint != ho.old_primary_final_checkpoint
                or old_primary.final_snapshot_digest != ho.old_primary_final_snapshot_digest
            ):
                raise S3TrustError(
                    "Old primary frozen status/checkpoint/snapshot mismatches handover_auth",
                    code="HANDOVER_OLD_PRIMARY_MISMATCH",
                )
        new_primary = next_by_slot[next_roster.active_primary_slot_id]
        if (
            new_primary.status != "active"
            or new_primary.role != "windows_primary"
            or new_primary.cert.issued_term != next_roster.primary_term
        ):
            raise S3TrustError(
                "New primary slot must be active windows_primary with cert.issued_term == primary_term",
                code="HANDOVER_NEW_PRIMARY_INVALID",
            )


def verify_authenticated_roster(
    prev_checkpoint: RosterCheckpoint | None,
    target_roster_envelope: bytes,
    *,
    expected_vault_id: str,
    expected_admin_pubkey_bytes: bytes,
    expected_protocol_version: int,
    expected_schema_version: int,
    expected_registered_tables_hash: Sha256Hex,
    rdk: bytes,
    crypto: SyncCryptoPort,
    target_rel_key: str = DEVICE_ROSTER_REL_KEY,
    intermediate_envelopes: Sequence[tuple[str, bytes]] = (),
) -> VerifiedRoster:
    """Unified roster verification & anti-rollback state machine (computes all digests internally)."""
    target_roster, target_digest = _open_and_validate_single_roster(
        target_roster_envelope,
        rel_key=target_rel_key,
        expected_vault_id=expected_vault_id,
        expected_admin_pubkey_bytes=expected_admin_pubkey_bytes,
        expected_protocol_version=expected_protocol_version,
        expected_schema_version=expected_schema_version,
        expected_registered_tables_hash=expected_registered_tables_hash,
        rdk=rdk,
        crypto=crypto,
    )

    if prev_checkpoint is None:
        # First-join: optionally verify any supplied genesis..target-1 archive chain if provided.
        if intermediate_envelopes:
            cur_roster: DeviceRoster | None = None
            cur_digest: Sha256Hex | None = None
            for idx, (arc_key, arc_env) in enumerate(intermediate_envelopes, start=1):
                expected_arc_key = roster_archive_rel_key(idx)
                if arc_key != expected_arc_key:
                    raise S3TrustError(
                        f"Expected archive {expected_arc_key}, got {arc_key}",
                        code="ROSTER_CHAIN_BROKEN",
                    )
                step_roster, step_digest = _open_and_validate_single_roster(
                    arc_env,
                    rel_key=arc_key,
                    expected_vault_id=expected_vault_id,
                    expected_admin_pubkey_bytes=expected_admin_pubkey_bytes,
                    expected_protocol_version=expected_protocol_version,
                    expected_schema_version=expected_schema_version,
                    expected_registered_tables_hash=expected_registered_tables_hash,
                    rdk=rdk,
                    crypto=crypto,
                )
                if cur_roster is not None and cur_digest is not None:
                    _verify_roster_step(
                        cur_roster,
                        cur_digest,
                        step_roster,
                        expected_admin_pubkey_bytes=expected_admin_pubkey_bytes,
                        crypto=crypto,
                    )
                cur_roster, cur_digest = step_roster, step_digest
            if cur_roster is not None and cur_digest is not None:
                _verify_roster_step(
                    cur_roster,
                    cur_digest,
                    target_roster,
                    expected_admin_pubkey_bytes=expected_admin_pubkey_bytes,
                    crypto=crypto,
                )
        cp = RosterCheckpoint(
            vault_id=target_roster.vault_id,
            roster_generation=target_roster.roster_generation,
            roster_digest=target_digest,
            primary_term=target_roster.primary_term,
            active_primary_slot_id=target_roster.active_primary_slot_id,
            verified_roster=target_roster,
        )
        return VerifiedRoster(
            roster=target_roster,
            roster_digest=target_digest,
            checkpoint=cp,
            unchanged=False,
        )

    # Already-joined device: verify internal checkpoint integrity first.
    if prev_checkpoint.vault_id != expected_vault_id:
        raise S3TrustError("Local checkpoint vault_id mismatch", code="ROSTER_VAULT_MISMATCH")
    recomputed_prev_digest = crypto.sha256_hex(prev_checkpoint.verified_roster.to_canonical_bytes())
    if recomputed_prev_digest != prev_checkpoint.roster_digest:
        raise S3TrustError(
            "Local RosterCheckpoint digest does not match embedded verified_roster",
            code="INVALID_ROSTER_CHECKPOINT",
        )

    if target_roster.roster_generation < prev_checkpoint.roster_generation:
        raise S3TrustError(
            f"Roster rollback detected: remote gen {target_roster.roster_generation} < local {prev_checkpoint.roster_generation}",
            code="ROSTER_ROLLBACK_DETECTED",
        )
    if target_roster.roster_generation == prev_checkpoint.roster_generation:
        if target_digest == prev_checkpoint.roster_digest:
            return VerifiedRoster(
                roster=prev_checkpoint.verified_roster,
                roster_digest=prev_checkpoint.roster_digest,
                checkpoint=prev_checkpoint,
                unchanged=True,
            )
        raise S3TrustError(
            f"Roster fork detected at generation {target_roster.roster_generation}",
            code="ROSTER_FORK_DETECTED",
        )

    needed_intermediates = target_roster.roster_generation - prev_checkpoint.roster_generation - 1
    if len(intermediate_envelopes) != needed_intermediates:
        raise S3TrustError(
            f"Skipped roster generations ({prev_checkpoint.roster_generation} -> {target_roster.roster_generation}) "
            f"require {needed_intermediates} intermediate archive envelopes, got {len(intermediate_envelopes)}",
            code="ROSTER_CHAIN_BROKEN",
        )

    cur_roster = prev_checkpoint.verified_roster
    cur_digest = prev_checkpoint.roster_digest
    for offset, (arc_key, arc_env) in enumerate(intermediate_envelopes, start=1):
        expected_gen = prev_checkpoint.roster_generation + offset
        expected_arc_key = roster_archive_rel_key(expected_gen)
        if arc_key != expected_arc_key:
            raise S3TrustError(
                f"Expected intermediate archive {expected_arc_key}, got {arc_key}",
                code="ROSTER_CHAIN_BROKEN",
            )
        step_roster, step_digest = _open_and_validate_single_roster(
            arc_env,
            rel_key=arc_key,
            expected_vault_id=expected_vault_id,
            expected_admin_pubkey_bytes=expected_admin_pubkey_bytes,
            expected_protocol_version=expected_protocol_version,
            expected_schema_version=expected_schema_version,
            expected_registered_tables_hash=expected_registered_tables_hash,
            rdk=rdk,
            crypto=crypto,
        )
        _verify_roster_step(
            cur_roster,
            cur_digest,
            step_roster,
            expected_admin_pubkey_bytes=expected_admin_pubkey_bytes,
            crypto=crypto,
        )
        cur_roster, cur_digest = step_roster, step_digest

    _verify_roster_step(
        cur_roster,
        cur_digest,
        target_roster,
        expected_admin_pubkey_bytes=expected_admin_pubkey_bytes,
        crypto=crypto,
    )

    new_cp = RosterCheckpoint(
        vault_id=target_roster.vault_id,
        roster_generation=target_roster.roster_generation,
        roster_digest=target_digest,
        primary_term=target_roster.primary_term,
        active_primary_slot_id=target_roster.active_primary_slot_id,
        verified_roster=target_roster,
    )
    return VerifiedRoster(
        roster=target_roster,
        roster_digest=target_digest,
        checkpoint=new_cp,
        unchanged=False,
    )


def publish_roster_update_safely(
    store: AppendOnlyObjectStorePort,
    *,
    current_verified: VerifiedRoster,
    current_head_etag: str,
    next_roster: DeviceRoster,
    admin_seed_32b: bytes,
    expected_admin_pubkey_bytes: bytes,
    rdk: bytes,
    crypto: SyncCryptoPort,
) -> tuple[str, VerifiedRoster]:
    """Deadlock-free roster publish: archive committed gen g first, then If-Match head to g+1."""
    # Pre-validate the transition locally before any remote write.
    _verify_roster_step(
        current_verified.roster,
        current_verified.roster_digest,
        next_roster,
        expected_admin_pubkey_bytes=expected_admin_pubkey_bytes,
        crypto=crypto,
    )
    # Step 1: Archive already-committed generation g under rosters/gen-<g>.lpe.
    archive_key = roster_archive_rel_key(current_verified.roster.roster_generation)
    archive_env = crypto.seal_lpe2(
        current_verified.roster.to_canonical_bytes(),
        vault_id=current_verified.roster.vault_id,
        rel_key=archive_key,
        signer_kind=LPE2_SIGNER_ADMIN,
        signer_slot_id_hex=_ADMIN_SLOT_HEX,
        signing_seed_32b=admin_seed_32b,
        rdk=rdk,
    )
    try:
        store.put_object(archive_key, archive_env, if_none_match="*")
    except S3PreconditionFailedError:
        existing = store.get_object(archive_key)
        if existing is None:
            raise S3TrustError(
                f"Archive {archive_key} returned 412 but vanished on re-read",
                code="ROSTER_ARCHIVE_CONFLICT",
            ) from None
        existing_roster, existing_digest = _open_and_validate_single_roster(
            existing.body,
            rel_key=archive_key,
            expected_vault_id=current_verified.roster.vault_id,
            expected_admin_pubkey_bytes=expected_admin_pubkey_bytes,
            expected_protocol_version=current_verified.roster.protocol_version,
            expected_schema_version=current_verified.roster.schema_version,
            expected_registered_tables_hash=current_verified.roster.registered_tables_hash,
            rdk=rdk,
            crypto=crypto,
        )
        if (
            existing_roster.roster_generation != current_verified.roster.roster_generation
            or existing_digest != current_verified.roster_digest
        ):
            raise S3TrustError(
                f"Existing archive {archive_key} digest mismatches committed gen "
                f"{current_verified.roster.roster_generation}",
                code="ROSTER_ARCHIVE_CONFLICT",
            ) from None

    # Step 2: Conditionally advance device_roster.lpe to g+1 using If-Match on current_head_etag.
    next_env = crypto.seal_lpe2(
        next_roster.to_canonical_bytes(),
        vault_id=next_roster.vault_id,
        rel_key=DEVICE_ROSTER_REL_KEY,
        signer_kind=LPE2_SIGNER_ADMIN,
        signer_slot_id_hex=_ADMIN_SLOT_HEX,
        signing_seed_32b=admin_seed_32b,
        rdk=rdk,
    )
    put_res = store.put_object(DEVICE_ROSTER_REL_KEY, next_env, if_match=current_head_etag)
    next_verified = verify_authenticated_roster(
        current_verified.checkpoint,
        next_env,
        expected_vault_id=next_roster.vault_id,
        expected_admin_pubkey_bytes=expected_admin_pubkey_bytes,
        expected_protocol_version=next_roster.protocol_version,
        expected_schema_version=next_roster.schema_version,
        expected_registered_tables_hash=next_roster.registered_tables_hash,
        rdk=rdk,
        crypto=crypto,
    )
    return put_res.etag, next_verified


def verify_and_authorize_active_envelope(
    envelope_bytes: bytes,
    *,
    rel_key: str,
    object_kind: S3ObjectKind,
    verified_roster: VerifiedRoster,
    rdk: bytes,
    crypto: SyncCryptoPort,
    expected_latest: SnapshotLatestPointer | None = None,
    expected_part_ref: SnapshotPartRef | None = None,
) -> AuthorizedEnvelopePayload:
    """Unified LPE2 verification & role/slot/term authorization gate for active device objects."""
    roster = verified_roster.roster
    if object_kind in (S3ObjectKind.DEVICE_ROSTER, S3ObjectKind.ROSTER_ARCHIVE):
        raise S3TrustError(
            "Roster envelopes must be verified via verify_authenticated_roster()",
            code="WRONG_VERIFICATION_ENTRY",
        )

    entry: RosterDeviceEntry | None
    expected_term = roster.primary_term

    if object_kind == S3ObjectKind.DEVICE_MANIFEST:
        m = _DEVICE_MANIFEST_RE.fullmatch(rel_key)
        if m is None:
            raise S3TrustError(f"Invalid manifest rel_key: {rel_key!r}", code="INVALID_REL_KEY")
        slot_id = m.group(1)
        entry = roster.device_by_slot(slot_id)
        if entry is None or entry.status != "active":
            raise S3TrustError(
                f"Slot {slot_id} is not active in verified roster", code="SIGNER_NOT_ACTIVE"
            )
        if entry.role == "windows_primary" and entry.slot_id != roster.active_primary_slot_id:
            raise S3TrustError("Slot is not the active primary", code="SIGNER_NOT_ACTIVE_PRIMARY")

    elif object_kind == S3ObjectKind.DEVICE_SEGMENT:
        m = _DEVICE_SEGMENT_RE.fullmatch(rel_key)
        if m is None:
            raise S3TrustError(f"Invalid segment rel_key: {rel_key!r}", code="INVALID_REL_KEY")
        slot_id = m.group(1)
        entry = roster.device_by_slot(slot_id)
        if entry is None or entry.status != "active":
            raise S3TrustError(
                f"Slot {slot_id} is not active; retired/revoked segments MUST use verify_historical_commit_chain()",
                code="SIGNER_NOT_ACTIVE",
            )
        if entry.role == "windows_primary" and entry.slot_id != roster.active_primary_slot_id:
            raise S3TrustError("Slot is not the active primary", code="SIGNER_NOT_ACTIVE_PRIMARY")

    elif object_kind == S3ObjectKind.SNAPSHOT_LATEST:
        m = _SNAPSHOT_LATEST_RE.fullmatch(rel_key)
        if m is None:
            raise S3TrustError(
                f"Invalid snapshot latest rel_key: {rel_key!r}", code="INVALID_REL_KEY"
            )
        term = int(m.group(1))
        if term != roster.primary_term:
            raise S3TrustError(
                f"Active snapshot latest term {term} != roster primary_term {roster.primary_term}",
                code="SNAPSHOT_TERM_MISMATCH",
            )
        entry = roster.device_by_slot(roster.active_primary_slot_id)
        if entry is None or entry.status != "active" or entry.role != "windows_primary":
            raise S3TrustError("No active windows_primary in roster", code="SIGNER_UNAUTHORIZED")
        expected_term = term

    elif object_kind == S3ObjectKind.SNAPSHOT_META:
        m = _SNAPSHOT_META_RE.fullmatch(rel_key)
        if m is None:
            raise S3TrustError(
                f"Invalid snapshot meta rel_key: {rel_key!r}", code="INVALID_REL_KEY"
            )
        term = int(m.group(1))
        snapshot_id = m.group(2)
        if term != roster.primary_term:
            raise S3TrustError("Active snapshot meta term mismatch", code="SNAPSHOT_TERM_MISMATCH")
        if expected_latest is None:
            raise S3TrustError(
                "SNAPSHOT_META verification requires authenticated expected_latest",
                code="SNAPSHOT_LATEST_REQUIRED",
            )
        if expected_latest.primary_term != term or expected_latest.snapshot_id != snapshot_id:
            raise S3TrustError(
                "SNAPSHOT_META mismatches expected_latest", code="SNAPSHOT_META_MISMATCH"
            )
        entry = roster.device_by_slot(roster.active_primary_slot_id)
        if entry is None or entry.status != "active" or entry.role != "windows_primary":
            raise S3TrustError("No active windows_primary in roster", code="SIGNER_UNAUTHORIZED")
        expected_term = term

    elif object_kind == S3ObjectKind.SNAPSHOT_PART:
        m = _SNAPSHOT_PART_RE.fullmatch(rel_key)
        if m is None:
            raise S3TrustError(
                f"Invalid snapshot part rel_key: {rel_key!r}", code="INVALID_REL_KEY"
            )
        term = int(m.group(1))
        if term != roster.primary_term:
            raise S3TrustError("Active snapshot part term mismatch", code="SNAPSHOT_TERM_MISMATCH")
        if expected_part_ref is None:
            raise S3TrustError(
                "SNAPSHOT_PART verification requires authenticated expected_part_ref from SnapshotMeta",
                code="SNAPSHOT_META_REQUIRED",
            )
        if expected_part_ref.rel_key != rel_key:
            raise S3TrustError(
                "SNAPSHOT_PART rel_key mismatches SnapshotPartRef", code="SNAPSHOT_PART_MISMATCH"
            )
        if len(envelope_bytes) != expected_part_ref.ciphertext_size:
            raise S3TrustError(
                "SNAPSHOT_PART ciphertext_size mismatch", code="SNAPSHOT_PART_MISMATCH"
            )
        if crypto.sha256_hex(envelope_bytes) != expected_part_ref.ciphertext_sha256:
            raise S3TrustError(
                "SNAPSHOT_PART ciphertext_sha256 mismatch", code="SNAPSHOT_PART_MISMATCH"
            )
        entry = roster.device_by_slot(roster.active_primary_slot_id)
        if entry is None or entry.status != "active" or entry.role != "windows_primary":
            raise S3TrustError("No active windows_primary in roster", code="SIGNER_UNAUTHORIZED")
        expected_term = term

    else:  # pragma: no cover - exhaustive enum
        raise S3TrustError(f"Unsupported object kind: {object_kind!r}", code="INVALID_OBJECT_KIND")

    _, plaintext = crypto.open_lpe2(
        envelope_bytes,
        vault_id=roster.vault_id,
        rel_key=rel_key,
        expected_signer_kind=LPE2_SIGNER_DEVICE,
        expected_signer_slot_id_hex=entry.slot_id,
        signer_pubkey_32b=entry.cert.device_pubkey_bytes,
        rdk=rdk,
    )

    if object_kind == S3ObjectKind.SNAPSHOT_META and expected_latest is not None:
        meta = SnapshotMeta.from_bytes(plaintext)
        actual_meta_digest = crypto.sha256_hex(meta.to_canonical_bytes())
        if actual_meta_digest != expected_latest.meta_digest:
            raise S3TrustError(
                "SNAPSHOT_META digest mismatches latest.meta_digest", code="SNAPSHOT_META_MISMATCH"
            )
        if (
            meta.vault_id != roster.vault_id
            or meta.protocol_version != roster.protocol_version
            or meta.schema_version != roster.schema_version
            or meta.registered_tables_hash != roster.registered_tables_hash
        ):
            raise S3TrustError(
                "SNAPSHOT_META version/table binding mismatch", code="SNAPSHOT_META_MISMATCH"
            )
    elif object_kind == S3ObjectKind.SNAPSHOT_PART and expected_part_ref is not None:
        if len(plaintext) != expected_part_ref.plain_size:
            raise S3TrustError("SNAPSHOT_PART plain_size mismatch", code="SNAPSHOT_PART_MISMATCH")
        if crypto.sha256_hex(plaintext) != expected_part_ref.plain_sha256:
            raise S3TrustError("SNAPSHOT_PART plain_sha256 mismatch", code="SNAPSHOT_PART_MISMATCH")
    elif (
        object_kind in (S3ObjectKind.DEVICE_MANIFEST, S3ObjectKind.DEVICE_SEGMENT)
        and entry.role == "windows_primary"
    ):
        payload_obj = parse_strict_control_json(plaintext)
        if "primary_term" in payload_obj:
            pt = require_strict_int(payload_obj["primary_term"], "primary_term")
            if pt != roster.primary_term:
                raise S3TrustError(
                    f"Active primary payload primary_term {pt} != roster {roster.primary_term}",
                    code="PRIMARY_TERM_MISMATCH",
                )

    return AuthorizedEnvelopePayload(
        object_kind=object_kind,
        rel_key=rel_key,
        plaintext=plaintext,
        signer_slot_id=entry.slot_id,
        signer_instance_id=entry.instance_id,
        trusted_role=entry.role,
        primary_term=expected_term,
        envelope_sha256=crypto.sha256_hex(envelope_bytes),
    )


def verify_historical_commit_chain(
    verified_roster: VerifiedRoster,
    *,
    slot_id: str,
    commit_envelopes_newest_to_oldest: Sequence[tuple[str, bytes]],
    stop_at_checkpoint: CommitCheckpoint | None = None,
    rdk: bytes,
    crypto: SyncCryptoPort,
) -> list[AuthorizedHistoricalCommit]:
    """Cryptographically verify a retired/revoked slot's contiguous commit hash chain back to stop_at_checkpoint or genesis."""
    require_hex32(slot_id, "slot_id")
    roster = verified_roster.roster
    entry = roster.device_by_slot(slot_id)
    if entry is None:
        raise S3TrustError(f"Unknown slot_id {slot_id}", code="UNKNOWN_SLOT")
    if entry.status not in ("retired", "revoked"):
        raise S3TrustError(
            f"Slot {slot_id} has status {entry.status!r}; historical chain verifier is for retired/revoked slots",
            code="INVALID_HISTORICAL_SLOT",
        )
    fc = entry.effective_final_checkpoint
    if fc is None:
        raise S3TrustError(
            f"Slot {slot_id} ({entry.status}) has no frozen final_checkpoint; historical commits cannot be trusted",
            code="HISTORICAL_CHAIN_INVALID",
        )

    expected_id: str | None = fc.last_commit_id
    expected_digest: Sha256Hex | None = fc.last_commit_digest
    expected_through_seq: int = fc.through_seq

    # Explicit genesis cutoff (0, None, None): expects zero commit envelopes!
    if expected_through_seq == 0:
        if commit_envelopes_newest_to_oldest:
            raise S3TrustError(
                "Genesis final_checkpoint (0, None, None) cannot accept commit envelopes",
                code="HISTORICAL_CHAIN_INVALID",
            )
        if stop_at_checkpoint is not None and stop_at_checkpoint.through_seq != 0:
            raise S3TrustError(
                "stop_at_checkpoint exceeds genesis final_checkpoint",
                code="HISTORICAL_CHAIN_INVALID",
            )
        return []

    if stop_at_checkpoint is not None and (
        stop_at_checkpoint.through_seq == expected_through_seq
        and stop_at_checkpoint.last_commit_id == expected_id
        and stop_at_checkpoint.last_commit_digest == expected_digest
    ):
        if commit_envelopes_newest_to_oldest:
            raise S3TrustError(
                "Received unexpected commits when stop_at_checkpoint already equals final_checkpoint",
                code="HISTORICAL_CHAIN_INVALID",
            )
        return []

    verified_newest_to_oldest: list[AuthorizedHistoricalCommit] = []
    for rel_key, env_bytes in commit_envelopes_newest_to_oldest:
        if expected_id is None or expected_digest is None:
            raise S3TrustError(
                "Extra commit envelopes supplied after genesis",
                code="HISTORICAL_CHAIN_INVALID",
            )
        expected_rel_key = f"devices/{slot_id}/segments/{expected_id}.lpe"
        if rel_key != expected_rel_key:
            raise S3TrustError(
                f"Expected segment {expected_rel_key}, got {rel_key}",
                code="HISTORICAL_CHAIN_INVALID",
            )
        _, plaintext = crypto.open_lpe2(
            env_bytes,
            vault_id=roster.vault_id,
            rel_key=rel_key,
            expected_signer_kind=LPE2_SIGNER_DEVICE,
            expected_signer_slot_id_hex=entry.slot_id,
            signer_pubkey_32b=entry.cert.device_pubkey_bytes,
            rdk=rdk,
        )
        payload = parse_strict_control_json(plaintext)
        actual_digest = crypto.sha256_hex(canonical_json_value(payload).encode("utf-8"))
        if actual_digest != expected_digest:
            raise S3TrustError(
                f"Commit {expected_id} canonical digest mismatch",
                code="HISTORICAL_CHAIN_INVALID",
            )

        if (
            payload.get("vault_id") != roster.vault_id
            or payload.get("slot_id") != entry.slot_id
            or require_strict_int(payload.get("protocol_version"), "protocol_version")
            != roster.protocol_version
            or require_strict_int(payload.get("schema_version"), "schema_version")
            != roster.schema_version
            or payload.get("registered_tables_hash") != str(roster.registered_tables_hash)
        ):
            raise S3TrustError(
                f"Commit {expected_id} vault/slot/version/tables binding mismatch",
                code="HISTORICAL_CHAIN_INVALID",
            )
        if entry.role == "windows_primary":
            pt = require_strict_int(payload.get("primary_term"), "primary_term")
            if pt != entry.cert.issued_term:
                raise S3TrustError(
                    f"Historical primary commit {expected_id} term {pt} != cert term {entry.cert.issued_term}",
                    code="HISTORICAL_CHAIN_INVALID",
                )

        commit_id = payload.get("commit_id")
        if not isinstance(commit_id, str) or commit_id != expected_id:
            raise S3TrustError("Commit payload commit_id mismatch", code="HISTORICAL_CHAIN_INVALID")

        from_seq_excl = require_strict_int(payload.get("from_seq_exclusive"), "from_seq_exclusive")
        through_seq = require_strict_int(payload.get("through_seq"), "through_seq")
        if through_seq != expected_through_seq or not (0 <= from_seq_excl < through_seq):
            raise S3TrustError(
                f"Commit {commit_id} coverage ({from_seq_excl}, {through_seq}] breaks contiguous chain "
                f"(expected through_seq={expected_through_seq})",
                code="HISTORICAL_CHAIN_INVALID",
            )

        prev_cid_raw = payload.get("prev_commit_id")
        prev_cdig_raw = payload.get("prev_commit_digest")
        if (prev_cid_raw is None) != (prev_cdig_raw is None):
            raise S3TrustError(
                "prev_commit_id and prev_commit_digest must either both be null or both be set",
                code="HISTORICAL_CHAIN_INVALID",
            )
        prev_cid: str | None = None
        prev_cdig: Sha256Hex | None = None
        if prev_cid_raw is not None and prev_cdig_raw is not None:
            if not isinstance(prev_cid_raw, str) or not isinstance(prev_cdig_raw, str):
                raise S3TrustError("Invalid prev_commit fields", code="HISTORICAL_CHAIN_INVALID")
            prev_cid = require_identifier(prev_cid_raw, "prev_commit_id")
            prev_cdig = require_hex64(prev_cdig_raw, "prev_commit_digest")

        verified_newest_to_oldest.append(
            AuthorizedHistoricalCommit(
                rel_key=rel_key,
                commit_id=commit_id,
                commit_digest=actual_digest,
                from_seq_exclusive=from_seq_excl,
                through_seq=through_seq,
                prev_commit_id=prev_cid,
                prev_commit_digest=prev_cdig,
                signer_slot_id=entry.slot_id,
                signer_instance_id=entry.instance_id,
                trusted_role=entry.role,
                payload=payload,
                plaintext=plaintext,
            )
        )
        expected_id = prev_cid
        expected_digest = prev_cdig
        expected_through_seq = from_seq_excl

    # Chain MUST close cleanly either at trusted stop_at_checkpoint or at genesis (0, None, None).
    if stop_at_checkpoint is not None:
        if (
            expected_id != stop_at_checkpoint.last_commit_id
            or expected_digest != stop_at_checkpoint.last_commit_digest
            or expected_through_seq != stop_at_checkpoint.through_seq
        ):
            raise S3TrustError(
                "Historical commit chain did not close onto trusted stop_at_checkpoint",
                code="HISTORICAL_CHAIN_INVALID",
            )
    else:
        if expected_id is not None or expected_digest is not None or expected_through_seq != 0:
            raise S3TrustError(
                "Historical commit chain did not reach genesis (through_seq=0, prev=None)",
                code="HISTORICAL_CHAIN_INVALID",
            )

    verified_newest_to_oldest.reverse()
    return verified_newest_to_oldest


def verify_snapshot_header(
    verified_roster: VerifiedRoster,
    *,
    term: int,
    meta_envelope: bytes,
    latest_envelope: bytes | None = None,
    expected_snapshot_ref: SnapshotAuthorizedRef | None = None,
    allow_historical_term: bool = False,
    rdk: bytes,
    crypto: SyncCryptoPort,
) -> VerifiedSnapshotHeader:
    """Verify snapshot header (Latest -> Meta for active/legacy-v2, or immutable Ref -> Meta for historical v3)."""
    checked_term = require_strict_int(term, "term")
    if checked_term < 1:
        raise S3TrustError("Snapshot term must be >= 1", code="INVALID_SNAPSHOT_TERM")
    if len(meta_envelope) > S3_SNAPSHOT_META_MAX_ENVELOPE_BYTES:
        raise S3TrustError(
            "Snapshot meta envelope exceeds 4 MiB hard cap", code="SNAPSHOT_TOO_LARGE"
        )
    roster = verified_roster.roster

    signer_entry: RosterDeviceEntry | None = None
    is_historical = False
    pinned_ref: SnapshotAuthorizedRef | None = None
    pinned_legacy_digest: Sha256Hex | None = None

    if checked_term == roster.primary_term:
        signer_entry = roster.device_by_slot(roster.active_primary_slot_id)
        if (
            signer_entry is None
            or signer_entry.status != "active"
            or signer_entry.role != "windows_primary"
            or signer_entry.cert.issued_term != checked_term
        ):
            raise S3TrustError(
                "No valid active primary for current term", code="SIGNER_UNAUTHORIZED"
            )
        if latest_envelope is None and expected_snapshot_ref is None:
            raise S3TrustError(
                "Active term snapshot verification requires latest_envelope or expected_snapshot_ref",
                code="SNAPSHOT_LATEST_REQUIRED",
            )
        pinned_ref = expected_snapshot_ref
    elif checked_term < roster.primary_term and allow_historical_term:
        is_historical = True
        matches = [
            d
            for d in roster.devices
            if d.role == "windows_primary" and d.cert.issued_term == checked_term
        ]
        if len(matches) != 1:
            raise S3TrustError(
                f"Cannot uniquely resolve historical primary for term {checked_term}",
                code="SIGNER_UNAUTHORIZED",
            )
        cand = matches[0]
        if cand.status not in ("retired", "revoked"):
            raise S3TrustError(
                f"Historical primary {cand.slot_id} is not retired/revoked",
                code="HISTORICAL_SNAPSHOT_UNTRUSTED",
            )
        if cand.final_snapshot_ref is not None:
            pinned_ref = cand.final_snapshot_ref
            if expected_snapshot_ref is not None and expected_snapshot_ref != pinned_ref:
                raise S3TrustError(
                    "Provided expected_snapshot_ref mismatches roster final_snapshot_ref",
                    code="HISTORICAL_SNAPSHOT_MISMATCH",
                )
        elif cand.effective_final_snapshot_digest is not None:
            pinned_legacy_digest = cand.effective_final_snapshot_digest
            if latest_envelope is None and expected_snapshot_ref is None:
                raise S3TrustError(
                    "Legacy v2 historical snapshot verification requires latest_envelope or expected_snapshot_ref",
                    code="SNAPSHOT_LATEST_REQUIRED",
                )
            if (
                expected_snapshot_ref is not None
                and expected_snapshot_ref.meta_digest != pinned_legacy_digest
            ):
                raise S3TrustError(
                    "expected_snapshot_ref mismatches legacy final_snapshot_digest",
                    code="HISTORICAL_SNAPSHOT_MISMATCH",
                )
            pinned_ref = expected_snapshot_ref
        else:
            raise S3TrustError(
                f"Historical primary {cand.slot_id} (status={cand.status}) has no frozen snapshot reference",
                code="HISTORICAL_SNAPSHOT_UNTRUSTED",
            )
        signer_entry = cand
    else:
        raise S3TrustError(
            f"Snapshot term {checked_term} is not authorized (current term={roster.primary_term}, "
            f"allow_historical_term={allow_historical_term})",
            code="SNAPSHOT_TERM_UNAUTHORIZED",
        )

    latest: SnapshotLatestPointer | None = None
    target_snapshot_id: str
    target_meta_digest: Sha256Hex

    if pinned_ref is not None:
        # Immutable ref lookup (historical v3 primary or explicit pinned ref): NEVER trusts mutable latest.lpe!
        if pinned_ref.primary_term != checked_term:
            raise S3TrustError(
                "Pinned snapshot ref primary_term mismatch", code="SNAPSHOT_TERM_MISMATCH"
            )
        target_snapshot_id = pinned_ref.snapshot_id
        target_meta_digest = pinned_ref.meta_digest
    else:
        if latest_envelope is None:
            raise S3TrustError(
                "Missing latest_envelope for snapshot header verification",
                code="SNAPSHOT_LATEST_REQUIRED",
            )
        if len(latest_envelope) > S3_SNAPSHOT_META_MAX_ENVELOPE_BYTES:
            raise S3TrustError(
                "Snapshot latest envelope exceeds 4 MiB hard cap", code="SNAPSHOT_TOO_LARGE"
            )
        latest_key = snapshot_latest_rel_key(checked_term)
        _, latest_plain = crypto.open_lpe2(
            latest_envelope,
            vault_id=roster.vault_id,
            rel_key=latest_key,
            expected_signer_kind=LPE2_SIGNER_DEVICE,
            expected_signer_slot_id_hex=signer_entry.slot_id,
            signer_pubkey_32b=signer_entry.cert.device_pubkey_bytes,
            rdk=rdk,
        )
        latest = SnapshotLatestPointer.from_bytes(latest_plain)
        if (
            latest.vault_id != roster.vault_id
            or latest.protocol_version != roster.protocol_version
            or latest.schema_version != roster.schema_version
            or latest.registered_tables_hash != roster.registered_tables_hash
            or latest.primary_term != checked_term
        ):
            raise S3TrustError(
                "Snapshot latest pointer binding mismatch", code="INVALID_SNAPSHOT_LATEST"
            )
        if pinned_legacy_digest is not None and latest.meta_digest != pinned_legacy_digest:
            raise S3TrustError(
                "Historical snapshot latest.meta_digest mismatches frozen final_snapshot_digest",
                code="HISTORICAL_SNAPSHOT_MISMATCH",
            )
        target_snapshot_id = latest.snapshot_id
        target_meta_digest = latest.meta_digest

    meta_key = snapshot_meta_rel_key(checked_term, target_snapshot_id)
    _, meta_plain = crypto.open_lpe2(
        meta_envelope,
        vault_id=roster.vault_id,
        rel_key=meta_key,
        expected_signer_kind=LPE2_SIGNER_DEVICE,
        expected_signer_slot_id_hex=signer_entry.slot_id,
        signer_pubkey_32b=signer_entry.cert.device_pubkey_bytes,
        rdk=rdk,
    )
    meta = SnapshotMeta.from_bytes(meta_plain)
    actual_meta_digest = crypto.sha256_hex(meta.to_canonical_bytes())
    if actual_meta_digest != target_meta_digest:
        raise S3TrustError(
            "Snapshot meta canonical digest mismatches expected meta_digest",
            code="SNAPSHOT_META_MISMATCH",
        )
    if pinned_legacy_digest is not None and actual_meta_digest != pinned_legacy_digest:
        raise S3TrustError(
            "Historical snapshot meta digest mismatches frozen final_snapshot_digest",
            code="HISTORICAL_SNAPSHOT_MISMATCH",
        )
    if (
        meta.vault_id != roster.vault_id
        or meta.protocol_version != roster.protocol_version
        or meta.schema_version != roster.schema_version
        or meta.registered_tables_hash != roster.registered_tables_hash
        or meta.primary_term != checked_term
        or meta.snapshot_id != target_snapshot_id
    ):
        raise S3TrustError("Snapshot meta binding mismatch", code="SNAPSHOT_META_MISMATCH")
    if meta.registered_tables:
        rth_check = crypto.sha256_hex(compute_registered_tables_hash_input(meta.registered_tables))
        if rth_check != roster.registered_tables_hash:
            raise S3TrustError(
                "Snapshot meta registered_tables mismatch", code="SNAPSHOT_META_MISMATCH"
            )
    if meta.created_by_slot_id != "0" * 32 and (
        meta.created_by_slot_id != signer_entry.slot_id
        or meta.created_by_instance_id != signer_entry.instance_id
    ):
        raise S3TrustError(
            "Snapshot meta creator slot/instance mismatches authenticated signer",
            code="SNAPSHOT_META_MISMATCH",
        )
    if meta.roster_generation > roster.roster_generation:
        raise S3TrustError(
            f"Snapshot meta roster_generation {meta.roster_generation} > current {roster.roster_generation}",
            code="SNAPSHOT_ROSTER_AHEAD",
        )
    if (
        meta.roster_generation == roster.roster_generation
        and meta.roster_digest != Sha256Hex("0" * 64)
        and meta.roster_digest != verified_roster.roster_digest
    ):
        raise S3TrustError(
            "Snapshot meta roster_digest mismatches current roster digest",
            code="SNAPSHOT_META_MISMATCH",
        )
    # Validate any declared covered_checkpoints against current roster identities & historical bounds.
    if meta.covered_checkpoints:
        signer_cov = meta.covered_by_slot(signer_entry.slot_id)
        if signer_cov is None or signer_cov.role != "windows_primary":
            raise S3TrustError(
                "Snapshot meta covered_checkpoints must include signer primary slot",
                code="SNAPSHOT_META_MISMATCH",
            )
        for cov in meta.covered_checkpoints:
            r_entry = roster.device_by_slot(cov.slot_id)
            if (
                r_entry is None
                or r_entry.instance_id != cov.instance_id
                or r_entry.role != cov.role
            ):
                raise S3TrustError(
                    f"Snapshot covered_checkpoint for {cov.slot_id} mismatches roster",
                    code="SNAPSHOT_META_MISMATCH",
                )
        if is_historical and signer_entry.effective_final_checkpoint is not None:
            sfc = signer_entry.effective_final_checkpoint
            if signer_cov.through_seq > sfc.through_seq or (
                signer_cov.through_seq == sfc.through_seq
                and (
                    signer_cov.commit_id != sfc.last_commit_id
                    or signer_cov.commit_digest != sfc.last_commit_digest
                )
            ):
                raise S3TrustError(
                    "Historical snapshot signer covered_checkpoint exceeds or forks from frozen final_checkpoint",
                    code="HISTORICAL_SNAPSHOT_MISMATCH",
                )

    return VerifiedSnapshotHeader(
        term=checked_term,
        snapshot_id=target_snapshot_id,
        signer_slot_id=signer_entry.slot_id,
        signer_instance_id=signer_entry.instance_id,
        signer_pubkey_bytes=signer_entry.cert.device_pubkey_bytes,
        latest=latest,
        meta=meta,
        meta_digest=actual_meta_digest,
        is_historical=is_historical,
    )


def verify_snapshot_part(
    header: VerifiedSnapshotHeader,
    *,
    part_index: int,
    part_envelope: bytes,
    rdk: bytes,
    crypto: SyncCryptoPort,
) -> bytes:
    """Verify one ordered snapshot part envelope against an already-verified SnapshotMeta header."""
    idx = require_strict_int(part_index, "part_index")
    if idx < 0 or idx >= header.meta.part_count:
        raise S3TrustError(
            f"Snapshot part index {idx} out of range 0..{header.meta.part_count - 1}",
            code="SNAPSHOT_PART_MISMATCH",
        )
    if len(part_envelope) > S3_SNAPSHOT_PART_MAX_ENVELOPE_BYTES:
        raise S3TrustError("Snapshot part envelope exceeds hard cap", code="SNAPSHOT_TOO_LARGE")
    part_ref = header.meta.parts[idx]
    if len(part_envelope) != part_ref.ciphertext_size:
        raise S3TrustError(
            f"Snapshot part {idx} ciphertext_size mismatch", code="SNAPSHOT_PART_MISMATCH"
        )
    if crypto.sha256_hex(part_envelope) != part_ref.ciphertext_sha256:
        raise S3TrustError(
            f"Snapshot part {idx} ciphertext_sha256 mismatch", code="SNAPSHOT_PART_MISMATCH"
        )
    _, part_plain = crypto.open_lpe2(
        part_envelope,
        vault_id=header.meta.vault_id,
        rel_key=part_ref.rel_key,
        expected_signer_kind=LPE2_SIGNER_DEVICE,
        expected_signer_slot_id_hex=header.signer_slot_id,
        signer_pubkey_32b=header.signer_pubkey_bytes,
        rdk=rdk,
    )
    if len(part_plain) != part_ref.plain_size:
        raise S3TrustError(
            f"Snapshot part {idx} plain_size mismatch", code="SNAPSHOT_PART_MISMATCH"
        )
    if crypto.sha256_hex(part_plain) != part_ref.plain_sha256:
        raise S3TrustError(
            f"Snapshot part {idx} plain_sha256 mismatch", code="SNAPSHOT_PART_MISMATCH"
        )
    return part_plain


def verify_authenticated_snapshot(
    verified_roster: VerifiedRoster,
    *,
    term: int,
    latest_envelope: bytes | None,
    meta_envelope: bytes,
    part_envelopes_by_index: Mapping[int, bytes],
    expected_snapshot_ref: SnapshotAuthorizedRef | None = None,
    allow_historical_term: bool = False,
    rdk: bytes,
    crypto: SyncCryptoPort,
) -> VerifiedSnapshot:
    """Unified complete snapshot verification (Latest/Ref -> Meta -> ALL ordered Parts 0..N-1)."""
    header = verify_snapshot_header(
        verified_roster,
        term=term,
        meta_envelope=meta_envelope,
        latest_envelope=latest_envelope,
        expected_snapshot_ref=expected_snapshot_ref,
        allow_historical_term=allow_historical_term,
        rdk=rdk,
        crypto=crypto,
    )
    expected_indices = set(range(header.meta.part_count))
    actual_indices = set(part_envelopes_by_index.keys())
    if actual_indices != expected_indices:
        raise S3TrustError(
            f"Snapshot part set {sorted(actual_indices)} != expected 0..{header.meta.part_count - 1}",
            code="SNAPSHOT_PARTS_INCOMPLETE",
        )
    parts_plaintext = tuple(
        verify_snapshot_part(
            header,
            part_index=part_ref.index,
            part_envelope=part_envelopes_by_index[part_ref.index],
            rdk=rdk,
            crypto=crypto,
        )
        for part_ref in header.meta.parts
    )
    return VerifiedSnapshot(
        term=header.term,
        snapshot_id=header.snapshot_id,
        signer_slot_id=header.signer_slot_id,
        signer_instance_id=header.signer_instance_id,
        latest=header.latest,
        meta=header.meta,
        meta_digest=header.meta_digest,
        parts_plaintext=parts_plaintext,
    )


def verify_checkpoint_dominance_step(
    old_cp: SnapshotCoveredCheckpoint,
    new_cp: SnapshotCoveredCheckpoint,
    *,
    roster_entry: RosterDeviceEntry,
) -> CheckpointDominanceOutcome:
    """Pure domain per-slot dominance verifier enforcing v4.1 Rules 0, 1, 2 & head-kind matrix."""
    if (
        old_cp.slot_id != new_cp.slot_id
        or old_cp.instance_id != new_cp.instance_id
        or old_cp.role != new_cp.role
        or roster_entry.slot_id != new_cp.slot_id
        or roster_entry.instance_id != new_cp.instance_id
        or roster_entry.role != new_cp.role
    ):
        raise S3TrustError(
            f"Checkpoint identity mismatch for slot {old_cp.slot_id}",
            code="SNAPSHOT_DOMINANCE_VIOLATION",
        )

    # Rule 0 (FIRST): Universal sequence non-regression!
    if new_cp.through_seq < old_cp.through_seq:
        raise S3TrustError(
            f"Slot {old_cp.slot_id} through_seq regressed ({old_cp.through_seq} -> {new_cp.through_seq})",
            code="SNAPSHOT_DOMINANCE_VIOLATION",
        )

    # Rule 1: Universal equal-height non-fork (even if manifest_generation advanced!).
    if new_cp.through_seq == old_cp.through_seq and (
        new_cp.commit_id != old_cp.commit_id or new_cp.commit_digest != old_cp.commit_digest
    ):
        raise S3TrustError(
            f"Slot {old_cp.slot_id} equal-height commit fork at seq={old_cp.through_seq}",
            code="SNAPSHOT_DOMINANCE_VIOLATION",
        )

    # Rule 2: Manifest generation monotonicity whenever BOTH carry genuine manifest evidence (>=1).
    if old_cp.manifest_generation >= 1 and new_cp.manifest_generation >= 1:
        if new_cp.manifest_generation < old_cp.manifest_generation:
            raise S3TrustError(
                f"Slot {old_cp.slot_id} manifest_generation regressed "
                f"({old_cp.manifest_generation} -> {new_cp.manifest_generation})",
                code="SNAPSHOT_DOMINANCE_VIOLATION",
            )
        if new_cp.manifest_generation == old_cp.manifest_generation:
            if (
                new_cp.manifest_digest != old_cp.manifest_digest
                or new_cp.through_seq != old_cp.through_seq
            ):
                raise S3TrustError(
                    f"Slot {old_cp.slot_id} same-generation manifest fork at gen={old_cp.manifest_generation}",
                    code="SNAPSHOT_DOMINANCE_VIOLATION",
                )
        elif new_cp.through_seq > old_cp.through_seq:
            pass  # Legal: both seq and gen strictly increased
    elif (
        old_cp.head_kind == "manifest"
        and new_cp.head_kind == "manifest"
        and new_cp.through_seq > old_cp.through_seq
        and new_cp.manifest_generation <= old_cp.manifest_generation
    ):
        raise S3TrustError(
            f"Slot {old_cp.slot_id} through_seq increased without manifest_generation increase",
            code="SNAPSHOT_DOMINANCE_VIOLATION",
        )

    # Head-kind transition matrix:
    if old_cp.head_kind == "final_checkpoint":
        if new_cp.head_kind != "final_checkpoint":
            raise S3TrustError(
                f"Retired/revoked slot {old_cp.slot_id} cannot resurrect to {new_cp.head_kind}",
                code="SNAPSHOT_DOMINANCE_VIOLATION",
            )
        if (
            new_cp.through_seq != old_cp.through_seq
            or new_cp.commit_id != old_cp.commit_id
            or new_cp.commit_digest != old_cp.commit_digest
            or new_cp.manifest_generation != old_cp.manifest_generation
            or new_cp.manifest_digest != old_cp.manifest_digest
        ):
            raise S3TrustError(
                f"Frozen final_checkpoint for slot {old_cp.slot_id} mutated between snapshots",
                code="SNAPSHOT_DOMINANCE_VIOLATION",
            )
        return CheckpointDominanceOutcome(
            slot_id=old_cp.slot_id,
            advanced=False,
            needs_ancestry_proof=False,
            ancestry_from_seq_exclusive=old_cp.through_seq,
            ancestry_stop_checkpoint=None,
        )

    if old_cp.head_kind == "none":
        if new_cp.head_kind == "none":
            return CheckpointDominanceOutcome(
                slot_id=old_cp.slot_id,
                advanced=False,
                needs_ancestry_proof=False,
                ancestry_from_seq_exclusive=0,
                ancestry_stop_checkpoint=None,
            )
        if new_cp.head_kind == "final_checkpoint" and roster_entry.status == "active":
            raise S3TrustError(
                f"Active slot {old_cp.slot_id} cannot have head_kind='final_checkpoint'",
                code="SNAPSHOT_DOMINANCE_VIOLATION",
            )
        return CheckpointDominanceOutcome(
            slot_id=old_cp.slot_id,
            advanced=True,
            needs_ancestry_proof=new_cp.through_seq >= 1,
            ancestry_from_seq_exclusive=0,
            ancestry_stop_checkpoint=None,
        )

    # old_cp.head_kind == "manifest":
    if new_cp.head_kind == "none":
        raise S3TrustError(
            f"Slot {old_cp.slot_id} cannot regress from manifest to none",
            code="SNAPSHOT_DOMINANCE_VIOLATION",
        )
    if new_cp.head_kind == "manifest":
        if roster_entry.status != "active":
            raise S3TrustError(
                f"Inactive slot {old_cp.slot_id} must transition to final_checkpoint, not manifest",
                code="SNAPSHOT_DOMINANCE_VIOLATION",
            )
        advanced = (
            new_cp.through_seq > old_cp.through_seq
            or new_cp.manifest_generation > old_cp.manifest_generation
        )
        stop_cp = (
            CommitCheckpoint(
                through_seq=old_cp.through_seq,
                last_commit_id=old_cp.commit_id,
                last_commit_digest=old_cp.commit_digest,
            )
            if old_cp.through_seq >= 1
            else None
        )
        return CheckpointDominanceOutcome(
            slot_id=old_cp.slot_id,
            advanced=advanced,
            needs_ancestry_proof=new_cp.through_seq > old_cp.through_seq,
            ancestry_from_seq_exclusive=old_cp.through_seq,
            ancestry_stop_checkpoint=stop_cp,
        )

    # manifest -> final_checkpoint: authorized retirement/revocation transition!
    if roster_entry.status not in ("retired", "revoked"):
        raise S3TrustError(
            f"Slot {old_cp.slot_id} cannot transition manifest -> final_checkpoint while active",
            code="SNAPSHOT_DOMINANCE_VIOLATION",
        )
    fc = roster_entry.effective_final_checkpoint
    if fc is None:
        if new_cp.through_seq != 0:
            raise S3TrustError(
                f"Revoked slot {old_cp.slot_id} with no final_checkpoint cannot cover seq > 0",
                code="SNAPSHOT_DOMINANCE_VIOLATION",
            )
    else:
        if (
            new_cp.through_seq != fc.through_seq
            or new_cp.commit_id != fc.last_commit_id
            or new_cp.commit_digest != fc.last_commit_digest
        ):
            raise S3TrustError(
                f"Slot {old_cp.slot_id} final_checkpoint mismatches roster frozen checkpoint",
                code="SNAPSHOT_DOMINANCE_VIOLATION",
            )
    if roster_entry.final_head is not None:
        fh = roster_entry.final_head
        if (
            new_cp.manifest_generation != fh.last_manifest_generation
            or new_cp.manifest_digest != fh.last_manifest_digest
        ):
            raise S3TrustError(
                f"Slot {old_cp.slot_id} final_checkpoint manifest metadata mismatches roster final_head",
                code="SNAPSHOT_DOMINANCE_VIOLATION",
            )
    stop_cp = (
        CommitCheckpoint(
            through_seq=old_cp.through_seq,
            last_commit_id=old_cp.commit_id,
            last_commit_digest=old_cp.commit_digest,
        )
        if old_cp.through_seq >= 1
        else None
    )
    return CheckpointDominanceOutcome(
        slot_id=old_cp.slot_id,
        advanced=True,  # Authorized retirement transition itself counts as roster/head progress!
        needs_ancestry_proof=new_cp.through_seq > old_cp.through_seq,
        ancestry_from_seq_exclusive=old_cp.through_seq,
        ancestry_stop_checkpoint=stop_cp,
    )
