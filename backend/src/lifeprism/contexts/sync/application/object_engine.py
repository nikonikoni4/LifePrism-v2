from __future__ import annotations

import base64
import json
import re
from collections.abc import Callable, Mapping, Sequence
from contextlib import suppress
from dataclasses import dataclass
from typing import Any, Literal, cast

from lifeprism.contexts.sync.domain.models import SYNC_PROTOCOL_VERSION
from lifeprism.contexts.sync.domain.ports import PreSyncHookPort, SyncChannelCoordinatorPort
from lifeprism.contexts.sync.domain.s3_models import (
    ARGON2ID_DEFAULT_M_KIB,
    ARGON2ID_DEFAULT_P,
    ARGON2ID_DEFAULT_T,
    DEVICE_ROSTER_REL_KEY,
    LPB2_HEADER_LEN,
    LPB2_PLAIN_CHUNK_SIZE,
    LPB2_TAG_LEN,
    LPE2_ADMIN_SLOT_BYTES,
    LPE2_SIGNER_ADMIN,
    LPE2_SIGNER_DEVICE,
    S3_ROSTER_FORMAT_V3,
    S3_SNAPSHOT_MAX_PARTS,
    S3_SNAPSHOT_MAX_TOTAL_PLAIN_BYTES,
    S3_SNAPSHOT_META_MAX_ENVELOPE_BYTES,
    S3_SNAPSHOT_PART_MAX_ENVELOPE_BYTES,
    S3_SNAPSHOT_PART_MAX_PLAIN_BYTES,
    S3_SNAPSHOT_PART_SOFT_BUDGET_BYTES,
    VAULT_HEADER_REL_KEY,
    CommitCheckpoint,
    DeviceRetirementTicket,
    DeviceRoster,
    FrozenSlotHead,
    LPB2UploadPlan,
    RosterCheckpoint,
    RosterDeviceEntry,
    S3AmbiguousWriteError,
    S3CapabilityReport,
    S3ConditionalConflictError,
    S3Config,
    S3CryptoError,
    S3NotFoundError,
    S3ObjectKind,
    S3PreconditionFailedError,
    S3RecoveryProofKind,
    S3StorageError,
    S3TrustError,
    S3UploadedPart,
    SnapshotAuthorizedRef,
    SnapshotBaselineRebaseRequired,
    SnapshotCoveredCheckpoint,
    SnapshotLatestPointer,
    SnapshotMeta,
    SnapshotPartRef,
    SnapshotRequiredBlob,
    VaultHeader,
    compute_snapshot_required_blobs_digest,
    encode_strict_base64,
    roster_archive_rel_key,
    snapshot_latest_rel_key,
    snapshot_meta_rel_key,
    snapshot_part_rel_key,
)
from lifeprism.contexts.sync.domain.s3_ports import AppendOnlyObjectStorePort, SyncCryptoPort
from lifeprism.contexts.sync.domain.s3_trust import (
    VerifiedRoster,
    VerifiedSnapshotHeader,
    issue_device_cert,
    issue_handover_auth_v2,
    issue_retirement_ticket,
    publish_roster_update_safely,
    verify_and_authorize_active_envelope,
    verify_authenticated_roster,
    verify_checkpoint_dominance_step,
    verify_historical_commit_chain,
    verify_retirement_ticket,
    verify_snapshot_header,
    verify_snapshot_part,
)
from lifeprism.contexts.sync.domain.s3_wal import (
    S3_CONTROL_MAX_GET_BYTES,
    S3_DOWNLOAD_RANGE_STEP_BYTES,
    S3_MANIFEST_RECENT_COMMITS_WINDOW,
    S3_MULTIPART_CHUNKS_PER_PART,
    S3_SEGMENT_MAX_GET_BYTES,
    S3_SEGMENT_SOFT_BUDGET_BYTES,
    S3_SINGLE_PUT_BLOB_LIMIT_BYTES,
    BackupVerifyMode,
    DeviceManifestPayload,
    DeviceSegmentPayload,
    PreMergeBackupVerifierPort,
    PreMergeSafetyBackupReceipt,
    RuntimeSideEffectReconcilerPort,
    S3AcceptedCreationWire,
    S3BackupVerificationReport,
    S3BlobPartition,
    S3BlobTaskRecord,
    S3DeviceProfilePort,
    S3DivergenceRejoinReport,
    S3EngineBackendPort,
    S3FrozenSnapshotPartEntry,
    S3HandoverIntentRecord,
    S3HandoverMode,
    S3HandoverReport,
    S3KeyMaterial,
    S3KeyStorePort,
    S3OutboxWalRecord,
    S3PartitionBlobStorePort,
    S3PublishReport,
    S3PullReport,
    S3RequiredBlobDecl,
    S3SnapshotPublishIntentRecord,
    S3SnapshotPublishReport,
    S3SnapshotRestoreReport,
    S3SyncReport,
    S3SyncStateRecord,
    S3WalFileStagingPort,
    S3WalKind,
    S3WalSegmentEntry,
    SegmentSummaryRef,
    SnapshotPartPayload,
    compute_bucket_fingerprint,
    compute_lpb2_chunk_count,
    compute_registered_tables_hash,
    device_manifest_rel_key,
    device_segment_rel_key,
    expected_lpb2_ciphertext_size,
    make_counting_null_writer,
    parse_lpb2_header_bytes,
)
from lifeprism.shared import (
    ClockPort,
    ConflictError,
    DataIntegrityError,
    InstanceId,
    Sha256Hex,
    SyncRole,
    SyncRow,
    ValidationError,
    canonical_json_value,
    format_utc_us,
    new_uuid7,
    sha256_text,
)

S3_SCHEMA_VERSION = 2
_ADMIN_SLOT_HEX = LPE2_ADMIN_SLOT_BYTES.hex()
_MAX_INIT_404_RETRIES = 3
_MAX_WAL_PREPARE_RETRIES = 2
_CONTENT_RANGE_TOTAL_RE = re.compile(r"^bytes\s+(\d+)-(\d+)/(\d+)$")
_AuthAction = Literal["startup", "publish", "reconcile", "pull"]


def _slot_id_from_uuid() -> str:
    return new_uuid7().replace("-", "")[:32].lower()


def _parse_content_range_total(content_range: str | None) -> int | None:
    if not content_range:
        return None
    m = _CONTENT_RANGE_TOTAL_RE.fullmatch(content_range.strip())
    if m is None:
        return None
    return int(m.group(3))


def _build_multipart_layout(plain_size: int) -> dict[str, object]:
    """Build deterministic 2-chunk-aligned LPB2 multipart part layout."""
    chunk_count = compute_lpb2_chunk_count(plain_size)
    cipher_size = expected_lpb2_ciphertext_size(plain_size)
    chunks_per_part = S3_MULTIPART_CHUNKS_PER_PART
    parts: list[dict[str, int]] = []
    part_num = 1
    chunk_idx = 0
    while chunk_idx < chunk_count:
        end_chunk = min(chunk_idx + chunks_per_part, chunk_count)
        plain_start = chunk_idx * LPB2_PLAIN_CHUNK_SIZE
        plain_end = min(plain_size, end_chunk * LPB2_PLAIN_CHUNK_SIZE)
        plain_len = plain_end - plain_start
        num_chunks = end_chunk - chunk_idx
        part_cipher_len = (
            (LPB2_HEADER_LEN if part_num == 1 else 0) + plain_len + num_chunks * LPB2_TAG_LEN
        )
        parts.append(
            {
                "part_number": part_num,
                "plain_offset": plain_start,
                "plain_length": plain_len,
                "cipher_length": part_cipher_len,
                "chunk_start": chunk_idx,
                "chunk_count": num_chunks,
            }
        )
        chunk_idx = end_chunk
        part_num += 1
    return {
        "plain_size": plain_size,
        "cipher_size": cipher_size,
        "chunk_count": chunk_count,
        "chunks_per_part": chunks_per_part,
        "parts": parts,
    }


def _reconstruct_plan_from_header_b64(
    *,
    vault_id: str,
    rel_key: str,
    plain_sha256: Sha256Hex,
    header_b64: str,
) -> LPB2UploadPlan:
    header_bytes = base64.b64decode(header_b64.encode("ascii"))
    plain_chunk_size, plain_size, blob_salt, nonce_prefix = parse_lpb2_header_bytes(header_bytes)
    return LPB2UploadPlan(
        vault_id=vault_id,
        rel_key=rel_key,
        plain_sha256=plain_sha256,
        total_plain_size=plain_size,
        plain_chunk_size=plain_chunk_size,
        expected_ciphertext_size=expected_lpb2_ciphertext_size(plain_size),
        chunk_count=compute_lpb2_chunk_count(plain_size),
        blob_salt=blob_salt,
        nonce_prefix=nonce_prefix,
        header_bytes=header_bytes,
    )


def _require_vault_id(state: S3SyncStateRecord) -> str:
    if state.vault_id is None:
        raise DataIntegrityError("Missing vault_id in S3 state", code="S3_STATE_CORRUPT")
    return state.vault_id


def _require_bucket_fp(state: S3SyncStateRecord) -> Sha256Hex:
    if state.bucket_fingerprint is None:
        raise DataIntegrityError("Missing bucket_fingerprint in S3 state", code="S3_STATE_CORRUPT")
    return state.bucket_fingerprint


def _require_slot_id(state: S3SyncStateRecord) -> str:
    if state.local_slot_id is None:
        raise DataIntegrityError("Missing local_slot_id in S3 state", code="S3_STATE_CORRUPT")
    return state.local_slot_id


@dataclass(frozen=True, slots=True)
class _RetirementPrepPermit:
    """Internal non-exported permit allowing publish steps strictly inside prepare_*_retirement."""

    slot_id: str


def _zero_bytearray(buf: bytearray | None) -> None:
    if buf is None:
        return
    for i in range(len(buf)):
        buf[i] = 0


def _upgrade_entry_to_v3(entry: RosterDeviceEntry) -> RosterDeviceEntry:
    """Carry an existing Roster v2/v3 device entry into a valid Roster v3 entry preserving history."""
    if entry.entry_format == "v3":
        return entry
    if entry.status == "active":
        return RosterDeviceEntry(
            slot_id=entry.slot_id,
            instance_id=entry.instance_id,
            role=entry.role,
            device_pubkey_b64=entry.device_pubkey_b64,
            status="active",
            cert=entry.cert,
            entry_format="v3",
        )
    fh: FrozenSlotHead | None = None
    if entry.final_checkpoint is not None:
        fh = FrozenSlotHead(
            checkpoint=entry.final_checkpoint,
            last_manifest_generation=0,
            last_manifest_digest=None,
            device_name=None,
            proof_kind="legacy_v2",
            recovery_baseline_ref=None,
        )
    return RosterDeviceEntry(
        slot_id=entry.slot_id,
        instance_id=entry.instance_id,
        role=entry.role,
        device_pubkey_b64=entry.device_pubkey_b64,
        status=entry.status,
        cert=entry.cert,
        final_head=fh,
        final_snapshot_ref=None,
        legacy_v2_final_snapshot_digest=entry.final_snapshot_digest,
        entry_format="v3",
    )


class ObjectSyncEngine:
    """S3-compatible E2EE Object Storage Sync engine (Phases 3-4: WAL, snapshots, handover).

    Pure application orchestrator: zero sqlite3/os/pathlib/botocore/cryptography imports.
    Accepts ONLY AppendOnlyObjectStorePort (compile-time guarantee: zero delete_object calls).
    """

    def __init__(
        self,
        *,
        backend: S3EngineBackendPort,
        store: AppendOnlyObjectStorePort,
        crypto: SyncCryptoPort,
        coordinator: SyncChannelCoordinatorPort,
        key_store: S3KeyStorePort,
        staging: S3WalFileStagingPort,
        partition_blobs: S3PartitionBlobStorePort,
        reconciler: RuntimeSideEffectReconcilerPort,
        device_profile: S3DeviceProfilePort,
        clock: ClockPort,
        pre_merge_verifier: PreMergeBackupVerifierPort | None = None,
        pre_sync_hooks: Sequence[PreSyncHookPort] = (),
        segment_soft_budget_bytes: int = S3_SEGMENT_SOFT_BUDGET_BYTES,
        snapshot_part_soft_budget_bytes: int = S3_SNAPSHOT_PART_SOFT_BUDGET_BYTES,
        isolated_rebuild_executor: Callable[
            ..., tuple[S3SnapshotRestoreReport, RosterCheckpoint, str | None]
        ]
        | None = None,
    ) -> None:
        self._backend = backend
        self._store = store
        self._crypto = crypto
        self._coordinator = coordinator
        self._key_store = key_store
        self._staging = staging
        self._partition_blobs = partition_blobs
        self._reconciler = reconciler
        self._device_profile = device_profile
        self._clock = clock
        self._pre_merge_verifier = pre_merge_verifier
        self._pre_sync_hooks = tuple(pre_sync_hooks)
        self._segment_soft_budget_bytes = segment_soft_budget_bytes
        self._snapshot_part_soft_budget_bytes = snapshot_part_soft_budget_bytes
        self._isolated_rebuild_executor = isolated_rebuild_executor

    @property
    def registered_tables_hash(self) -> Sha256Hex:
        return compute_registered_tables_hash(self._backend.registered_tables)

    def _require_state(self) -> S3SyncStateRecord:
        st = self._backend.get_state()
        if st is None:
            raise ConflictError("S3 object storage is not configured", code="S3_NOT_CONFIGURED")
        return st

    def _load_keys_verified(self, state: S3SyncStateRecord) -> S3KeyMaterial:
        if state.key_ref is None:
            raise S3TrustError("Missing key_ref in local S3 state", code="KEY_MATERIAL_MISSING")
        mat = self._key_store.load(state.key_ref)
        if mat is None:
            raise S3TrustError(
                f"Key material for key_ref={state.key_ref!r} not found in keystore",
                code="KEY_MATERIAL_MISSING",
            )
        if state.vault_id is not None and mat.vault_id != state.vault_id:
            raise S3TrustError("Key material vault_id mismatch", code="KEY_MATERIAL_MISMATCH")
        return mat

    # -----------------------------------------------------------------------
    # Configuration & Capability Probe
    # -----------------------------------------------------------------------

    def configure_bucket(
        self,
        config: S3Config,
        *,
        local_role: SyncRole = "windows_primary",
    ) -> S3SyncStateRecord:
        return self._backend.configure_bucket(config, local_role=local_role)

    def probe_and_record_capabilities(
        self, config: S3Config
    ) -> tuple[S3CapabilityReport, S3SyncStateRecord]:
        """Probe remote conditional-write capabilities and bind result to current config_revision."""
        st = self._require_state()
        fp = compute_bucket_fingerprint(config)
        if st.bucket_fingerprint != fp:
            raise ConflictError(
                "Configured bucket_fingerprint does not match provided S3Config",
                code="S3_CONFIG_MISMATCH",
            )
        report = self._store.probe_capabilities()
        updated = self._backend.record_capability_probe(
            config_revision=st.config_revision,
            bucket_fingerprint=fp,
            report=report,
        )
        return report, updated

    # -----------------------------------------------------------------------
    # 6-State Atomic Vault Initialization & Crash Resume
    # -----------------------------------------------------------------------

    def init_vault(
        self,
        *,
        passphrase: str | None = None,
        rk_16b: bytes | None = None,
        local_slot_id: str | None = None,
        m_kib: int = ARGON2ID_DEFAULT_M_KIB,
        t: int = ARGON2ID_DEFAULT_T,
        p: int = ARGON2ID_DEFAULT_P,
    ) -> tuple[S3SyncStateRecord, str | None]:
        """Initialize a new encrypted vault or idempotently resume interrupted initialization.

        State machine:
          UNCONFIGURED -> VAULT_PREPARED -> VAULT_CREATED
                       -> ROSTER_PREPARED -> ROSTER_CREATED -> READY
        """
        with self._coordinator.s3_lease(f"s3-init:{self._backend.instance_id}"):
            st = self._require_state()
            if st.remote_halt_reason is not None:
                raise S3TrustError(
                    f"Cannot initialize or resume halted S3 state: {st.remote_halt_reason}",
                    code=st.remote_halt_reason,
                )
            if st.read_only_restore_only:
                raise S3TrustError(
                    "Connection is read-only or requires a successful storage probe",
                    code="S3_READ_ONLY_BUCKET",
                )
            if st.local_role != "windows_primary":
                raise S3TrustError(
                    "Only windows_primary may initialize a new vault",
                    code="PRIMARY_REQUIRED_FOR_INIT",
                )

            formatted_rk: str | None = None
            if st.init_state == "READY":
                return st, None

            transient_admin_seed: bytearray | None = None
            try:
                # Step 1: UNCONFIGURED -> VAULT_PREPARED
                if st.init_state == "UNCONFIGURED":
                    if rk_16b is None:
                        rk_16b, formatted_rk = self._crypto.generate_recovery_key()
                    else:
                        formatted_rk = self._crypto.format_recovery_key(rk_16b)
                    header, secrets = self._crypto.create_vault_header(
                        rk_16b=rk_16b,
                        passphrase=passphrase,
                        protocol_version=SYNC_PROTOCOL_VERSION,
                        schema_version=S3_SCHEMA_VERSION,
                        registered_tables_hash=self.registered_tables_hash,
                        m_kib=m_kib,
                        t=t,
                        p=p,
                    )
                    transient_admin_seed = bytearray(secrets.vault_admin_seed)
                    slot_id = local_slot_id or _slot_id_from_uuid()
                    dev_seed, dev_pub = self._crypto.generate_ed25519_keypair()
                    key_ref = f"vault:{header.vault_id}:slot:{slot_id}"
                    # Operational keys ONLY (NEVER persist admin_seed_32b!).
                    material = S3KeyMaterial(
                        vault_id=header.vault_id,
                        rdk_32b=secrets.rdk,
                        admin_pubkey_32b=secrets.vault_admin_pubkey,
                        local_slot_id=slot_id,
                        device_seed_32b=dev_seed,
                        device_pubkey_32b=dev_pub,
                    )
                    # Persist keys FIRST and immediately read-back verify before writing DB pointer.
                    self._key_store.save(key_ref, material)
                    verified_mat = self._key_store.load(key_ref)
                    if (
                        verified_mat is None
                        or verified_mat.admin_pubkey_32b != secrets.vault_admin_pubkey
                        or verified_mat.device_pubkey_32b != dev_pub
                        or verified_mat.rdk_32b != secrets.rdk
                    ):
                        raise S3TrustError(
                            "KeyStore read-back verification failed during vault preparation",
                            code="KEYSTORE_VERIFY_FAILED",
                        )
                    vault_rel_path = f"init/{header.vault_id}/vault.json"
                    frozen_vault_sha = self._staging.write_frozen_file(
                        vault_rel_path, header.to_canonical_bytes()
                    )
                    st = self._backend.save_vault_prepared(
                        vault_id=header.vault_id,
                        local_slot_id=slot_id,
                        local_role="windows_primary",
                        key_ref=key_ref,
                        frozen_init_vault_rel_path=vault_rel_path,
                        frozen_init_vault_sha256=frozen_vault_sha,
                    )

                vault_id = _require_vault_id(st)
                local_slot = _require_slot_id(st)
                keys = self._load_keys_verified(st)

                # Step 2: VAULT_PREPARED -> VAULT_CREATED (only AFTER remote write/readback verified!)
                if st.init_state == "VAULT_PREPARED":
                    if st.frozen_init_vault_rel_path is None or st.frozen_init_vault_sha256 is None:
                        raise S3TrustError(
                            "Missing frozen init vault pointers", code="INIT_STATE_CORRUPT"
                        )
                    frozen_vault = self._staging.read_frozen_file(st.frozen_init_vault_rel_path)
                    if (
                        frozen_vault is None
                        or self._crypto.sha256_hex(frozen_vault) != st.frozen_init_vault_sha256
                    ):
                        self._backend.set_remote_halt("INIT_FROZEN_FILE_CORRUPT")
                        raise S3TrustError(
                            "Frozen init vault.json is missing or corrupted",
                            code="INIT_FROZEN_FILE_CORRUPT",
                        )
                    self._put_init_object_idempotent(
                        rel_key=VAULT_HEADER_REL_KEY,
                        frozen_bytes=frozen_vault,
                        expected_sha256=st.frozen_init_vault_sha256,
                        conflict_halt_code="VAULT_ALREADY_EXISTS",
                        content_type="application/json",
                    )
                    st = self._backend.mark_vault_created(vault_id=vault_id)

                # Step 3: VAULT_CREATED -> ROSTER_PREPARED (re-verify remote vault.json first!)
                if st.init_state == "VAULT_CREATED":
                    self._verify_remote_vault_identity(st)
                    if keys.device_pubkey_32b is None:
                        raise S3TrustError(
                            "Missing device keys for genesis roster creation",
                            code="KEY_MATERIAL_MISSING",
                        )
                    if transient_admin_seed is None:
                        # Crash resume before ROSTER_PREPARED: transiently unwrap from frozen vault.json!
                        if rk_16b is None:
                            raise ValidationError(
                                "Resuming vault initialization before ROSTER_PREPARED requires rk_16b",
                                code="ADMIN_CREDENTIALS_REQUIRED",
                            )
                        if st.frozen_init_vault_rel_path is None:
                            raise S3TrustError(
                                "Missing frozen vault.json path during init resume",
                                code="INIT_STATE_CORRUPT",
                            )
                        fv_bytes = self._staging.read_frozen_file(st.frozen_init_vault_rel_path)
                        if (
                            fv_bytes is None
                            or st.frozen_init_vault_sha256 is None
                            or self._crypto.sha256_hex(fv_bytes) != st.frozen_init_vault_sha256
                        ):
                            self._backend.set_remote_halt("INIT_FROZEN_FILE_CORRUPT")
                            raise S3TrustError(
                                "Frozen init vault.json missing or corrupt on resume",
                                code="INIT_FROZEN_FILE_CORRUPT",
                            )
                        unwrapped_init = self._crypto.unwrap_vault_keys(
                            VaultHeader.from_bytes(fv_bytes),
                            rk_16b=rk_16b,
                            passphrase=passphrase,
                        )
                        if unwrapped_init.vault_admin_pubkey != keys.admin_pubkey_32b:
                            raise S3TrustError(
                                "Unwrapped admin key mismatches local keystore",
                                code="ADMIN_PUBKEY_MISMATCH",
                            )
                        transient_admin_seed = bytearray(unwrapped_init.vault_admin_seed)

                    admin_seed_bytes = bytes(transient_admin_seed)
                    cert = issue_device_cert(
                        vault_id=vault_id,
                        slot_id=local_slot,
                        instance_id=self._backend.instance_id,
                        device_pubkey_b64=encode_strict_base64(keys.device_pubkey_32b),
                        role="windows_primary",
                        issued_term=1,
                        admin_seed_32b=admin_seed_bytes,
                        crypto=self._crypto,
                    )
                    entry = RosterDeviceEntry(
                        slot_id=local_slot,
                        instance_id=self._backend.instance_id,
                        role="windows_primary",
                        device_pubkey_b64=cert.device_pubkey_b64,
                        status="active",
                        cert=cert,
                        entry_format="v3",
                    )
                    genesis_roster = DeviceRoster(
                        format=S3_ROSTER_FORMAT_V3,
                        vault_id=vault_id,
                        protocol_version=SYNC_PROTOCOL_VERSION,
                        schema_version=S3_SCHEMA_VERSION,
                        registered_tables_hash=self.registered_tables_hash,
                        roster_generation=1,
                        prev_roster_digest=None,
                        primary_term=1,
                        active_primary_slot_id=local_slot,
                        devices=(entry,),
                    )
                    roster_plain = genesis_roster.to_canonical_bytes()
                    roster_digest = self._crypto.sha256_hex(roster_plain)
                    roster_env = self._crypto.seal_lpe2(
                        roster_plain,
                        vault_id=vault_id,
                        rel_key=DEVICE_ROSTER_REL_KEY,
                        signer_kind=LPE2_SIGNER_ADMIN,
                        signer_slot_id_hex=_ADMIN_SLOT_HEX,
                        signing_seed_32b=admin_seed_bytes,
                        rdk=keys.rdk_32b,
                    )
                    roster_rel_path = f"init/{vault_id}/device_roster.lpe"
                    frozen_roster_sha = self._staging.write_frozen_file(roster_rel_path, roster_env)
                    st = self._backend.save_roster_prepared(
                        vault_id=vault_id,
                        frozen_init_roster_rel_path=roster_rel_path,
                        frozen_init_roster_sha256=frozen_roster_sha,
                        frozen_init_roster_digest=roster_digest,
                    )
            finally:
                _zero_bytearray(transient_admin_seed)

            # Step 4: ROSTER_PREPARED -> ROSTER_CREATED (re-verify remote vault.json first!)
            if st.init_state == "ROSTER_PREPARED":
                self._verify_remote_vault_identity(st)
                if (
                    st.frozen_init_roster_rel_path is None
                    or st.frozen_init_roster_sha256 is None
                    or st.frozen_init_roster_digest is None
                ):
                    raise S3TrustError(
                        "Missing frozen init roster pointers", code="INIT_STATE_CORRUPT"
                    )
                frozen_roster = self._staging.read_frozen_file(st.frozen_init_roster_rel_path)
                if (
                    frozen_roster is None
                    or self._crypto.sha256_hex(frozen_roster) != st.frozen_init_roster_sha256
                ):
                    self._backend.set_remote_halt("INIT_FROZEN_FILE_CORRUPT")
                    raise S3TrustError(
                        "Frozen init device_roster.lpe is missing or corrupted",
                        code="INIT_FROZEN_FILE_CORRUPT",
                    )
                roster_etag = self._put_init_object_idempotent(
                    rel_key=DEVICE_ROSTER_REL_KEY,
                    frozen_bytes=frozen_roster,
                    expected_sha256=st.frozen_init_roster_sha256,
                    conflict_halt_code="ROSTER_INIT_CONFLICT",
                    verify_roster_args=(vault_id, keys, st.frozen_init_roster_digest),
                )
                st = self._backend.mark_roster_created(vault_id=vault_id, roster_etag=roster_etag)

            # Step 5: ROSTER_CREATED -> READY (atomic tx, cleanup frozen files ONLY AFTER commit!)
            if st.init_state == "ROSTER_CREATED":
                remote_roster = self._store.get_object(
                    DEVICE_ROSTER_REL_KEY, max_bytes=S3_CONTROL_MAX_GET_BYTES
                )
                if remote_roster is None:
                    raise S3StorageError(
                        "Remote device_roster.lpe vanished before READY finalization",
                        code="ROSTER_MISSING",
                    )
                verified = verify_authenticated_roster(
                    None,
                    remote_roster.body,
                    expected_vault_id=vault_id,
                    expected_admin_pubkey_bytes=keys.admin_pubkey_32b,
                    expected_protocol_version=SYNC_PROTOCOL_VERSION,
                    expected_schema_version=S3_SCHEMA_VERSION,
                    expected_registered_tables_hash=self.registered_tables_hash,
                    rdk=keys.rdk_32b,
                    crypto=self._crypto,
                )
                if (
                    st.frozen_init_roster_digest is not None
                    and verified.roster_digest != st.frozen_init_roster_digest
                ):
                    self._backend.set_remote_halt("ROSTER_INIT_CONFLICT")
                    raise S3TrustError(
                        "Genesis roster digest mismatch during READY transition",
                        code="ROSTER_INIT_CONFLICT",
                    )
                st = self._backend.complete_init_ready_atomic(
                    vault_id=vault_id,
                    checkpoint=verified.checkpoint,
                    roster_etag=remote_roster.etag or st.frozen_init_roster_etag,
                    local_role="windows_primary",
                )
                self._device_profile.record_s3_device_name(
                    vault_id=vault_id,
                    instance_id=self._backend.instance_id,
                    device_name=self._device_profile.get_local_device_name(),
                    role="windows_primary",
                )
                self._coordinator.set_s3_enabled(True)
                self._staging.remove_wal_dir(f"init/{vault_id}")

            return st, formatted_rk

    def _verify_remote_vault_identity(self, st: S3SyncStateRecord) -> None:
        if st.frozen_init_vault_sha256 is None:
            raise S3TrustError("Missing frozen_init_vault_sha256", code="INIT_STATE_CORRUPT")
        remote = self._store.get_object(VAULT_HEADER_REL_KEY, max_bytes=S3_CONTROL_MAX_GET_BYTES)
        if remote is None:
            raise S3StorageError(
                "Remote vault.json not found when verifying vault identity",
                code="VAULT_NOT_FOUND",
            )
        if self._crypto.sha256_hex(remote.body) != st.frozen_init_vault_sha256:
            self._backend.set_remote_halt("VAULT_ALREADY_EXISTS")
            raise S3TrustError(
                "Remote vault.json does not match our prepared vault identity",
                code="VAULT_ALREADY_EXISTS",
            )

    def _put_init_object_idempotent(
        self,
        *,
        rel_key: str,
        frozen_bytes: bytes,
        expected_sha256: Sha256Hex,
        conflict_halt_code: str,
        content_type: str = "application/octet-stream",
        verify_roster_args: tuple[str, S3KeyMaterial, Sha256Hex] | None = None,
    ) -> str:
        """Conditional If-None-Match:* init PUT with bounded 409/412/Ambiguous -> 404 retry."""
        for attempt in range(_MAX_INIT_404_RETRIES):
            try:
                res = self._store.put_object(
                    rel_key,
                    frozen_bytes,
                    if_none_match="*",
                    content_type=content_type,
                )
                return res.etag
            except (S3PreconditionFailedError, S3ConditionalConflictError, S3AmbiguousWriteError):
                remote = self._store.get_object(rel_key, max_bytes=S3_CONTROL_MAX_GET_BYTES)
                if remote is None:
                    # 409/412/Ambiguous followed by 404: keep *_PREPARED and retry boundedly.
                    if attempt + 1 < _MAX_INIT_404_RETRIES:
                        continue
                    raise S3StorageError(
                        f"Conditional create of {rel_key} returned conflict/ambiguous then 404",
                        code="INIT_TRANSIENT_CONFLICT",
                    ) from None
                actual_sha = self._crypto.sha256_hex(remote.body)
                if actual_sha != expected_sha256:
                    self._backend.set_remote_halt(conflict_halt_code)
                    raise S3TrustError(
                        f"Competing remote object already exists at {rel_key}",
                        code=conflict_halt_code,
                    ) from None
                if verify_roster_args is not None:
                    vault_id, keys, expected_roster_digest = verify_roster_args
                    verified = verify_authenticated_roster(
                        None,
                        remote.body,
                        expected_vault_id=vault_id,
                        expected_admin_pubkey_bytes=keys.admin_pubkey_32b,
                        expected_protocol_version=SYNC_PROTOCOL_VERSION,
                        expected_schema_version=S3_SCHEMA_VERSION,
                        expected_registered_tables_hash=self.registered_tables_hash,
                        rdk=keys.rdk_32b,
                        crypto=self._crypto,
                    )
                    if verified.roster_digest != expected_roster_digest:
                        self._backend.set_remote_halt(conflict_halt_code)
                        raise S3TrustError(
                            "Remote genesis roster digest mismatched our prepared roster",
                            code=conflict_halt_code,
                        ) from None
                return remote.etag or ""
        raise S3StorageError(
            f"Exhausted init retries for {rel_key}", code="INIT_TRANSIENT_CONFLICT"
        )

    # -----------------------------------------------------------------------
    # Join Existing Vault / Read-Only Restore / Pre-Merge Safety Receipt
    # -----------------------------------------------------------------------

    def join_existing_vault(
        self,
        *,
        local_role: SyncRole,
        local_slot_id: str | None = None,
        device_seed_32b: bytes | None = None,
        rk_16b: bytes | None = None,
        passphrase: str | None = None,
        pre_unwrapped_rdk_32b: bytes | None = None,
        expected_admin_pubkey_32b: bytes | None = None,
        read_only_restore_only: bool = False,
        restore_mode: bool = False,
        pre_merge_receipt: PreMergeSafetyBackupReceipt | None = None,
    ) -> S3SyncStateRecord:
        """Join an existing S3 vault (normal client, authorized empty restore, or read-only restore)."""
        with self._coordinator.s3_lease(f"s3-join:{self._backend.instance_id}"):
            st = self._require_state()
            if st.init_state != "UNCONFIGURED":
                raise ConflictError(
                    "Local S3 state must be UNCONFIGURED before joining an existing vault",
                    code="INVALID_INIT_STATE",
                )
            cur_seq = self._backend.current_sync_seq()
            if restore_mode and cur_seq > 0:
                raise ValidationError(
                    "restore_mode=True is strictly limited to an empty database (current_sync_seq == 0)",
                    code="RESTORE_REQUIRES_EMPTY_DB",
                )
            if cur_seq > 0:
                if pre_merge_receipt is None or self._pre_merge_verifier is None:
                    raise ValidationError(
                        "Joining an existing vault with non-empty local data requires a verified "
                        "PreMergeSafetyBackupReceipt",
                        code="PRE_MERGE_SAFETY_BACKUP_REQUIRED",
                    )
                self._pre_merge_verifier.verify_receipt(
                    pre_merge_receipt,
                    expected_instance_id=self._backend.instance_id,
                    expected_sync_seq=cur_seq,
                )

            vault_obj = self._store.get_object(
                VAULT_HEADER_REL_KEY, max_bytes=S3_CONTROL_MAX_GET_BYTES
            )
            if vault_obj is None:
                raise S3NotFoundError("Remote vault.json not found", code="VAULT_NOT_FOUND")
            header = VaultHeader.from_bytes(vault_obj.body)
            if (
                header.protocol_version != SYNC_PROTOCOL_VERSION
                or header.schema_version != S3_SCHEMA_VERSION
                or header.registered_tables_hash != self.registered_tables_hash
            ):
                raise S3TrustError(
                    "Vault protocol_version, schema_version, or registered_tables_hash mismatch",
                    code="VAULT_VERSION_MISMATCH",
                )

            if rk_16b is not None:
                unwrapped = self._crypto.unwrap_vault_keys(
                    header, rk_16b=rk_16b, passphrase=passphrase
                )
                rdk = unwrapped.rdk
                admin_pub = unwrapped.vault_admin_pubkey
            elif pre_unwrapped_rdk_32b is not None and expected_admin_pubkey_32b is not None:
                rdk = pre_unwrapped_rdk_32b
                admin_pub = expected_admin_pubkey_32b
                if header.vault_admin_pubkey_bytes != admin_pub:
                    raise S3TrustError(
                        "Expected admin_pubkey mismatches vault.json admin_pubkey",
                        code="ADMIN_PUBKEY_MISMATCH",
                    )
            else:
                raise ValidationError(
                    "Provide either rk_16b or (pre_unwrapped_rdk_32b + expected_admin_pubkey_32b)",
                    code="MISSING_VAULT_CREDENTIALS",
                )

            roster_obj = self._store.get_object(
                DEVICE_ROSTER_REL_KEY, max_bytes=S3_CONTROL_MAX_GET_BYTES
            )
            if roster_obj is None:
                raise S3NotFoundError("Remote device_roster.lpe not found", code="ROSTER_NOT_FOUND")

            # Peek generation after opening via verify_authenticated_roster; fetch full genesis archive chain if gen > 1.
            head_verified = verify_authenticated_roster(
                None,
                roster_obj.body,
                expected_vault_id=header.vault_id,
                expected_admin_pubkey_bytes=admin_pub,
                expected_protocol_version=SYNC_PROTOCOL_VERSION,
                expected_schema_version=S3_SCHEMA_VERSION,
                expected_registered_tables_hash=self.registered_tables_hash,
                rdk=rdk,
                crypto=self._crypto,
            )
            if head_verified.roster.roster_generation > 1:
                archives: list[tuple[str, bytes]] = []
                for gen in range(1, head_verified.roster.roster_generation):
                    arc_key = roster_archive_rel_key(gen)
                    arc_obj = self._store.get_object(arc_key, max_bytes=S3_CONTROL_MAX_GET_BYTES)
                    if arc_obj is None:
                        raise S3TrustError(
                            f"Missing genesis roster archive {arc_key}",
                            code="ROSTER_CHAIN_BROKEN",
                        )
                    archives.append((arc_key, arc_obj.body))
                head_verified = verify_authenticated_roster(
                    None,
                    roster_obj.body,
                    expected_vault_id=header.vault_id,
                    expected_admin_pubkey_bytes=admin_pub,
                    expected_protocol_version=SYNC_PROTOCOL_VERSION,
                    expected_schema_version=S3_SCHEMA_VERSION,
                    expected_registered_tables_hash=self.registered_tables_hash,
                    rdk=rdk,
                    crypto=self._crypto,
                    intermediate_envelopes=archives,
                )

            effective_ro = bool(
                read_only_restore_only or st.read_only_restore_only or local_slot_id is None
            )
            dev_pub: bytes | None = None
            if local_slot_id is not None:
                entry = head_verified.roster.device_by_slot(local_slot_id)
                if entry is None:
                    raise S3TrustError(
                        f"Local slot {local_slot_id} is not present in verified device roster",
                        code="UNKNOWN_LOCAL_SLOT",
                    )
                if device_seed_32b is not None:
                    dev_pub = self._crypto.ed25519_pubkey_from_seed(device_seed_32b)
                if not effective_ro:
                    if (
                        entry.status != "active"
                        or entry.instance_id != self._backend.instance_id
                        or entry.role != local_role
                        or dev_pub is None
                        or encode_strict_base64(dev_pub) != entry.device_pubkey_b64
                    ):
                        raise S3TrustError(
                            "Local device slot credentials/role/status are not active in roster",
                            code="LOCAL_SLOT_UNAUTHORIZED",
                        )
                    if local_role == "windows_primary" and (
                        head_verified.roster.active_primary_slot_id != local_slot_id
                        or entry.cert.issued_term != head_verified.roster.primary_term
                    ):
                        raise S3TrustError(
                            "Local slot is not the active windows_primary for current term",
                            code="LOCAL_SLOT_UNAUTHORIZED",
                        )

            key_ref = (
                f"vault:{header.vault_id}:slot:{local_slot_id}"
                if local_slot_id is not None
                else f"vault:{header.vault_id}:readonly"
            )
            material = S3KeyMaterial(
                vault_id=header.vault_id,
                rdk_32b=rdk,
                admin_pubkey_32b=admin_pub,
                local_slot_id=local_slot_id,
                device_seed_32b=device_seed_32b,
                device_pubkey_32b=dev_pub,
            )
            self._key_store.save(key_ref, material)
            if self._key_store.load(key_ref) is None:
                raise S3TrustError(
                    "KeyStore read-back failed on join", code="KEYSTORE_VERIFY_FAILED"
                )

            updated = self._backend.complete_join_ready_atomic(
                vault_id=header.vault_id,
                local_slot_id=local_slot_id,
                local_role=local_role,
                primary_term=head_verified.roster.primary_term,
                key_ref=key_ref,
                read_only_restore_only=effective_ro,
                checkpoint=head_verified.checkpoint,
                roster_etag=roster_obj.etag,
                restore_mode=restore_mode,
            )
            if not effective_ro:
                self._coordinator.set_s3_enabled(True)
            return updated

    # -----------------------------------------------------------------------
    # Roster Sync, Authorization Gate & Self-Manifest Check
    # -----------------------------------------------------------------------

    def _sync_latest_roster(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
    ) -> tuple[VerifiedRoster, str | None]:
        vault_id = _require_vault_id(state)
        bucket_fp = _require_bucket_fp(state)
        _ = bucket_fp
        cp_pair = self._backend.get_roster_checkpoint(vault_id)
        prev_cp = cp_pair[0] if cp_pair is not None else None
        prev_etag = cp_pair[1] if cp_pair is not None else None

        res = self._store.get_object(
            DEVICE_ROSTER_REL_KEY,
            if_none_match=prev_etag,
            max_bytes=S3_CONTROL_MAX_GET_BYTES,
        )
        if res is None:
            self._backend.set_remote_halt("ROSTER_DISAPPEARED")
            raise S3TrustError("Remote device_roster.lpe disappeared", code="ROSTER_DISAPPEARED")
        if res.not_modified:
            if prev_cp is not None:
                return (
                    VerifiedRoster(
                        roster=prev_cp.verified_roster,
                        roster_digest=prev_cp.roster_digest,
                        checkpoint=prev_cp,
                        unchanged=True,
                    ),
                    prev_etag,
                )
            # Unconditional fallback if cache missing.
            res = self._store.get_object(DEVICE_ROSTER_REL_KEY, max_bytes=S3_CONTROL_MAX_GET_BYTES)
            if res is None:
                self._backend.set_remote_halt("ROSTER_DISAPPEARED")
                raise S3TrustError(
                    "Remote device_roster.lpe disappeared", code="ROSTER_DISAPPEARED"
                )

        try:
            # First authenticate target envelope individually to discover target generation.
            peek = verify_authenticated_roster(
                None,
                res.body,
                expected_vault_id=vault_id,
                expected_admin_pubkey_bytes=keys.admin_pubkey_32b,
                expected_protocol_version=SYNC_PROTOCOL_VERSION,
                expected_schema_version=S3_SCHEMA_VERSION,
                expected_registered_tables_hash=self.registered_tables_hash,
                rdk=keys.rdk_32b,
                crypto=self._crypto,
            )
            intermediates: list[tuple[str, bytes]] = []
            if (
                prev_cp is not None
                and peek.roster.roster_generation > prev_cp.roster_generation + 1
            ):
                for gen in range(prev_cp.roster_generation + 1, peek.roster.roster_generation):
                    arc_key = roster_archive_rel_key(gen)
                    arc_obj = self._store.get_object(arc_key, max_bytes=S3_CONTROL_MAX_GET_BYTES)
                    if arc_obj is None:
                        raise S3TrustError(
                            f"Missing intermediate roster archive {arc_key}",
                            code="ROSTER_CHAIN_BROKEN",
                        )
                    intermediates.append((arc_key, arc_obj.body))
            verified = verify_authenticated_roster(
                prev_cp,
                res.body,
                expected_vault_id=vault_id,
                expected_admin_pubkey_bytes=keys.admin_pubkey_32b,
                expected_protocol_version=SYNC_PROTOCOL_VERSION,
                expected_schema_version=S3_SCHEMA_VERSION,
                expected_registered_tables_hash=self.registered_tables_hash,
                rdk=keys.rdk_32b,
                crypto=self._crypto,
                intermediate_envelopes=intermediates,
            )
        except S3TrustError as exc:
            self._backend.set_remote_halt(exc.code)
            raise

        new_etag = res.etag or prev_etag
        self._backend.save_roster_checkpoint(
            vault_id=vault_id,
            bucket_fingerprint=bucket_fp,
            checkpoint=verified.checkpoint,
            roster_etag=new_etag,
        )
        return verified, new_etag

    def _is_entry_active_authorized_local(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        verified_roster: VerifiedRoster,
    ) -> tuple[bool, RosterDeviceEntry | None]:
        if state.local_slot_id is None:
            return False, None
        entry = verified_roster.roster.device_by_slot(state.local_slot_id)
        if entry is None:
            return False, None
        if keys.device_pubkey_32b is None:
            return False, entry
        if (
            entry.status != "active"
            or entry.instance_id != self._backend.instance_id
            or entry.role != state.local_role
            or entry.device_pubkey_b64 != encode_strict_base64(keys.device_pubkey_32b)
        ):
            return False, entry
        if state.local_role == "windows_primary" and (
            verified_roster.roster.active_primary_slot_id != state.local_slot_id
            or verified_roster.roster.primary_term != state.primary_term
            or entry.cert.issued_term != state.primary_term
        ):
            return False, entry
        return True, entry

    def _is_wal_covered_by_final_checkpoint(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        verified_roster: VerifiedRoster,
        entry: RosterDeviceEntry,
        wal: S3OutboxWalRecord,
    ) -> bool:
        fc = entry.effective_final_checkpoint
        if (
            wal.wal_kind != "data"
            or fc is None
            or fc.is_genesis
            or fc.last_commit_id is None
            or fc.last_commit_digest is None
            or wal.target_commit_id is None
            or wal.target_commit_digest is None
        ):
            return False
        if wal.through_seq_inclusive > fc.through_seq:
            return False
        if (
            wal.through_seq_inclusive == fc.through_seq
            and wal.target_commit_id == fc.last_commit_id
            and wal.target_commit_digest == fc.last_commit_digest
        ):
            # Verify the segment exists and validates cryptographically under historical chain.
            seg_key = device_segment_rel_key(entry.slot_id, fc.last_commit_id)
            env = self._store.get_object(seg_key, max_bytes=S3_SEGMENT_MAX_GET_BYTES)
            if env is None:
                return False
            stop_cp = (
                CommitCheckpoint(
                    through_seq=wal.from_seq_exclusive,
                    last_commit_id=wal.prev_commit_id,
                    last_commit_digest=wal.prev_commit_digest,
                )
                if wal.prev_commit_id is not None and wal.prev_commit_digest is not None
                else None
            )
            # Walk back from fc to stop_cp (may span multiple WAL segments).
            envelopes: list[tuple[str, bytes]] = []
            cur_id: str | None = fc.last_commit_id
            stop_id = stop_cp.last_commit_id if stop_cp is not None else None
            while cur_id is not None and cur_id != stop_id:
                k = device_segment_rel_key(entry.slot_id, cur_id)
                got = self._store.get_object(k, max_bytes=S3_SEGMENT_MAX_GET_BYTES)
                if got is None:
                    return False
                envelopes.append((k, got.body))
                # Peek prev_commit_id safely via open_lpe2.
                _, plain = self._crypto.open_lpe2(
                    got.body,
                    vault_id=verified_roster.roster.vault_id,
                    rel_key=k,
                    expected_signer_kind=LPE2_SIGNER_DEVICE,
                    expected_signer_slot_id_hex=entry.slot_id,
                    signer_pubkey_32b=entry.cert.device_pubkey_bytes,
                    rdk=keys.rdk_32b,
                )
                seg_payload = DeviceSegmentPayload.from_bytes(plain)
                cur_id = seg_payload.prev_commit_id
            try:
                verify_historical_commit_chain(
                    verified_roster,
                    slot_id=entry.slot_id,
                    commit_envelopes_newest_to_oldest=envelopes,
                    stop_at_checkpoint=stop_cp,
                    rdk=keys.rdk_32b,
                    crypto=self._crypto,
                )
                return True
            except S3TrustError:
                return False

        # Strictly older than final_checkpoint: walk backwards from fc until reaching wal.target_commit_id.
        envelopes_to_target: list[tuple[str, bytes]] = []
        cur_id = fc.last_commit_id
        found_target = False
        while cur_id is not None:
            if cur_id == wal.target_commit_id:
                found_target = True
                break
            k = device_segment_rel_key(entry.slot_id, cur_id)
            got = self._store.get_object(k, max_bytes=S3_SEGMENT_MAX_GET_BYTES)
            if got is None:
                return False
            envelopes_to_target.append((k, got.body))
            _, plain = self._crypto.open_lpe2(
                got.body,
                vault_id=verified_roster.roster.vault_id,
                rel_key=k,
                expected_signer_kind=LPE2_SIGNER_DEVICE,
                expected_signer_slot_id_hex=entry.slot_id,
                signer_pubkey_32b=entry.cert.device_pubkey_bytes,
                rdk=keys.rdk_32b,
            )
            seg_payload = DeviceSegmentPayload.from_bytes(plain)
            if seg_payload.through_seq <= wal.through_seq_inclusive:
                break
            cur_id = seg_payload.prev_commit_id
        if not found_target:
            return False
        target_cp = CommitCheckpoint(
            through_seq=wal.through_seq_inclusive,
            last_commit_id=wal.target_commit_id,
            last_commit_digest=wal.target_commit_digest,
        )
        try:
            verify_historical_commit_chain(
                verified_roster,
                slot_id=entry.slot_id,
                commit_envelopes_newest_to_oldest=envelopes_to_target,
                stop_at_checkpoint=target_cp,
                rdk=keys.rdk_32b,
                crypto=self._crypto,
            )
            return True
        except S3TrustError:
            return False

    def _adjudicate_wal_for_inactive_slot(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        verified_roster: VerifiedRoster,
        entry: RosterDeviceEntry | None,
        wal: S3OutboxWalRecord,
        *,
        remote_etag_hint: str | None = None,
    ) -> None:
        """Read-only cutoff adjudication when a retired/revoked slot holds an unconfirmed WAL."""
        if (
            entry is not None
            and entry.effective_final_checkpoint is not None
            and not entry.effective_final_checkpoint.is_genesis
            and self._is_wal_covered_by_final_checkpoint(state, keys, verified_roster, entry, wal)
        ):
            etag = remote_etag_hint or state.local_manifest_etag or '"retired-converged"'
            self._backend.confirm_wal_atomic(
                wal=wal,
                remote_etag=etag,
                halt_reason_after="LOCAL_SLOT_REVOKED_OR_RETIRED",
            )
            self._staging.remove_wal_dir(wal.wal_id)
            raise S3TrustError(
                "Local slot was retired/revoked; covered data WAL converged read-only and writing halted",
                code="LOCAL_SLOT_REVOKED_OR_RETIRED",
            )

        self._backend.set_remote_halt("LOCAL_SLOT_REVOKED_OR_RETIRED", halt_wal_id=wal.wal_id)
        raise S3TrustError(
            "Local slot was retired/revoked and unconfirmed WAL is outside final_checkpoint; halted",
            code="LOCAL_SLOT_REVOKED_OR_RETIRED",
        )

    def _refresh_and_authorize_local_slot(
        self,
        action: _AuthAction,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
    ) -> tuple[VerifiedRoster, S3OutboxWalRecord | None]:
        """Unified pre-flight roster verification, halt gate, slot routing & self-manifest check."""
        vault_id = _require_vault_id(state)
        if state.init_state != "READY":
            raise ConflictError(
                f"Vault is not READY (init_state={state.init_state})",
                code="VAULT_NOT_READY",
            )

        active_wal = (
            self._backend.get_active_wal(vault_id, state.local_slot_id)
            if state.local_slot_id is not None
            else None
        )

        # Step 0 (v4 P0-01): hard halt gate on ALL publish / reconcile entry points.
        if action in ("publish", "reconcile"):
            if state.remote_halt_reason is not None:
                raise S3TrustError(
                    f"S3 writing is halted: {state.remote_halt_reason}",
                    code=state.remote_halt_reason,
                )
            if active_wal is not None and active_wal.state == "HALTED":
                self._backend.set_remote_halt("REMOTE_ROLLBACK_OR_CLONE_DETECTED")
                raise S3TrustError(
                    "Refusing to automatically retry HALTED WAL; manual recovery required",
                    code="REMOTE_ROLLBACK_OR_CLONE_DETECTED",
                )

        # Step 1: Verify latest remote roster first.
        verified_roster, _ = self._sync_latest_roster(state, keys)

        # Step 2A: Read-only restore client without a bound local slot.
        if state.local_slot_id is None:
            if action in ("publish", "reconcile"):
                raise S3TrustError(
                    "Read-only restore client without local slot cannot publish",
                    code="S3_READ_ONLY_RESTORE_ONLY",
                )
            return verified_roster, None

        # Step 2B: Bound slot is NO LONGER active -> forbid remote writes, route WAL to cutoff adjudication.
        is_active_auth, entry = self._is_entry_active_authorized_local(state, keys, verified_roster)
        if not is_active_auth:
            if active_wal is not None and active_wal.state != "HALTED":
                self._adjudicate_wal_for_inactive_slot(
                    state, keys, verified_roster, entry, active_wal
                )
            if action in ("publish", "reconcile"):
                self._backend.set_remote_halt("LOCAL_SLOT_REVOKED_OR_RETIRED")
                raise S3TrustError(
                    "Local device slot is not active/authorized in current roster",
                    code="LOCAL_SLOT_REVOKED_OR_RETIRED",
                )
            return verified_roster, active_wal

        # Step 2C: Active authorized local slot.
        if action in ("publish", "reconcile") and state.read_only_restore_only:
            raise S3TrustError(
                "S3 bucket is in read-only restore mode; publishing is forbidden",
                code="S3_READ_ONLY_RESTORE_ONLY",
            )

        # When NO active WAL exists, run self-manifest genesis/consistency check (v3 P0-01!).
        if active_wal is None:
            manifest_key = device_manifest_rel_key(state.local_slot_id)
            if state.local_manifest_generation == 0:
                # Genesis state: remote manifest MUST NOT exist (404 is the legal genesis state).
                remote_m = self._store.get_object(manifest_key, max_bytes=S3_CONTROL_MAX_GET_BYTES)
                if remote_m is not None:
                    self._backend.set_remote_halt("REMOTE_ROLLBACK_OR_CLONE_DETECTED")
                    raise S3TrustError(
                        "Remote manifest unexpectedly exists while local_manifest_generation == 0",
                        code="REMOTE_ROLLBACK_OR_CLONE_DETECTED",
                    )
            else:
                remote_m = self._store.get_object(
                    manifest_key,
                    if_none_match=state.local_manifest_etag,
                    max_bytes=S3_CONTROL_MAX_GET_BYTES,
                )
                if remote_m is None:
                    self._backend.set_remote_halt("REMOTE_ROLLBACK_OR_CLONE_DETECTED")
                    raise S3TrustError(
                        "Local slot's remote manifest disappeared (rollback detected)",
                        code="REMOTE_ROLLBACK_OR_CLONE_DETECTED",
                    )
                if not remote_m.not_modified:
                    try:
                        auth_env = verify_and_authorize_active_envelope(
                            remote_m.body,
                            rel_key=manifest_key,
                            object_kind=S3ObjectKind.DEVICE_MANIFEST,
                            verified_roster=verified_roster,
                            rdk=keys.rdk_32b,
                            crypto=self._crypto,
                        )
                        payload = DeviceManifestPayload.from_bytes(auth_env.plaintext)
                    except (S3TrustError, S3CryptoError):
                        self._backend.set_remote_halt("REMOTE_ROLLBACK_OR_CLONE_DETECTED")
                        raise S3TrustError(
                            "Local slot's remote manifest failed authentication",
                            code="REMOTE_ROLLBACK_OR_CLONE_DETECTED",
                        ) from None
                    remote_bytes_sha = self._crypto.sha256_hex(remote_m.body)
                    if (
                        payload.manifest_generation != state.local_manifest_generation
                        or payload.through_seq != state.local_last_pushed_seq
                        or payload.last_commit_id != state.local_last_commit_id
                        or payload.last_commit_digest != state.local_last_commit_digest
                        or remote_bytes_sha != state.local_manifest_bytes_sha256
                    ):
                        self._backend.set_remote_halt("REMOTE_ROLLBACK_OR_CLONE_DETECTED")
                        raise S3TrustError(
                            "Remote manifest for local slot diverged from local checkpoint (clone/rollback)",
                            code="REMOTE_ROLLBACK_OR_CLONE_DETECTED",
                        )

        return verified_roster, active_wal

    def _confirm_after_authorization_recheck(
        self,
        *,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        wal: S3OutboxWalRecord,
        remote_etag: str,
    ) -> S3SyncStateRecord:
        """Unified post-PUT / Branch-1 / Branch-2 confirmation gate (v2 P0-01)."""
        # Re-fetch roster via conditional GET; transient network error leaves WAL unconfirmed for retry!
        verified_roster, _ = self._sync_latest_roster(state, keys)
        is_active_auth, entry = self._is_entry_active_authorized_local(state, keys, verified_roster)
        if not is_active_auth:
            self._adjudicate_wal_for_inactive_slot(
                state,
                keys,
                verified_roster,
                entry,
                wal,
                remote_etag_hint=remote_etag,
            )
        updated = self._backend.confirm_wal_atomic(wal=wal, remote_etag=remote_etag)
        self._staging.remove_wal_dir(wal.wal_id)
        return updated

    def _ensure_publish_allowed(
        self,
        state: S3SyncStateRecord,
        *,
        prep_permit: _RetirementPrepPermit | None = None,
    ) -> None:
        """Unified publish barrier blocking writes during restore or handover/retirement freeze."""
        if self._backend.get_bootstrap_state() == "restoring":
            raise ConflictError(
                "Publishing is blocked while bootstrap restore is in progress",
                code="PUBLISH_BLOCKED_DURING_RESTORE",
            )
        rs = self._backend.get_restore_state()
        if rs is not None and rs.phase != "idle":
            raise ConflictError(
                f"Publishing is blocked while s3_restore_state.phase={rs.phase!r}",
                code="PUBLISH_BLOCKED_DURING_RESTORE",
            )
        if state.handover_freeze_state == "none":
            return
        if (
            prep_permit is not None
            and state.handover_freeze_state == "preparing_retirement"
            and state.local_slot_id == prep_permit.slot_id
        ):
            return
        raise ConflictError(
            f"Publishing is blocked while handover_freeze_state={state.handover_freeze_state!r}",
            code="PUBLISH_BLOCKED_BY_HANDOVER_FREEZE",
        )

    # -----------------------------------------------------------------------
    # Publish Pipeline, Zero-Write-Lock WAL Freeze & 3-Branch Self-Reconcile
    # -----------------------------------------------------------------------

    def publish_local_changes(self) -> S3PublishReport:
        """Publish local business changes and/or device rename via frozen-ciphertext WAL."""
        with self._coordinator.s3_lease(f"s3-publish:{self._backend.instance_id}"):
            return self._publish_local_changes_leased()

    def _publish_local_changes_leased(
        self,
        *,
        _prep_permit: _RetirementPrepPermit | None = None,
    ) -> S3PublishReport:
        # Run pre-sync hooks BEFORE snapshot freeze so external edits enter SQLite first.
        for hook in self._pre_sync_hooks:
            hook.before_sync_read()

        st = self._require_state()
        self._ensure_publish_allowed(st, prep_permit=_prep_permit)
        keys = self._load_keys_verified(st)
        verified_roster, active_wal = self._refresh_and_authorize_local_slot("publish", st, keys)
        vault_id = _require_vault_id(st)
        _require_slot_id(st)
        _require_bucket_fp(st)

        # Step 1: Reconcile any existing unconfirmed WAL before creating a new one.
        reconciled_existing = False
        if active_wal is not None:
            reconciled_report = self._self_reconcile_wal(st, keys, verified_roster, active_wal)
            reconciled_existing = True
            # Reload fresh state to see if more changes or a concurrent rename occurred while uploading!
            st = self._require_state()
            vault_id = _require_vault_id(st)
            verified_roster, _ = self._refresh_and_authorize_local_slot("publish", st, keys)
            if (
                self._backend.current_sync_seq() <= st.local_last_pushed_seq
                and self._device_profile.get_local_device_name() == st.local_device_name_synced
            ):
                return reconciled_report

        # Clean up any orphan wal_staging pins left by an earlier crashed freeze.
        self._backend.cleanup_orphan_wal_staging_pins(vault_id)

        # Step 2: Prepare new WAL (zero write lock during snapshot/encryption!).
        wal = self._prepare_wal_zero_write_lock(st, keys)
        if wal is None:
            return S3PublishReport(
                published=reconciled_existing,
                manifest_generation=st.local_manifest_generation,
                through_seq=st.local_last_pushed_seq,
                reconciled_existing_wal=reconciled_existing,
            )

        # Step 3: Strict 3-phase conditional upload (Blobs -> Segments -> Pre-PUT Check -> Manifest).
        return self._execute_wal_upload_and_confirm(
            st, keys, verified_roster, wal, reconciled=reconciled_existing
        )

    def _prepare_wal_zero_write_lock(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
    ) -> S3OutboxWalRecord | None:
        vault_id = _require_vault_id(state)
        local_slot_id = _require_slot_id(state)
        bucket_fp = _require_bucket_fp(state)
        _ = (local_slot_id, bucket_fp)
        if keys.device_seed_32b is None:
            raise S3TrustError("Missing device signing seed", code="KEY_MATERIAL_MISSING")

        # Load recent commits from prior remote/local manifest if available (up to 32 entries).
        prior_recent = self._load_local_recent_commits(state, keys)

        for _attempt in range(_MAX_WAL_PREPARE_RETRIES):
            current_name = self._device_profile.get_local_device_name()
            snap = self._backend.capture_publish_snapshot(
                vault_id=vault_id,
                since_seq=state.local_last_pushed_seq,
                publish_role=state.local_role,
                segment_soft_budget_bytes=self._segment_soft_budget_bytes,
            )
            has_data = snap.upper_seq > state.local_last_pushed_seq
            has_rename = state.local_device_name_synced != current_name
            if not has_data and not has_rename:
                return None

            wal_id = new_uuid7()
            wal_kind: S3WalKind = "data" if has_data else "metadata_only"

            try:
                # Acquire wal_staging upload pins BEFORE slow encryption so _retire() cannot unlink snapshots!
                if has_data and snap.all_required_blobs:
                    self._backend.acquire_wal_staging_pins(
                        vault_id=vault_id,
                        wal_id=wal_id,
                        blobs=snap.all_required_blobs,
                    )
                    missing_source = False
                    for b in snap.all_required_blobs:
                        if self._partition_blobs.has_verified_in_partition(
                            b.partition, b.sha256, expected_size=b.size_bytes
                        ):
                            continue
                        # Check if already verified remotely before aborting freeze.
                        cached_up = self._backend.get_uploaded_blob(
                            vault_id=vault_id,
                            bucket_fingerprint=bucket_fp,
                            partition=b.partition,
                            plain_sha256=b.sha256,
                        )
                        if cached_up is None:
                            missing_source = True
                            break
                    if missing_source:
                        self._backend.release_wal_staging_pins(vault_id=vault_id, wal_id=wal_id)
                        if _attempt + 1 < _MAX_WAL_PREPARE_RETRIES:
                            continue
                        raise ValidationError(
                            "Required local immutable blob source vanished before WAL freeze",
                            code="LOCAL_BLOB_MISSING",
                        )

                # Freeze segments & manifest to `.s3-wal/<wal_id>/` holding ZERO DB lock!
                wal_segments: list[S3WalSegmentEntry] = []
                new_summaries: list[SegmentSummaryRef] = []
                chain_prev_id = state.local_last_commit_id
                chain_prev_digest = state.local_last_commit_digest

                if has_data:
                    slices = snap.slices
                    # Pure role-filtering empty-range safeguard: still emit 1 positive-width empty segment.
                    if not slices:
                        from lifeprism.contexts.sync.domain.models import (
                            SyncChangesBatch,
                            SyncChangesPage,
                        )
                        from lifeprism.contexts.sync.domain.s3_wal import PublishSegmentSlice

                        empty_batch = SyncChangesBatch(
                            from_instance_id=self._backend.instance_id,
                            max_seq=snap.upper_seq,
                            tables={},
                        )
                        slices = (
                            PublishSegmentSlice(
                                from_seq_exclusive=state.local_last_pushed_seq,
                                through_seq=snap.upper_seq,
                                page=SyncChangesPage(
                                    batch=empty_batch,
                                    upper_seq=snap.upper_seq,
                                    current_seq=snap.upper_seq,
                                    has_more=False,
                                ),
                                accepted_creations=(),
                                required_blobs=(),
                            ),
                        )

                    for idx, sl in enumerate(slices):
                        seg_commit_id = new_uuid7()
                        seg_rel_key = device_segment_rel_key(local_slot_id, seg_commit_id)
                        seg_payload = DeviceSegmentPayload(
                            vault_id=vault_id,
                            slot_id=local_slot_id,
                            instance_id=self._backend.instance_id,
                            primary_term=(
                                state.primary_term
                                if state.local_role == "windows_primary"
                                else None
                            ),
                            protocol_version=SYNC_PROTOCOL_VERSION,
                            schema_version=S3_SCHEMA_VERSION,
                            registered_tables_hash=self.registered_tables_hash,
                            commit_id=seg_commit_id,
                            prev_commit_id=chain_prev_id,
                            prev_commit_digest=chain_prev_digest,
                            from_seq_exclusive=sl.from_seq_exclusive,
                            through_seq=sl.through_seq,
                            tables=sl.page.batch.tables,
                            creation_proofs=sl.page.batch.creation_proofs,
                            dependency_hints=sl.page.batch.dependency_hints,
                            accepted_mobile_type_creations=(
                                sl.accepted_creations
                                if state.local_role == "windows_primary"
                                else ()
                            ),
                            required_blobs=sl.required_blobs,
                        )
                        seg_plain = seg_payload.to_canonical_bytes()
                        seg_commit_digest = self._crypto.sha256_hex(seg_plain)
                        seg_env = self._crypto.seal_lpe2(
                            seg_plain,
                            vault_id=vault_id,
                            rel_key=seg_rel_key,
                            signer_kind=LPE2_SIGNER_DEVICE,
                            signer_slot_id_hex=local_slot_id,
                            signing_seed_32b=keys.device_seed_32b,
                            rdk=keys.rdk_32b,
                        )
                        frozen_seg_path = f"{wal_id}/seg-{idx:04d}-{seg_commit_id}.lpe"
                        seg_bytes_sha = self._staging.write_frozen_file(frozen_seg_path, seg_env)
                        wal_segments.append(
                            S3WalSegmentEntry(
                                commit_id=seg_commit_id,
                                rel_key=seg_rel_key,
                                frozen_seg_rel_path=frozen_seg_path,
                                seg_bytes_sha256=seg_bytes_sha,
                                ciphertext_size=len(seg_env),
                                plain_sha256=seg_commit_digest,
                                plain_size=len(seg_plain),
                                commit_digest=seg_commit_digest,
                                from_seq_exclusive=sl.from_seq_exclusive,
                                through_seq=sl.through_seq,
                                prev_commit_id=chain_prev_id,
                                prev_commit_digest=chain_prev_digest,
                            )
                        )
                        new_summaries.append(
                            SegmentSummaryRef(
                                commit_id=seg_commit_id,
                                rel_key=seg_rel_key,
                                commit_digest=seg_commit_digest,
                                ciphertext_sha256=seg_bytes_sha,
                                ciphertext_size=len(seg_env),
                                plain_sha256=seg_commit_digest,
                                plain_size=len(seg_plain),
                                from_seq_exclusive=sl.from_seq_exclusive,
                                through_seq=sl.through_seq,
                                prev_commit_id=chain_prev_id,
                                prev_commit_digest=chain_prev_digest,
                            )
                        )
                        chain_prev_id = seg_commit_id
                        chain_prev_digest = seg_commit_digest

                target_through_seq = snap.upper_seq if has_data else state.local_last_pushed_seq
                target_commit_id = chain_prev_id if has_data else state.local_last_commit_id
                target_commit_digest = (
                    chain_prev_digest if has_data else state.local_last_commit_digest
                )
                combined_recent = tuple(
                    (list(prior_recent) + new_summaries)[-S3_MANIFEST_RECENT_COMMITS_WINDOW:]
                )
                target_manifest_gen = state.local_manifest_generation + 1
                manifest_key = device_manifest_rel_key(local_slot_id)
                manifest_payload = DeviceManifestPayload(
                    vault_id=vault_id,
                    slot_id=local_slot_id,
                    instance_id=self._backend.instance_id,
                    primary_term=(
                        state.primary_term if state.local_role == "windows_primary" else None
                    ),
                    protocol_version=SYNC_PROTOCOL_VERSION,
                    schema_version=S3_SCHEMA_VERSION,
                    registered_tables_hash=self.registered_tables_hash,
                    manifest_generation=target_manifest_gen,
                    device_name=current_name,
                    through_seq=target_through_seq,
                    last_commit_id=target_commit_id,
                    last_commit_digest=target_commit_digest,
                    recent_commits=combined_recent,
                )
                manifest_env = self._crypto.seal_lpe2(
                    manifest_payload.to_canonical_bytes(),
                    vault_id=vault_id,
                    rel_key=manifest_key,
                    signer_kind=LPE2_SIGNER_DEVICE,
                    signer_slot_id_hex=local_slot_id,
                    signing_seed_32b=keys.device_seed_32b,
                    rdk=keys.rdk_32b,
                )
                frozen_manifest_path = f"{wal_id}/manifest.lpe"
                frozen_manifest_sha = self._staging.write_frozen_file(
                    frozen_manifest_path, manifest_env
                )

                blinded_map: dict[Sha256Hex, str] = {}
                for b in snap.all_required_blobs:
                    if b.sha256 not in blinded_map:
                        blinded_map[b.sha256] = self._crypto.compute_blinded_blob_rel_key(
                            vault_id=vault_id, plain_sha256=b.sha256, rdk=keys.rdk_32b
                        )

                now_ts = format_utc_us(self._clock.now_utc())
                wal_draft = S3OutboxWalRecord(
                    wal_id=wal_id,
                    vault_id=vault_id,
                    bucket_fingerprint=bucket_fp,
                    slot_id=local_slot_id,
                    primary_term=state.primary_term,
                    wal_kind=wal_kind,
                    is_initial_manifest=(state.local_manifest_generation == 0),
                    expected_manifest_etag=state.local_manifest_etag,
                    expected_manifest_bytes_sha256=state.local_manifest_bytes_sha256,
                    expected_manifest_generation=state.local_manifest_generation,
                    target_manifest_generation=target_manifest_gen,
                    prev_commit_id=state.local_last_commit_id,
                    prev_commit_digest=state.local_last_commit_digest,
                    target_commit_id=target_commit_id,
                    target_commit_digest=target_commit_digest,
                    from_seq_exclusive=state.local_last_pushed_seq,
                    through_seq_inclusive=target_through_seq,
                    frozen_device_name=current_name,
                    frozen_manifest_rel_path=frozen_manifest_path,
                    frozen_manifest_bytes_sha256=frozen_manifest_sha,
                    segments=tuple(wal_segments),
                    required_blobs=snap.all_required_blobs if has_data else (),
                    state="PREPARED",
                    created_at=now_ts,
                    updated_at=now_ts,
                )

                return self._backend.register_prepared_wal_atomic(
                    wal=wal_draft,
                    blinded_keys_by_sha=blinded_map,
                    expected_pushed_seq=state.local_last_pushed_seq,
                    expected_manifest_generation=state.local_manifest_generation,
                    expected_manifest_etag=state.local_manifest_etag,
                )
            except BaseException:
                self._backend.release_wal_staging_pins(vault_id=vault_id, wal_id=wal_id)
                self._staging.remove_wal_dir(wal_id)
                raise

        return None

    def _load_local_recent_commits(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
    ) -> tuple[SegmentSummaryRef, ...]:
        if (
            state.local_manifest_generation == 0
            or state.local_slot_id is None
            or state.vault_id is None
        ):
            return ()
        manifest_key = device_manifest_rel_key(state.local_slot_id)
        remote = self._store.get_object(manifest_key, max_bytes=S3_CONTROL_MAX_GET_BYTES)
        if remote is None or keys.device_pubkey_32b is None:
            return ()
        _, plain = self._crypto.open_lpe2(
            remote.body,
            vault_id=state.vault_id,
            rel_key=manifest_key,
            expected_signer_kind=LPE2_SIGNER_DEVICE,
            expected_signer_slot_id_hex=state.local_slot_id,
            signer_pubkey_32b=keys.device_pubkey_32b,
            rdk=keys.rdk_32b,
        )
        return DeviceManifestPayload.from_bytes(plain).recent_commits

    def _execute_wal_upload_and_confirm(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        verified_roster: VerifiedRoster,
        wal: S3OutboxWalRecord,
        *,
        reconciled: bool,
    ) -> S3PublishReport:
        # Phase A: UPLOADING_BLOBS (all required blobs MUST upload & verify before segments!)
        blobs_uploaded = 0
        if wal.required_blobs:
            self._backend.update_wal_state(wal.wal_id, "UPLOADING_BLOBS")
            for b in wal.required_blobs:
                uploaded = self._upload_required_blob(state, keys, b)
                if uploaded:
                    blobs_uploaded += 1

        # Phase B: UPLOADING_SEGMENTS (If-None-Match:* + 412 exact frozen byte & digest verification)
        segments_uploaded = 0
        if wal.segments:
            self._backend.update_wal_state(wal.wal_id, "UPLOADING_SEGMENTS")
            for seg in wal.segments:
                frozen_seg = self._staging.read_frozen_file(seg.frozen_seg_rel_path)
                if (
                    frozen_seg is None
                    or self._crypto.sha256_hex(frozen_seg) != seg.seg_bytes_sha256
                ):
                    self._backend.set_remote_halt(
                        "REMOTE_ROLLBACK_OR_CLONE_DETECTED", halt_wal_id=wal.wal_id
                    )
                    raise S3TrustError(
                        f"Frozen WAL segment {seg.commit_id} missing or corrupted",
                        code="REMOTE_ROLLBACK_OR_CLONE_DETECTED",
                    )
                try:
                    self._store.put_object(seg.rel_key, frozen_seg, if_none_match="*")
                    segments_uploaded += 1
                except (S3PreconditionFailedError, S3ConditionalConflictError):
                    existing = self._store.get_object(
                        seg.rel_key, max_bytes=S3_SEGMENT_MAX_GET_BYTES
                    )
                    if existing is None:
                        raise S3StorageError(
                            f"Segment {seg.rel_key} returned 412 then 404",
                            code="SEGMENT_CONFLICT_VANISHED",
                        ) from None
                    auth = verify_and_authorize_active_envelope(
                        existing.body,
                        rel_key=seg.rel_key,
                        object_kind=S3ObjectKind.DEVICE_SEGMENT,
                        verified_roster=verified_roster,
                        rdk=keys.rdk_32b,
                        crypto=self._crypto,
                    )
                    existing_payload = DeviceSegmentPayload.from_bytes(auth.plaintext)
                    existing_digest = self._crypto.sha256_hex(existing_payload.to_canonical_bytes())
                    if (
                        self._crypto.sha256_hex(existing.body) != seg.seg_bytes_sha256
                        or existing_digest != seg.commit_digest
                    ):
                        self._backend.set_remote_halt(
                            "REMOTE_ROLLBACK_OR_CLONE_DETECTED", halt_wal_id=wal.wal_id
                        )
                        raise S3TrustError(
                            f"Conflicting remote segment at {seg.rel_key}",
                            code="REMOTE_ROLLBACK_OR_CLONE_DETECTED",
                        ) from None

        # Phase C: COMMITTING_MANIFEST (pre-PUT roster check + conditional PutObject)
        self._backend.update_wal_state(wal.wal_id, "COMMITTING_MANIFEST")
        frozen_manifest = self._staging.read_frozen_file(wal.frozen_manifest_rel_path)
        if (
            frozen_manifest is None
            or self._crypto.sha256_hex(frozen_manifest) != wal.frozen_manifest_bytes_sha256
        ):
            self._backend.set_remote_halt(
                "REMOTE_ROLLBACK_OR_CLONE_DETECTED", halt_wal_id=wal.wal_id
            )
            raise S3TrustError(
                "Frozen WAL manifest.lpe missing or corrupted",
                code="REMOTE_ROLLBACK_OR_CLONE_DETECTED",
            )

        # Pre-PUT lightweight conditional roster re-check.
        fresh_roster, _ = self._sync_latest_roster(state, keys)
        is_active_auth, entry = self._is_entry_active_authorized_local(state, keys, fresh_roster)
        if not is_active_auth:
            self._adjudicate_wal_for_inactive_slot(state, keys, fresh_roster, entry, wal)

        manifest_key = device_manifest_rel_key(wal.slot_id)
        try:
            if wal.is_initial_manifest:
                put_res = self._store.put_object(manifest_key, frozen_manifest, if_none_match="*")
            else:
                if wal.expected_manifest_etag is None:
                    raise DataIntegrityError(
                        "Non-initial WAL missing expected_manifest_etag", code="WAL_STATE_CORRUPT"
                    )
                put_res = self._store.put_object(
                    manifest_key, frozen_manifest, if_match=wal.expected_manifest_etag
                )
        except (S3PreconditionFailedError, S3ConditionalConflictError, S3AmbiguousWriteError):
            return self._self_reconcile_wal(state, keys, fresh_roster, wal)

        updated_state = self._confirm_after_authorization_recheck(
            state=state,
            keys=keys,
            wal=wal,
            remote_etag=put_res.etag,
        )
        return S3PublishReport(
            published=True,
            wal_id=wal.wal_id,
            wal_kind=wal.wal_kind,
            segments_uploaded=segments_uploaded,
            blobs_uploaded=blobs_uploaded,
            manifest_generation=updated_state.local_manifest_generation,
            through_seq=updated_state.local_last_pushed_seq,
            reconciled_existing_wal=reconciled,
        )

    def _self_reconcile_wal(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        verified_roster: VerifiedRoster,
        wal: S3OutboxWalRecord,
    ) -> S3PublishReport:
        """Exact 3-branch Self-Reconcile adjudication for an unconfirmed WAL."""
        manifest_key = device_manifest_rel_key(wal.slot_id)
        remote = self._store.get_object(manifest_key, max_bytes=S3_CONTROL_MAX_GET_BYTES)

        # Branch 1: Remote exists AND matches exact target generation, chain head & frozen manifest bytes SHA-256!
        if remote is not None:
            remote_bytes_sha = self._crypto.sha256_hex(remote.body)
            try:
                auth_env = verify_and_authorize_active_envelope(
                    remote.body,
                    rel_key=manifest_key,
                    object_kind=S3ObjectKind.DEVICE_MANIFEST,
                    verified_roster=verified_roster,
                    rdk=keys.rdk_32b,
                    crypto=self._crypto,
                )
                payload = DeviceManifestPayload.from_bytes(auth_env.plaintext)
            except (S3TrustError, S3CryptoError):
                self._backend.set_remote_halt(
                    "REMOTE_ROLLBACK_OR_CLONE_DETECTED", halt_wal_id=wal.wal_id
                )
                raise S3TrustError(
                    "Remote manifest failed authentication during Self-Reconcile",
                    code="REMOTE_ROLLBACK_OR_CLONE_DETECTED",
                ) from None

            if (
                payload.manifest_generation == wal.target_manifest_generation
                and payload.through_seq == wal.through_seq_inclusive
                and payload.last_commit_id == wal.target_commit_id
                and payload.last_commit_digest == wal.target_commit_digest
                and remote_bytes_sha == wal.frozen_manifest_bytes_sha256
            ):
                updated = self._confirm_after_authorization_recheck(
                    state=state,
                    keys=keys,
                    wal=wal,
                    remote_etag=remote.etag or "",
                )
                return S3PublishReport(
                    published=True,
                    wal_id=wal.wal_id,
                    wal_kind=wal.wal_kind,
                    manifest_generation=updated.local_manifest_generation,
                    through_seq=updated.local_last_pushed_seq,
                    reconciled_existing_wal=True,
                )

            # Branch 2 (non-initial): Remote still sits at exact predecessor -> resume with original frozen bytes!
            if (
                not wal.is_initial_manifest
                and remote.etag == wal.expected_manifest_etag
                and payload.manifest_generation == wal.expected_manifest_generation
                and payload.through_seq == wal.from_seq_exclusive
                and payload.last_commit_id == wal.prev_commit_id
                and payload.last_commit_digest == wal.prev_commit_digest
                and remote_bytes_sha == wal.expected_manifest_bytes_sha256
            ):
                self._verify_wal_frozen_files_intact_or_halt(wal)
                return self._execute_wal_upload_and_confirm(
                    state, keys, verified_roster, wal, reconciled=True
                )

            # Branch 3: Clone advance, same-generation fork, rollback, or byte mismatch -> HALT!
            self._backend.set_remote_halt(
                "REMOTE_ROLLBACK_OR_CLONE_DETECTED", halt_wal_id=wal.wal_id
            )
            raise S3TrustError(
                "Remote manifest diverged from WAL predecessor/target (clone/fork/rollback detected)",
                code="REMOTE_ROLLBACK_OR_CLONE_DETECTED",
            )

        # Remote is 404: Branch 2 ONLY if wal.is_initial_manifest == True, else Branch 3 HALT!
        if wal.is_initial_manifest:
            self._verify_wal_frozen_files_intact_or_halt(wal)
            return self._execute_wal_upload_and_confirm(
                state, keys, verified_roster, wal, reconciled=True
            )

        self._backend.set_remote_halt("REMOTE_ROLLBACK_OR_CLONE_DETECTED", halt_wal_id=wal.wal_id)
        raise S3TrustError(
            "Expected predecessor remote manifest vanished (rollback detected)",
            code="REMOTE_ROLLBACK_OR_CLONE_DETECTED",
        )

    def _verify_wal_frozen_files_intact_or_halt(self, wal: S3OutboxWalRecord) -> None:
        if not self._staging.verify_frozen_file(
            wal.frozen_manifest_rel_path, wal.frozen_manifest_bytes_sha256
        ):
            self._backend.set_remote_halt(
                "REMOTE_ROLLBACK_OR_CLONE_DETECTED", halt_wal_id=wal.wal_id
            )
            raise S3TrustError(
                "Frozen WAL manifest file missing or corrupted on resume",
                code="REMOTE_ROLLBACK_OR_CLONE_DETECTED",
            )
        for seg in wal.segments:
            if not self._staging.verify_frozen_file(seg.frozen_seg_rel_path, seg.seg_bytes_sha256):
                self._backend.set_remote_halt(
                    "REMOTE_ROLLBACK_OR_CLONE_DETECTED", halt_wal_id=wal.wal_id
                )
                raise S3TrustError(
                    f"Frozen WAL segment {seg.commit_id} missing or corrupted on resume",
                    code="REMOTE_ROLLBACK_OR_CLONE_DETECTED",
                )

    # -----------------------------------------------------------------------
    # Consumer Pull (Active & Retired/Revoked Slots) + Pure-Rename Propagation
    # -----------------------------------------------------------------------

    def pull_remote_changes(
        self,
        *,
        restore_mode: bool = False,
        download_blobs: bool = True,
    ) -> S3PullReport:
        with self._coordinator.s3_lease(f"s3-pull:{self._backend.instance_id}"):
            return self._pull_remote_changes_leased(
                restore_mode=restore_mode, download_blobs=download_blobs
            )

    def _pull_remote_changes_leased(
        self,
        *,
        restore_mode: bool,
        download_blobs: bool,
    ) -> S3PullReport:
        st = self._require_state()
        keys = self._load_keys_verified(st)
        verified_roster, _ = self._refresh_and_authorize_local_slot("pull", st, keys)
        _require_vault_id(st)
        _require_bucket_fp(st)

        segments_applied = 0
        rows_mutated = 0
        pure_renames = 0

        for entry in verified_roster.roster.devices:
            if st.local_slot_id is not None and entry.slot_id == st.local_slot_id:
                continue
            if entry.status == "active":
                applied, mutated, renamed = self._consume_active_slot(
                    st, keys, verified_roster, entry, restore_mode=restore_mode
                )
                segments_applied += applied
                rows_mutated += mutated
                pure_renames += renamed
            else:
                applied, mutated = self._consume_inactive_slot(
                    st, keys, verified_roster, entry, restore_mode=restore_mode
                )
                segments_applied += applied
                rows_mutated += mutated

        blobs_downloaded = 0
        blobs_installed = 0
        blobs_deferred = 0
        if download_blobs:
            blobs_downloaded, blobs_installed, blobs_deferred = self._process_download_tasks(
                st, keys
            )

        return S3PullReport(
            roster_generation=verified_roster.roster.roster_generation,
            segments_applied=segments_applied,
            rows_mutated=rows_mutated,
            blobs_downloaded=blobs_downloaded,
            blobs_installed=blobs_installed,
            blobs_deferred=blobs_deferred,
            pure_renames_observed=pure_renames,
        )

    def _consume_active_slot(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        verified_roster: VerifiedRoster,
        entry: RosterDeviceEntry,
        *,
        restore_mode: bool,
    ) -> tuple[int, int, int]:
        vault_id = _require_vault_id(state)
        _require_bucket_fp(state)
        cursor = self._backend.get_device_cursor(vault_id, entry.slot_id)
        manifest_key = device_manifest_rel_key(entry.slot_id)
        if_none_match = cursor.observed_manifest_etag if cursor is not None else None

        res = self._store.get_object(
            manifest_key,
            if_none_match=if_none_match,
            max_bytes=S3_CONTROL_MAX_GET_BYTES,
        )
        if res is None:
            if cursor is not None and cursor.observed_manifest_generation > 0:
                self._backend.set_remote_halt("REMOTE_MANIFEST_DISAPPEARED")
                raise S3TrustError(
                    f"Previously observed manifest for slot {entry.slot_id} disappeared (404)",
                    code="REMOTE_MANIFEST_DISAPPEARED",
                )
            return 0, 0, 0

        manifest: DeviceManifestPayload | None = None
        pure_renamed = 0
        verified_new_segments_asc: list[tuple[DeviceSegmentPayload, Sha256Hex]] | None = None

        if res.not_modified:
            cached_ok = False
            if (
                cursor is not None
                and cursor.cached_manifest_json is not None
                and cursor.observed_manifest_digest is not None
            ):
                try:
                    cand = DeviceManifestPayload.from_bytes(
                        cursor.cached_manifest_json.encode("utf-8")
                    )
                    if (
                        self._crypto.sha256_hex(cand.to_canonical_bytes())
                        == cursor.observed_manifest_digest
                    ):
                        manifest = cand
                        cached_ok = True
                except (S3TrustError, ValidationError, ValueError):
                    cached_ok = False
            if not cached_ok:
                # 304 without intact cached manifest -> unconditional GET fallback!
                res = self._store.get_object(manifest_key, max_bytes=S3_CONTROL_MAX_GET_BYTES)
                if res is None:
                    self._backend.set_remote_halt("REMOTE_MANIFEST_DISAPPEARED")
                    raise S3TrustError(
                        f"Manifest for slot {entry.slot_id} disappeared after 304 fallback",
                        code="REMOTE_MANIFEST_DISAPPEARED",
                    )

        if not res.not_modified:
            auth = verify_and_authorize_active_envelope(
                res.body,
                rel_key=manifest_key,
                object_kind=S3ObjectKind.DEVICE_MANIFEST,
                verified_roster=verified_roster,
                rdk=keys.rdk_32b,
                crypto=self._crypto,
            )
            manifest = DeviceManifestPayload.from_bytes(auth.plaintext)
            self._validate_manifest_bindings(vault_id, entry, verified_roster, manifest)
            new_digest = self._crypto.sha256_hex(manifest.to_canonical_bytes())

            obs_gen = cursor.observed_manifest_generation if cursor is not None else 0
            obs_digest = cursor.observed_manifest_digest if cursor is not None else None
            obs_seq = cursor.observed_through_seq if cursor is not None else 0
            obs_cid = cursor.observed_commit_id if cursor is not None else None
            obs_cdig = cursor.observed_commit_digest if cursor is not None else None

            # Rule 0 (FIRST): universal sequence non-regression!
            if manifest.through_seq < obs_seq:
                self._backend.set_remote_halt("REMOTE_MANIFEST_ROLLBACK")
                raise S3TrustError(
                    f"Slot {entry.slot_id} through_seq regressed {obs_seq} -> {manifest.through_seq}",
                    code="REMOTE_MANIFEST_ROLLBACK",
                )
            if manifest.manifest_generation < obs_gen:
                self._backend.set_remote_halt("REMOTE_MANIFEST_ROLLBACK")
                raise S3TrustError(
                    f"Slot {entry.slot_id} manifest generation regressed {obs_gen} -> {manifest.manifest_generation}",
                    code="REMOTE_MANIFEST_ROLLBACK",
                )
            if manifest.manifest_generation == obs_gen:
                if (
                    new_digest != obs_digest
                    or manifest.through_seq != obs_seq
                    or manifest.last_commit_id != obs_cid
                    or manifest.last_commit_digest != obs_cdig
                ):
                    self._backend.set_remote_halt("REMOTE_MANIFEST_FORK")
                    raise S3TrustError(
                        f"Slot {entry.slot_id} same-generation manifest fork at gen={obs_gen}",
                        code="REMOTE_MANIFEST_FORK",
                    )
                canonical_text = manifest.to_canonical_bytes().decode("utf-8")
                new_etag = res.etag or ""
                if (
                    cursor is None
                    or cursor.observed_head_kind != "manifest"
                    or cursor.cached_manifest_json != canonical_text
                    or cursor.observed_manifest_etag != new_etag
                ):
                    cursor = self._backend.save_observed_manifest(
                        vault_id=vault_id,
                        slot_id=entry.slot_id,
                        instance_id=entry.instance_id,
                        manifest_etag=new_etag,
                        manifest_generation=manifest.manifest_generation,
                        manifest_digest=new_digest,
                        through_seq=manifest.through_seq,
                        last_commit_id=manifest.last_commit_id,
                        last_commit_digest=manifest.last_commit_digest,
                        cached_manifest_json=canonical_text,
                        device_name=manifest.device_name,
                    )
            else:
                if manifest.through_seq == obs_seq:
                    # Pure rename / metadata-only advance (v4 P1-01): verify chain head equality,
                    # then atomically update observed_* + cache + device name WITHOUT pulling segments!
                    if (
                        manifest.last_commit_id != obs_cid
                        or manifest.last_commit_digest != obs_cdig
                    ):
                        self._backend.set_remote_halt("REMOTE_MANIFEST_FORK")
                        raise S3TrustError(
                            f"Slot {entry.slot_id} manifest fork at same through_seq={obs_seq}",
                            code="REMOTE_MANIFEST_FORK",
                        )
                    cursor = self._backend.save_observed_manifest(
                        vault_id=vault_id,
                        slot_id=entry.slot_id,
                        instance_id=entry.instance_id,
                        manifest_etag=res.etag or "",
                        manifest_generation=manifest.manifest_generation,
                        manifest_digest=new_digest,
                        through_seq=manifest.through_seq,
                        last_commit_id=manifest.last_commit_id,
                        last_commit_digest=manifest.last_commit_digest,
                        cached_manifest_json=manifest.to_canonical_bytes().decode("utf-8"),
                        device_name=manifest.device_name,
                    )
                    self._device_profile.record_s3_device_name(
                        vault_id=vault_id,
                        instance_id=entry.instance_id,
                        device_name=manifest.device_name,
                        role=entry.role,
                    )
                    pure_renamed = 1
                else:
                    # Advancing through_seq: PROVE ancestry back to previously observed head BEFORE updating cache!
                    verified_new_segments_asc = self._fetch_and_verify_active_chain(
                        state=state,
                        keys=keys,
                        verified_roster=verified_roster,
                        entry=entry,
                        manifest=manifest,
                        stop_seq=obs_seq,
                        stop_commit_id=obs_cid,
                        stop_commit_digest=obs_cdig,
                    )
                    cursor = self._backend.save_observed_manifest(
                        vault_id=vault_id,
                        slot_id=entry.slot_id,
                        instance_id=entry.instance_id,
                        manifest_etag=res.etag or "",
                        manifest_generation=manifest.manifest_generation,
                        manifest_digest=new_digest,
                        through_seq=manifest.through_seq,
                        last_commit_id=manifest.last_commit_id,
                        last_commit_digest=manifest.last_commit_digest,
                        cached_manifest_json=manifest.to_canonical_bytes().decode("utf-8"),
                        device_name=manifest.device_name,
                    )
                    self._device_profile.record_s3_device_name(
                        vault_id=vault_id,
                        instance_id=entry.instance_id,
                        device_name=manifest.device_name,
                        role=entry.role,
                    )

        # Now apply any unapplied segments from cursor.applied_* up to manifest.through_seq.
        if manifest is None:
            raise DataIntegrityError(
                "Expected verified manifest after GET/304", code="INVALID_MANIFEST"
            )
        applied_seq = cursor.applied_through_seq if cursor is not None else 0
        applied_cid = cursor.applied_commit_id if cursor is not None else None
        applied_cdig = cursor.applied_commit_digest if cursor is not None else None
        if manifest.through_seq <= applied_seq:
            return 0, 0, pure_renamed

        if (
            verified_new_segments_asc is not None
            and verified_new_segments_asc
            and verified_new_segments_asc[0][0].from_seq_exclusive == applied_seq
            and verified_new_segments_asc[0][0].prev_commit_id == applied_cid
        ):
            to_apply = verified_new_segments_asc
        else:
            to_apply = self._fetch_and_verify_active_chain(
                state=state,
                keys=keys,
                verified_roster=verified_roster,
                entry=entry,
                manifest=manifest,
                stop_seq=applied_seq,
                stop_commit_id=applied_cid,
                stop_commit_digest=applied_cdig,
            )

        segs_count, mutated_total = self._apply_verified_segments_forward(
            state=state,
            keys=keys,
            entry=entry,
            segments_asc=to_apply,
            restore_mode=restore_mode,
        )
        return segs_count, mutated_total, pure_renamed

    def _consume_inactive_slot(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        verified_roster: VerifiedRoster,
        entry: RosterDeviceEntry,
        *,
        restore_mode: bool,
    ) -> tuple[int, int]:
        vault_id = _require_vault_id(state)
        _require_bucket_fp(state)
        cursor = self._backend.get_device_cursor(vault_id, entry.slot_id)
        obs_seq = cursor.observed_through_seq if cursor is not None else 0
        obs_cid = cursor.observed_commit_id if cursor is not None else None
        obs_cdig = cursor.observed_commit_digest if cursor is not None else None
        app_seq = cursor.applied_through_seq if cursor is not None else 0
        app_cid = cursor.applied_commit_id if cursor is not None else None
        app_cdig = cursor.applied_commit_digest if cursor is not None else None

        fc = entry.effective_final_checkpoint
        fh = entry.final_head
        fh_gen = fh.last_manifest_generation if fh is not None else None
        fh_dig = fh.last_manifest_digest if fh is not None else None
        fh_name = fh.device_name if fh is not None else None

        if fc is None:
            if obs_seq > 0 or app_seq > 0:
                self._backend.set_remote_halt("HISTORICAL_CHECKPOINT_CONFLICT")
                raise S3TrustError(
                    f"Revoked slot {entry.slot_id} has final_checkpoint=None but local cursor > 0",
                    code="HISTORICAL_CHECKPOINT_CONFLICT",
                )
            return 0, 0

        # Rule 0: universal sequence non-regression.
        if app_seq > fc.through_seq or obs_seq > fc.through_seq:
            self._backend.set_remote_halt("HISTORICAL_CHECKPOINT_EXCEEDED")
            raise S3TrustError(
                f"Local cursor exceeds frozen final_checkpoint for retired/revoked slot {entry.slot_id}",
                code="HISTORICAL_CHECKPOINT_EXCEEDED",
            )
        # Rule 1: universal equal-height non-fork.
        if app_seq == fc.through_seq and (
            app_cid != fc.last_commit_id or app_cdig != fc.last_commit_digest
        ):
            self._backend.set_remote_halt("HISTORICAL_CHECKPOINT_FORK")
            raise S3TrustError(
                f"Equal-height commit fork at final_checkpoint for slot {entry.slot_id}",
                code="HISTORICAL_CHECKPOINT_FORK",
            )
        if obs_seq == fc.through_seq and (
            obs_cid != fc.last_commit_id or obs_cdig != fc.last_commit_digest
        ):
            self._backend.set_remote_halt("HISTORICAL_CHECKPOINT_FORK")
            raise S3TrustError(
                f"Observed cursor forks from final_checkpoint for slot {entry.slot_id}",
                code="HISTORICAL_CHECKPOINT_FORK",
            )
        # Rule 2: manifest generation monotonicity when both sides carry genuine manifest evidence.
        if cursor is not None and fh_gen is not None and fh_gen >= 1:
            local_mgen = (
                cursor.observed_manifest_generation
                if cursor.observed_head_kind in ("manifest", "snapshot")
                else (cursor.frozen_manifest_generation or 0)
            )
            local_mdig = (
                cursor.observed_manifest_digest
                if cursor.observed_head_kind in ("manifest", "snapshot")
                else cursor.frozen_manifest_digest
            )
            if local_mgen >= 1:
                if fh_gen < local_mgen:
                    self._backend.set_remote_halt("HISTORICAL_CHECKPOINT_FORK")
                    raise S3TrustError(
                        f"Frozen final_head manifest_generation {fh_gen} regressed below observed {local_mgen}",
                        code="HISTORICAL_CHECKPOINT_FORK",
                    )
                if fh_gen == local_mgen and (fh_dig != local_mdig or fc.through_seq != obs_seq):
                    self._backend.set_remote_halt("HISTORICAL_CHECKPOINT_FORK")
                    raise S3TrustError(
                        f"Frozen final_head manifest fork at gen={local_mgen} for slot {entry.slot_id}",
                        code="HISTORICAL_CHECKPOINT_FORK",
                    )

        if fc.is_genesis or app_seq == fc.through_seq:
            if cursor is None or cursor.observed_head_kind != "final_checkpoint":
                self._backend.save_observed_final_checkpoint(
                    vault_id=vault_id,
                    slot_id=entry.slot_id,
                    instance_id=entry.instance_id,
                    through_seq=fc.through_seq,
                    last_commit_id=fc.last_commit_id,
                    last_commit_digest=fc.last_commit_digest,
                    frozen_manifest_generation=fh_gen,
                    frozen_manifest_digest=fh_dig,
                    device_name=fh_name,
                )
            if fh_name is not None:
                self._device_profile.record_s3_device_name(
                    vault_id=vault_id,
                    instance_id=entry.instance_id,
                    device_name=fh_name,
                    role=entry.role,
                )
            return 0, 0

        # Resolve optional authorized snapshot baseline for SnapshotProof fallback (T02).
        baseline_ref: SnapshotAuthorizedRef | None = (
            fh.recovery_baseline_ref
            if fh is not None and fh.recovery_baseline_ref is not None
            else entry.final_snapshot_ref
        )

        # Fetch historical envelopes backwards from fc.last_commit_id down to applied_commit_id.
        # Stops IMMEDIATELY at app_cid without reading app_cid's own segment (SnapshotProof stop rule!).
        envelopes_desc: list[tuple[str, bytes]] = []
        cur_id: str | None = fc.last_commit_id
        saw_observed = obs_seq == app_seq
        chain_broken_reason: str | None = None
        while cur_id is not None and cur_id != app_cid:
            rel_key = device_segment_rel_key(entry.slot_id, cur_id)
            got = self._store.get_object(rel_key, max_bytes=S3_SEGMENT_MAX_GET_BYTES)
            if got is None:
                chain_broken_reason = (
                    f"Missing historical segment {rel_key} for slot {entry.slot_id}"
                )
                break
            try:
                _, plain = self._crypto.open_lpe2(
                    got.body,
                    vault_id=vault_id,
                    rel_key=rel_key,
                    expected_signer_kind=LPE2_SIGNER_DEVICE,
                    expected_signer_slot_id_hex=entry.slot_id,
                    signer_pubkey_32b=entry.cert.device_pubkey_bytes,
                    rdk=keys.rdk_32b,
                )
                seg_obj = DeviceSegmentPayload.from_bytes(plain)
                seg_dig = self._crypto.sha256_hex(seg_obj.to_canonical_bytes())
            except (S3TrustError, S3CryptoError, ValidationError) as exc:
                chain_broken_reason = f"Corrupt historical segment {rel_key}: {exc}"
                break
            envelopes_desc.append((rel_key, got.body))
            if obs_seq > app_seq and seg_obj.commit_id == obs_cid and seg_dig == obs_cdig:
                saw_observed = True
            cur_id = seg_obj.prev_commit_id

        if chain_broken_reason is not None:
            if baseline_ref is not None:
                try:
                    baseline_header = self._fetch_and_verify_snapshot_header(
                        verified_roster,
                        term=baseline_ref.primary_term,
                        expected_snapshot_ref=baseline_ref,
                        allow_historical_term=True,
                        keys=keys,
                    )
                    snap_cov = baseline_header.meta.covered_by_slot(entry.slot_id)
                except (S3TrustError, S3CryptoError, S3StorageError):
                    snap_cov = None
                if snap_cov is not None and snap_cov.through_seq > app_seq:
                    raise SnapshotBaselineRebaseRequired(
                        f"Slot {entry.slot_id} historical chain is broken before authorized snapshot baseline "
                        f"{baseline_ref.snapshot_id}; rebase required",
                        slot_id=entry.slot_id,
                        snapshot_ref=baseline_ref,
                        unprovable_local_anchor=(app_seq > 0),
                    )
            raise S3TrustError(chain_broken_reason, code="HISTORICAL_CHAIN_INVALID")

        if obs_seq > app_seq and not saw_observed:
            self._backend.set_remote_halt("HISTORICAL_CHECKPOINT_FORK")
            raise S3TrustError(
                f"Historical chain for slot {entry.slot_id} does not pass through previously observed head",
                code="HISTORICAL_CHECKPOINT_FORK",
            )

        stop_cp = (
            CommitCheckpoint(
                through_seq=app_seq,
                last_commit_id=app_cid,
                last_commit_digest=app_cdig,
            )
            if app_seq >= 1 and app_cid is not None and app_cdig is not None
            else None
        )
        verified_hist = verify_historical_commit_chain(
            verified_roster,
            slot_id=entry.slot_id,
            commit_envelopes_newest_to_oldest=envelopes_desc,
            stop_at_checkpoint=stop_cp,
            rdk=keys.rdk_32b,
            crypto=self._crypto,
        )

        parsed_asc: list[tuple[DeviceSegmentPayload, Sha256Hex]] = []
        for item in verified_hist:
            seg = DeviceSegmentPayload.from_bytes(item.plaintext)
            self._validate_segment_content(vault_id, entry, verified_roster, seg)
            parsed_asc.append((seg, item.commit_digest))

        # Register authenticated final_checkpoint as observed head FIRST with paired frozen manifest metadata!
        self._backend.save_observed_final_checkpoint(
            vault_id=vault_id,
            slot_id=entry.slot_id,
            instance_id=entry.instance_id,
            through_seq=fc.through_seq,
            last_commit_id=fc.last_commit_id,
            last_commit_digest=fc.last_commit_digest,
            frozen_manifest_generation=fh_gen,
            frozen_manifest_digest=fh_dig,
            device_name=fh_name,
        )
        if fh_name is not None:
            self._device_profile.record_s3_device_name(
                vault_id=vault_id,
                instance_id=entry.instance_id,
                device_name=fh_name,
                role=entry.role,
            )
        return self._apply_verified_segments_forward(
            state=state,
            keys=keys,
            entry=entry,
            segments_asc=parsed_asc,
            restore_mode=restore_mode,
        )

    def _validate_manifest_bindings(
        self,
        vault_id: str,
        entry: RosterDeviceEntry,
        verified_roster: VerifiedRoster,
        manifest: DeviceManifestPayload,
    ) -> None:
        if (
            manifest.vault_id != vault_id
            or manifest.slot_id != entry.slot_id
            or manifest.instance_id != entry.instance_id
            or manifest.protocol_version != SYNC_PROTOCOL_VERSION
            or manifest.schema_version != S3_SCHEMA_VERSION
            or manifest.registered_tables_hash != self.registered_tables_hash
        ):
            raise S3TrustError(
                f"Manifest identity/version/tables binding mismatch for slot {entry.slot_id}",
                code="INVALID_MANIFEST",
            )
        if (
            entry.role == "windows_primary"
            and manifest.primary_term != verified_roster.roster.primary_term
        ):
            raise S3TrustError(
                f"Active primary manifest term {manifest.primary_term} != roster {verified_roster.roster.primary_term}",
                code="PRIMARY_TERM_MISMATCH",
            )

    def _validate_segment_content(
        self,
        vault_id: str,
        entry: RosterDeviceEntry,
        verified_roster: VerifiedRoster,
        seg: DeviceSegmentPayload,
    ) -> None:
        if (
            seg.vault_id != vault_id
            or seg.slot_id != entry.slot_id
            or seg.instance_id != entry.instance_id
            or seg.protocol_version != SYNC_PROTOCOL_VERSION
            or seg.schema_version != S3_SCHEMA_VERSION
            or seg.registered_tables_hash != self.registered_tables_hash
        ):
            raise S3TrustError(
                f"Segment {seg.commit_id} identity/version/tables binding mismatch",
                code="INVALID_SEGMENT",
            )
        if entry.role == "windows_primary":
            expected_term = (
                verified_roster.roster.primary_term
                if entry.status == "active"
                else entry.cert.issued_term
            )
            if seg.primary_term != expected_term:
                raise S3TrustError(
                    f"Segment {seg.commit_id} primary_term {seg.primary_term} != {expected_term}",
                    code="PRIMARY_TERM_MISMATCH",
                )
        if entry.role != "windows_primary" and seg.accepted_mobile_type_creations:
            raise S3TrustError(
                "Non-primary segment MUST NOT carry accepted_mobile_type_creations",
                code="UNAUTHORIZED_ACCEPTED_TYPE_CREATIONS",
            )

        # Cross-check declared required_blobs against actual blob refs extracted from validated rows.
        extracted: set[tuple[str, str, int, str]] = set()
        for tbl_name, rows in seg.tables.items():
            if tbl_name not in self._backend.registered_tables:
                raise S3TrustError(
                    f"Segment {seg.commit_id} contains unregistered table {tbl_name!r}",
                    code="UNKNOWN_SYNC_TABLE",
                )
            for row in rows:
                for ref in self._backend.extract_blob_refs_from_row(row):
                    extracted.add((ref.partition, str(ref.sha256), ref.size_bytes, ref.ref_version))
        declared = {
            (b.partition, str(b.sha256), b.size_bytes, b.ref_version) for b in seg.required_blobs
        }
        if not extracted.issubset(declared):
            raise S3TrustError(
                f"Segment {seg.commit_id} omits required_blobs referenced by business rows",
                code="REQUIRED_BLOBS_MISMATCH",
            )

    def _fetch_and_verify_active_chain(
        self,
        *,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        verified_roster: VerifiedRoster,
        entry: RosterDeviceEntry,
        manifest: DeviceManifestPayload,
        stop_seq: int,
        stop_commit_id: str | None,
        stop_commit_digest: Sha256Hex | None,
    ) -> list[tuple[DeviceSegmentPayload, Sha256Hex]]:
        vault_id = _require_vault_id(state)
        _ = vault_id
        recent_by_id = {r.commit_id: r for r in manifest.recent_commits}
        expected_id = manifest.last_commit_id
        expected_digest = manifest.last_commit_digest
        expected_through = manifest.through_seq

        collected_desc: list[tuple[DeviceSegmentPayload, Sha256Hex]] = []
        while expected_id is not None:
            if expected_id == stop_commit_id:
                break
            if expected_through <= stop_seq:
                self._backend.set_remote_halt("REMOTE_SEGMENT_CHAIN_BROKEN")
                raise S3TrustError(
                    f"Active segment chain for slot {entry.slot_id} overshot stop_seq={stop_seq} without closing onto {stop_commit_id}",
                    code="REMOTE_SEGMENT_CHAIN_BROKEN",
                )
            rel_key = device_segment_rel_key(entry.slot_id, expected_id)
            got = self._store.get_object(rel_key, max_bytes=S3_SEGMENT_MAX_GET_BYTES)
            if got is None:
                raise S3TrustError(
                    f"Missing remote segment {rel_key}",
                    code="REMOTE_SEGMENT_MISSING",
                )
            auth = verify_and_authorize_active_envelope(
                got.body,
                rel_key=rel_key,
                object_kind=S3ObjectKind.DEVICE_SEGMENT,
                verified_roster=verified_roster,
                rdk=keys.rdk_32b,
                crypto=self._crypto,
            )
            seg = DeviceSegmentPayload.from_bytes(auth.plaintext)
            actual_digest = self._crypto.sha256_hex(seg.to_canonical_bytes())
            if seg.commit_id != expected_id or actual_digest != expected_digest:
                self._backend.set_remote_halt("REMOTE_SEGMENT_CHAIN_BROKEN")
                raise S3TrustError(
                    f"Segment {expected_id} digest/id mismatch",
                    code="REMOTE_SEGMENT_CHAIN_BROKEN",
                )
            if seg.through_seq != expected_through:
                self._backend.set_remote_halt("REMOTE_SEGMENT_CHAIN_BROKEN")
                raise S3TrustError(
                    f"Segment {expected_id} through_seq={seg.through_seq} != expected {expected_through}",
                    code="REMOTE_SEGMENT_CHAIN_BROKEN",
                )
            summary = recent_by_id.get(expected_id)
            if summary is not None and (
                summary.rel_key != rel_key
                or summary.ciphertext_size != len(got.body)
                or summary.ciphertext_sha256 != self._crypto.sha256_hex(got.body)
                or summary.plain_size != len(auth.plaintext)
                or summary.plain_sha256 != self._crypto.sha256_hex(auth.plaintext)
                or summary.commit_digest != actual_digest
                or summary.from_seq_exclusive != seg.from_seq_exclusive
                or summary.through_seq != seg.through_seq
            ):
                self._backend.set_remote_halt("REMOTE_SEGMENT_CHAIN_BROKEN")
                raise S3TrustError(
                    f"Segment {expected_id} mismatches manifest recent_commits summary digests",
                    code="REMOTE_SEGMENT_CHAIN_BROKEN",
                )

            self._validate_segment_content(vault_id, entry, verified_roster, seg)
            collected_desc.append((seg, actual_digest))

            expected_id = seg.prev_commit_id
            expected_digest = seg.prev_commit_digest
            expected_through = seg.from_seq_exclusive

        if (
            expected_id != stop_commit_id
            or expected_digest != stop_commit_digest
            or expected_through != stop_seq
        ):
            self._backend.set_remote_halt("REMOTE_SEGMENT_CHAIN_BROKEN")
            raise S3TrustError(
                f"Active segment chain for slot {entry.slot_id} failed to close onto "
                f"({stop_seq}, {stop_commit_id})",
                code="REMOTE_SEGMENT_CHAIN_BROKEN",
            )

        collected_desc.reverse()
        return collected_desc

    def _apply_verified_segments_forward(
        self,
        *,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        entry: RosterDeviceEntry,
        segments_asc: Sequence[tuple[DeviceSegmentPayload, Sha256Hex]],
        restore_mode: bool,
    ) -> tuple[int, int]:
        vault_id = _require_vault_id(state)
        bucket_fp = _require_bucket_fp(state)

        def _blinded(sha: Sha256Hex) -> str:
            return self._crypto.compute_blinded_blob_rel_key(
                vault_id=vault_id, plain_sha256=sha, rdk=keys.rdk_32b
            )

        applied_count = 0
        mutated_total = 0
        for seg, commit_digest in segments_asc:
            res = self._backend.apply_remote_segment_atomic(
                vault_id=vault_id,
                bucket_fingerprint=bucket_fp,
                slot_id=entry.slot_id,
                signer_instance_id=entry.instance_id,
                trusted_role=entry.role,
                segment=seg,
                commit_digest=commit_digest,
                blinded_key_fn=_blinded,
                restore_mode=restore_mode,
            )
            applied_count += 1
            mutated_total += res.mutated

            # Post-commit deferred drain & retryable post-sync hooks (outside outer tx!).
            changed_map: dict[str, set[str]] = {
                tbl: set(pks) for tbl, pks in res.changed_keys_by_table.items()
            }
            if changed_map:
                drained = self._backend.drain_deferred_rows(
                    depends_on_filter={tbl: frozenset(pks) for tbl, pks in changed_map.items()}
                )
                mutated_total += drained.mutated
                for tbl, pks in drained.changed_keys_by_table.items():
                    changed_map.setdefault(tbl, set()).update(pks)
                self._reconciler.run_post_sync_hooks(
                    {tbl: frozenset(pks) for tbl, pks in changed_map.items()}
                )

        return applied_count, mutated_total

    # -----------------------------------------------------------------------
    # Explicit-Partition Blob Upload (2-Chunk Multipart + 412 Verify) & Download
    # -----------------------------------------------------------------------

    def _upload_required_blob(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        blob: S3RequiredBlobDecl,
    ) -> bool:
        vault_id = _require_vault_id(state)
        bucket_fp = _require_bucket_fp(state)
        task = self._backend.get_blob_task(
            vault_id=vault_id,
            bucket_fingerprint=bucket_fp,
            direction="upload",
            partition=blob.partition,
            plain_sha256=blob.sha256,
        )
        if task is None:
            raise ValidationError(
                f"Missing upload task for required blob {blob.sha256}", code="BLOB_TASK_MISSING"
            )
        if task.state == "verified":
            return False

        expected_cipher_size = expected_lpb2_ciphertext_size(blob.size_bytes)

        # Fast-path check if already verified remotely under this exact bucket_fingerprint.
        cached_up = self._backend.get_uploaded_blob(
            vault_id=vault_id,
            bucket_fingerprint=bucket_fp,
            partition=blob.partition,
            plain_sha256=blob.sha256,
        )
        if cached_up is not None and cached_up.full_verified:
            head = self._store.head_object(task.blinded_rel_key)
            if (
                head is not None
                and head.etag == cached_up.remote_etag
                and head.content_length == expected_cipher_size
            ):
                self._backend.update_blob_task(
                    task.task_id, state="verified", remote_etag=head.etag, last_error=None
                )
                return False

        # Verify immutable local plaintext source exists and matches expected_size + SHA-256.
        if not self._partition_blobs.has_verified_in_partition(
            blob.partition, blob.sha256, expected_size=blob.size_bytes
        ):
            self._backend.update_blob_task(
                task.task_id, state="failed", last_error="LOCAL_BLOB_MISSING"
            )
            raise ValidationError(
                f"Immutable local source blob missing/corrupt for {blob.partition}/{blob.sha256}",
                code="LOCAL_BLOB_MISSING",
            )

        self._backend.update_blob_task(
            task.task_id,
            state="in_progress",
            source_verified_sha256=blob.sha256,
            last_error=None,
        )

        if expected_cipher_size <= S3_SINGLE_PUT_BLOB_LIMIT_BYTES:
            return self._upload_blob_single_put(state, keys, task, expected_cipher_size)
        return self._upload_blob_multipart(state, keys, task, expected_cipher_size)

    def _upload_blob_single_put(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        task: S3BlobTaskRecord,
        expected_cipher_size: int,
    ) -> bool:
        vault_id = _require_vault_id(state)
        bucket_fp = _require_bucket_fp(state)
        if task.lpb2_header_b64 is not None and task.source_verified_sha256 == task.plain_sha256:
            plan = _reconstruct_plan_from_header_b64(
                vault_id=vault_id,
                rel_key=task.blinded_rel_key,
                plain_sha256=task.plain_sha256,
                header_b64=task.lpb2_header_b64,
            )
        else:
            plan = self._crypto.create_lpb2_upload_plan(
                vault_id=vault_id,
                plain_sha256=task.plain_sha256,
                total_plain_size=task.expected_size,
                rdk=keys.rdk_32b,
            )
            self._backend.update_blob_task(
                task.task_id,
                lpb2_header_b64=base64.b64encode(plan.header_bytes).decode("ascii"),
                source_verified_sha256=task.plain_sha256,
            )

        tmp_rel = f"upload-{task.task_id}.lpb.tmp"
        src = self._partition_blobs.open_verified_source_reader(
            task.partition, task.plain_sha256, expected_size=task.expected_size
        )
        if src is None:
            raise ValidationError(
                "Local blob source missing during upload", code="LOCAL_BLOB_MISSING"
            )
        try:
            with src, self._staging.open_partial_writer(tmp_rel) as dst:
                self._crypto.encrypt_lpb2_stream(plan, src, dst, rdk=keys.rdk_32b)
            with self._staging.open_partial_reader(tmp_rel) as rdr:
                cipher_bytes = rdr.read()
        finally:
            self._staging.delete_partial_file(tmp_rel)

        try:
            res = self._store.put_object(task.blinded_rel_key, cipher_bytes, if_none_match="*")
            self._backend.upsert_uploaded_blob(
                vault_id=vault_id,
                bucket_fingerprint=bucket_fp,
                partition=task.partition,
                plain_sha256=task.plain_sha256,
                blinded_rel_key=task.blinded_rel_key,
                plain_size=task.expected_size,
                ciphertext_size=expected_cipher_size,
                remote_etag=res.etag,
                full_verified=False,
            )
            self._backend.update_blob_task(
                task.task_id,
                state="verified",
                remote_etag=res.etag,
                bytes_transferred=expected_cipher_size,
                last_error=None,
            )
            return True
        except (S3PreconditionFailedError, S3ConditionalConflictError, S3AmbiguousWriteError):
            self._verify_existing_remote_blob_or_raise(state, keys, task, expected_cipher_size)
            return False

    def _upload_blob_multipart(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        task: S3BlobTaskRecord,
        expected_cipher_size: int,
    ) -> bool:
        """2-chunk-aligned Multipart Upload with resumable local ETag check & mandatory If-None-Match:*."""
        vault_id = _require_vault_id(state)
        bucket_fp = _require_bucket_fp(state)
        layout = _build_multipart_layout(task.expected_size)
        layout_json = canonical_json_value(layout)
        part_specs = cast(list[dict[str, int]], layout["parts"])

        plan: LPB2UploadPlan | None = None
        upload_id = task.upload_id
        local_parts: dict[int, S3UploadedPart] = {}

        # Attempt resume only if upload_id, lpb2_header_b64, source_verified_sha256, and layout all match!
        if (
            upload_id is not None
            and task.lpb2_header_b64 is not None
            and task.part_layout_json == layout_json
            and task.source_verified_sha256 == task.plain_sha256
        ):
            try:
                plan = _reconstruct_plan_from_header_b64(
                    vault_id=vault_id,
                    rel_key=task.blinded_rel_key,
                    plain_sha256=task.plain_sha256,
                    header_b64=task.lpb2_header_b64,
                )
                raw_local = cast(list[dict[str, Any]], json.loads(task.uploaded_parts_json))
                local_map = {
                    int(p["part_number"]): S3UploadedPart(
                        part_number=int(p["part_number"]),
                        etag=str(p["etag"]),
                        size=int(p["size"]) if p.get("size") is not None else None,
                    )
                    for p in raw_local
                }
                remote_parts = {
                    p.part_number: p
                    for p in self._store.list_parts(task.blinded_rel_key, upload_id=upload_id)
                }
                # Trust a part ONLY when BOTH remote ListParts AND locally persisted ETag + expected size match!
                for spec in part_specs:
                    pnum = spec["part_number"]
                    lp = local_map.get(pnum)
                    rp = remote_parts.get(pnum)
                    if (
                        lp is not None
                        and rp is not None
                        and lp.etag == rp.etag
                        and (rp.size is None or rp.size == spec["cipher_length"])
                        and (lp.size is None or lp.size == spec["cipher_length"])
                    ):
                        local_parts[pnum] = lp
            except S3NotFoundError:
                # NoSuchUpload: FIRST check whether CompleteMultipartUpload already succeeded!
                if self._check_remote_blob_already_exists_and_verify(
                    state, keys, task, expected_cipher_size
                ):
                    return False
                upload_id = None
                plan = None
                local_parts.clear()
            except (S3CryptoError, ValueError):
                with suppress(Exception):
                    self._store.abort_multipart_upload(task.blinded_rel_key, upload_id=upload_id)
                upload_id = None
                plan = None
                local_parts.clear()
        elif upload_id is not None:
            with suppress(Exception):
                self._store.abort_multipart_upload(task.blinded_rel_key, upload_id=upload_id)
            upload_id = None

        if upload_id is None or plan is None:
            plan = self._crypto.create_lpb2_upload_plan(
                vault_id=vault_id,
                plain_sha256=task.plain_sha256,
                total_plain_size=task.expected_size,
                rdk=keys.rdk_32b,
            )
            upload_id = self._store.create_multipart_upload(task.blinded_rel_key)
            local_parts.clear()
            self._backend.update_blob_task(
                task.task_id,
                upload_id=upload_id,
                lpb2_header_b64=base64.b64encode(plan.header_bytes).decode("ascii"),
                part_layout_json=layout_json,
                uploaded_parts_json="[]",
                source_verified_sha256=task.plain_sha256,
                bytes_transferred=0,
            )

        # Upload missing or untrusted parts deterministically from the frozen LPB2UploadPlan.
        for spec in part_specs:
            pnum = spec["part_number"]
            if pnum in local_parts:
                continue
            plain_slice = self._partition_blobs.read_verified_source_slice(
                task.partition,
                task.plain_sha256,
                expected_size=task.expected_size,
                offset=spec["plain_offset"],
                length=spec["plain_length"],
            )
            if plain_slice is None or len(plain_slice) != spec["plain_length"]:
                raise ValidationError(
                    "Immutable blob source missing/short during multipart upload",
                    code="LOCAL_BLOB_MISSING",
                )
            part_cipher = self._crypto.encrypt_lpb2_part(
                plan,
                plain_slice,
                part_number=pnum,
                chunks_per_part=S3_MULTIPART_CHUNKS_PER_PART,
                rdk=keys.rdk_32b,
            )
            if len(part_cipher) != spec["cipher_length"]:
                raise S3CryptoError(
                    f"Multipart part {pnum} encrypted length {len(part_cipher)} != layout {spec['cipher_length']}",
                    code="INVALID_LPB2",
                )
            uploaded_part = self._store.upload_part(
                task.blinded_rel_key,
                upload_id=upload_id,
                part_number=pnum,
                body=part_cipher,
            )
            local_parts[pnum] = S3UploadedPart(
                part_number=pnum, etag=uploaded_part.etag, size=len(part_cipher)
            )
            ordered_parts = [local_parts[k] for k in sorted(local_parts.keys())]
            self._backend.update_blob_task(
                task.task_id,
                uploaded_parts_json=json.dumps(
                    [
                        {"part_number": p.part_number, "etag": p.etag, "size": p.size}
                        for p in ordered_parts
                    ],
                    separators=(",", ":"),
                ),
                bytes_transferred=sum(p.size or 0 for p in ordered_parts),
            )

        ordered_all = [local_parts[spec["part_number"]] for spec in part_specs]
        try:
            # MANDATORY conditional CompleteMultipartUpload with If-None-Match: * (v2 P1-05!).
            comp = self._store.complete_multipart_upload(
                task.blinded_rel_key,
                upload_id=upload_id,
                parts=ordered_all,
                if_none_match="*",
            )
        except (
            S3PreconditionFailedError,
            S3ConditionalConflictError,
            S3AmbiguousWriteError,
            S3NotFoundError,
        ):
            if self._check_remote_blob_already_exists_and_verify(
                state, keys, task, expected_cipher_size
            ):
                return False
            # Confirmed 404 after Complete ambiguity/NoSuchUpload: abort old session and rethrow to retry.
            with suppress(Exception):
                self._store.abort_multipart_upload(task.blinded_rel_key, upload_id=upload_id)
            self._backend.update_blob_task(
                task.task_id,
                upload_id=None,
                uploaded_parts_json="[]",
                state="failed",
                last_error="MULTIPART_COMPLETE_FAILED_REMOTE_ABSENT",
            )
            raise

        self._backend.upsert_uploaded_blob(
            vault_id=vault_id,
            bucket_fingerprint=bucket_fp,
            partition=task.partition,
            plain_sha256=task.plain_sha256,
            blinded_rel_key=task.blinded_rel_key,
            plain_size=task.expected_size,
            ciphertext_size=expected_cipher_size,
            remote_etag=comp.etag,
            full_verified=False,
        )
        self._backend.update_blob_task(
            task.task_id,
            state="verified",
            upload_id=None,
            remote_etag=comp.etag,
            bytes_transferred=expected_cipher_size,
            last_error=None,
        )
        return True

    def _check_remote_blob_already_exists_and_verify(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        task: S3BlobTaskRecord,
        expected_cipher_size: int,
    ) -> bool:
        head = self._store.head_object(task.blinded_rel_key)
        if head is None:
            return False
        self._verify_existing_remote_blob_or_raise(
            state,
            keys,
            task,
            expected_cipher_size,
            head_etag=head.etag,
            head_length=head.content_length,
        )
        return True

    def _verify_existing_remote_blob_or_raise(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        task: S3BlobTaskRecord,
        expected_cipher_size: int,
        *,
        head_etag: str | None = None,
        head_length: int | None = None,
    ) -> None:
        """On 412/conflict, stream-decrypt remote blob and prove plaintext + JSONL match ours."""
        vault_id = _require_vault_id(state)
        bucket_fp = _require_bucket_fp(state)
        _ = (vault_id, bucket_fp)
        if head_etag is None or head_length is None:
            head = self._store.head_object(task.blinded_rel_key)
            if head is None:
                raise S3StorageError(
                    f"Remote blob {task.blinded_rel_key} returned 412 then vanished (404)",
                    code="BLOB_CONFLICT_VANISHED",
                )
            head_etag = head.etag
            head_length = head.content_length

        if head_length != expected_cipher_size:
            self._backend.update_blob_task(
                task.task_id, state="corrupt", last_error="BLOB_CONFLICT_CORRUPT_REMOTE"
            )
            raise S3TrustError(
                f"Existing remote blob {task.blinded_rel_key} size {head_length} != expected {expected_cipher_size}",
                code="BLOB_CONFLICT_CORRUPT_REMOTE",
            )

        tmp_cipher = f"verify-{task.task_id}.lpb.tmp"
        tmp_plain = f"verify-{task.task_id}.plain.tmp"
        try:
            with self._staging.open_partial_writer(tmp_cipher) as sink:
                got_head = self._store.get_object_stream(
                    task.blinded_rel_key,
                    sink,
                    if_match=head_etag,
                    max_bytes=expected_cipher_size,
                )
            if got_head is None:
                raise S3StorageError(
                    "Remote blob vanished during conflict verify", code="BLOB_CONFLICT_VANISHED"
                )
            with self._staging.open_partial_reader(tmp_cipher) as rdr:
                if task.partition == "session_snapshot":
                    with self._staging.open_partial_writer(tmp_plain) as pw:
                        self._crypto.decrypt_lpb2_stream(
                            rdr,
                            pw,
                            vault_id=vault_id,
                            rel_key=task.blinded_rel_key,
                            expected_plain_sha256=task.plain_sha256,
                            expected_plain_size=task.expected_size,
                            expected_partition=task.partition,
                            rdk=keys.rdk_32b,
                        )
                    self._partition_blobs.validate_session_snapshot_partial(tmp_plain)
                else:
                    self._crypto.decrypt_lpb2_stream(
                        rdr,
                        make_counting_null_writer(),
                        vault_id=vault_id,
                        rel_key=task.blinded_rel_key,
                        expected_plain_sha256=task.plain_sha256,
                        expected_plain_size=task.expected_size,
                        expected_partition=task.partition,
                        rdk=keys.rdk_32b,
                    )
        except (S3CryptoError, ValidationError) as exc:
            self._backend.update_blob_task(
                task.task_id, state="corrupt", last_error=f"BLOB_CONFLICT_CORRUPT_REMOTE: {exc}"
            )
            raise S3TrustError(
                f"Existing remote blob at {task.blinded_rel_key} is corrupt or mismatches plaintext",
                code="BLOB_CONFLICT_CORRUPT_REMOTE",
            ) from exc
        finally:
            self._staging.delete_partial_file(tmp_cipher)
            self._staging.delete_partial_file(tmp_plain)

        self._backend.upsert_uploaded_blob(
            vault_id=vault_id,
            bucket_fingerprint=bucket_fp,
            partition=task.partition,
            plain_sha256=task.plain_sha256,
            blinded_rel_key=task.blinded_rel_key,
            plain_size=task.expected_size,
            ciphertext_size=expected_cipher_size,
            remote_etag=head_etag,
            full_verified=True,
        )
        self._backend.update_blob_task(
            task.task_id,
            state="verified",
            upload_id=None,
            remote_etag=head_etag,
            bytes_transferred=expected_cipher_size,
            last_error=None,
        )

    def _process_download_tasks(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
    ) -> tuple[int, int, int]:
        vault_id = _require_vault_id(state)
        tasks = self._backend.list_blob_tasks(
            vault_id,
            direction="download",
            states=("pending", "in_progress", "failed", "verified"),
        )
        downloaded = 0
        installed = 0
        deferred = 0
        for task in tasks:
            plain_rel = f"{task.task_id}.plain.part"
            if task.state != "verified":
                ok = self._download_and_decrypt_blob(state, keys, task, plain_rel)
                if not ok:
                    continue
                downloaded += 1

            # Install from staged plaintext (or already-installed partition check if deferred retry).
            if self._staging.stat_partial_file(plain_rel) == task.expected_size:
                outcome = self._partition_blobs.install_staged_partial(
                    partition=task.partition,
                    staged_rel_path=plain_rel,
                    expected_sha256=task.plain_sha256,
                    expected_size=task.expected_size,
                )
            elif self._partition_blobs.has_verified_in_partition(
                task.partition, task.plain_sha256, expected_size=task.expected_size
            ):
                # Previously installed into snapshots/media while chat run was busy -> retry install via reconciler!
                rep = self._reconciler.reconcile_online()
                outcome = "deferred" if rep.deferred_count > 0 else "installed"
            else:
                # Staged plain file lost after crash while task='verified' -> reset to pending & re-download.
                self._backend.update_blob_task(task.task_id, state="pending", bytes_transferred=0)
                ok = self._download_and_decrypt_blob(state, keys, task, plain_rel)
                if not ok:
                    continue
                downloaded += 1
                outcome = self._partition_blobs.install_staged_partial(
                    partition=task.partition,
                    staged_rel_path=plain_rel,
                    expected_sha256=task.plain_sha256,
                    expected_size=task.expected_size,
                )

            if outcome == "installed":
                self._staging.delete_partial_file(plain_rel)
                self._backend.update_blob_task(
                    task.task_id, state="installed", staged_rel_path=None, last_error=None
                )
                self._backend.release_download_pins_for_blob(
                    vault_id=vault_id,
                    partition=task.partition,
                    plain_sha256=task.plain_sha256,
                )
                installed += 1
            elif outcome == "obsolete":
                self._staging.delete_partial_file(plain_rel)
                self._backend.update_blob_task(
                    task.task_id,
                    state="obsolete",
                    remote_etag=None,
                    staged_rel_path=None,
                    bytes_transferred=0,
                    last_error=None,
                )
                self._backend.release_download_pins_for_blob(
                    vault_id=vault_id,
                    partition=task.partition,
                    plain_sha256=task.plain_sha256,
                )
            else:
                # deferred (e.g., chat session currently running): keep state='verified' & pin active!
                deferred += 1
        return downloaded, installed, deferred

    def _download_and_decrypt_blob(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        task: S3BlobTaskRecord,
        plain_rel: str,
    ) -> bool:
        vault_id = _require_vault_id(state)
        _ = vault_id
        expected_cipher_size = expected_lpb2_ciphertext_size(task.expected_size)
        head = self._store.head_object(task.blinded_rel_key)
        if head is None:
            self._backend.update_blob_task(
                task.task_id, state="failed", last_error="REMOTE_BLOB_MISSING"
            )
            return False
        if head.content_length != expected_cipher_size:
            self._backend.update_blob_task(
                task.task_id, state="corrupt", last_error="REMOTE_BLOB_SIZE_MISMATCH"
            )
            return False

        cipher_rel = task.staged_rel_path or f"{task.task_id}.lpb.part"
        pinned_etag = task.remote_etag
        offset = task.bytes_transferred

        if pinned_etag != head.etag:
            self._staging.delete_partial_file(cipher_rel)
            pinned_etag = head.etag
            offset = 0
        else:
            # Reconcile actual on-disk `.s3-partial/` size with persisted DB offset (v2 P1-05!).
            actual_disk = self._staging.stat_partial_file(cipher_rel)
            if actual_disk > offset:
                self._staging.truncate_partial_file(cipher_rel, offset)
            elif actual_disk < offset:
                offset = actual_disk

        self._backend.update_blob_task(
            task.task_id,
            state="in_progress",
            remote_etag=pinned_etag,
            staged_rel_path=cipher_rel,
            bytes_transferred=offset,
            last_error=None,
        )

        # Range + If-Match download in 4 MiB steps; restart cleanly ONCE if ETag changes (412).
        for attempt in range(2):
            try:
                while offset < expected_cipher_size:
                    end_incl = min(
                        offset + S3_DOWNLOAD_RANGE_STEP_BYTES - 1, expected_cipher_size - 1
                    )
                    rg = self._store.get_object(
                        task.blinded_rel_key,
                        if_match=pinned_etag,
                        byte_range=(offset, end_incl),
                    )
                    if rg is None:
                        self._backend.update_blob_task(
                            task.task_id, state="failed", last_error="REMOTE_BLOB_MISSING"
                        )
                        return False
                    cr_total = _parse_content_range_total(rg.content_range)
                    if cr_total is not None and cr_total != expected_cipher_size:
                        self._backend.update_blob_task(
                            task.task_id, state="corrupt", last_error="CONTENT_RANGE_TOTAL_MISMATCH"
                        )
                        self._staging.delete_partial_file(cipher_rel)
                        return False
                    offset = self._staging.append_partial_bytes(cipher_rel, rg.body)
                    self._backend.update_blob_task(task.task_id, bytes_transferred=offset)
                break
            except S3PreconditionFailedError:
                self._staging.delete_partial_file(cipher_rel)
                if attempt == 1:
                    self._backend.update_blob_task(
                        task.task_id,
                        state="failed",
                        bytes_transferred=0,
                        last_error="ETAG_CHANGED_RETRY",
                    )
                    return False
                fresh_head = self._store.head_object(task.blinded_rel_key)
                if fresh_head is None or fresh_head.content_length != expected_cipher_size:
                    self._backend.update_blob_task(
                        task.task_id,
                        state="failed",
                        bytes_transferred=0,
                        last_error="REMOTE_BLOB_CHANGED",
                    )
                    return False
                pinned_etag = fresh_head.etag
                offset = 0
                self._backend.update_blob_task(
                    task.task_id, remote_etag=pinned_etag, bytes_transferred=0
                )

        # Decrypt full LPB2 stream & verify all AEAD tags, EOF, size, and SHA-256!
        try:
            with (
                self._staging.open_partial_reader(cipher_rel) as rdr,
                self._staging.open_partial_writer(plain_rel) as pw,
            ):
                self._crypto.decrypt_lpb2_stream(
                    rdr,
                    pw,
                    vault_id=vault_id,
                    rel_key=task.blinded_rel_key,
                    expected_plain_sha256=task.plain_sha256,
                    expected_plain_size=task.expected_size,
                    expected_partition=task.partition,
                    rdk=keys.rdk_32b,
                )
        except (S3CryptoError, ValidationError) as exc:
            self._staging.delete_partial_file(cipher_rel)
            self._staging.delete_partial_file(plain_rel)
            self._backend.update_blob_task(
                task.task_id, state="corrupt", bytes_transferred=0, last_error=str(exc)
            )
            return False
        finally:
            self._staging.delete_partial_file(cipher_rel)

        self._backend.update_blob_task(
            task.task_id,
            state="verified",
            staged_rel_path=plain_rel,
            bytes_transferred=expected_cipher_size,
            last_error=None,
        )
        return True

    # -----------------------------------------------------------------------
    # Combined Sync Cycle
    # -----------------------------------------------------------------------

    def sync_once(self) -> S3SyncReport:
        """Run one coordinated S3 cycle: pull remote changes -> publish local changes (if writable)."""
        with self._coordinator.s3_lease(f"s3-sync:{self._backend.instance_id}"):
            pull_report = self._pull_remote_changes_leased(restore_mode=False, download_blobs=True)
            st = self._require_state()
            pub_report: S3PublishReport | None = None
            if (
                not st.read_only_restore_only
                and st.local_slot_id is not None
                and st.remote_halt_reason is None
                and st.handover_freeze_state == "none"
                and self._backend.get_bootstrap_state() != "restoring"
            ):
                pub_report = self._publish_local_changes_leased()
            final_state = self._require_state()
            return S3SyncReport(
                pull=pull_report,
                publish=pub_report,
                backup_status=final_state.backup_status,
            )

    # -----------------------------------------------------------------------
    # Full-History Bound Backup Completeness Verification (v4 P0-01/P0-02/P0-05)
    # -----------------------------------------------------------------------

    def verify_backup_completeness(
        self,
        *,
        mode: BackupVerifyMode = "certify",
        snapshot_checkpoint: SnapshotAuthorizedRef | None = None,
    ) -> S3BackupVerificationReport:
        """Verify end-to-end recoverability (genesis_chain OR snapshot_baseline + blobs + no drift)."""
        with self._coordinator.s3_lease(f"s3-verify:{self._backend.instance_id}"):
            return self._verify_backup_completeness_leased(
                mode=mode, snapshot_checkpoint=snapshot_checkpoint
            )

    def _verify_backup_completeness_leased(
        self,
        *,
        mode: BackupVerifyMode = "certify",
        snapshot_checkpoint: SnapshotAuthorizedRef | None = None,
    ) -> S3BackupVerificationReport:
        st = self._require_state()
        if st.init_state != "READY" or st.vault_id is None or st.bucket_fingerprint is None:
            raise ConflictError(
                "Vault is not READY for backup verification", code="VAULT_NOT_READY"
            )
        keys = self._load_keys_verified(st)

        # 1. Online runtime side-effect reconciliation (NEVER calls offline SessionFiles.recover()!).
        side_effects = self._reconciler.reconcile_online()

        # 2. Refresh roster + check slot checkpoints without modifying data.
        verified_roster, _ = self._refresh_and_authorize_local_slot("startup", st, keys)
        roster_cp = self._backend.get_roster_checkpoint(st.vault_id)
        roster_etag = roster_cp[1] if roster_cp is not None else None
        roster = verified_roster.roster
        start_seq = self._backend.current_sync_seq()
        cursors = {c.slot_id: c for c in self._backend.list_device_cursors(st.vault_id)}

        slot_checkpoints: dict[str, dict[str, object]] = {}
        unconsumed_remote = False
        manifest_etags_before: dict[str, str | None] = {}
        manifest_hashes_before: dict[str, Sha256Hex | None] = {}

        for entry in roster.devices:
            if st.local_slot_id is not None and entry.slot_id == st.local_slot_id:
                slot_checkpoints[entry.slot_id] = {
                    "role": entry.role,
                    "status": entry.status,
                    "through_seq": st.local_last_pushed_seq,
                    "commit_id": st.local_last_commit_id,
                    "commit_digest": (
                        str(st.local_last_commit_digest)
                        if st.local_last_commit_digest is not None
                        else None
                    ),
                }
                manifest_etags_before[entry.slot_id] = st.local_manifest_etag
                manifest_hashes_before[entry.slot_id] = st.local_manifest_bytes_sha256
                continue

            cur = cursors.get(entry.slot_id)
            if entry.status == "active":
                mkey = device_manifest_rel_key(entry.slot_id)
                mobj = self._store.get_object(mkey, max_bytes=S3_CONTROL_MAX_GET_BYTES)
                if mobj is None:
                    manifest_etags_before[entry.slot_id] = None
                    if cur is not None and cur.observed_manifest_generation > 0:
                        unconsumed_remote = True
                    slot_checkpoints[entry.slot_id] = {
                        "role": entry.role,
                        "status": entry.status,
                        "through_seq": 0,
                        "commit_id": None,
                        "commit_digest": None,
                    }
                else:
                    manifest_etags_before[entry.slot_id] = mobj.etag
                    manifest_hashes_before[entry.slot_id] = self._crypto.sha256_hex(mobj.body)
                    auth = verify_and_authorize_active_envelope(
                        mobj.body,
                        rel_key=mkey,
                        object_kind=S3ObjectKind.DEVICE_MANIFEST,
                        verified_roster=verified_roster,
                        rdk=keys.rdk_32b,
                        crypto=self._crypto,
                    )
                    mp = DeviceManifestPayload.from_bytes(auth.plaintext)
                    if (
                        cur is None
                        or cur.applied_through_seq != mp.through_seq
                        or cur.applied_commit_id != mp.last_commit_id
                        or cur.applied_commit_digest != mp.last_commit_digest
                    ) and mp.through_seq > 0:
                        unconsumed_remote = True
                    slot_checkpoints[entry.slot_id] = {
                        "role": entry.role,
                        "status": entry.status,
                        "through_seq": mp.through_seq,
                        "commit_id": mp.last_commit_id,
                        "commit_digest": (
                            str(mp.last_commit_digest)
                            if mp.last_commit_digest is not None
                            else None
                        ),
                    }
            else:
                fc = entry.effective_final_checkpoint
                if fc is not None and not fc.is_genesis:
                    if (
                        cur is None
                        or cur.applied_through_seq != fc.through_seq
                        or cur.applied_commit_id != fc.last_commit_id
                        or cur.applied_commit_digest != fc.last_commit_digest
                    ):
                        unconsumed_remote = True
                    slot_checkpoints[entry.slot_id] = {
                        "role": entry.role,
                        "status": entry.status,
                        "through_seq": fc.through_seq,
                        "commit_id": fc.last_commit_id,
                        "commit_digest": str(fc.last_commit_digest),
                    }
                else:
                    slot_checkpoints[entry.slot_id] = {
                        "role": entry.role,
                        "status": entry.status,
                        "through_seq": 0,
                        "commit_id": None,
                        "commit_digest": None,
                    }

        slot_checkpoints_json = canonical_json_value(slot_checkpoints)

        # 3. Verify recovery proof: try genesis_chain first, then authorized snapshot_baseline!
        history_ok = True
        history_segments_verified = 0
        failure_reason: str | None = None
        recovery_proof_kind: S3RecoveryProofKind = "genesis_chain"
        snapshot_baseline_ref: SnapshotAuthorizedRef | None = None
        checkpoint_kind: Literal["commit", "snapshot"] = "commit"

        v_obj = self._store.get_object(VAULT_HEADER_REL_KEY, max_bytes=S3_CONTROL_MAX_GET_BYTES)
        if v_obj is None:
            history_ok = False
            failure_reason = "VAULT_HEADER_MISSING"
        else:
            try:
                vh = VaultHeader.from_bytes(v_obj.body)
                if vh.vault_id != st.vault_id:
                    history_ok = False
                    failure_reason = "VAULT_HEADER_MISMATCH"
            except S3TrustError:
                history_ok = False
                failure_reason = "VAULT_HEADER_CORRUPT"

        if history_ok and roster.roster_generation > 1:
            for gen in range(1, roster.roster_generation):
                arc_key = roster_archive_rel_key(gen)
                arc = self._store.get_object(arc_key, max_bytes=S3_CONTROL_MAX_GET_BYTES)
                if arc is None:
                    history_ok = False
                    failure_reason = "MISSING_ROSTER_ARCHIVE"
                    break

        if history_ok:
            for entry in roster.devices:
                cp_info = slot_checkpoints[entry.slot_id]
                t_seq = cast(int, cp_info["through_seq"])
                cid = cast(str | None, cp_info["commit_id"])
                cdig = cast(str | None, cp_info["commit_digest"])
                if t_seq == 0 or cid is None or cdig is None:
                    continue
                seg_ok, count = self._verify_full_slot_history_from_genesis(
                    st, keys, verified_roster, entry, cid, Sha256Hex(cdig), t_seq
                )
                history_segments_verified += count
                if not seg_ok:
                    history_ok = False
                    failure_reason = "MISSING_OR_CORRUPT_HISTORY_SEGMENT"
                    break

        # Dual recovery proof fallback (or explicit snapshot_checkpoint certification):
        if (not history_ok and failure_reason == "MISSING_OR_CORRUPT_HISTORY_SEGMENT") or (
            snapshot_checkpoint is not None and history_ok
        ):
            baseline_header: VerifiedSnapshotHeader | None = None
            try:
                if snapshot_checkpoint is not None:
                    baseline_header = self._fetch_and_verify_snapshot_header(
                        verified_roster,
                        term=snapshot_checkpoint.primary_term,
                        expected_snapshot_ref=snapshot_checkpoint,
                        allow_historical_term=True,
                        keys=keys,
                    )
                else:
                    baseline_header = self._resolve_best_authorized_snapshot_header(
                        verified_roster, keys=keys
                    )
            except (S3TrustError, S3CryptoError, S3NotFoundError):
                baseline_header = None
            except S3StorageError:
                if snapshot_checkpoint is not None:
                    raise
                baseline_header = None

            if baseline_header is not None:
                snap_ok, suffix_segs = self._verify_snapshot_baseline_recovery_proof(
                    st,
                    keys,
                    verified_roster,
                    baseline_header,
                    slot_checkpoints,
                )
                if snap_ok:
                    snapshot_baseline_ref = SnapshotAuthorizedRef(
                        primary_term=baseline_header.term,
                        snapshot_id=baseline_header.snapshot_id,
                        meta_digest=baseline_header.meta_digest,
                    )
                    if not history_ok or snapshot_checkpoint is not None:
                        recovery_proof_kind = "snapshot_baseline"
                        checkpoint_kind = "snapshot"
                        history_segments_verified = (
                            history_segments_verified if history_ok else suffix_segs
                        )
                        failure_reason = None

        # An explicit checkpoint must itself be recoverable. An empty history is
        # trivially complete even when the only published snapshot is corrupt.
        if snapshot_checkpoint is not None and snapshot_baseline_ref != snapshot_checkpoint:
            failure_reason = failure_reason or "MISSING_OR_CORRUPT_SNAPSHOT"

        # 4. Verify all required active blobs (full stream decryption in certify mode!).
        required_refs = self._backend.active_blob_refs()
        req_decls_json = [
            {
                "partition": r.partition,
                "ref_version": r.ref_version,
                "sha256": str(r.sha256),
                "size_bytes": r.size_bytes,
            }
            for r in required_refs
        ]
        frozen_blobs_digest = sha256_text(canonical_json_value(req_decls_json))

        unique_blobs: dict[tuple[S3BlobPartition, Sha256Hex, int], None] = {}
        for r in required_refs:
            unique_blobs[(r.partition, r.sha256, r.size_bytes)] = None

        verified_blob_count = 0
        missing_blob_count = 0
        corrupt_blob_count = 0
        missing_list: list[dict[str, object]] = []

        for partition, sha, plain_size in sorted(unique_blobs.keys()):
            rel_key = self._crypto.compute_blinded_blob_rel_key(
                vault_id=st.vault_id, plain_sha256=sha, rdk=keys.rdk_32b
            )
            expected_cipher = expected_lpb2_ciphertext_size(plain_size)
            head = self._store.head_object(rel_key)
            if head is None:
                missing_blob_count += 1
                missing_list.append(
                    {"partition": partition, "sha256": str(sha), "reason": "missing"}
                )
                continue
            if head.content_length != expected_cipher:
                corrupt_blob_count += 1
                missing_list.append(
                    {"partition": partition, "sha256": str(sha), "reason": "size_mismatch"}
                )
                continue

            if mode == "patrol":
                cached = self._backend.get_uploaded_blob(
                    vault_id=st.vault_id,
                    bucket_fingerprint=st.bucket_fingerprint,
                    partition=partition,
                    plain_sha256=sha,
                )
                if cached is not None and cached.full_verified and cached.remote_etag == head.etag:
                    verified_blob_count += 1
                    continue

            blob_ok = self._stream_verify_remote_blob(
                vault_id=st.vault_id,
                keys=keys,
                partition=partition,
                plain_sha256=sha,
                plain_size=plain_size,
                rel_key=rel_key,
                expected_etag=head.etag,
                expected_cipher_size=expected_cipher,
            )
            if blob_ok:
                self._backend.upsert_uploaded_blob(
                    vault_id=st.vault_id,
                    bucket_fingerprint=st.bucket_fingerprint,
                    partition=partition,
                    plain_sha256=sha,
                    blinded_rel_key=rel_key,
                    plain_size=plain_size,
                    ciphertext_size=expected_cipher,
                    remote_etag=head.etag,
                    full_verified=True,
                )
                verified_blob_count += 1
            else:
                corrupt_blob_count += 1
                missing_list.append(
                    {"partition": partition, "sha256": str(sha), "reason": "corrupt"}
                )

        # 5. Post-verification remote drift re-check (roster + active slot manifests!).
        remote_drifted = False
        post_roster = self._store.get_object(
            DEVICE_ROSTER_REL_KEY,
            if_none_match=roster_etag,
            max_bytes=S3_CONTROL_MAX_GET_BYTES,
        )
        if post_roster is None or not post_roster.not_modified:
            if post_roster is None:
                remote_drifted = True
            else:
                try:
                    post_v = verify_authenticated_roster(
                        None,
                        post_roster.body,
                        expected_vault_id=st.vault_id,
                        expected_admin_pubkey_bytes=keys.admin_pubkey_32b,
                        expected_protocol_version=SYNC_PROTOCOL_VERSION,
                        expected_schema_version=S3_SCHEMA_VERSION,
                        expected_registered_tables_hash=self.registered_tables_hash,
                        rdk=keys.rdk_32b,
                        crypto=self._crypto,
                    )
                    if post_v.roster_digest != verified_roster.roster_digest:
                        remote_drifted = True
                except S3TrustError:
                    remote_drifted = True

        if not remote_drifted:
            for entry in roster.devices:
                if entry.status != "active":
                    continue
                mkey = device_manifest_rel_key(entry.slot_id)
                before_etag = manifest_etags_before.get(entry.slot_id)
                if before_etag is None:
                    if self._store.head_object(mkey) is not None:
                        remote_drifted = True
                        break
                else:
                    recheck = self._store.get_object(
                        mkey,
                        if_none_match=before_etag,
                        max_bytes=S3_CONTROL_MAX_GET_BYTES,
                    )
                    # Some stores ignore If-None-Match and send the entire manifest.
                    # Accept a 200 only for the same version AND the authenticated bytes.
                    if recheck is None or (
                        not recheck.not_modified
                        and (
                            recheck.etag != before_etag
                            or self._crypto.sha256_hex(recheck.body)
                            != manifest_hashes_before.get(entry.slot_id)
                        )
                    ):
                        remote_drifted = True
                        break

        # 6. Final short write tx re-checking ALL local & runtime invariants!
        if checkpoint_kind == "snapshot" and snapshot_baseline_ref is not None:
            checkpoint_id = snapshot_baseline_ref.snapshot_id
            commit_digest = snapshot_baseline_ref.meta_digest
        else:
            checkpoint_id = st.local_last_commit_id or f"roster-gen-{roster.roster_generation}"
            commit_digest = st.local_last_commit_digest or verified_roster.roster_digest
        running_now = self._reconciler.count_running_sessions()
        baseline_ref_json = (
            canonical_json_value(snapshot_baseline_ref.to_dict())
            if snapshot_baseline_ref is not None
            else None
        )

        record, new_status = self._backend.finalize_backup_verification_atomic(
            vault_id=st.vault_id,
            bucket_fingerprint=st.bucket_fingerprint,
            mode=mode,
            start_seq=start_seq,
            roster_generation=roster.roster_generation,
            roster_digest=verified_roster.roster_digest,
            active_primary_slot_id=roster.active_primary_slot_id,
            checkpoint_kind=checkpoint_kind,
            checkpoint_id=checkpoint_id,
            commit_digest=commit_digest,
            slot_checkpoints_json=slot_checkpoints_json,
            recovery_proof_kind=recovery_proof_kind,
            snapshot_baseline_ref_json=baseline_ref_json,
            history_segments_verified=history_segments_verified,
            history_chain_complete=history_ok,
            frozen_required_blobs_digest=frozen_blobs_digest,
            required_blob_count=len(unique_blobs),
            verified_blob_count=verified_blob_count,
            missing_blob_count=missing_blob_count,
            corrupt_blob_count=corrupt_blob_count,
            missing_blobs_json=canonical_json_value(missing_list),
            unconsumed_remote_commits=unconsumed_remote,
            remote_drifted_during_verify=remote_drifted,
            side_effects_report=side_effects,
            running_sessions_now=running_now,
            failure_reason=failure_reason,
        )
        return S3BackupVerificationReport(
            verification=record,
            backup_status=new_status,
            side_effects=side_effects,
        )

    def _verify_snapshot_baseline_recovery_proof(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        verified_roster: VerifiedRoster,
        header: VerifiedSnapshotHeader,
        slot_checkpoints: Mapping[str, Mapping[str, object]],
    ) -> tuple[bool, int]:
        """Verify all snapshot parts + suffix segments from covered_checkpoints to current slot heads."""
        vault_id = _require_vault_id(state)
        # 1. Verify every snapshot part envelope cryptographically.
        for part_ref in header.meta.parts:
            part_obj = self._store.get_object(
                part_ref.rel_key, max_bytes=S3_SNAPSHOT_PART_MAX_ENVELOPE_BYTES
            )
            if part_obj is None:
                return False, 0
            try:
                verify_snapshot_part(
                    header,
                    part_index=part_ref.index,
                    part_envelope=part_obj.body,
                    rdk=keys.rdk_32b,
                    crypto=self._crypto,
                )
            except (S3TrustError, S3CryptoError):
                return False, 0

        # 2. For every slot in roster, verify suffix from snapshot covered checkpoint to current head!
        # Stops IMMEDIATELY upon reaching snap_cov without reading snap_cov's own segment!
        total_suffix = 0
        for entry in verified_roster.roster.devices:
            cp_info = slot_checkpoints[entry.slot_id]
            t_seq = cast(int, cp_info["through_seq"])
            cid = cast(str | None, cp_info["commit_id"])
            cdig = cast(str | None, cp_info["commit_digest"])
            snap_cov = header.meta.covered_by_slot(entry.slot_id)
            stop_seq = snap_cov.through_seq if snap_cov is not None else 0
            stop_cid = snap_cov.commit_id if snap_cov is not None else None
            stop_cdig = snap_cov.commit_digest if snap_cov is not None else None
            if t_seq < stop_seq:
                return False, total_suffix
            if t_seq == stop_seq:
                if cid != stop_cid or (Sha256Hex(cdig) if cdig is not None else None) != stop_cdig:
                    return False, total_suffix
                continue
            if cid is None or cdig is None:
                return False, total_suffix
            seg_ok, cnt = self._verify_slot_suffix_to_stop(
                vault_id=vault_id,
                keys=keys,
                verified_roster=verified_roster,
                entry=entry,
                head_commit_id=cid,
                head_commit_digest=Sha256Hex(cdig),
                head_through_seq=t_seq,
                stop_seq=stop_seq,
                stop_commit_id=stop_cid,
                stop_commit_digest=stop_cdig,
            )
            total_suffix += cnt
            if not seg_ok:
                return False, total_suffix
        return True, total_suffix

    def _verify_slot_suffix_to_stop(
        self,
        *,
        vault_id: str,
        keys: S3KeyMaterial,
        verified_roster: VerifiedRoster,
        entry: RosterDeviceEntry,
        head_commit_id: str,
        head_commit_digest: Sha256Hex,
        head_through_seq: int,
        stop_seq: int,
        stop_commit_id: str | None,
        stop_commit_digest: Sha256Hex | None,
    ) -> tuple[bool, int]:
        """Walk suffix backwards from head down to (stop_seq, stop_commit_id, stop_commit_digest) without reading stop segment."""
        cur_id: str | None = head_commit_id
        cur_digest: Sha256Hex | None = head_commit_digest
        cur_through = head_through_seq
        count = 0
        while cur_id is not None and cur_id != stop_commit_id:
            if cur_through <= stop_seq:
                return False, count
            rel_key = device_segment_rel_key(entry.slot_id, cur_id)
            got = self._store.get_object(rel_key, max_bytes=S3_SEGMENT_MAX_GET_BYTES)
            if got is None:
                return False, count
            try:
                _, plain = self._crypto.open_lpe2(
                    got.body,
                    vault_id=vault_id,
                    rel_key=rel_key,
                    expected_signer_kind=LPE2_SIGNER_DEVICE,
                    expected_signer_slot_id_hex=entry.slot_id,
                    signer_pubkey_32b=entry.cert.device_pubkey_bytes,
                    rdk=keys.rdk_32b,
                )
                seg = DeviceSegmentPayload.from_bytes(plain)
                actual_dig = self._crypto.sha256_hex(seg.to_canonical_bytes())
                if (
                    seg.commit_id != cur_id
                    or actual_dig != cur_digest
                    or seg.through_seq != cur_through
                ):
                    return False, count
                self._validate_segment_content(vault_id, entry, verified_roster, seg)
            except (S3TrustError, S3CryptoError, ValidationError):
                return False, count
            count += 1
            cur_id = seg.prev_commit_id
            cur_digest = seg.prev_commit_digest
            cur_through = seg.from_seq_exclusive
        return (
            cur_id == stop_commit_id
            and cur_digest == stop_commit_digest
            and cur_through == stop_seq
        ), count

    def _verify_full_slot_history_from_genesis(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        verified_roster: VerifiedRoster,
        entry: RosterDeviceEntry,
        head_commit_id: str,
        head_commit_digest: Sha256Hex,
        head_through_seq: int,
    ) -> tuple[bool, int]:
        vault_id = _require_vault_id(state)
        cur_id: str | None = head_commit_id
        cur_digest: Sha256Hex | None = head_commit_digest
        cur_through = head_through_seq
        count = 0
        while cur_id is not None:
            rel_key = device_segment_rel_key(entry.slot_id, cur_id)
            got = self._store.get_object(rel_key, max_bytes=S3_SEGMENT_MAX_GET_BYTES)
            if got is None:
                return False, count
            try:
                _, plain = self._crypto.open_lpe2(
                    got.body,
                    vault_id=vault_id,
                    rel_key=rel_key,
                    expected_signer_kind=LPE2_SIGNER_DEVICE,
                    expected_signer_slot_id_hex=entry.slot_id,
                    signer_pubkey_32b=entry.cert.device_pubkey_bytes,
                    rdk=keys.rdk_32b,
                )
                seg = DeviceSegmentPayload.from_bytes(plain)
                actual_dig = self._crypto.sha256_hex(seg.to_canonical_bytes())
                if (
                    seg.commit_id != cur_id
                    or actual_dig != cur_digest
                    or seg.through_seq != cur_through
                ):
                    return False, count
                self._validate_segment_content(vault_id, entry, verified_roster, seg)
            except (S3TrustError, S3CryptoError, ValidationError):
                return False, count
            count += 1
            cur_id = seg.prev_commit_id
            cur_digest = seg.prev_commit_digest
            cur_through = seg.from_seq_exclusive

        return (cur_id is None and cur_digest is None and cur_through == 0), count

    def _stream_verify_remote_blob(
        self,
        *,
        vault_id: str,
        keys: S3KeyMaterial,
        partition: S3BlobPartition,
        plain_sha256: Sha256Hex,
        plain_size: int,
        rel_key: str,
        expected_etag: str,
        expected_cipher_size: int,
    ) -> bool:
        tmp_id = new_uuid7()
        cipher_rel = f"bverify-{tmp_id}.lpb.tmp"
        plain_rel = f"bverify-{tmp_id}.plain.tmp"
        try:
            with self._staging.open_partial_writer(cipher_rel) as sink:
                got = self._store.get_object_stream(
                    rel_key,
                    sink,
                    if_match=expected_etag,
                    max_bytes=expected_cipher_size,
                )
            if got is None or got.content_length != expected_cipher_size:
                return False
            with self._staging.open_partial_reader(cipher_rel) as rdr:
                if partition == "session_snapshot":
                    with self._staging.open_partial_writer(plain_rel) as pw:
                        self._crypto.decrypt_lpb2_stream(
                            rdr,
                            pw,
                            vault_id=vault_id,
                            rel_key=rel_key,
                            expected_plain_sha256=plain_sha256,
                            expected_plain_size=plain_size,
                            expected_partition=partition,
                            rdk=keys.rdk_32b,
                        )
                    self._partition_blobs.validate_session_snapshot_partial(plain_rel)
                else:
                    self._crypto.decrypt_lpb2_stream(
                        rdr,
                        make_counting_null_writer(),
                        vault_id=vault_id,
                        rel_key=rel_key,
                        expected_plain_sha256=plain_sha256,
                        expected_plain_size=plain_size,
                        expected_partition=partition,
                        rdk=keys.rdk_32b,
                    )
            return True
        except (S3CryptoError, S3StorageError, ValidationError):
            return False
        finally:
            self._staging.delete_partial_file(cipher_rel)
            self._staging.delete_partial_file(plain_rel)

    # -----------------------------------------------------------------------
    # Explicit Manual Halt Recovery
    # -----------------------------------------------------------------------

    def reset_halted_state_for_rejoin(self) -> None:
        """Explicit user-triggered reset after halt (archives HALTED WALs & cleans `.s3-wal/`)."""
        with self._coordinator.s3_lease(f"s3-reset:{self._backend.instance_id}"):
            wal_dirs = self._backend.reset_halted_state_for_rejoin()
            for rel_dir in wal_dirs:
                self._staging.remove_wal_dir(rel_dir)
            self._coordinator.set_s3_enabled(False)

    # -----------------------------------------------------------------------
    # Phase 4: Startup Recovery, Lock-Free Snapshot Publish & Restore
    # -----------------------------------------------------------------------

    def recover_startup_state(self) -> tuple[bool, list[str]]:
        """Recover crashed rebuild journals, prune temp staging dirs & revert incomplete freezes."""
        with self._coordinator.s3_lease(f"s3-startup:{self._backend.instance_id}"):
            return self._backend.recover_incomplete_freeze_on_startup()

    def _unwrap_transient_admin_seed_from_remote(
        self,
        *,
        expected_vault_id: str | None,
        expected_admin_pubkey_32b: bytes | None,
        rk_16b: bytes,
        passphrase: str | None,
    ) -> tuple[VaultHeader, bytes, bytes, bytearray]:
        """Unwrap `(vault_header, rdk, admin_pubkey, zeroable_admin_seed)` transiently from vault.json."""
        v_obj = self._store.get_object(VAULT_HEADER_REL_KEY, max_bytes=S3_CONTROL_MAX_GET_BYTES)
        if v_obj is None:
            raise S3NotFoundError("Remote vault.json not found", code="VAULT_NOT_FOUND")
        vh = VaultHeader.from_bytes(v_obj.body)
        if expected_vault_id is not None and vh.vault_id != expected_vault_id:
            raise S3TrustError("Remote vault.json vault_id mismatch", code="VAULT_MISMATCH")
        if (
            vh.protocol_version != SYNC_PROTOCOL_VERSION
            or vh.schema_version != S3_SCHEMA_VERSION
            or vh.registered_tables_hash != self.registered_tables_hash
        ):
            raise S3TrustError(
                "Vault protocol_version, schema_version, or registered_tables_hash mismatch",
                code="VAULT_VERSION_MISMATCH",
            )
        unwrapped = self._crypto.unwrap_vault_keys(vh, rk_16b=rk_16b, passphrase=passphrase)
        if (
            expected_admin_pubkey_32b is not None
            and unwrapped.vault_admin_pubkey != expected_admin_pubkey_32b
        ):
            raise S3TrustError(
                "Unwrapped admin pubkey mismatches local keystore", code="ADMIN_PUBKEY_MISMATCH"
            )
        return (
            vh,
            unwrapped.rdk,
            unwrapped.vault_admin_pubkey,
            bytearray(unwrapped.vault_admin_seed),
        )

    def _fetch_full_verified_roster_from_remote(
        self,
        *,
        vault_id: str,
        admin_pubkey_32b: bytes,
        rdk_32b: bytes,
        prev_checkpoint: RosterCheckpoint | None = None,
    ) -> tuple[VerifiedRoster, str]:
        """Fetch and verify full remote roster chain from prev_checkpoint (or genesis) to head."""
        roster_obj = self._store.get_object(
            DEVICE_ROSTER_REL_KEY, max_bytes=S3_CONTROL_MAX_GET_BYTES
        )
        if roster_obj is None:
            raise S3NotFoundError("Remote device_roster.lpe not found", code="ROSTER_NOT_FOUND")
        peek = verify_authenticated_roster(
            None,
            roster_obj.body,
            expected_vault_id=vault_id,
            expected_admin_pubkey_bytes=admin_pubkey_32b,
            expected_protocol_version=SYNC_PROTOCOL_VERSION,
            expected_schema_version=S3_SCHEMA_VERSION,
            expected_registered_tables_hash=self.registered_tables_hash,
            rdk=rdk_32b,
            crypto=self._crypto,
        )
        start_gen = (prev_checkpoint.roster_generation + 1) if prev_checkpoint is not None else 1
        intermediates: list[tuple[str, bytes]] = []
        if peek.roster.roster_generation > start_gen:
            for gen in range(start_gen, peek.roster.roster_generation):
                arc_key = roster_archive_rel_key(gen)
                arc_obj = self._store.get_object(arc_key, max_bytes=S3_CONTROL_MAX_GET_BYTES)
                if arc_obj is None:
                    raise S3TrustError(
                        f"Missing roster archive {arc_key}", code="ROSTER_CHAIN_BROKEN"
                    )
                intermediates.append((arc_key, arc_obj.body))
        verified = verify_authenticated_roster(
            prev_checkpoint,
            roster_obj.body,
            expected_vault_id=vault_id,
            expected_admin_pubkey_bytes=admin_pubkey_32b,
            expected_protocol_version=SYNC_PROTOCOL_VERSION,
            expected_schema_version=S3_SCHEMA_VERSION,
            expected_registered_tables_hash=self.registered_tables_hash,
            rdk=rdk_32b,
            crypto=self._crypto,
            intermediate_envelopes=intermediates,
        )
        return verified, (roster_obj.etag or "")

    def _fetch_and_verify_snapshot_header(
        self,
        verified_roster: VerifiedRoster,
        *,
        term: int,
        expected_snapshot_ref: SnapshotAuthorizedRef | None = None,
        allow_historical_term: bool = False,
        keys: S3KeyMaterial,
    ) -> VerifiedSnapshotHeader:
        latest_env: bytes | None = None
        if expected_snapshot_ref is not None:
            meta_key = expected_snapshot_ref.meta_rel_key()
            meta_obj = self._store.get_object(
                meta_key, max_bytes=S3_SNAPSHOT_META_MAX_ENVELOPE_BYTES
            )
            if meta_obj is None:
                raise S3NotFoundError(
                    f"Authorized snapshot meta {meta_key} not found", code="SNAPSHOT_META_MISSING"
                )
            return verify_snapshot_header(
                verified_roster,
                term=term,
                meta_envelope=meta_obj.body,
                latest_envelope=None,
                expected_snapshot_ref=expected_snapshot_ref,
                allow_historical_term=allow_historical_term,
                rdk=keys.rdk_32b,
                crypto=self._crypto,
            )

        latest_key = snapshot_latest_rel_key(term)
        latest_obj = self._store.get_object(
            latest_key, max_bytes=S3_SNAPSHOT_META_MAX_ENVELOPE_BYTES
        )
        if latest_obj is None:
            raise S3NotFoundError(
                f"Snapshot latest pointer {latest_key} not found", code="SNAPSHOT_LATEST_MISSING"
            )
        latest_env = latest_obj.body
        # Resolve signer pubkey via roster for term so we can locate meta.lpe cleanly.
        roster = verified_roster.roster
        signer = next(
            (
                d
                for d in roster.devices
                if d.role == "windows_primary" and d.cert.issued_term == term
            ),
            None,
        )
        if signer is None:
            raise S3TrustError(f"No primary signer for term {term}", code="SIGNER_UNAUTHORIZED")
        _, latest_plain = self._crypto.open_lpe2(
            latest_env,
            vault_id=roster.vault_id,
            rel_key=latest_key,
            expected_signer_kind=LPE2_SIGNER_DEVICE,
            expected_signer_slot_id_hex=signer.slot_id,
            signer_pubkey_32b=signer.cert.device_pubkey_bytes,
            rdk=keys.rdk_32b,
        )
        latest_ptr = SnapshotLatestPointer.from_bytes(latest_plain)
        meta_key = snapshot_meta_rel_key(term, latest_ptr.snapshot_id)
        meta_obj = self._store.get_object(meta_key, max_bytes=S3_SNAPSHOT_META_MAX_ENVELOPE_BYTES)
        if meta_obj is None:
            raise S3NotFoundError(
                f"Snapshot meta {meta_key} not found", code="SNAPSHOT_META_MISSING"
            )
        return verify_snapshot_header(
            verified_roster,
            term=term,
            meta_envelope=meta_obj.body,
            latest_envelope=latest_env,
            expected_snapshot_ref=None,
            allow_historical_term=allow_historical_term,
            rdk=keys.rdk_32b,
            crypto=self._crypto,
        )

    def _resolve_best_authorized_snapshot_header(
        self,
        verified_roster: VerifiedRoster,
        *,
        keys: S3KeyMaterial,
    ) -> VerifiedSnapshotHeader | None:
        """Locate the newest authorized snapshot (current term latest -> historical final_snapshot_ref)."""
        roster = verified_roster.roster
        # 1. Current active primary term `snapshots/terms/<T>/latest.lpe`.
        try:
            return self._fetch_and_verify_snapshot_header(
                verified_roster,
                term=roster.primary_term,
                expected_snapshot_ref=None,
                allow_historical_term=False,
                keys=keys,
            )
        except S3NotFoundError:
            pass

        # 2. Walk backward across retired/revoked historical primary terms (immutable ref first!).
        for term in range(roster.primary_term - 1, 0, -1):
            cand = next(
                (
                    d
                    for d in roster.devices
                    if d.role == "windows_primary"
                    and d.cert.issued_term == term
                    and d.status in ("retired", "revoked")
                ),
                None,
            )
            if cand is None:
                continue
            if cand.final_snapshot_ref is not None:
                return self._fetch_and_verify_snapshot_header(
                    verified_roster,
                    term=term,
                    expected_snapshot_ref=cand.final_snapshot_ref,
                    allow_historical_term=True,
                    keys=keys,
                )
            if cand.effective_final_snapshot_digest is not None:
                return self._fetch_and_verify_snapshot_header(
                    verified_roster,
                    term=term,
                    expected_snapshot_ref=None,
                    allow_historical_term=True,
                    keys=keys,
                )
        return None

    def publish_snapshot(self) -> S3SnapshotPublishReport:
        """Publish an authenticated multi-part full snapshot (windows_primary ONLY)."""
        with self._coordinator.s3_lease(f"s3-snapshot:{self._backend.instance_id}"):
            return self._publish_snapshot_leased()

    def _publish_snapshot_leased(
        self,
        *,
        _prep_permit: _RetirementPrepPermit | None = None,
    ) -> S3SnapshotPublishReport:
        st = self._require_state()
        if st.local_role != "windows_primary":
            raise S3TrustError(
                "Only windows_primary may publish snapshots",
                code="PRIMARY_REQUIRED_FOR_SNAPSHOT",
            )
        self._ensure_publish_allowed(st, prep_permit=_prep_permit)
        keys = self._load_keys_verified(st)
        if keys.device_seed_32b is None or keys.device_pubkey_32b is None:
            raise S3TrustError("Missing device signing keys", code="KEY_MATERIAL_MISSING")
        verified_roster, _ = self._refresh_and_authorize_local_slot("publish", st, keys)
        vault_id = _require_vault_id(st)
        local_slot_id = _require_slot_id(st)
        bucket_fp = _require_bucket_fp(st)

        # Step 0: Reconcile any existing unconfirmed snapshot publish intent first!
        existing_intent = self._backend.get_active_snapshot_publish_intent(vault_id)
        if existing_intent is not None:
            return self._reconcile_snapshot_publish_intent_leased(
                st, keys, verified_roster, existing_intent
            )

        # Step 1: Converge local & remote state before lock-free SQLite Online Backup copy!
        se = self._reconciler.reconcile_online()
        if se.status != "completed" or se.remaining_count > 0 or se.running_sessions_count > 0:
            raise ConflictError(
                "Online side effects or active chat sessions must finish before publishing snapshot",
                code="SNAPSHOT_SIDE_EFFECTS_PENDING",
            )
        self._pull_remote_changes_leased(restore_mode=False, download_blobs=True)
        self._publish_local_changes_leased(_prep_permit=_prep_permit)

        # Reload fresh state and verified roster after pull + publish.
        st = self._require_state()
        self._ensure_publish_allowed(st, prep_permit=_prep_permit)
        verified_roster, _ = self._refresh_and_authorize_local_slot("publish", st, keys)
        roster = verified_roster.roster
        if roster.active_primary_slot_id != local_slot_id or roster.primary_term != st.primary_term:
            raise S3TrustError(
                "Local slot is no longer active windows_primary for current term",
                code="LOCAL_SLOT_REVOKED_OR_RETIRED",
            )

        # Step 2: Inspect current-term latest.lpe & predecessor snapshot ref (cross-term T1 -> T2!).
        latest_key = snapshot_latest_rel_key(st.primary_term)
        remote_latest = self._store.get_object(
            latest_key, max_bytes=S3_SNAPSHOT_META_MAX_ENVELOPE_BYTES
        )
        expected_current_term_latest_etag: str | None = None
        prev_snapshot_ref: SnapshotAuthorizedRef | None = None
        prev_header: VerifiedSnapshotHeader | None = None

        if remote_latest is not None:
            prev_header = self._fetch_and_verify_snapshot_header(
                verified_roster,
                term=st.primary_term,
                expected_snapshot_ref=None,
                allow_historical_term=False,
                keys=keys,
            )
            expected_current_term_latest_etag = remote_latest.etag or ""
            prev_snapshot_ref = SnapshotAuthorizedRef(
                primary_term=prev_header.term,
                snapshot_id=prev_header.snapshot_id,
                meta_digest=prev_header.meta_digest,
            )
        else:
            # First snapshot in a new Term >= 2: expected_current_term_latest_etag is NULL,
            # while prev_snapshot_ref independently references previous term primary's snapshot!
            prev_header = self._resolve_best_authorized_snapshot_header(verified_roster, keys=keys)
            if prev_header is not None:
                prev_snapshot_ref = SnapshotAuthorizedRef(
                    primary_term=prev_header.term,
                    snapshot_id=prev_header.snapshot_id,
                    meta_digest=prev_header.meta_digest,
                )

        # Obtain exact verified local manifest digest when local_manifest_generation >= 1.
        expected_local_manifest_digest: Sha256Hex | None = None
        if st.local_manifest_generation >= 1:
            mkey = device_manifest_rel_key(local_slot_id)
            mobj = self._store.get_object(mkey, max_bytes=S3_CONTROL_MAX_GET_BYTES)
            if mobj is None:
                raise S3TrustError(
                    "Local slot manifest missing while preparing snapshot",
                    code="REMOTE_MANIFEST_DISAPPEARED",
                )
            mauth = verify_and_authorize_active_envelope(
                mobj.body,
                rel_key=mkey,
                object_kind=S3ObjectKind.DEVICE_MANIFEST,
                verified_roster=verified_roster,
                rdk=keys.rdk_32b,
                crypto=self._crypto,
            )
            mp = DeviceManifestPayload.from_bytes(mauth.plaintext)
            expected_local_manifest_digest = self._crypto.sha256_hex(mp.to_canonical_bytes())

        # Step 3: Lock-free SQLite Online Backup copy + 7 in-copy safety checks + full export!
        roster_entries_by_slot = {d.slot_id: d for d in roster.devices}
        capture = self._backend.capture_lock_free_snapshot_copy(
            vault_id=vault_id,
            bucket_fingerprint=bucket_fp,
            expected_roster_generation=roster.roster_generation,
            expected_roster_digest=verified_roster.roster_digest,
            expected_primary_term=st.primary_term,
            expected_local_slot_id=local_slot_id,
            expected_local_device_name=self._device_profile.get_local_device_name(),
            expected_local_manifest_digest=expected_local_manifest_digest,
            roster_entries_by_slot=roster_entries_by_slot,
        )
        try:
            # Step 4: Verify remote blob evidence for every active physical blob in snapshot!
            self._ensure_snapshot_blob_evidence_leased(st, keys, capture.required_blobs)

            # Step 5: Verify strict per-slot dominance against prev_snapshot_ref!
            if prev_header is not None:
                new_by_slot = {c.slot_id: c for c in capture.covered_checkpoints}
                for old_cp in prev_header.meta.covered_checkpoints:
                    new_cp = new_by_slot.get(old_cp.slot_id)
                    r_entry = roster.device_by_slot(old_cp.slot_id)
                    if new_cp is None or r_entry is None:
                        raise S3TrustError(
                            f"New snapshot omits previously covered slot {old_cp.slot_id}",
                            code="SNAPSHOT_DOMINANCE_VIOLATION",
                        )
                    outcome = verify_checkpoint_dominance_step(old_cp, new_cp, roster_entry=r_entry)
                    if outcome.needs_ancestry_proof and new_cp.through_seq >= 1:
                        if new_cp.commit_id is None or new_cp.commit_digest is None:
                            raise S3TrustError(
                                "Missing commit head for dominance ancestry proof",
                                code="SNAPSHOT_DOMINANCE_VIOLATION",
                            )
                        stop_seq = (
                            outcome.ancestry_stop_checkpoint.through_seq
                            if outcome.ancestry_stop_checkpoint is not None
                            else 0
                        )
                        stop_cid = (
                            outcome.ancestry_stop_checkpoint.last_commit_id
                            if outcome.ancestry_stop_checkpoint is not None
                            else None
                        )
                        stop_cdig = (
                            outcome.ancestry_stop_checkpoint.last_commit_digest
                            if outcome.ancestry_stop_checkpoint is not None
                            else None
                        )
                        anc_ok, _ = self._verify_slot_suffix_to_stop(
                            vault_id=vault_id,
                            keys=keys,
                            verified_roster=verified_roster,
                            entry=r_entry,
                            head_commit_id=new_cp.commit_id,
                            head_commit_digest=new_cp.commit_digest,
                            head_through_seq=new_cp.through_seq,
                            stop_seq=stop_seq,
                            stop_commit_id=stop_cid,
                            stop_commit_digest=stop_cdig,
                        )
                        if not anc_ok:
                            raise S3TrustError(
                                f"Cannot prove commit ancestry for slot {old_cp.slot_id} from prev snapshot",
                                code="SNAPSHOT_DOMINANCE_VIOLATION",
                            )

            # Step 6: Deterministic sharding into multi-part LPE2 envelopes in `.s3-wal/snapshots/<intent_id>/`.
            intent_id = new_uuid7()
            snapshot_id = new_uuid7()
            frozen_dir = f"snapshots/{intent_id}"
            part_payloads = self._shard_snapshot_parts(
                vault_id=vault_id,
                primary_term=st.primary_term,
                snapshot_id=snapshot_id,
                tables=capture.tables,
                accepted_creations=capture.accepted_creations,
                required_blobs=capture.required_blobs,
            )

            frozen_parts: list[S3FrozenSnapshotPartEntry] = []
            part_refs: list[SnapshotPartRef] = []
            total_plain_bytes = 0
            try:
                for p_payload in part_payloads:
                    part_plain = p_payload.to_canonical_bytes()
                    total_plain_bytes += len(part_plain)
                    if total_plain_bytes > S3_SNAPSHOT_MAX_TOTAL_PLAIN_BYTES:
                        raise S3TrustError(
                            "Snapshot total plaintext size exceeds 512 MiB limit",
                            code="SNAPSHOT_TOO_LARGE",
                        )
                    part_rel_key = snapshot_part_rel_key(
                        st.primary_term, snapshot_id, p_payload.part_index
                    )
                    part_plain_sha = self._crypto.sha256_hex(part_plain)
                    part_env = self._crypto.seal_lpe2(
                        part_plain,
                        vault_id=vault_id,
                        rel_key=part_rel_key,
                        signer_kind=LPE2_SIGNER_DEVICE,
                        signer_slot_id_hex=local_slot_id,
                        signing_seed_32b=keys.device_seed_32b,
                        rdk=keys.rdk_32b,
                    )
                    frozen_part_rel = f"{frozen_dir}/parts/{p_payload.part_index:06d}.lpe"
                    part_cipher_sha = self._staging.write_frozen_file(frozen_part_rel, part_env)
                    frozen_parts.append(
                        S3FrozenSnapshotPartEntry(
                            index=p_payload.part_index,
                            rel_key=part_rel_key,
                            frozen_rel_path=frozen_part_rel,
                            plain_size=len(part_plain),
                            plain_sha256=part_plain_sha,
                            ciphertext_size=len(part_env),
                            ciphertext_sha256=part_cipher_sha,
                        )
                    )
                    part_refs.append(
                        SnapshotPartRef(
                            index=p_payload.part_index,
                            rel_key=part_rel_key,
                            plain_size=len(part_plain),
                            plain_sha256=part_plain_sha,
                            ciphertext_size=len(part_env),
                            ciphertext_sha256=part_cipher_sha,
                        )
                    )

                now_ts = format_utc_us(self._clock.now_utc())
                sorted_tables = tuple(
                    sorted(self._backend.registered_tables, key=lambda s: s.encode("utf-8"))
                )
                req_blobs_digest = compute_snapshot_required_blobs_digest(capture.required_blobs)
                meta = SnapshotMeta(
                    vault_id=vault_id,
                    protocol_version=SYNC_PROTOCOL_VERSION,
                    schema_version=S3_SCHEMA_VERSION,
                    registered_tables=sorted_tables,
                    registered_tables_hash=self.registered_tables_hash,
                    primary_term=st.primary_term,
                    snapshot_id=snapshot_id,
                    created_at=now_ts,
                    created_by_slot_id=local_slot_id,
                    created_by_instance_id=self._backend.instance_id,
                    roster_generation=roster.roster_generation,
                    roster_digest=verified_roster.roster_digest,
                    prev_snapshot_ref=prev_snapshot_ref,
                    covered_checkpoints=capture.covered_checkpoints,
                    required_blobs_digest=req_blobs_digest,
                    required_blob_count=len(capture.required_blobs),
                    total_row_count=capture.total_row_count,
                    accepted_mobile_type_creations_count=len(capture.accepted_creations),
                    part_count=len(part_refs),
                    parts=tuple(part_refs),
                )
                meta_plain = meta.to_canonical_bytes()
                meta_digest = self._crypto.sha256_hex(meta_plain)
                meta_key = snapshot_meta_rel_key(st.primary_term, snapshot_id)
                meta_env = self._crypto.seal_lpe2(
                    meta_plain,
                    vault_id=vault_id,
                    rel_key=meta_key,
                    signer_kind=LPE2_SIGNER_DEVICE,
                    signer_slot_id_hex=local_slot_id,
                    signing_seed_32b=keys.device_seed_32b,
                    rdk=keys.rdk_32b,
                )
                frozen_meta_sha = self._staging.write_frozen_file(
                    f"{frozen_dir}/meta.lpe", meta_env
                )

                latest_ptr = SnapshotLatestPointer(
                    vault_id=vault_id,
                    protocol_version=SYNC_PROTOCOL_VERSION,
                    schema_version=S3_SCHEMA_VERSION,
                    registered_tables_hash=self.registered_tables_hash,
                    primary_term=st.primary_term,
                    snapshot_id=snapshot_id,
                    meta_digest=meta_digest,
                )
                latest_env = self._crypto.seal_lpe2(
                    latest_ptr.to_canonical_bytes(),
                    vault_id=vault_id,
                    rel_key=latest_key,
                    signer_kind=LPE2_SIGNER_DEVICE,
                    signer_slot_id_hex=local_slot_id,
                    signing_seed_32b=keys.device_seed_32b,
                    rdk=keys.rdk_32b,
                )
                frozen_latest_sha = self._staging.write_frozen_file(
                    f"{frozen_dir}/latest.lpe", latest_env
                )

                intent = S3SnapshotPublishIntentRecord(
                    intent_id=intent_id,
                    vault_id=vault_id,
                    bucket_fingerprint=bucket_fp,
                    primary_term=st.primary_term,
                    snapshot_id=snapshot_id,
                    roster_generation=roster.roster_generation,
                    roster_digest=verified_roster.roster_digest,
                    expected_current_term_latest_etag=expected_current_term_latest_etag,
                    prev_snapshot_ref=prev_snapshot_ref,
                    target_meta_digest=meta_digest,
                    target_local_seq=capture.local_sync_seq,
                    frozen_dir_rel_path=frozen_dir,
                    frozen_parts=tuple(frozen_parts),
                    frozen_meta_sha256=frozen_meta_sha,
                    frozen_latest_sha256=frozen_latest_sha,
                    state="PREPARED",
                    created_at=now_ts,
                    updated_at=now_ts,
                )
                intent = self._backend.register_snapshot_publish_intent_atomic(intent)
            except BaseException:
                self._staging.remove_wal_dir(frozen_dir)
                raise
        finally:
            self._backend.cleanup_snapshot_copy_file(capture.snapshot_copy_rel_path)

        return self._execute_snapshot_publish_intent_leased(
            st,
            keys,
            intent,
            total_rows=capture.total_row_count,
            required_blob_count=len(capture.required_blobs),
            reconciled=False,
        )

    def _ensure_snapshot_blob_evidence_leased(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        required_blobs: Sequence[SnapshotRequiredBlob],
    ) -> None:
        vault_id = _require_vault_id(state)
        bucket_fp = _require_bucket_fp(state)
        for blob in required_blobs:
            rel_key = self._crypto.compute_blinded_blob_rel_key(
                vault_id=vault_id, plain_sha256=blob.sha256, rdk=keys.rdk_32b
            )
            expected_cipher = expected_lpb2_ciphertext_size(blob.size_bytes)
            head = self._store.head_object(rel_key)
            cached = self._backend.get_uploaded_blob(
                vault_id=vault_id,
                bucket_fingerprint=bucket_fp,
                partition=blob.partition,
                plain_sha256=blob.sha256,
            )
            if (
                head is not None
                and head.content_length == expected_cipher
                and cached is not None
                and cached.full_verified
                and cached.remote_etag == head.etag
            ):
                continue
            if head is not None and head.content_length == expected_cipher:
                ok = self._stream_verify_remote_blob(
                    vault_id=vault_id,
                    keys=keys,
                    partition=blob.partition,
                    plain_sha256=blob.sha256,
                    plain_size=blob.size_bytes,
                    rel_key=rel_key,
                    expected_etag=head.etag,
                    expected_cipher_size=expected_cipher,
                )
                if ok:
                    self._backend.upsert_uploaded_blob(
                        vault_id=vault_id,
                        bucket_fingerprint=bucket_fp,
                        partition=blob.partition,
                        plain_sha256=blob.sha256,
                        blinded_rel_key=rel_key,
                        plain_size=blob.size_bytes,
                        ciphertext_size=expected_cipher,
                        remote_etag=head.etag,
                        full_verified=True,
                    )
                    continue
            raise ValidationError(
                f"Snapshot required blob ({blob.partition}, {blob.sha256}) missing or corrupt remotely",
                code="SNAPSHOT_BLOB_EVIDENCE_MISSING",
            )

    def _shard_snapshot_parts(
        self,
        *,
        vault_id: str,
        primary_term: int,
        snapshot_id: str,
        tables: Mapping[str, tuple[SyncRow, ...]],
        accepted_creations: tuple[S3AcceptedCreationWire, ...],
        required_blobs: tuple[SnapshotRequiredBlob, ...],
    ) -> tuple[SnapshotPartPayload, ...]:
        """Deterministically shard snapshot tables into >= 1 bounded SnapshotPartPayload parts."""
        budget = min(self._snapshot_part_soft_budget_bytes, S3_SNAPSHOT_PART_MAX_PLAIN_BYTES)
        # Preserve export order (custom_record_types first, followed by remaining tables).
        ordered_items: list[tuple[str, SyncRow]] = []
        if "custom_record_types" in tables:
            for r in tables["custom_record_types"]:
                ordered_items.append(("custom_record_types", r))
        for tbl_name, rows in tables.items():
            if tbl_name == "custom_record_types":
                continue
            for r in rows:
                ordered_items.append((tbl_name, r))

        # Partition items into buckets honoring soft budget per part.
        buckets: list[dict[str, list[SyncRow]]] = []
        cur_tables: dict[str, list[SyncRow]] = {}
        cur_est = 256
        for tbl_name, row in ordered_items:
            row_est = len(canonical_json_value(dict(row.payload)).encode("utf-8")) + 220
            if cur_tables and cur_est + row_est > budget:
                buckets.append(cur_tables)
                cur_tables = {}
                cur_est = 256
            cur_tables.setdefault(tbl_name, []).append(row)
            cur_est += row_est
        if cur_tables or not buckets:
            buckets.append(cur_tables)

        if len(buckets) > S3_SNAPSHOT_MAX_PARTS:
            raise S3TrustError(
                f"Snapshot shard count {len(buckets)} exceeds {S3_SNAPSHOT_MAX_PARTS}",
                code="SNAPSHOT_TOO_LARGE",
            )

        part_count = len(buckets)
        payloads: list[SnapshotPartPayload] = []
        for idx, bucket in enumerate(buckets):
            part_tables = {t: tuple(rs) for t, rs in bucket.items()}
            # Put accepted creations & physical required_blobs canonically on part 0.
            p_acc = accepted_creations if idx == 0 else ()
            p_blobs = required_blobs if idx == 0 else ()
            payload = SnapshotPartPayload(
                vault_id=vault_id,
                primary_term=primary_term,
                snapshot_id=snapshot_id,
                part_index=idx,
                part_count=part_count,
                tables=part_tables,
                accepted_mobile_type_creations=p_acc,
                required_blobs=p_blobs,
            )
            # Validate canonical byte ceiling.
            _ = payload.to_canonical_bytes()
            payloads.append(payload)
        return tuple(payloads)

    def _execute_snapshot_publish_intent_leased(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        intent: S3SnapshotPublishIntentRecord,
        *,
        total_rows: int,
        required_blob_count: int,
        reconciled: bool,
    ) -> S3SnapshotPublishReport:
        local_slot_id = _require_slot_id(state)

        # Phase 1: UPLOADING_PARTS
        self._backend.update_snapshot_publish_intent_state(intent.intent_id, "UPLOADING_PARTS")
        for part in intent.frozen_parts:
            part_bytes = self._staging.read_frozen_file(part.frozen_rel_path)
            if part_bytes is None or self._crypto.sha256_hex(part_bytes) != part.ciphertext_sha256:
                self._backend.update_snapshot_publish_intent_state(intent.intent_id, "HALTED")
                self._backend.set_remote_halt("SNAPSHOT_FROZEN_FILE_CORRUPT")
                raise S3TrustError(
                    f"Frozen snapshot part {part.index} missing or corrupted",
                    code="SNAPSHOT_FROZEN_FILE_CORRUPT",
                )
            try:
                self._store.put_object(part.rel_key, part_bytes, if_none_match="*")
            except (S3PreconditionFailedError, S3ConditionalConflictError):
                existing = self._store.get_object(
                    part.rel_key, max_bytes=S3_SNAPSHOT_PART_MAX_ENVELOPE_BYTES
                )
                if (
                    existing is None
                    or self._crypto.sha256_hex(existing.body) != part.ciphertext_sha256
                ):
                    self._backend.update_snapshot_publish_intent_state(intent.intent_id, "HALTED")
                    self._backend.set_remote_halt("SNAPSHOT_CONFLICT_DETECTED")
                    raise S3TrustError(
                        f"Conflicting remote snapshot part at {part.rel_key}",
                        code="SNAPSHOT_CONFLICT_DETECTED",
                    ) from None

        # Phase 2: UPLOADING_META
        self._backend.update_snapshot_publish_intent_state(intent.intent_id, "UPLOADING_META")
        meta_rel_path = f"{intent.frozen_dir_rel_path}/meta.lpe"
        meta_bytes = self._staging.read_frozen_file(meta_rel_path)
        if meta_bytes is None or self._crypto.sha256_hex(meta_bytes) != intent.frozen_meta_sha256:
            self._backend.update_snapshot_publish_intent_state(intent.intent_id, "HALTED")
            self._backend.set_remote_halt("SNAPSHOT_FROZEN_FILE_CORRUPT")
            raise S3TrustError(
                "Frozen snapshot meta.lpe missing or corrupted",
                code="SNAPSHOT_FROZEN_FILE_CORRUPT",
            )
        meta_key = snapshot_meta_rel_key(intent.primary_term, intent.snapshot_id)
        try:
            self._store.put_object(meta_key, meta_bytes, if_none_match="*")
        except (S3PreconditionFailedError, S3ConditionalConflictError):
            existing_meta = self._store.get_object(
                meta_key, max_bytes=S3_SNAPSHOT_META_MAX_ENVELOPE_BYTES
            )
            if (
                existing_meta is None
                or self._crypto.sha256_hex(existing_meta.body) != intent.frozen_meta_sha256
            ):
                self._backend.update_snapshot_publish_intent_state(intent.intent_id, "HALTED")
                self._backend.set_remote_halt("SNAPSHOT_CONFLICT_DETECTED")
                raise S3TrustError(
                    f"Conflicting remote snapshot meta at {meta_key}",
                    code="SNAPSHOT_CONFLICT_DETECTED",
                ) from None

        # Phase 3: COMMITTING_LATEST (pre-switch roster recheck -> conditional PUT -> post-switch roster recheck!)
        self._backend.update_snapshot_publish_intent_state(intent.intent_id, "COMMITTING_LATEST")
        latest_rel_path = f"{intent.frozen_dir_rel_path}/latest.lpe"
        latest_bytes = self._staging.read_frozen_file(latest_rel_path)
        if (
            latest_bytes is None
            or self._crypto.sha256_hex(latest_bytes) != intent.frozen_latest_sha256
        ):
            self._backend.update_snapshot_publish_intent_state(intent.intent_id, "HALTED")
            self._backend.set_remote_halt("SNAPSHOT_FROZEN_FILE_CORRUPT")
            raise S3TrustError(
                "Frozen snapshot latest.lpe missing or corrupted",
                code="SNAPSHOT_FROZEN_FILE_CORRUPT",
            )

        pre_roster, _ = self._sync_latest_roster(state, keys)
        is_active_auth, _ = self._is_entry_active_authorized_local(state, keys, pre_roster)
        if (
            not is_active_auth
            or pre_roster.roster.active_primary_slot_id != local_slot_id
            or pre_roster.roster.primary_term != intent.primary_term
        ):
            self._backend.update_snapshot_publish_intent_state(intent.intent_id, "HALTED")
            self._backend.set_remote_halt("LOCAL_SLOT_REVOKED_OR_RETIRED")
            raise S3TrustError(
                "Local primary lost authorization before switching snapshots/latest.lpe",
                code="LOCAL_SLOT_REVOKED_OR_RETIRED",
            )

        latest_key = snapshot_latest_rel_key(intent.primary_term)
        try:
            if intent.expected_current_term_latest_etag is None:
                put_res = self._store.put_object(latest_key, latest_bytes, if_none_match="*")
            else:
                put_res = self._store.put_object(
                    latest_key, latest_bytes, if_match=intent.expected_current_term_latest_etag
                )
            final_etag = put_res.etag
        except (S3PreconditionFailedError, S3ConditionalConflictError, S3AmbiguousWriteError):
            return self._reconcile_snapshot_publish_intent_leased(state, keys, pre_roster, intent)

        # Post-switch roster re-check BEFORE confirming intent!
        post_roster, _ = self._sync_latest_roster(state, keys)
        post_ok, _ = self._is_entry_active_authorized_local(state, keys, post_roster)
        if (
            not post_ok
            or post_roster.roster.active_primary_slot_id != local_slot_id
            or post_roster.roster.primary_term != intent.primary_term
        ):
            self._backend.update_snapshot_publish_intent_state(intent.intent_id, "HALTED")
            self._backend.set_remote_halt("LOCAL_SLOT_REVOKED_OR_RETIRED")
            raise S3TrustError(
                "Local primary lost authorization after switching snapshots/latest.lpe",
                code="LOCAL_SLOT_REVOKED_OR_RETIRED",
            )

        self._backend.confirm_snapshot_publish_intent_atomic(intent=intent, latest_etag=final_etag)
        self._staging.remove_wal_dir(intent.frozen_dir_rel_path)
        return S3SnapshotPublishReport(
            snapshot_ref=SnapshotAuthorizedRef(
                primary_term=intent.primary_term,
                snapshot_id=intent.snapshot_id,
                meta_digest=intent.target_meta_digest,
            ),
            part_count=len(intent.frozen_parts),
            total_rows=total_rows,
            required_blob_count=required_blob_count,
            latest_etag=final_etag,
            reconciled_existing_intent=reconciled,
        )

    def _reconcile_snapshot_publish_intent_leased(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        verified_roster: VerifiedRoster,
        intent: S3SnapshotPublishIntentRecord,
    ) -> S3SnapshotPublishReport:
        if intent.state == "HALTED":
            raise S3TrustError(
                "Snapshot publish intent is HALTED; manual recovery required",
                code="SNAPSHOT_INTENT_HALTED",
            )
        latest_key = snapshot_latest_rel_key(intent.primary_term)
        remote = self._store.get_object(latest_key, max_bytes=S3_SNAPSHOT_META_MAX_ENVELOPE_BYTES)
        if remote is not None:
            rem_sha = self._crypto.sha256_hex(remote.body)
            if rem_sha == intent.frozen_latest_sha256:
                # Branch 1: target latest.lpe already committed remotely!
                post_roster, _ = self._sync_latest_roster(state, keys)
                post_ok, _ = self._is_entry_active_authorized_local(state, keys, post_roster)
                if (
                    not post_ok
                    or post_roster.roster.active_primary_slot_id != state.local_slot_id
                    or post_roster.roster.primary_term != intent.primary_term
                ):
                    self._backend.update_snapshot_publish_intent_state(intent.intent_id, "HALTED")
                    self._backend.set_remote_halt("LOCAL_SLOT_REVOKED_OR_RETIRED")
                    raise S3TrustError(
                        "Primary lost authorization while reconciling committed snapshot",
                        code="LOCAL_SLOT_REVOKED_OR_RETIRED",
                    )
                self._backend.confirm_snapshot_publish_intent_atomic(
                    intent=intent, latest_etag=(remote.etag or "")
                )
                self._staging.remove_wal_dir(intent.frozen_dir_rel_path)
                return S3SnapshotPublishReport(
                    snapshot_ref=SnapshotAuthorizedRef(
                        primary_term=intent.primary_term,
                        snapshot_id=intent.snapshot_id,
                        meta_digest=intent.target_meta_digest,
                    ),
                    part_count=len(intent.frozen_parts),
                    total_rows=0,
                    required_blob_count=0,
                    latest_etag=(remote.etag or ""),
                    reconciled_existing_intent=True,
                )
            if (
                intent.expected_current_term_latest_etag is not None
                and remote.etag == intent.expected_current_term_latest_etag
            ):
                # Branch 2: still at exact predecessor -> retry upload with original frozen bytes!
                return self._execute_snapshot_publish_intent_leased(
                    state,
                    keys,
                    intent,
                    total_rows=0,
                    required_blob_count=0,
                    reconciled=True,
                )
            # Branch 3: diverged!
            self._backend.update_snapshot_publish_intent_state(intent.intent_id, "HALTED")
            self._backend.set_remote_halt("SNAPSHOT_CONFLICT_DETECTED")
            raise S3TrustError(
                "Remote snapshots/latest.lpe diverged from snapshot intent predecessor/target",
                code="SNAPSHOT_CONFLICT_DETECTED",
            )

        if intent.expected_current_term_latest_etag is None:
            return self._execute_snapshot_publish_intent_leased(
                state,
                keys,
                intent,
                total_rows=0,
                required_blob_count=0,
                reconciled=True,
            )
        self._backend.update_snapshot_publish_intent_state(intent.intent_id, "HALTED")
        self._backend.set_remote_halt("SNAPSHOT_CONFLICT_DETECTED")
        raise S3TrustError(
            "Expected predecessor snapshots/latest.lpe disappeared",
            code="SNAPSHOT_CONFLICT_DETECTED",
        )

    # -----------------------------------------------------------------------
    # Ciphertext-Staged Snapshot Restore + Delta Catch-Up + 7-Condition Gate
    # -----------------------------------------------------------------------

    def restore_from_snapshot(
        self,
        *,
        allow_non_empty_catchup: bool = False,
        download_blobs: bool = True,
    ) -> S3SnapshotRestoreReport:
        """Restore from newest authorized snapshot (or no-snapshot genesis chain) + catch-up."""
        with self._coordinator.s3_lease(f"s3-restore:{self._backend.instance_id}"):
            return self._restore_from_snapshot_leased(
                allow_non_empty_catchup=allow_non_empty_catchup,
                download_blobs=download_blobs,
            )

    def _authenticate_snapshot_historical_roster_and_coverage(
        self,
        *,
        header: VerifiedSnapshotHeader,
        verified_roster: VerifiedRoster,
        keys: S3KeyMaterial,
    ) -> None:
        """Verify snapshot's historical roster chain & live coverage proof BEFORE touching SQLite."""
        vault_id = verified_roster.roster.vault_id
        meta = header.meta
        # 1. Authenticate exact historical roster at meta.roster_generation via hash chain!
        if meta.roster_generation > verified_roster.roster.roster_generation:
            raise S3TrustError(
                f"Snapshot roster_generation {meta.roster_generation} exceeds verified head "
                f"{verified_roster.roster.roster_generation}",
                code="SNAPSHOT_ROSTER_GENERATION_INVALID",
            )
        if meta.roster_generation == verified_roster.roster.roster_generation:
            if meta.roster_digest != verified_roster.roster_digest:
                raise S3TrustError(
                    "Snapshot roster_digest mismatches verified roster head",
                    code="SNAPSHOT_ROSTER_DIGEST_MISMATCH",
                )
            snap_roster = verified_roster.roster
        else:
            # Walk backward from verified_roster via archived rosters/gen-*.lpe down to meta.roster_generation!
            expected_digest = verified_roster.roster.prev_roster_digest
            snap_roster_found: DeviceRoster | None = None
            for g in range(
                verified_roster.roster.roster_generation - 1, meta.roster_generation - 1, -1
            ):
                arc_key = roster_archive_rel_key(g)
                arc_obj = self._store.get_object(arc_key, max_bytes=S3_CONTROL_MAX_GET_BYTES)
                if arc_obj is None:
                    raise S3TrustError(
                        f"Missing historical roster archive {arc_key} for snapshot verification",
                        code="ROSTER_CHAIN_BROKEN",
                    )
                _, arc_plain = self._crypto.open_lpe2(
                    arc_obj.body,
                    vault_id=vault_id,
                    rel_key=arc_key,
                    expected_signer_kind=LPE2_SIGNER_ADMIN,
                    expected_signer_slot_id_hex=_ADMIN_SLOT_HEX,
                    signer_pubkey_32b=keys.admin_pubkey_32b,
                    rdk=keys.rdk_32b,
                )
                r_obj = DeviceRoster.from_bytes(arc_plain)
                r_dig = self._crypto.sha256_hex(r_obj.to_canonical_bytes())
                if (
                    r_obj.roster_generation != g
                    or expected_digest is None
                    or r_dig != expected_digest
                ):
                    raise S3TrustError(
                        f"Historical roster archive {arc_key} hash chain broken",
                        code="ROSTER_CHAIN_BROKEN",
                    )
                if g == meta.roster_generation:
                    if r_dig != meta.roster_digest:
                        raise S3TrustError(
                            "Snapshot roster_digest mismatches authenticated historical roster",
                            code="SNAPSHOT_ROSTER_DIGEST_MISMATCH",
                        )
                    snap_roster_found = r_obj
                expected_digest = r_obj.prev_roster_digest
            if snap_roster_found is None:
                raise S3TrustError(
                    "Unable to resolve snapshot historical roster",
                    code="ROSTER_CHAIN_BROKEN",
                )
            snap_roster = snap_roster_found

        if (
            snap_roster.primary_term != meta.primary_term
            or snap_roster.active_primary_slot_id != meta.created_by_slot_id
        ):
            raise S3TrustError(
                "Snapshot signer/term mismatches its historical roster",
                code="SNAPSHOT_SIGNER_MISMATCH",
            )
        expected_slots = {d.slot_id for d in snap_roster.devices}
        covered_slots = {c.slot_id for c in meta.covered_checkpoints}
        if covered_slots != expected_slots:
            raise S3TrustError(
                "Snapshot covered_checkpoints slot set mismatches historical roster devices",
                code="SNAPSHOT_COVERAGE_MISMATCH",
            )

        # 2. Verify cryptographic dominance & commit ancestry of EVERY covered slot against current remote state!
        for cov in meta.covered_checkpoints:
            r_entry = verified_roster.roster.device_by_slot(cov.slot_id)
            if r_entry is None:
                raise S3TrustError(
                    f"Snapshot covered slot {cov.slot_id} absent from current verified roster",
                    code="SNAPSHOT_COVERAGE_CONFLICT",
                )
            if r_entry.status == "active":
                mkey = device_manifest_rel_key(cov.slot_id)
                mobj = self._store.get_object(mkey, max_bytes=S3_CONTROL_MAX_GET_BYTES)
                if mobj is None:
                    if (
                        cov.head_kind != "none"
                        or cov.through_seq > 0
                        or cov.manifest_generation > 0
                    ):
                        raise S3TrustError(
                            f"Active slot {cov.slot_id} manifest missing while snapshot covers seq {cov.through_seq}",
                            code="SNAPSHOT_COVERAGE_CONFLICT",
                        )
                    continue
                mauth = verify_and_authorize_active_envelope(
                    mobj.body,
                    rel_key=mkey,
                    object_kind=S3ObjectKind.DEVICE_MANIFEST,
                    verified_roster=verified_roster,
                    rdk=keys.rdk_32b,
                    crypto=self._crypto,
                )
                mp = DeviceManifestPayload.from_bytes(mauth.plaintext)
                self._validate_manifest_bindings(vault_id, r_entry, verified_roster, mp)
                mp_dig = self._crypto.sha256_hex(mp.to_canonical_bytes())
                live_cov = SnapshotCoveredCheckpoint(
                    slot_id=cov.slot_id,
                    instance_id=r_entry.instance_id,
                    role=r_entry.role,
                    head_kind="manifest",
                    manifest_generation=mp.manifest_generation,
                    manifest_digest=mp_dig,
                    through_seq=mp.through_seq,
                    commit_id=mp.last_commit_id,
                    commit_digest=mp.last_commit_digest,
                    device_name=mp.device_name,
                    proof_kind=None,
                )
                outcome = verify_checkpoint_dominance_step(cov, live_cov, roster_entry=r_entry)
                if outcome.needs_ancestry_proof and mp.through_seq > cov.through_seq:
                    if mp.last_commit_id is None or mp.last_commit_digest is None:
                        raise S3TrustError(
                            "Live manifest missing commit head for snapshot coverage proof",
                            code="SNAPSHOT_COVERAGE_CONFLICT",
                        )
                    ok, _ = self._verify_slot_suffix_to_stop(
                        vault_id=vault_id,
                        keys=keys,
                        verified_roster=verified_roster,
                        entry=r_entry,
                        head_commit_id=mp.last_commit_id,
                        head_commit_digest=mp.last_commit_digest,
                        head_through_seq=mp.through_seq,
                        stop_seq=cov.through_seq,
                        stop_commit_id=cov.commit_id,
                        stop_commit_digest=cov.commit_digest,
                    )
                    if not ok:
                        raise S3TrustError(
                            f"Snapshot covered checkpoint for active slot {cov.slot_id} is not an ancestor of live manifest",
                            code="SNAPSHOT_COVERAGE_CONFLICT",
                        )
            else:
                fc = r_entry.effective_final_checkpoint
                fh = r_entry.final_head
                if fc is None:
                    if cov.through_seq > 0:
                        raise S3TrustError(
                            f"Snapshot covers seq {cov.through_seq} for slot {cov.slot_id} revoked with empty cutoff",
                            code="SNAPSHOT_COVERAGE_CONFLICT",
                        )
                    continue
                target_cov = SnapshotCoveredCheckpoint(
                    slot_id=cov.slot_id,
                    instance_id=r_entry.instance_id,
                    role=r_entry.role,
                    head_kind="final_checkpoint",
                    manifest_generation=fh.last_manifest_generation if fh is not None else 0,
                    manifest_digest=fh.last_manifest_digest if fh is not None else None,
                    through_seq=fc.through_seq,
                    commit_id=fc.last_commit_id,
                    commit_digest=fc.last_commit_digest,
                    device_name=fh.device_name if fh is not None else None,
                    proof_kind=fh.proof_kind if fh is not None else None,
                )
                outcome = verify_checkpoint_dominance_step(cov, target_cov, roster_entry=r_entry)
                if outcome.needs_ancestry_proof and fc.through_seq > cov.through_seq:
                    if fc.last_commit_id is None or fc.last_commit_digest is None:
                        raise S3TrustError(
                            "Frozen final_checkpoint missing commit head for snapshot coverage proof",
                            code="SNAPSHOT_COVERAGE_CONFLICT",
                        )
                    ok, _ = self._verify_slot_suffix_to_stop(
                        vault_id=vault_id,
                        keys=keys,
                        verified_roster=verified_roster,
                        entry=r_entry,
                        head_commit_id=fc.last_commit_id,
                        head_commit_digest=fc.last_commit_digest,
                        head_through_seq=fc.through_seq,
                        stop_seq=cov.through_seq,
                        stop_commit_id=cov.commit_id,
                        stop_commit_digest=cov.commit_digest,
                    )
                    if not ok:
                        raise S3TrustError(
                            f"Snapshot covered checkpoint for inactive slot {cov.slot_id} is not an ancestor of frozen final_checkpoint",
                            code="SNAPSHOT_COVERAGE_CONFLICT",
                        )

    def _restore_from_snapshot_leased(
        self,
        *,
        allow_non_empty_catchup: bool = False,
        download_blobs: bool = True,
    ) -> S3SnapshotRestoreReport:
        st = self._require_state()
        vault_id = _require_vault_id(st)
        bucket_fp = _require_bucket_fp(st)
        keys = self._load_keys_verified(st)
        verified_roster, _ = self._sync_latest_roster(st, keys)

        rs = self._backend.get_restore_state()
        cur_seq = self._backend.current_sync_seq()
        is_non_empty_merge = cur_seq > 0 and (
            allow_non_empty_catchup and (rs is None or rs.phase != "snapshot_applied_catching_up")
        )
        if rs is None or rs.phase == "idle":
            if cur_seq == 0 or self._backend.get_bootstrap_state() == "restoring":
                rs = self._backend.set_restore_state_atomic(
                    phase="awaiting_snapshot",
                    vault_id=vault_id,
                    bucket_fingerprint=bucket_fp,
                    snapshot_ref=None,
                )
            elif allow_non_empty_catchup:
                # Non-empty catch-up: check zero active WALs and zero unresolved deferred rows!
                has_wal = (
                    st.local_slot_id is not None
                    and self._backend.get_active_wal(vault_id, st.local_slot_id) is not None
                )
                if has_wal or self._backend.count_unresolved_deferred() > 0:
                    pull_fb = self._pull_remote_changes_leased(
                        restore_mode=False, download_blobs=download_blobs
                    )
                    return S3SnapshotRestoreReport(
                        snapshot_ref=None,
                        rows_applied=pull_fb.rows_mutated,
                        delta_segments_applied=pull_fb.segments_applied,
                        blobs_downloaded=pull_fb.blobs_downloaded,
                        blobs_installed=pull_fb.blobs_installed,
                        blobs_deferred=pull_fb.blobs_deferred,
                        restore_completed=True,
                        incomplete_reason=None,
                    )
                rs = self._backend.set_restore_state_atomic(
                    phase="awaiting_snapshot",
                    vault_id=vault_id,
                    bucket_fingerprint=bucket_fp,
                    snapshot_ref=None,
                )
            else:
                raise ConflictError(
                    "Snapshot restore on non-empty DB requires allow_non_empty_catchup=True",
                    code="NON_EMPTY_RESTORE_NOT_ALLOWED",
                )

        applied_snapshot_ref: SnapshotAuthorizedRef | None = None
        snapshot_rows_applied = 0
        fallback_incremental = False

        if rs.phase == "snapshot_applied_catching_up":
            if (
                rs.snapshot_term is not None
                and rs.snapshot_id is not None
                and rs.snapshot_meta_digest is not None
            ):
                applied_snapshot_ref = SnapshotAuthorizedRef(
                    primary_term=rs.snapshot_term,
                    snapshot_id=rs.snapshot_id,
                    meta_digest=rs.snapshot_meta_digest,
                )
        elif rs.phase == "awaiting_snapshot":
            # Check local snapshot anti-rollback against s3_snapshot_state.last_restored_*!
            snap_state = self._backend.get_snapshot_state(vault_id)
            header = self._resolve_best_authorized_snapshot_header(verified_roster, keys=keys)
            if (
                snap_state is not None
                and snap_state.last_restored_term is not None
                and snap_state.last_restored_term == verified_roster.roster.primary_term
                and snap_state.last_restored_meta_digest is not None
            ):
                last_restored_term = snap_state.last_restored_term
                if header is None or header.term < verified_roster.roster.primary_term:
                    self._backend.set_remote_halt("SNAPSHOT_POINTER_DISAPPEARED")
                    raise S3TrustError(
                        "Previously restored current-term snapshot latest.lpe disappeared",
                        code="SNAPSHOT_POINTER_DISAPPEARED",
                    )
                if header.meta_digest != snap_state.last_restored_meta_digest:
                    # Verify header descends from last_restored_meta_digest via prev_snapshot_ref chain.
                    descended = False
                    probe_ref = header.meta.prev_snapshot_ref
                    hops = 0
                    while probe_ref is not None and hops < 64:
                        hops += 1
                        if probe_ref.meta_digest == snap_state.last_restored_meta_digest:
                            descended = True
                            break
                        if probe_ref.primary_term < last_restored_term:
                            break
                        prev_h = self._fetch_and_verify_snapshot_header(
                            verified_roster,
                            term=probe_ref.primary_term,
                            expected_snapshot_ref=probe_ref,
                            allow_historical_term=(
                                probe_ref.primary_term < verified_roster.roster.primary_term
                            ),
                            keys=keys,
                        )
                        probe_ref = prev_h.meta.prev_snapshot_ref
                    if not descended:
                        self._backend.set_remote_halt("SNAPSHOT_ROLLBACK_OR_FORK")
                        raise S3TrustError(
                            "Remote snapshot does not descend from locally restored snapshot",
                            code="SNAPSHOT_ROLLBACK_OR_FORK",
                        )

            # For non-empty catch-up, ensure every existing remote cursor is cleanly dominated by snapshot;
            # on mixed/incomparable dominance, fall back cleanly to incremental pull!
            if header is not None and is_non_empty_merge:
                existing_cursors = self._backend.list_device_cursors(vault_id)
                for cur in existing_cursors:
                    if st.local_slot_id is not None and cur.slot_id == st.local_slot_id:
                        continue
                    cov_for_cur = header.meta.covered_by_slot(cur.slot_id)
                    if cov_for_cur is None or cov_for_cur.through_seq < cur.applied_through_seq:
                        fallback_incremental = True
                        break
                    if (
                        cov_for_cur.through_seq == cur.applied_through_seq
                        and cur.applied_through_seq >= 1
                        and (
                            cov_for_cur.commit_id != cur.applied_commit_id
                            or cov_for_cur.commit_digest != cur.applied_commit_digest
                        )
                    ):
                        fallback_incremental = True
                        break

            if header is not None and not fallback_incremental:
                # Authenticate historical roster chain + live remote coverage proof BEFORE staging/commit!
                self._authenticate_snapshot_historical_roster_and_coverage(
                    header=header,
                    verified_roster=verified_roster,
                    keys=keys,
                )

                # Pass 1: Stage raw signed LPE2 ciphertext + isolated SQLite verify_index.db (ZERO plaintext on disk!).
                session = self._backend.begin_snapshot_restore_verification(
                    vault_id=vault_id, snapshot_id=header.snapshot_id
                )
                try:
                    for part_ref in header.meta.parts:
                        part_obj = self._store.get_object(
                            part_ref.rel_key, max_bytes=S3_SNAPSHOT_PART_MAX_ENVELOPE_BYTES
                        )
                        if part_obj is None:
                            raise S3NotFoundError(
                                f"Snapshot part {part_ref.rel_key} missing",
                                code="SNAPSHOT_PART_MISSING",
                            )
                        session.stage_part_ciphertext(part_ref.index, part_obj.body)
                        part_plain = verify_snapshot_part(
                            header,
                            part_index=part_ref.index,
                            part_envelope=part_obj.body,
                            rdk=keys.rdk_32b,
                            crypto=self._crypto,
                        )
                        part_payload = SnapshotPartPayload.from_bytes(part_plain)
                        if (
                            part_payload.vault_id != vault_id
                            or part_payload.primary_term != header.term
                            or part_payload.snapshot_id != header.snapshot_id
                            or part_payload.part_index != part_ref.index
                            or part_payload.part_count != header.meta.part_count
                        ):
                            raise S3TrustError(
                                f"Snapshot part {part_ref.index} header bindings mismatch meta",
                                code="SNAPSHOT_PART_MISMATCH",
                            )
                        session.record_verified_part(part_ref.index, part_payload)

                    # Full pre-commit structural & blob proof BEFORE touching live DB!
                    session.finalize_and_verify_meta(
                        meta=header.meta,
                        registered_tables=self._backend.registered_tables,
                    )

                    # Pass 2: Re-verify staged signed ciphertext per part & apply atomically in ONE tx!
                    def _decrypt_staged_part(part_idx: int) -> SnapshotPartPayload:
                        env_bytes = session.read_staged_part_ciphertext(part_idx)
                        plain = verify_snapshot_part(
                            header,
                            part_index=part_idx,
                            part_envelope=env_bytes,
                            rdk=keys.rdk_32b,
                            crypto=self._crypto,
                        )
                        return SnapshotPartPayload.from_bytes(plain)

                    def _blinded(sha: Sha256Hex) -> str:
                        return self._crypto.compute_blinded_blob_rel_key(
                            vault_id=vault_id, plain_sha256=sha, rdk=keys.rdk_32b
                        )

                    apply_res = self._backend.apply_staged_snapshot_atomic(
                        vault_id=vault_id,
                        bucket_fingerprint=bucket_fp,
                        signer_slot_id=header.signer_slot_id,
                        signer_instance_id=header.signer_instance_id,
                        meta=header.meta,
                        meta_digest=header.meta_digest,
                        local_slot_id=st.local_slot_id,
                        decrypt_part_fn=_decrypt_staged_part,
                        blinded_key_fn=_blinded,
                        restore_mode=(not is_non_empty_merge),
                        advance_restore_state=True,
                    )
                    snapshot_rows_applied = apply_res.mutated
                    applied_snapshot_ref = SnapshotAuthorizedRef(
                        primary_term=header.term,
                        snapshot_id=header.snapshot_id,
                        meta_digest=header.meta_digest,
                    )
                    # Record remote device names from snapshot (never overwrite local device name!).
                    for cov in header.meta.covered_checkpoints:
                        if cov.device_name is None:
                            continue
                        if cov.instance_id == self._backend.instance_id:
                            continue
                        self._device_profile.record_s3_device_name(
                            vault_id=vault_id,
                            instance_id=cov.instance_id,
                            device_name=cov.device_name,
                            role=cov.role,
                        )
                    if apply_res.changed_keys_by_table:
                        self._backend.drain_deferred_rows(
                            depends_on_filter=apply_res.changed_keys_by_table
                        )
                        self._reconciler.run_post_sync_hooks(apply_res.changed_keys_by_table)
                finally:
                    session.close_and_cleanup()
            else:
                # T06 (or non-empty fallback): persist snapshot_applied_catching_up(NULL) BEFORE first segment!
                self._backend.set_restore_state_atomic(
                    phase="snapshot_applied_catching_up",
                    vault_id=vault_id,
                    bucket_fingerprint=bucket_fp,
                    snapshot_ref=None,
                )

        # Catch up all post-snapshot (or genesis) incremental delta segments!
        pull_rep = self._pull_remote_changes_leased(
            restore_mode=(not is_non_empty_merge), download_blobs=False
        )

        # Reconcile ALL download tasks against current active business refs (obsoleting deleted & reactivating re-referenced!).
        def _blinded_key(sha: Sha256Hex) -> str:
            return self._crypto.compute_blinded_blob_rel_key(
                vault_id=vault_id, plain_sha256=sha, rdk=keys.rdk_32b
            )

        self._backend.reconcile_download_tasks_with_active_refs(
            vault_id=vault_id,
            bucket_fingerprint=bucket_fp,
            blinded_key_fn=_blinded_key,
        )

        blobs_downloaded = 0
        blobs_installed = 0
        blobs_deferred = 0
        if download_blobs:
            st = self._require_state()
            blobs_downloaded, blobs_installed, blobs_deferred = self._process_download_tasks(
                st, keys
            )

        side_effects = self._reconciler.reconcile_online()
        all_caught_up = self._check_all_remote_slots_caught_up(
            self._require_state(), keys, verified_roster
        )
        completed, reason = self._backend.evaluate_restore_completion_atomic(
            vault_id=vault_id,
            bucket_fingerprint=bucket_fp,
            all_slots_caught_up=all_caught_up,
            side_effects_completed=(
                side_effects.status == "completed" and side_effects.remaining_count == 0
            ),
            running_sessions_count=self._reconciler.count_running_sessions(),
            download_blobs_enabled=download_blobs,
        )
        return S3SnapshotRestoreReport(
            snapshot_ref=applied_snapshot_ref,
            rows_applied=snapshot_rows_applied + pull_rep.rows_mutated,
            delta_segments_applied=pull_rep.segments_applied,
            blobs_downloaded=blobs_downloaded,
            blobs_installed=blobs_installed,
            blobs_deferred=blobs_deferred,
            restore_completed=completed,
            incomplete_reason=reason,
        )

    def _check_all_remote_slots_caught_up(
        self,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        verified_roster: VerifiedRoster,
    ) -> bool:
        vault_id = _require_vault_id(state)
        cursors = {c.slot_id: c for c in self._backend.list_device_cursors(vault_id)}
        for entry in verified_roster.roster.devices:
            if state.local_slot_id is not None and entry.slot_id == state.local_slot_id:
                continue
            cur = cursors.get(entry.slot_id)
            if entry.status == "active":
                mkey = device_manifest_rel_key(entry.slot_id)
                mobj = self._store.get_object(mkey, max_bytes=S3_CONTROL_MAX_GET_BYTES)
                if mobj is None:
                    continue
                auth = verify_and_authorize_active_envelope(
                    mobj.body,
                    rel_key=mkey,
                    object_kind=S3ObjectKind.DEVICE_MANIFEST,
                    verified_roster=verified_roster,
                    rdk=keys.rdk_32b,
                    crypto=self._crypto,
                )
                mp = DeviceManifestPayload.from_bytes(auth.plaintext)
                if mp.through_seq > 0 and (
                    cur is None
                    or cur.applied_through_seq != mp.through_seq
                    or cur.applied_commit_id != mp.last_commit_id
                    or cur.applied_commit_digest != mp.last_commit_digest
                ):
                    return False
            else:
                fc = entry.effective_final_checkpoint
                if (
                    fc is not None
                    and not fc.is_genesis
                    and (
                        cur is None
                        or cur.applied_through_seq != fc.through_seq
                        or cur.applied_commit_id != fc.last_commit_id
                        or cur.applied_commit_digest != fc.last_commit_digest
                    )
                ):
                    return False
        return True

    # -----------------------------------------------------------------------
    # 4-State Retirement Freeze & Admin-CAS Cancellation
    # -----------------------------------------------------------------------

    def prepare_primary_retirement(self) -> DeviceRetirementTicket:
        """Freeze active windows_primary, publish final delta + snapshot, and sign retirement ticket."""
        with self._coordinator.s3_lease(f"s3-retire-prep:{self._backend.instance_id}"):
            return self._prepare_retirement_leased(expected_role="windows_primary")

    def prepare_mobile_retirement(self) -> DeviceRetirementTicket:
        """Freeze active mobile_client, publish final delta, and sign retirement ticket."""
        with self._coordinator.s3_lease(f"s3-retire-prep:{self._backend.instance_id}"):
            return self._prepare_retirement_leased(expected_role="mobile_client")

    def _prepare_retirement_leased(self, *, expected_role: SyncRole) -> DeviceRetirementTicket:
        st = self._require_state()
        if st.local_role != expected_role:
            raise S3TrustError(
                f"Expected role {expected_role!r} for retirement preparation, got {st.local_role!r}",
                code="ROLE_MISMATCH",
            )
        if st.handover_freeze_state == "frozen_for_retirement" and st.handover_freeze_ticket_json:
            return DeviceRetirementTicket.from_bytes(st.handover_freeze_ticket_json)
        if st.handover_freeze_state != "none":
            raise ConflictError(
                f"Cannot prepare retirement while handover_freeze_state={st.handover_freeze_state!r}",
                code="INVALID_FREEZE_STATE",
            )
        if self._backend.get_bootstrap_state() == "restoring":
            raise ConflictError(
                "Cannot prepare retirement while bootstrap restore is in progress",
                code="PUBLISH_BLOCKED_DURING_RESTORE",
            )
        keys = self._load_keys_verified(st)
        if keys.device_seed_32b is None or keys.device_pubkey_32b is None:
            raise S3TrustError("Missing device signing keys", code="KEY_MATERIAL_MISSING")
        local_slot_id = _require_slot_id(st)
        vault_id = _require_vault_id(st)

        # Transition 'none' -> 'preparing_retirement' (reverted on any error before ticket commit!).
        self._backend.set_handover_freeze_state("preparing_retirement", ticket_json=None)
        permit = _RetirementPrepPermit(slot_id=local_slot_id)
        try:
            se = self._reconciler.reconcile_online()
            if se.status != "completed" or se.remaining_count > 0 or se.running_sessions_count > 0:
                raise ConflictError(
                    "Online side effects or running sessions must finish before retirement",
                    code="RETIREMENT_SIDE_EFFECTS_PENDING",
                )
            self._pull_remote_changes_leased(restore_mode=False, download_blobs=True)
            self._publish_local_changes_leased(_prep_permit=permit)
            snap_ref: SnapshotAuthorizedRef | None = None
            if expected_role == "windows_primary":
                snap_rep = self._publish_snapshot_leased(_prep_permit=permit)
                snap_ref = snap_rep.snapshot_ref

            st = self._require_state()
            verified_roster, _ = self._refresh_and_authorize_local_slot("publish", st, keys)

            manifest_digest: Sha256Hex | None = None
            if st.local_manifest_generation >= 1:
                mkey = device_manifest_rel_key(local_slot_id)
                mobj = self._store.get_object(mkey, max_bytes=S3_CONTROL_MAX_GET_BYTES)
                if mobj is None:
                    raise S3TrustError(
                        "Local slot manifest missing when signing retirement ticket",
                        code="REMOTE_MANIFEST_DISAPPEARED",
                    )
                mauth = verify_and_authorize_active_envelope(
                    mobj.body,
                    rel_key=mkey,
                    object_kind=S3ObjectKind.DEVICE_MANIFEST,
                    verified_roster=verified_roster,
                    rdk=keys.rdk_32b,
                    crypto=self._crypto,
                )
                mp = DeviceManifestPayload.from_bytes(mauth.plaintext)
                manifest_digest = self._crypto.sha256_hex(mp.to_canonical_bytes())

            fc = (
                CommitCheckpoint(
                    through_seq=st.local_last_pushed_seq,
                    last_commit_id=st.local_last_commit_id,
                    last_commit_digest=st.local_last_commit_digest,
                )
                if st.local_last_pushed_seq >= 1
                else CommitCheckpoint.genesis()
            )
            ticket = issue_retirement_ticket(
                vault_id=vault_id,
                slot_id=local_slot_id,
                instance_id=self._backend.instance_id,
                role=expected_role,
                primary_term=verified_roster.roster.primary_term,
                roster_generation=verified_roster.roster.roster_generation,
                roster_digest=verified_roster.roster_digest,
                manifest_generation=st.local_manifest_generation,
                manifest_digest=manifest_digest,
                final_checkpoint=fc,
                final_snapshot_ref=snap_ref,
                device_name=st.local_device_name_synced
                or self._device_profile.get_local_device_name(),
                device_seed_32b=keys.device_seed_32b,
                crypto=self._crypto,
            )
            # Durably commit 'frozen_for_retirement' + ticket BEFORE returning ticket to caller!
            self._backend.set_handover_freeze_state(
                "frozen_for_retirement",
                ticket_json=ticket.to_canonical_bytes().decode("utf-8"),
            )
            return ticket
        except BaseException:
            cur_st = self._backend.get_state()
            if cur_st is not None and cur_st.handover_freeze_state == "preparing_retirement":
                self._backend.set_handover_freeze_state("none", ticket_json=None)
            raise

    def cancel_retirement_freeze(
        self,
        *,
        rk_16b: bytes,
        passphrase: str | None = None,
    ) -> S3SyncStateRecord:
        """Admin-CAS expire an unused retirement ticket and unfreeze local slot cleanly (T01)."""
        with self._coordinator.s3_lease(f"s3-cancel-freeze:{self._backend.instance_id}"):
            st = self._require_state()
            if (
                st.handover_freeze_state != "frozen_for_retirement"
                or st.handover_freeze_ticket_json is None
            ):
                raise ConflictError(
                    "Local device is not in frozen_for_retirement state",
                    code="NOT_FROZEN_FOR_RETIREMENT",
                )
            vault_id = _require_vault_id(st)
            bucket_fp = _require_bucket_fp(st)
            keys = self._load_keys_verified(st)
            ticket = DeviceRetirementTicket.from_bytes(st.handover_freeze_ticket_json)

            def _evaluate_advanced_roster(
                vr: VerifiedRoster, etag: str
            ) -> S3SyncStateRecord | None:
                entry = vr.roster.device_by_slot(ticket.slot_id)
                if entry is None or entry.status != "active":
                    self._backend.set_remote_halt("LOCAL_SLOT_REVOKED_OR_RETIRED")
                    raise S3TrustError(
                        "Cannot cancel retirement freeze: local slot is already retired/revoked remotely",
                        code="LOCAL_SLOT_REVOKED_OR_RETIRED",
                    )
                if vr.roster.roster_generation > ticket.roster_generation:
                    # Ticket permanently expired (e.g. previous cancel CAS succeeded before response dropped)!
                    # Role-specific unfreeze rules (v4.1 §1.4):
                    if ticket.role == "mobile_client":
                        if (
                            entry.instance_id != ticket.instance_id
                            or entry.role != "mobile_client"
                            or keys.device_pubkey_32b is None
                            or entry.device_pubkey_b64
                            != encode_strict_base64(keys.device_pubkey_32b)
                        ):
                            self._backend.set_remote_halt("LOCAL_SLOT_REVOKED_OR_RETIRED")
                            raise S3TrustError(
                                "Mobile slot identity mismatch during freeze cancellation",
                                code="LOCAL_SLOT_REVOKED_OR_RETIRED",
                            )
                        self._backend.save_roster_checkpoint(
                            vault_id=vault_id,
                            bucket_fingerprint=bucket_fp,
                            checkpoint=vr.checkpoint,
                            roster_etag=etag,
                        )
                        return self._backend.set_handover_freeze_state("none", ticket_json=None)
                    # windows_primary additionally requires still active primary at ticket.primary_term!
                    if (
                        vr.roster.active_primary_slot_id == ticket.slot_id
                        and vr.roster.primary_term == ticket.primary_term
                        and entry.instance_id == ticket.instance_id
                        and keys.device_pubkey_32b is not None
                        and entry.device_pubkey_b64 == encode_strict_base64(keys.device_pubkey_32b)
                    ):
                        self._backend.save_roster_checkpoint(
                            vault_id=vault_id,
                            bucket_fingerprint=bucket_fp,
                            checkpoint=vr.checkpoint,
                            roster_etag=etag,
                        )
                        return self._backend.set_handover_freeze_state("none", ticket_json=None)
                    self._backend.set_remote_halt("LOCAL_SLOT_REVOKED_OR_RETIRED")
                    raise S3TrustError(
                        "Primary term/slot changed before retirement freeze cancellation",
                        code="LOCAL_SLOT_REVOKED_OR_RETIRED",
                    )
                return None

            # Step 1: Verify full remote roster chain FIRST!
            cp_pair = self._backend.get_roster_checkpoint(vault_id)
            prev_cp = cp_pair[0] if cp_pair is not None else None
            verified_roster, roster_etag = self._fetch_full_verified_roster_from_remote(
                vault_id=vault_id,
                admin_pubkey_32b=keys.admin_pubkey_32b,
                rdk_32b=keys.rdk_32b,
                prev_checkpoint=prev_cp,
            )
            already = _evaluate_advanced_roster(verified_roster, roster_etag)
            if already is not None:
                return already

            # Step 2: Still at ticket.roster_generation -> execute admin CAS G -> G+1!
            _, _, _, admin_seed_buf = self._unwrap_transient_admin_seed_from_remote(
                expected_vault_id=vault_id,
                expected_admin_pubkey_32b=keys.admin_pubkey_32b,
                rk_16b=rk_16b,
                passphrase=passphrase,
            )
            try:
                prev_roster = verified_roster.roster
                next_devices = tuple(_upgrade_entry_to_v3(d) for d in prev_roster.devices)
                next_roster = DeviceRoster(
                    format=S3_ROSTER_FORMAT_V3,
                    vault_id=vault_id,
                    protocol_version=SYNC_PROTOCOL_VERSION,
                    schema_version=S3_SCHEMA_VERSION,
                    registered_tables_hash=self.registered_tables_hash,
                    roster_generation=prev_roster.roster_generation + 1,
                    prev_roster_digest=verified_roster.roster_digest,
                    primary_term=prev_roster.primary_term,
                    active_primary_slot_id=prev_roster.active_primary_slot_id,
                    devices=next_devices,
                    handover_auth=None,
                )
                prev_env = self._store.get_object(
                    DEVICE_ROSTER_REL_KEY, max_bytes=S3_CONTROL_MAX_GET_BYTES
                )
                if prev_env is None:
                    raise S3NotFoundError(
                        "Remote device_roster.lpe vanished", code="ROSTER_MISSING"
                    )
                try:
                    new_etag, next_vr = publish_roster_update_safely(
                        self._store,
                        current_verified=verified_roster,
                        current_head_etag=prev_env.etag or roster_etag,
                        next_roster=next_roster,
                        admin_seed_32b=bytes(admin_seed_buf),
                        expected_admin_pubkey_bytes=keys.admin_pubkey_32b,
                        rdk=keys.rdk_32b,
                        crypto=self._crypto,
                    )
                except (S3PreconditionFailedError, S3ConditionalConflictError):
                    # Lost race (e.g. handover won OR retry cancel won) -> re-read full chain & re-evaluate!
                    latest_vr, latest_etag = self._fetch_full_verified_roster_from_remote(
                        vault_id=vault_id,
                        admin_pubkey_32b=keys.admin_pubkey_32b,
                        rdk_32b=keys.rdk_32b,
                        prev_checkpoint=verified_roster.checkpoint,
                    )
                    res_after = _evaluate_advanced_roster(latest_vr, latest_etag)
                    if res_after is not None:
                        return res_after
                    raise S3TrustError(
                        "Concurrent roster update did not resolve retirement freeze",
                        code="ROSTER_CAS_CONFLICT",
                    ) from None

                self._backend.save_roster_checkpoint(
                    vault_id=vault_id,
                    bucket_fingerprint=bucket_fp,
                    checkpoint=next_vr.checkpoint,
                    roster_etag=new_etag,
                )
                return self._backend.set_handover_freeze_state("none", ticket_json=None)
            finally:
                _zero_bytearray(admin_seed_buf)

    def complete_retirement_freeze_if_retired(self) -> bool:
        """Check remote roster; if frozen slot is now retired/revoked, halt writing cleanly."""
        with self._coordinator.s3_lease(f"s3-retire-check:{self._backend.instance_id}"):
            st = self._require_state()
            keys = self._load_keys_verified(st)
            vr, _ = self._sync_latest_roster(st, keys)
            is_active, _ = self._is_entry_active_authorized_local(st, keys, vr)
            if not is_active:
                self._backend.set_remote_halt("LOCAL_SLOT_REVOKED_OR_RETIRED")
                return True
            return False

    # -----------------------------------------------------------------------
    # Primary Handover (Normal + Emergency Revoke + 5-Branch Crash Resume)
    # -----------------------------------------------------------------------

    def handover_primary_normal(
        self,
        *,
        retirement_ticket: DeviceRetirementTicket,
        rk_16b: bytes,
        passphrase: str | None = None,
        pre_merge_receipt: PreMergeSafetyBackupReceipt | None = None,
        download_blobs: bool = True,
        new_slot_id: str | None = None,
    ) -> S3HandoverReport:
        """Planned primary handover (T -> T+1) anchored on old primary's signed retirement ticket."""
        with self._coordinator.s3_lease(f"s3-handover:{self._backend.instance_id}"):
            return self._handover_primary_leased(
                mode="normal",
                retirement_ticket=retirement_ticket,
                rk_16b=rk_16b,
                passphrase=passphrase,
                pre_merge_receipt=pre_merge_receipt,
                download_blobs=download_blobs,
                new_slot_id=new_slot_id,
            )

    def handover_primary_emergency_revoke(
        self,
        *,
        rk_16b: bytes,
        passphrase: str | None = None,
        pre_merge_receipt: PreMergeSafetyBackupReceipt | None = None,
        download_blobs: bool = True,
        new_slot_id: str | None = None,
        allow_empty_cutoff: bool = False,
    ) -> S3HandoverReport:
        """Emergency primary revocation & takeover (T -> T+1) with multi-anchor cutoff discovery."""
        with self._coordinator.s3_lease(f"s3-handover:{self._backend.instance_id}"):
            return self._handover_primary_leased(
                mode="emergency_revoke",
                retirement_ticket=None,
                rk_16b=rk_16b,
                passphrase=passphrase,
                pre_merge_receipt=pre_merge_receipt,
                download_blobs=download_blobs,
                new_slot_id=new_slot_id,
                allow_empty_cutoff=allow_empty_cutoff,
            )

    def resume_handover_intent(
        self,
        *,
        rk_16b: bytes | None = None,
        passphrase: str | None = None,
        download_blobs: bool = True,
    ) -> S3HandoverReport:
        """Idempotently resume an interrupted primary handover intent (5-branch adjudication + T04 SUPERSEDED)."""
        with self._coordinator.s3_lease(f"s3-handover-resume:{self._backend.instance_id}"):
            st = self._require_state()
            vault_id = st.vault_id
            if vault_id is None:
                # Find active handover intent by peeking vault.json if s3_sync_state wasn't bound yet.
                v_obj = self._store.get_object(
                    VAULT_HEADER_REL_KEY, max_bytes=S3_CONTROL_MAX_GET_BYTES
                )
                if v_obj is None:
                    raise S3NotFoundError("Remote vault.json not found", code="VAULT_NOT_FOUND")
                vault_id = VaultHeader.from_bytes(v_obj.body).vault_id
            intent = self._backend.get_active_handover_intent(vault_id)
            if intent is None:
                raise ConflictError(
                    "No active handover intent to resume", code="HANDOVER_INTENT_MISSING"
                )
            keys = self._key_store.load(intent.key_ref)
            if keys is None:
                raise S3TrustError(
                    "Operational keystore entry missing for handover intent",
                    code="KEY_MATERIAL_MISSING",
                )
            return self._execute_or_resume_handover_intent_leased(
                st=st,
                intent=intent,
                keys=keys,
                rk_16b=rk_16b,
                passphrase=passphrase,
                download_blobs=download_blobs,
            )

    def _handover_primary_leased(
        self,
        *,
        mode: S3HandoverMode,
        retirement_ticket: DeviceRetirementTicket | None,
        rk_16b: bytes,
        passphrase: str | None,
        pre_merge_receipt: PreMergeSafetyBackupReceipt | None,
        download_blobs: bool,
        new_slot_id: str | None,
        allow_empty_cutoff: bool = False,
    ) -> S3HandoverReport:
        st = self._require_state()
        bucket_fp = _require_bucket_fp(st)
        if st.read_only_restore_only:
            raise S3TrustError(
                "Bucket capability probe must pass before executing primary handover",
                code="S3_READ_ONLY_BUCKET",
            )
        if st.init_state != "UNCONFIGURED":
            raise ConflictError(
                "Primary handover requires an UNCONFIGURED new primary target (or use resume_handover_intent)",
                code="INVALID_INIT_STATE",
            )

        cur_seq = self._backend.current_sync_seq()
        restore_mode_str: Literal["empty", "non_empty_merge"] = (
            "empty" if cur_seq == 0 else "non_empty_merge"
        )
        if cur_seq > 0:
            if pre_merge_receipt is None or self._pre_merge_verifier is None:
                raise ValidationError(
                    "Non-empty primary takeover requires a verified PreMergeSafetyBackupReceipt",
                    code="PRE_MERGE_SAFETY_BACKUP_REQUIRED",
                )
            self._pre_merge_verifier.verify_receipt(
                pre_merge_receipt,
                expected_instance_id=self._backend.instance_id,
                expected_sync_seq=cur_seq,
            )

        vh, rdk, admin_pub, admin_seed_buf = self._unwrap_transient_admin_seed_from_remote(
            expected_vault_id=None,
            expected_admin_pubkey_32b=None,
            rk_16b=rk_16b,
            passphrase=passphrase,
        )
        try:
            vault_id = vh.vault_id
            existing_intent = self._backend.get_active_handover_intent(vault_id)
            if existing_intent is not None:
                ex_keys = self._key_store.load(existing_intent.key_ref)
                if ex_keys is None:
                    raise S3TrustError(
                        "Keystore entry missing for existing handover intent",
                        code="KEY_MATERIAL_MISSING",
                    )
                return self._execute_or_resume_handover_intent_leased(
                    st=st,
                    intent=existing_intent,
                    keys=ex_keys,
                    rk_16b=rk_16b,
                    passphrase=passphrase,
                    download_blobs=download_blobs,
                )

            verified_roster, prev_etag = self._fetch_full_verified_roster_from_remote(
                vault_id=vault_id,
                admin_pubkey_32b=admin_pub,
                rdk_32b=rdk,
                prev_checkpoint=None,
            )
            prev_roster = verified_roster.roster
            old_primary = prev_roster.device_by_slot(prev_roster.active_primary_slot_id)
            if old_primary is None or old_primary.status != "active":
                raise S3TrustError(
                    "Active primary missing in verified roster", code="INVALID_ROSTER"
                )
            from_term = prev_roster.primary_term
            to_term = from_term + 1
            to_slot_id = new_slot_id or _slot_id_from_uuid()
            if to_slot_id == old_primary.slot_id:
                raise ValidationError(
                    "new_slot_id must differ from old primary slot_id", code="INVALID_HANDOVER"
                )

            temp_keys = S3KeyMaterial(vault_id=vault_id, rdk_32b=rdk, admin_pubkey_32b=admin_pub)
            old_final_head: FrozenSlotHead | None
            old_final_snapshot_ref: SnapshotAuthorizedRef | None
            advisories: list[str] = []

            if mode == "normal":
                if retirement_ticket is None:
                    raise ValidationError(
                        "Normal primary handover requires a signed DeviceRetirementTicket",
                        code="RETIREMENT_TICKET_REQUIRED",
                    )
                verify_retirement_ticket(
                    retirement_ticket,
                    verified_roster=verified_roster,
                    expected_slot_id=old_primary.slot_id,
                    expected_role="windows_primary",
                    crypto=self._crypto,
                )
                if (
                    retirement_ticket.role != "windows_primary"
                    or retirement_ticket.slot_id != old_primary.slot_id
                    or retirement_ticket.final_snapshot_ref is None
                ):
                    raise S3TrustError(
                        "Retirement ticket does not match active windows_primary",
                        code="INVALID_RETIRE_TICKET",
                    )
                # Independently verify the ticket's final_snapshot_ref exists & authenticates!
                self._fetch_and_verify_snapshot_header(
                    verified_roster,
                    term=from_term,
                    expected_snapshot_ref=retirement_ticket.final_snapshot_ref,
                    allow_historical_term=False,
                    keys=temp_keys,
                )
                old_final_head = retirement_ticket.to_frozen_head()
                old_final_snapshot_ref = retirement_ticket.final_snapshot_ref
                old_status: Literal["retired", "revoked"] = "retired"
            else:
                old_final_head, old_final_snapshot_ref = self._discover_emergency_cutoff(
                    verified_roster=verified_roster,
                    target_entry=old_primary,
                    keys=temp_keys,
                )
                if old_final_head is None and not allow_empty_cutoff:
                    raise ValidationError(
                        "No verifiable remote cutoff found for emergency primary revocation; "
                        "pass allow_empty_cutoff=True to confirm empty cutoff",
                        code="EMPTY_CUTOFF_CONFIRMATION_REQUIRED",
                    )
                old_status = "revoked"
                advisories.append(
                    "EMERGENCY_PRIMARY_REVOKE: Revoked primary still holds prior local RDK/S3 access until bucket credentials are rotated."
                )

            dev_seed, dev_pub = self._crypto.generate_ed25519_keypair()
            admin_seed_bytes = bytes(admin_seed_buf)
            new_cert = issue_device_cert(
                vault_id=vault_id,
                slot_id=to_slot_id,
                instance_id=self._backend.instance_id,
                device_pubkey_b64=encode_strict_base64(dev_pub),
                role="windows_primary",
                issued_term=to_term,
                admin_seed_32b=admin_seed_bytes,
                crypto=self._crypto,
            )
            handover_auth = issue_handover_auth_v2(
                vault_id=vault_id,
                from_slot_id=old_primary.slot_id,
                to_slot_id=to_slot_id,
                from_term=from_term,
                to_term=to_term,
                prev_roster_digest=verified_roster.roster_digest,
                old_primary_status=old_status,
                old_primary_final_head=old_final_head,
                old_primary_final_snapshot_ref=old_final_snapshot_ref,
                admin_seed_32b=admin_seed_bytes,
                crypto=self._crypto,
            )

            next_devices: list[RosterDeviceEntry] = []
            for d in prev_roster.devices:
                if d.slot_id == old_primary.slot_id:
                    next_devices.append(
                        RosterDeviceEntry(
                            slot_id=d.slot_id,
                            instance_id=d.instance_id,
                            role=d.role,
                            device_pubkey_b64=d.device_pubkey_b64,
                            status=old_status,
                            cert=d.cert,
                            final_head=old_final_head,
                            final_snapshot_ref=old_final_snapshot_ref,
                            entry_format="v3",
                        )
                    )
                else:
                    next_devices.append(_upgrade_entry_to_v3(d))
            next_devices.append(
                RosterDeviceEntry(
                    slot_id=to_slot_id,
                    instance_id=self._backend.instance_id,
                    role="windows_primary",
                    device_pubkey_b64=new_cert.device_pubkey_b64,
                    status="active",
                    cert=new_cert,
                    entry_format="v3",
                )
            )
            next_roster = DeviceRoster(
                format=S3_ROSTER_FORMAT_V3,
                vault_id=vault_id,
                protocol_version=SYNC_PROTOCOL_VERSION,
                schema_version=S3_SCHEMA_VERSION,
                registered_tables_hash=self.registered_tables_hash,
                roster_generation=prev_roster.roster_generation + 1,
                prev_roster_digest=verified_roster.roster_digest,
                primary_term=to_term,
                active_primary_slot_id=to_slot_id,
                devices=tuple(next_devices),
                handover_auth=handover_auth,
            )
            next_plain = next_roster.to_canonical_bytes()
            next_digest = self._crypto.sha256_hex(next_plain)
            next_env = self._crypto.seal_lpe2(
                next_plain,
                vault_id=vault_id,
                rel_key=DEVICE_ROSTER_REL_KEY,
                signer_kind=LPE2_SIGNER_ADMIN,
                signer_slot_id_hex=_ADMIN_SLOT_HEX,
                signing_seed_32b=admin_seed_bytes,
                rdk=rdk,
            )

            # Persist operational key material FIRST (NEVER admin_seed_32b!) and read-back verify.
            key_ref = f"vault:{vault_id}:slot:{to_slot_id}"
            op_mat = S3KeyMaterial(
                vault_id=vault_id,
                rdk_32b=rdk,
                admin_pubkey_32b=admin_pub,
                local_slot_id=to_slot_id,
                device_seed_32b=dev_seed,
                device_pubkey_32b=dev_pub,
            )
            self._key_store.save(key_ref, op_mat)
            if self._key_store.load(key_ref) != op_mat:
                raise S3TrustError(
                    "KeyStore read-back failed during primary handover",
                    code="KEYSTORE_VERIFY_FAILED",
                )

            prev_archive_key = roster_archive_rel_key(prev_roster.roster_generation)
            prev_archive_env = self._crypto.seal_lpe2(
                prev_roster.to_canonical_bytes(),
                vault_id=vault_id,
                rel_key=prev_archive_key,
                signer_kind=LPE2_SIGNER_ADMIN,
                signer_slot_id_hex=_ADMIN_SLOT_HEX,
                signing_seed_32b=admin_seed_bytes,
                rdk=rdk,
            )

            intent_id = new_uuid7()
            frozen_roster_rel = f"handover/{intent_id}/device_roster.lpe"
            frozen_roster_sha = self._staging.write_frozen_file(frozen_roster_rel, next_env)
            self._staging.write_frozen_file(
                f"handover/{intent_id}/prev_roster_archive.lpe", prev_archive_env
            )
            now_ts = format_utc_us(self._clock.now_utc())
            intent = S3HandoverIntentRecord(
                intent_id=intent_id,
                vault_id=vault_id,
                bucket_fingerprint=bucket_fp,
                config_revision=st.config_revision,
                initiator_instance_id=self._backend.instance_id,
                mode=mode,
                restore_mode=restore_mode_str,
                pre_merge_backup_id=(
                    pre_merge_receipt.backup_id if pre_merge_receipt is not None else None
                ),
                from_slot_id=old_primary.slot_id,
                to_slot_id=to_slot_id,
                from_term=from_term,
                to_term=to_term,
                expected_prev_roster_generation=prev_roster.roster_generation,
                expected_prev_roster_digest=verified_roster.roster_digest,
                expected_prev_roster_etag=prev_etag,
                target_roster_generation=next_roster.roster_generation,
                target_roster_digest=next_digest,
                frozen_next_roster_rel_path=frozen_roster_rel,
                frozen_next_roster_sha256=frozen_roster_sha,
                key_ref=key_ref,
                state="PREPARED",
                created_at=now_ts,
                updated_at=now_ts,
            )
            intent = self._backend.register_handover_intent_atomic(intent)
        finally:
            _zero_bytearray(admin_seed_buf)

        report = self._execute_or_resume_handover_intent_leased(
            st=st,
            intent=intent,
            keys=op_mat,
            rk_16b=rk_16b,
            passphrase=passphrase,
            download_blobs=download_blobs,
        )
        if advisories:
            return S3HandoverReport(
                mode=report.mode,
                from_slot_id=report.from_slot_id,
                to_slot_id=report.to_slot_id,
                from_term=report.from_term,
                to_term=report.to_term,
                roster_generation=report.roster_generation,
                roster_digest=report.roster_digest,
                old_primary_final_head=old_final_head,
                old_primary_final_snapshot_ref=old_final_snapshot_ref,
                restore_report=report.restore_report,
                status=report.status,
                security_advisories=tuple(advisories),
            )
        return S3HandoverReport(
            mode=report.mode,
            from_slot_id=report.from_slot_id,
            to_slot_id=report.to_slot_id,
            from_term=report.from_term,
            to_term=report.to_term,
            roster_generation=report.roster_generation,
            roster_digest=report.roster_digest,
            old_primary_final_head=old_final_head,
            old_primary_final_snapshot_ref=old_final_snapshot_ref,
            restore_report=report.restore_report,
            status=report.status,
            security_advisories=report.security_advisories,
        )

    def _execute_or_resume_handover_intent_leased(
        self,
        *,
        st: S3SyncStateRecord,
        intent: S3HandoverIntentRecord,
        keys: S3KeyMaterial,
        rk_16b: bytes | None,
        passphrase: str | None,
        download_blobs: bool,
    ) -> S3HandoverReport:
        """5-branch crash-recoverable handover roster adjudication + restore completion (T04)."""
        _ = (rk_16b, passphrase)
        vault_id = intent.vault_id

        # Step A: If still PREPARED, publish frozen roster archive + CAS (or adjudicate 5 branches on conflict/resume).
        committed_vr: VerifiedRoster | None = None
        committed_etag: str = ""

        if intent.state == "PREPARED":
            frozen_next = self._staging.read_frozen_file(intent.frozen_next_roster_rel_path)
            if (
                frozen_next is None
                or self._crypto.sha256_hex(frozen_next) != intent.frozen_next_roster_sha256
            ):
                raise S3TrustError(
                    "Frozen handover roster envelope missing or corrupted",
                    code="HANDOVER_FROZEN_FILE_CORRUPT",
                )
            # Check current remote roster first (handles crash resume AND 412 adjudication!).
            remote_vr, remote_etag = self._fetch_full_verified_roster_from_remote(
                vault_id=vault_id,
                admin_pubkey_32b=keys.admin_pubkey_32b,
                rdk_32b=keys.rdk_32b,
                prev_checkpoint=None,
            )
            r_gen = remote_vr.roster.roster_generation

            if r_gen == intent.expected_prev_roster_generation:
                if remote_vr.roster_digest != intent.expected_prev_roster_digest or (
                    remote_etag and remote_etag != intent.expected_prev_roster_etag
                ):
                    self._backend.update_handover_intent_state(intent.intent_id, "ABORTED")
                    self._staging.remove_wal_dir(f"handover/{intent.intent_id}")
                    raise S3TrustError(
                        "Remote roster diverged from handover predecessor",
                        code="HANDOVER_CONFLICT_SUPERSEDED",
                    )
                # Archive previous roster gen FIRST (re-sealed under rosters/gen-<g>.lpe!),
                # then If-Match CAS with frozen_next!
                arc_key = roster_archive_rel_key(intent.expected_prev_roster_generation)
                frozen_prev_arc = self._staging.read_frozen_file(
                    f"handover/{intent.intent_id}/prev_roster_archive.lpe"
                )
                if frozen_prev_arc is None:
                    raise S3TrustError(
                        "Frozen predecessor roster archive missing for handover intent",
                        code="HANDOVER_FROZEN_FILE_CORRUPT",
                    )
                try:
                    self._store.put_object(arc_key, frozen_prev_arc, if_none_match="*")
                except (S3PreconditionFailedError, S3ConditionalConflictError):
                    existing_arc = self._store.get_object(
                        arc_key, max_bytes=S3_CONTROL_MAX_GET_BYTES
                    )
                    if existing_arc is None:
                        raise S3TrustError(
                            f"Conflicting roster archive at {arc_key}",
                            code="ROSTER_ARCHIVE_CONFLICT",
                        ) from None
                    _, ex_arc_plain = self._crypto.open_lpe2(
                        existing_arc.body,
                        vault_id=vault_id,
                        rel_key=arc_key,
                        expected_signer_kind=LPE2_SIGNER_ADMIN,
                        expected_signer_slot_id_hex=_ADMIN_SLOT_HEX,
                        signer_pubkey_32b=keys.admin_pubkey_32b,
                        rdk=keys.rdk_32b,
                    )
                    ex_arc_dig = self._crypto.sha256_hex(
                        DeviceRoster.from_bytes(ex_arc_plain).to_canonical_bytes()
                    )
                    if ex_arc_dig != intent.expected_prev_roster_digest:
                        raise S3TrustError(
                            f"Conflicting roster archive digest at {arc_key}",
                            code="ROSTER_ARCHIVE_CONFLICT",
                        ) from None
                try:
                    put_res = self._store.put_object(
                        DEVICE_ROSTER_REL_KEY,
                        frozen_next,
                        if_match=intent.expected_prev_roster_etag,
                    )
                    committed_vr, committed_etag = self._fetch_full_verified_roster_from_remote(
                        vault_id=vault_id,
                        admin_pubkey_32b=keys.admin_pubkey_32b,
                        rdk_32b=keys.rdk_32b,
                        prev_checkpoint=None,
                    )
                    committed_etag = put_res.etag or committed_etag
                    self._backend.update_handover_intent_state(intent.intent_id, "ROSTER_COMMITTED")
                except (
                    S3PreconditionFailedError,
                    S3ConditionalConflictError,
                    S3AmbiguousWriteError,
                ):
                    remote_vr, remote_etag = self._fetch_full_verified_roster_from_remote(
                        vault_id=vault_id,
                        admin_pubkey_32b=keys.admin_pubkey_32b,
                        rdk_32b=keys.rdk_32b,
                        prev_checkpoint=None,
                    )
                    r_gen = remote_vr.roster.roster_generation

            if committed_vr is None:
                if r_gen == intent.target_roster_generation:
                    if remote_vr.roster_digest == intent.target_roster_digest:
                        # Branch 1: our exact handover won!
                        committed_vr = remote_vr
                        committed_etag = remote_etag
                        self._backend.update_handover_intent_state(
                            intent.intent_id, "ROSTER_COMMITTED"
                        )
                    else:
                        # Branch 5: competing update took target_roster_generation!
                        self._backend.update_handover_intent_state(intent.intent_id, "ABORTED")
                        self._staging.remove_wal_dir(f"handover/{intent.intent_id}")
                        raise S3TrustError(
                            "Competing roster update took target generation",
                            code="HANDOVER_CONFLICT_SUPERSEDED",
                        )
                elif r_gen > intent.target_roster_generation:
                    # Check archive at target_roster_generation!
                    arc_key = roster_archive_rel_key(intent.target_roster_generation)
                    arc_obj = self._store.get_object(arc_key, max_bytes=S3_CONTROL_MAX_GET_BYTES)
                    if arc_obj is None:
                        raise S3TrustError(
                            f"Missing roster archive {arc_key} during handover adjudication",
                            code="ROSTER_CHAIN_BROKEN",
                        )
                    _, arc_plain = self._crypto.open_lpe2(
                        arc_obj.body,
                        vault_id=vault_id,
                        rel_key=arc_key,
                        expected_signer_kind=LPE2_SIGNER_ADMIN,
                        expected_signer_slot_id_hex=_ADMIN_SLOT_HEX,
                        signer_pubkey_32b=keys.admin_pubkey_32b,
                        rdk=keys.rdk_32b,
                    )
                    arc_digest = self._crypto.sha256_hex(
                        DeviceRoster.from_bytes(arc_plain).to_canonical_bytes()
                    )
                    if arc_digest != intent.target_roster_digest:
                        # Branch 5: competing update took target_roster_generation!
                        self._backend.update_handover_intent_state(intent.intent_id, "ABORTED")
                        self._staging.remove_wal_dir(f"handover/{intent.intent_id}")
                        raise S3TrustError(
                            "Competing roster update superseded handover intent",
                            code="HANDOVER_CONFLICT_SUPERSEDED",
                        )
                    if remote_vr.roster.active_primary_slot_id == intent.to_slot_id:
                        # Branch 2: our handover won AND we are still active primary!
                        committed_vr = remote_vr
                        committed_etag = remote_etag
                        self._backend.update_handover_intent_state(
                            intent.intent_id, "ROSTER_COMMITTED"
                        )
                    else:
                        # Branch 3 (T04!): our G11 won, then G12 advanced to T3 -> SUPERSEDED!
                        # NEVER delete keystore keys and NEVER bind writable primary!
                        self._backend.update_handover_intent_state(intent.intent_id, "SUPERSEDED")
                        self._staging.remove_wal_dir(f"handover/{intent.intent_id}")
                        return S3HandoverReport(
                            mode=intent.mode,
                            from_slot_id=intent.from_slot_id,
                            to_slot_id=intent.to_slot_id,
                            from_term=intent.from_term,
                            to_term=intent.to_term,
                            roster_generation=remote_vr.roster.roster_generation,
                            roster_digest=remote_vr.roster_digest,
                            old_primary_final_head=None,
                            old_primary_final_snapshot_ref=None,
                            restore_report=None,
                            status="superseded",
                        )
                else:
                    raise S3TrustError(
                        f"Remote roster generation {r_gen} regressed below expected {intent.expected_prev_roster_generation}",
                        code="ROSTER_ROLLBACK_DETECTED",
                    )

        # Step B: Bind new primary locally when ROSTER_COMMITTED (re-verify still active primary first!).
        cur_intent = self._backend.get_active_handover_intent(vault_id) or intent
        if committed_vr is None:
            committed_vr, committed_etag = self._fetch_full_verified_roster_from_remote(
                vault_id=vault_id,
                admin_pubkey_32b=keys.admin_pubkey_32b,
                rdk_32b=keys.rdk_32b,
                prev_checkpoint=None,
            )
            if committed_vr.roster.active_primary_slot_id != intent.to_slot_id:
                self._backend.update_handover_intent_state(intent.intent_id, "SUPERSEDED")
                self._staging.remove_wal_dir(f"handover/{intent.intent_id}")
                return S3HandoverReport(
                    mode=intent.mode,
                    from_slot_id=intent.from_slot_id,
                    to_slot_id=intent.to_slot_id,
                    from_term=intent.from_term,
                    to_term=intent.to_term,
                    roster_generation=committed_vr.roster.roster_generation,
                    roster_digest=committed_vr.roster_digest,
                    old_primary_final_head=None,
                    old_primary_final_snapshot_ref=None,
                    restore_report=None,
                    status="superseded",
                )

        if cur_intent.state == "ROSTER_COMMITTED":
            self._backend.bind_new_primary_after_handover_roster_atomic(
                intent=cur_intent,
                checkpoint=committed_vr.checkpoint,
                roster_etag=committed_etag,
                restore_mode=True,
            )

        # Step C: Execute snapshot + delta restore before marking handover COMPLETED!
        restore_report = self._restore_from_snapshot_leased(
            allow_non_empty_catchup=(intent.restore_mode == "non_empty_merge"),
            download_blobs=download_blobs,
        )
        if restore_report.restore_completed:
            self._backend.complete_handover_intent_atomic(
                intent_id=intent.intent_id,
                vault_id=vault_id,
                local_role="windows_primary",
            )
            self._device_profile.record_s3_device_name(
                vault_id=vault_id,
                instance_id=self._backend.instance_id,
                device_name=self._device_profile.get_local_device_name(),
                role="windows_primary",
            )
            self._coordinator.set_s3_enabled(True)
            self._staging.remove_wal_dir(f"handover/{intent.intent_id}")
            status: Literal["completed", "superseded", "restoring_pending"] = "completed"
        else:
            status = "restoring_pending"

        return S3HandoverReport(
            mode=intent.mode,
            from_slot_id=intent.from_slot_id,
            to_slot_id=intent.to_slot_id,
            from_term=intent.from_term,
            to_term=intent.to_term,
            roster_generation=committed_vr.roster.roster_generation,
            roster_digest=committed_vr.roster_digest,
            old_primary_final_head=None,
            old_primary_final_snapshot_ref=None,
            restore_report=restore_report,
            status=status,
        )

    def _discover_emergency_cutoff(
        self,
        *,
        verified_roster: VerifiedRoster,
        target_entry: RosterDeviceEntry,
        keys: S3KeyMaterial,
    ) -> tuple[FrozenSlotHead | None, SnapshotAuthorizedRef | None]:
        """Multi-anchor cutoff discovery for emergency primary/mobile revocation."""
        vault_id = verified_roster.roster.vault_id
        # Anchor 1: Snapshot baseline (for windows_primary, its own term latest; for mobile, newest primary snapshot!).
        snap_header: VerifiedSnapshotHeader | None = None
        snap_ref: SnapshotAuthorizedRef | None = None
        if target_entry.role == "windows_primary":
            try:
                snap_header = self._fetch_and_verify_snapshot_header(
                    verified_roster,
                    term=target_entry.cert.issued_term,
                    expected_snapshot_ref=None,
                    allow_historical_term=(
                        target_entry.cert.issued_term < verified_roster.roster.primary_term
                    ),
                    keys=keys,
                )
                snap_ref = SnapshotAuthorizedRef(
                    primary_term=snap_header.term,
                    snapshot_id=snap_header.snapshot_id,
                    meta_digest=snap_header.meta_digest,
                )
            except (S3NotFoundError, S3TrustError, S3CryptoError):
                snap_header = None
                snap_ref = None
        else:
            try:
                snap_header = self._resolve_best_authorized_snapshot_header(
                    verified_roster, keys=keys
                )
                if snap_header is not None:
                    snap_ref = SnapshotAuthorizedRef(
                        primary_term=snap_header.term,
                        snapshot_id=snap_header.snapshot_id,
                        meta_digest=snap_header.meta_digest,
                    )
            except (S3NotFoundError, S3TrustError, S3CryptoError):
                snap_header = None
                snap_ref = None

        # Verify ALL snapshot parts before trusting snap_header as an emergency cutoff anchor!
        if snap_header is not None:
            try:
                for p_ref in snap_header.meta.parts:
                    p_obj = self._store.get_object(
                        p_ref.rel_key, max_bytes=S3_SNAPSHOT_PART_MAX_ENVELOPE_BYTES
                    )
                    if p_obj is None:
                        raise S3NotFoundError(
                            f"Snapshot part {p_ref.rel_key} missing", code="SNAPSHOT_PART_MISSING"
                        )
                    _ = verify_snapshot_part(
                        snap_header,
                        part_index=p_ref.index,
                        part_envelope=p_obj.body,
                        rdk=keys.rdk_32b,
                        crypto=self._crypto,
                    )
            except (S3NotFoundError, S3TrustError, S3CryptoError):
                snap_header = None
                snap_ref = None

        snap_cov = (
            snap_header.meta.covered_by_slot(target_entry.slot_id)
            if snap_header is not None
            else None
        )

        # Anchor 2: Remote slot manifest.lpe
        mkey = device_manifest_rel_key(target_entry.slot_id)
        mobj = self._store.get_object(mkey, max_bytes=S3_CONTROL_MAX_GET_BYTES)
        manifest: DeviceManifestPayload | None = None
        manifest_digest: Sha256Hex | None = None
        if mobj is not None:
            try:
                auth = verify_and_authorize_active_envelope(
                    mobj.body,
                    rel_key=mkey,
                    object_kind=S3ObjectKind.DEVICE_MANIFEST,
                    verified_roster=verified_roster,
                    rdk=keys.rdk_32b,
                    crypto=self._crypto,
                )
                cand = DeviceManifestPayload.from_bytes(auth.plaintext)
                self._validate_manifest_bindings(vault_id, target_entry, verified_roster, cand)
                manifest = cand
                manifest_digest = self._crypto.sha256_hex(cand.to_canonical_bytes())
            except (S3TrustError, S3CryptoError, ValidationError):
                manifest = None

        own_snapshot_ref = snap_ref if target_entry.role == "windows_primary" else None

        if manifest is not None:
            if manifest.through_seq == 0:
                return (
                    FrozenSlotHead(
                        checkpoint=CommitCheckpoint.genesis(),
                        last_manifest_generation=manifest.manifest_generation,
                        last_manifest_digest=manifest_digest,
                        device_name=manifest.device_name,
                        proof_kind="genesis_chain",
                        recovery_baseline_ref=None,
                    ),
                    own_snapshot_ref,
                )
            if manifest.last_commit_id is None or manifest.last_commit_digest is None:
                raise S3TrustError(
                    "Non-genesis manifest missing last_commit_id or last_commit_digest",
                    code="INVALID_MANIFEST",
                )
            # Try full genesis chain first!
            gen_ok, _ = self._verify_slot_suffix_to_stop(
                vault_id=vault_id,
                keys=keys,
                verified_roster=verified_roster,
                entry=target_entry,
                head_commit_id=manifest.last_commit_id,
                head_commit_digest=manifest.last_commit_digest,
                head_through_seq=manifest.through_seq,
                stop_seq=0,
                stop_commit_id=None,
                stop_commit_digest=None,
            )
            if gen_ok:
                return (
                    FrozenSlotHead(
                        checkpoint=CommitCheckpoint(
                            through_seq=manifest.through_seq,
                            last_commit_id=manifest.last_commit_id,
                            last_commit_digest=manifest.last_commit_digest,
                        ),
                        last_manifest_generation=manifest.manifest_generation,
                        last_manifest_digest=manifest_digest,
                        device_name=manifest.device_name,
                        proof_kind="genesis_chain",
                        recovery_baseline_ref=None,
                    ),
                    own_snapshot_ref,
                )
            # Fall back to snapshot_baseline suffix walk (stopping at snap_cov without reading snap_cov!).
            if (
                snap_ref is not None
                and snap_cov is not None
                and manifest.through_seq >= snap_cov.through_seq
            ):
                suf_ok, _ = self._verify_slot_suffix_to_stop(
                    vault_id=vault_id,
                    keys=keys,
                    verified_roster=verified_roster,
                    entry=target_entry,
                    head_commit_id=manifest.last_commit_id,
                    head_commit_digest=manifest.last_commit_digest,
                    head_through_seq=manifest.through_seq,
                    stop_seq=snap_cov.through_seq,
                    stop_commit_id=snap_cov.commit_id,
                    stop_commit_digest=snap_cov.commit_digest,
                )
                if suf_ok:
                    return (
                        FrozenSlotHead(
                            checkpoint=CommitCheckpoint(
                                through_seq=manifest.through_seq,
                                last_commit_id=manifest.last_commit_id,
                                last_commit_digest=manifest.last_commit_digest,
                            ),
                            last_manifest_generation=manifest.manifest_generation,
                            last_manifest_digest=manifest_digest,
                            device_name=manifest.device_name,
                            proof_kind="snapshot_baseline",
                            recovery_baseline_ref=snap_ref,
                        ),
                        own_snapshot_ref,
                    )

        # Fallback: snapshot covered checkpoint alone (when manifest is missing or corrupt).
        if snap_ref is not None and snap_cov is not None:
            cp = (
                CommitCheckpoint(
                    through_seq=snap_cov.through_seq,
                    last_commit_id=snap_cov.commit_id,
                    last_commit_digest=snap_cov.commit_digest,
                )
                if snap_cov.through_seq >= 1
                else CommitCheckpoint.genesis()
            )
            return (
                FrozenSlotHead(
                    checkpoint=cp,
                    last_manifest_generation=snap_cov.manifest_generation,
                    last_manifest_digest=snap_cov.manifest_digest,
                    device_name=snap_cov.device_name,
                    proof_kind="snapshot_baseline",
                    recovery_baseline_ref=snap_ref,
                ),
                own_snapshot_ref,
            )

        return None, own_snapshot_ref

    # -----------------------------------------------------------------------
    # Mobile / Device Slot Admin (Register, Retire, Revoke)
    # -----------------------------------------------------------------------

    def register_device_slot(
        self,
        *,
        new_instance_id: InstanceId,
        proven_public_key: bytes | None = None,
        role: SyncRole = "mobile_client",
        rk_16b: bytes,
        passphrase: str | None = None,
        new_slot_id: str | None = None,
    ) -> tuple[str, bytes, bytes, VerifiedRoster]:
        """Admin-sign a new device slot into Roster v3 (returns slot_id, dev_seed, dev_pub, roster)."""
        if role != "mobile_client":
            raise ValidationError(
                "Use handover_primary_normal or handover_primary_emergency_revoke to change windows_primary",
                code="USE_HANDOVER_FOR_PRIMARY",
            )
        with self._coordinator.s3_lease(f"s3-register-slot:{self._backend.instance_id}"):
            st = self._require_state()
            vault_id = _require_vault_id(st)
            bucket_fp = _require_bucket_fp(st)
            keys = self._load_keys_verified(st)
            _, _, _, admin_seed_buf = self._unwrap_transient_admin_seed_from_remote(
                expected_vault_id=vault_id,
                expected_admin_pubkey_32b=keys.admin_pubkey_32b,
                rk_16b=rk_16b,
                passphrase=passphrase,
            )
            try:
                cp_pair = self._backend.get_roster_checkpoint(vault_id)
                prev_cp = cp_pair[0] if cp_pair is not None else None
                vr, prev_etag = self._fetch_full_verified_roster_from_remote(
                    vault_id=vault_id,
                    admin_pubkey_32b=keys.admin_pubkey_32b,
                    rdk_32b=keys.rdk_32b,
                    prev_checkpoint=prev_cp,
                )
                prev_roster = vr.roster
                slot_id = new_slot_id or _slot_id_from_uuid()
                if proven_public_key is None:
                    dev_seed, dev_pub = self._crypto.generate_ed25519_keypair()
                else:
                    dev_seed, dev_pub = b"", proven_public_key
                cert = issue_device_cert(
                    vault_id=vault_id,
                    slot_id=slot_id,
                    instance_id=new_instance_id,
                    device_pubkey_b64=encode_strict_base64(dev_pub),
                    role="mobile_client",
                    issued_term=prev_roster.primary_term,
                    admin_seed_32b=bytes(admin_seed_buf),
                    crypto=self._crypto,
                )
                next_devices = [_upgrade_entry_to_v3(d) for d in prev_roster.devices]
                next_devices.append(
                    RosterDeviceEntry(
                        slot_id=slot_id,
                        instance_id=new_instance_id,
                        role="mobile_client",
                        device_pubkey_b64=cert.device_pubkey_b64,
                        status="active",
                        cert=cert,
                        entry_format="v3",
                    )
                )
                next_roster = DeviceRoster(
                    format=S3_ROSTER_FORMAT_V3,
                    vault_id=vault_id,
                    protocol_version=SYNC_PROTOCOL_VERSION,
                    schema_version=S3_SCHEMA_VERSION,
                    registered_tables_hash=self.registered_tables_hash,
                    roster_generation=prev_roster.roster_generation + 1,
                    prev_roster_digest=vr.roster_digest,
                    primary_term=prev_roster.primary_term,
                    active_primary_slot_id=prev_roster.active_primary_slot_id,
                    devices=tuple(next_devices),
                )
                prev_env = self._store.get_object(
                    DEVICE_ROSTER_REL_KEY, max_bytes=S3_CONTROL_MAX_GET_BYTES
                )
                if prev_env is None:
                    raise S3NotFoundError(
                        "Remote device_roster.lpe vanished", code="ROSTER_MISSING"
                    )
                new_etag, next_vr = publish_roster_update_safely(
                    self._store,
                    current_verified=vr,
                    current_head_etag=prev_env.etag or prev_etag,
                    next_roster=next_roster,
                    admin_seed_32b=bytes(admin_seed_buf),
                    expected_admin_pubkey_bytes=keys.admin_pubkey_32b,
                    rdk=keys.rdk_32b,
                    crypto=self._crypto,
                )
                self._backend.save_roster_checkpoint(
                    vault_id=vault_id,
                    bucket_fingerprint=bucket_fp,
                    checkpoint=next_vr.checkpoint,
                    roster_etag=new_etag,
                )
                return slot_id, dev_seed, dev_pub, next_vr
            finally:
                _zero_bytearray(admin_seed_buf)

    def retire_mobile_slot(
        self,
        *,
        retirement_ticket: DeviceRetirementTicket,
        rk_16b: bytes,
        passphrase: str | None = None,
    ) -> VerifiedRoster:
        """Retire an active mobile_client slot using its signed DeviceRetirementTicket."""
        with self._coordinator.s3_lease(f"s3-retire-mobile:{self._backend.instance_id}"):
            st = self._require_state()
            vault_id = _require_vault_id(st)
            bucket_fp = _require_bucket_fp(st)
            keys = self._load_keys_verified(st)
            _, _, _, admin_seed_buf = self._unwrap_transient_admin_seed_from_remote(
                expected_vault_id=vault_id,
                expected_admin_pubkey_32b=keys.admin_pubkey_32b,
                rk_16b=rk_16b,
                passphrase=passphrase,
            )
            try:
                cp_pair = self._backend.get_roster_checkpoint(vault_id)
                prev_cp = cp_pair[0] if cp_pair is not None else None
                vr, prev_etag = self._fetch_full_verified_roster_from_remote(
                    vault_id=vault_id,
                    admin_pubkey_32b=keys.admin_pubkey_32b,
                    rdk_32b=keys.rdk_32b,
                    prev_checkpoint=prev_cp,
                )
                verify_retirement_ticket(
                    retirement_ticket,
                    verified_roster=vr,
                    expected_slot_id=retirement_ticket.slot_id,
                    expected_role="mobile_client",
                    crypto=self._crypto,
                )
                if retirement_ticket.role != "mobile_client":
                    raise S3TrustError(
                        "retire_mobile_slot requires a mobile_client retirement ticket",
                        code="INVALID_RETIRE_TICKET",
                    )
                prev_roster = vr.roster
                next_devices: list[RosterDeviceEntry] = []
                for d in prev_roster.devices:
                    if d.slot_id == retirement_ticket.slot_id:
                        next_devices.append(
                            RosterDeviceEntry(
                                slot_id=d.slot_id,
                                instance_id=d.instance_id,
                                role=d.role,
                                device_pubkey_b64=d.device_pubkey_b64,
                                status="retired",
                                cert=d.cert,
                                final_head=retirement_ticket.to_frozen_head(),
                                final_snapshot_ref=None,
                                entry_format="v3",
                            )
                        )
                    else:
                        next_devices.append(_upgrade_entry_to_v3(d))
                next_roster = DeviceRoster(
                    format=S3_ROSTER_FORMAT_V3,
                    vault_id=vault_id,
                    protocol_version=SYNC_PROTOCOL_VERSION,
                    schema_version=S3_SCHEMA_VERSION,
                    registered_tables_hash=self.registered_tables_hash,
                    roster_generation=prev_roster.roster_generation + 1,
                    prev_roster_digest=vr.roster_digest,
                    primary_term=prev_roster.primary_term,
                    active_primary_slot_id=prev_roster.active_primary_slot_id,
                    devices=tuple(next_devices),
                )
                prev_env = self._store.get_object(
                    DEVICE_ROSTER_REL_KEY, max_bytes=S3_CONTROL_MAX_GET_BYTES
                )
                if prev_env is None:
                    raise S3NotFoundError(
                        "Remote device_roster.lpe vanished", code="ROSTER_MISSING"
                    )
                new_etag, next_vr = publish_roster_update_safely(
                    self._store,
                    current_verified=vr,
                    current_head_etag=prev_env.etag or prev_etag,
                    next_roster=next_roster,
                    admin_seed_32b=bytes(admin_seed_buf),
                    expected_admin_pubkey_bytes=keys.admin_pubkey_32b,
                    rdk=keys.rdk_32b,
                    crypto=self._crypto,
                )
                self._backend.save_roster_checkpoint(
                    vault_id=vault_id,
                    bucket_fingerprint=bucket_fp,
                    checkpoint=next_vr.checkpoint,
                    roster_etag=new_etag,
                )
                return next_vr
            finally:
                _zero_bytearray(admin_seed_buf)

    def revoke_mobile_slot(
        self,
        *,
        slot_id: str,
        rk_16b: bytes,
        passphrase: str | None = None,
        allow_empty_cutoff: bool = False,
    ) -> VerifiedRoster:
        """Emergency-revoke an active mobile_client slot with genesis or snapshot_baseline cutoff."""
        with self._coordinator.s3_lease(f"s3-revoke-mobile:{self._backend.instance_id}"):
            st = self._require_state()
            vault_id = _require_vault_id(st)
            bucket_fp = _require_bucket_fp(st)
            keys = self._load_keys_verified(st)
            _, _, _, admin_seed_buf = self._unwrap_transient_admin_seed_from_remote(
                expected_vault_id=vault_id,
                expected_admin_pubkey_32b=keys.admin_pubkey_32b,
                rk_16b=rk_16b,
                passphrase=passphrase,
            )
            try:
                cp_pair = self._backend.get_roster_checkpoint(vault_id)
                prev_cp = cp_pair[0] if cp_pair is not None else None
                vr, prev_etag = self._fetch_full_verified_roster_from_remote(
                    vault_id=vault_id,
                    admin_pubkey_32b=keys.admin_pubkey_32b,
                    rdk_32b=keys.rdk_32b,
                    prev_checkpoint=prev_cp,
                )
                prev_roster = vr.roster
                target = prev_roster.device_by_slot(slot_id)
                if target is None or target.role != "mobile_client" or target.status != "active":
                    raise S3TrustError(
                        f"Slot {slot_id} is not an active mobile_client",
                        code="INVALID_MOBILE_SLOT",
                    )
                final_head, _ = self._discover_emergency_cutoff(
                    verified_roster=vr,
                    target_entry=target,
                    keys=keys,
                )
                if final_head is None and not allow_empty_cutoff:
                    raise ValidationError(
                        "No verifiable remote cutoff found for mobile revocation; "
                        "pass allow_empty_cutoff=True to confirm empty cutoff",
                        code="EMPTY_CUTOFF_CONFIRMATION_REQUIRED",
                    )
                next_devices: list[RosterDeviceEntry] = []
                for d in prev_roster.devices:
                    if d.slot_id == slot_id:
                        next_devices.append(
                            RosterDeviceEntry(
                                slot_id=d.slot_id,
                                instance_id=d.instance_id,
                                role=d.role,
                                device_pubkey_b64=d.device_pubkey_b64,
                                status="revoked",
                                cert=d.cert,
                                final_head=final_head,
                                final_snapshot_ref=None,
                                entry_format="v3",
                            )
                        )
                    else:
                        next_devices.append(_upgrade_entry_to_v3(d))
                next_roster = DeviceRoster(
                    format=S3_ROSTER_FORMAT_V3,
                    vault_id=vault_id,
                    protocol_version=SYNC_PROTOCOL_VERSION,
                    schema_version=S3_SCHEMA_VERSION,
                    registered_tables_hash=self.registered_tables_hash,
                    roster_generation=prev_roster.roster_generation + 1,
                    prev_roster_digest=vr.roster_digest,
                    primary_term=prev_roster.primary_term,
                    active_primary_slot_id=prev_roster.active_primary_slot_id,
                    devices=tuple(next_devices),
                )
                prev_env = self._store.get_object(
                    DEVICE_ROSTER_REL_KEY, max_bytes=S3_CONTROL_MAX_GET_BYTES
                )
                if prev_env is None:
                    raise S3NotFoundError(
                        "Remote device_roster.lpe vanished", code="ROSTER_MISSING"
                    )
                new_etag, next_vr = publish_roster_update_safely(
                    self._store,
                    current_verified=vr,
                    current_head_etag=prev_env.etag or prev_etag,
                    next_roster=next_roster,
                    admin_seed_32b=bytes(admin_seed_buf),
                    expected_admin_pubkey_bytes=keys.admin_pubkey_32b,
                    rdk=keys.rdk_32b,
                    crypto=self._crypto,
                )
                self._backend.save_roster_checkpoint(
                    vault_id=vault_id,
                    bucket_fingerprint=bucket_fp,
                    checkpoint=next_vr.checkpoint,
                    roster_etag=new_etag,
                )
                return next_vr
            finally:
                _zero_bytearray(admin_seed_buf)

    # -----------------------------------------------------------------------
    # Isolated Historical Divergence Rebuild (T03 — ZERO Heuristic Auto-Reimport!)
    # -----------------------------------------------------------------------

    def rejoin_after_historical_divergence(
        self,
        *,
        pre_merge_receipt: PreMergeSafetyBackupReceipt,
        replacement_slot_id: str | None = None,
        replacement_device_seed_32b: bytes | None = None,
    ) -> S3DivergenceRejoinReport:
        """Isolated slotless read-only rebuild + quarantine archive + atomic swap + own-slot rebind."""
        if self._isolated_rebuild_executor is None:
            raise ValidationError(
                "isolated_rebuild_executor is required for historical divergence rebuild",
                code="DIVERGENCE_REBUILD_NOT_WIRED",
            )
        with self._coordinator.s3_lease(f"s3-divergence-rebuild:{self._backend.instance_id}"):
            st = self._require_state()
            keys = self._load_keys_verified(st)
            rep_pub = (
                self._crypto.ed25519_pubkey_from_seed(replacement_device_seed_32b)
                if replacement_device_seed_32b is not None
                else None
            )

            def _verify_own_slot_remote(
                latest_cp: RosterCheckpoint,
                old_slot_id: str,
                old_instance_id: InstanceId,
            ) -> tuple[
                bool,
                int,
                str | None,
                Sha256Hex | None,
                int,
                str | None,
                Sha256Hex | None,
                str | None,
            ]:
                entry = latest_cp.verified_roster.device_by_slot(old_slot_id)
                if (
                    entry is None
                    or entry.status != "active"
                    or entry.instance_id != old_instance_id
                    or keys.device_pubkey_32b is None
                    or entry.device_pubkey_b64 != encode_strict_base64(keys.device_pubkey_32b)
                ):
                    return False, 0, None, None, 0, None, None, None
                mkey = device_manifest_rel_key(old_slot_id)
                mobj = self._store.get_object(mkey, max_bytes=S3_CONTROL_MAX_GET_BYTES)
                if mobj is None:
                    return True, 0, None, None, 0, None, None, None
                vr = VerifiedRoster(
                    roster=latest_cp.verified_roster,
                    roster_digest=latest_cp.roster_digest,
                    checkpoint=latest_cp,
                    unchanged=True,
                )
                auth = verify_and_authorize_active_envelope(
                    mobj.body,
                    rel_key=mkey,
                    object_kind=S3ObjectKind.DEVICE_MANIFEST,
                    verified_roster=vr,
                    rdk=keys.rdk_32b,
                    crypto=self._crypto,
                )
                mp = DeviceManifestPayload.from_bytes(auth.plaintext)
                return (
                    True,
                    mp.manifest_generation,
                    mobj.etag or "",
                    self._crypto.sha256_hex(mobj.body),
                    mp.through_seq,
                    mp.last_commit_id,
                    mp.last_commit_digest,
                    mp.device_name,
                )

            if replacement_slot_id is not None and replacement_device_seed_32b is not None:
                rep_key_ref = f"vault:{keys.vault_id}:slot:{replacement_slot_id}"
                self._key_store.save(
                    rep_key_ref,
                    S3KeyMaterial(
                        vault_id=keys.vault_id,
                        rdk_32b=keys.rdk_32b,
                        admin_pubkey_32b=keys.admin_pubkey_32b,
                        local_slot_id=replacement_slot_id,
                        device_seed_32b=replacement_device_seed_32b,
                        device_pubkey_32b=rep_pub,
                    ),
                )

            return self._backend.run_isolated_divergence_rebuild(
                pre_merge_receipt=pre_merge_receipt,
                rebuild_executor=self._isolated_rebuild_executor,
                replacement_slot_id=replacement_slot_id,
                replacement_device_seed_32b=replacement_device_seed_32b,
                replacement_device_pubkey_32b=rep_pub,
                verify_own_slot_remote_fn=_verify_own_slot_remote,
            )
