from __future__ import annotations

import base64
import hashlib
import json
import os
import shutil
import sqlite3
import stat as stat_mod
import threading
from collections.abc import Callable, Iterable, Mapping, Sequence
from pathlib import Path
from typing import Any, BinaryIO, Literal, cast

from lifeprism.contexts.sync.domain.models import BatchApplyResult, SyncChangesBatch
from lifeprism.contexts.sync.domain.s3_models import (
    DEVICE_ROSTER_REL_KEY,
    LPE2_ADMIN_SLOT_BYTES,
    LPE2_SIGNER_ADMIN,
    DeviceRoster,
    RosterCheckpoint,
    RosterDeviceEntry,
    S3CapabilityReport,
    S3Config,
    S3KeyStoreUnavailableError,
    S3RecoveryProofKind,
    S3TrustError,
    SnapshotAuthorizedRef,
    SnapshotCoveredCheckpoint,
    SnapshotMeta,
    SnapshotRequiredBlob,
    VaultHeader,
    compute_snapshot_required_blobs_digest,
    encode_strict_base64,
    require_hex32,
)
from lifeprism.contexts.sync.domain.s3_ports import SyncCryptoPort
from lifeprism.contexts.sync.domain.s3_wal import (
    BackupVerifyMode,
    DeviceSegmentPayload,
    PreMergeSafetyBackupReceipt,
    PublishSegmentSlice,
    PublishSnapshotBundle,
    S3AcceptedCreationWire,
    S3BackupStatus,
    S3BackupVerificationRecord,
    S3BlobDirection,
    S3BlobPartition,
    S3BlobTaskRecord,
    S3BlobTaskState,
    S3DeviceCursorRecord,
    S3DivergenceRejoinReport,
    S3FrozenSnapshotPartEntry,
    S3HandoverFreezeState,
    S3HandoverIntentRecord,
    S3HandoverIntentState,
    S3HandoverMode,
    S3HandoverRestoreMode,
    S3InitState,
    S3KeyMaterial,
    S3KeyStoreMigrationState,
    S3KeyStorePort,
    S3ObservedHeadKind,
    S3OutboxWalRecord,
    S3RequiredBlobDecl,
    S3RestorePhase,
    S3RestoreStateRecord,
    S3SnapshotPublishIntentRecord,
    S3SnapshotPublishIntentState,
    S3SnapshotRestoreReport,
    S3SnapshotStateRecord,
    S3SyncStateRecord,
    S3UploadedBlobRecord,
    S3WalKind,
    S3WalSegmentEntry,
    S3WalState,
    SideEffectReconcileReport,
    SnapshotCopyCaptureResult,
    SnapshotPartPayload,
    SnapshotRestoreVerificationSummary,
    compute_bucket_fingerprint,
)
from lifeprism.contexts.sync.infra.outbox import SyncPublishOutboxStore
from lifeprism.contexts.sync.infra.sqlite_sync_store import (
    SqliteSyncStore,
    recompute_inbound_watermark_in_tx,
)
from lifeprism.infra.db import (
    AcceptedMobileTypeCreationRecord,
    ActiveBlobRef,
    Database,
    SqliteBlobReferenceProvider,
    SqliteSyncTableAdapter,
)
from lifeprism.shared import (
    ConflictError,
    DataIntegrityError,
    InstanceId,
    Sha256Hex,
    SyncApplyContext,
    SyncRole,
    SyncRow,
    UtcTimestamp,
    ValidationError,
    canonical_json_value,
    format_utc_us,
    new_uuid7,
    require_identifier,
    sha256_text,
    validate_sha256,
)

# ---------------------------------------------------------------------------
# Key Stores & Pre-Merge Backup Verifier
# ---------------------------------------------------------------------------


class InMemoryS3KeyStore:
    """Thread-safe in-memory S3KeyStorePort implementation for deterministic testing."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._items: dict[str, S3KeyMaterial] = {}

    def save(self, key_ref: str, material: S3KeyMaterial) -> None:
        checked = require_identifier(key_ref, "key_ref")
        with self._lock:
            self._items[checked] = material

    def load(self, key_ref: str) -> S3KeyMaterial | None:
        checked = require_identifier(key_ref, "key_ref")
        with self._lock:
            return self._items.get(checked)

    def delete(self, key_ref: str) -> None:
        checked = require_identifier(key_ref, "key_ref")
        with self._lock:
            self._items.pop(checked, None)


class LocalFileS3KeyStore:
    """Durable file-backed S3KeyStorePort outside SQLite (Phase 5 wraps with WindowsVault DPAPI)."""

    def __init__(self, root_dir: Path) -> None:
        self._root = root_dir.expanduser().resolve()
        self._root.mkdir(parents=True, exist_ok=True)
        self._lock = threading.Lock()

    def _path_for(self, key_ref: str) -> Path:
        checked = require_identifier(key_ref, "key_ref")
        digest = hashlib.sha256(checked.encode("utf-8")).hexdigest()
        target = self._root / f"{digest}.key.json"
        if target.is_symlink():
            raise DataIntegrityError("Symlink forbidden in key store", code="KEYSTORE_SYMLINK")
        return target

    def save(self, key_ref: str, material: S3KeyMaterial) -> None:
        path = self._path_for(key_ref)
        payload = {
            "vault_id": material.vault_id,
            "rdk_b64": base64.b64encode(material.rdk_32b).decode("ascii"),
            "admin_pubkey_b64": base64.b64encode(material.admin_pubkey_32b).decode("ascii"),
            "local_slot_id": material.local_slot_id,
            "device_seed_b64": (
                base64.b64encode(material.device_seed_32b).decode("ascii")
                if material.device_seed_32b is not None
                else None
            ),
            "device_pubkey_b64": (
                base64.b64encode(material.device_pubkey_32b).decode("ascii")
                if material.device_pubkey_32b is not None
                else None
            ),
        }
        raw = json.dumps(payload, separators=(",", ":"), sort_keys=True).encode("utf-8")
        with self._lock:
            tmp = path.with_suffix(".tmp")
            try:
                with tmp.open("wb") as fp:
                    fp.write(raw)
                    fp.flush()
                    os.fsync(fp.fileno())
                os.replace(tmp, path)
            finally:
                tmp.unlink(missing_ok=True)

    def load(self, key_ref: str) -> S3KeyMaterial | None:
        path = self._path_for(key_ref)
        with self._lock:
            if not path.exists():
                return None
            raw = path.read_bytes()
        obj = cast(dict[str, Any], json.loads(raw.decode("utf-8")))
        if obj.get("admin_seed_b64") is not None:
            raise DataIntegrityError(
                "Persisted S3 key material must never carry admin_seed_b64",
                code="ADMIN_SEED_PERSISTENCE_FORBIDDEN",
            )
        return S3KeyMaterial(
            vault_id=str(obj["vault_id"]),
            rdk_32b=base64.b64decode(str(obj["rdk_b64"])),
            admin_pubkey_32b=base64.b64decode(str(obj["admin_pubkey_b64"])),
            local_slot_id=(
                str(obj["local_slot_id"]) if obj.get("local_slot_id") is not None else None
            ),
            device_seed_32b=(
                base64.b64decode(str(obj["device_seed_b64"]))
                if obj.get("device_seed_b64") is not None
                else None
            ),
            device_pubkey_32b=(
                base64.b64decode(str(obj["device_pubkey_b64"]))
                if obj.get("device_pubkey_b64") is not None
                else None
            ),
        )

    def delete(self, key_ref: str) -> None:
        path = self._path_for(key_ref)
        with self._lock:
            path.unlink(missing_ok=True)


class FailClosedPreMergeBackupVerifier:
    """Verifies on-disk pre-merge safety backup manifests and active blobs strictly (fails closed)."""

    def __init__(
        self,
        backup_root_dir: Path,
        *,
        blob_providers: Sequence[SqliteBlobReferenceProvider] = (),
    ) -> None:
        self._root = backup_root_dir.expanduser().resolve()
        self._blob_providers = tuple(blob_providers)

    @property
    def providers(self) -> tuple[SqliteBlobReferenceProvider, ...]:
        return self._blob_providers

    def verify_receipt(
        self,
        receipt: Any,
        *,
        expected_instance_id: InstanceId,
        expected_sync_seq: int,
    ) -> None:
        if receipt.source_instance_id != expected_instance_id:
            raise ValidationError(
                "Pre-merge safety backup receipt instance_id mismatch",
                code="PRE_MERGE_SAFETY_BACKUP_INVALID",
            )
        if receipt.frozen_sync_seq != expected_sync_seq:
            raise ValidationError(
                f"Pre-merge safety backup frozen_sync_seq ({receipt.frozen_sync_seq}) != "
                f"current_sync_seq ({expected_sync_seq})",
                code="PRE_MERGE_SAFETY_BACKUP_STALE",
            )
        rel = Path(str(receipt.backup_dir_rel_path))
        if rel.is_absolute() or ".." in rel.parts:
            raise ValidationError(
                "Pre-merge safety backup path must be relative within backup root",
                code="PRE_MERGE_SAFETY_BACKUP_INVALID",
            )
        bundle_dir = (self._root / rel).resolve()
        if not bundle_dir.is_relative_to(self._root) or not bundle_dir.is_dir():
            raise ValidationError(
                "Pre-merge safety backup directory not found on disk",
                code="PRE_MERGE_SAFETY_BACKUP_REQUIRED",
            )
        manifest_path = bundle_dir / "manifest.json"
        if not manifest_path.is_file() or manifest_path.is_symlink():
            raise ValidationError(
                "Pre-merge safety backup manifest.json missing",
                code="PRE_MERGE_SAFETY_BACKUP_REQUIRED",
            )
        raw_manifest = manifest_path.read_bytes()
        actual_manifest_sha = hashlib.sha256(raw_manifest).hexdigest()
        if actual_manifest_sha != str(receipt.manifest_sha256):
            raise ValidationError(
                "Pre-merge safety backup manifest SHA-256 mismatch",
                code="PRE_MERGE_SAFETY_BACKUP_INVALID",
            )
        obj = cast(dict[str, Any], json.loads(raw_manifest.decode("utf-8")))
        if (
            obj.get("backup_id") != receipt.backup_id
            or obj.get("source_instance_id") != str(expected_instance_id)
            or obj.get("frozen_sync_seq") != expected_sync_seq
            or obj.get("db_sha256") != str(receipt.db_sha256)
        ):
            raise ValidationError(
                "Pre-merge safety backup manifest contents mismatch receipt",
                code="PRE_MERGE_SAFETY_BACKUP_INVALID",
            )
        db_copy = bundle_dir / "lifeprism.db"
        if not db_copy.is_file() or db_copy.is_symlink():
            raise ValidationError(
                "Pre-merge safety backup SQLite copy missing",
                code="PRE_MERGE_SAFETY_BACKUP_INVALID",
            )
        with db_copy.open("rb") as fp:
            actual_db_sha = hashlib.file_digest(fp, "sha256").hexdigest()
        if actual_db_sha != str(receipt.db_sha256):
            raise ValidationError(
                "Pre-merge safety backup SQLite copy SHA-256 mismatch",
                code="PRE_MERGE_SAFETY_BACKUP_INVALID",
            )

        # Verify backed-up lifeprism.db integrity, local_meta identity/seq, and ALL active blobs via OCP blob providers!
        required_blobs: dict[tuple[str, str], int] = {}
        try:
            ro_conn = sqlite3.connect(
                db_copy.as_uri() + "?mode=ro&immutable=1",
                uri=True,
                isolation_level=None,
            )
            ro_conn.row_factory = sqlite3.Row
            try:
                ro_conn.execute("PRAGMA query_only = ON;")
                meta_rows = {
                    str(r["key"]): str(r["value"])
                    for r in ro_conn.execute(
                        "SELECT key, value FROM local_meta WHERE key IN ('instance_id', 'current_sync_seq')"
                    ).fetchall()
                }
                if meta_rows.get("instance_id") != str(expected_instance_id):
                    raise ValidationError(
                        "Pre-merge safety backup DB instance_id mismatch",
                        code="PRE_MERGE_SAFETY_BACKUP_INVALID",
                    )
                try:
                    backed_seq = int(meta_rows.get("current_sync_seq", "-1"))
                except ValueError as exc:
                    raise ValidationError(
                        "Pre-merge safety backup DB current_sync_seq invalid",
                        code="PRE_MERGE_SAFETY_BACKUP_INVALID",
                    ) from exc
                if backed_seq != expected_sync_seq:
                    raise ValidationError(
                        f"Pre-merge safety backup DB current_sync_seq ({backed_seq}) != "
                        f"expected ({expected_sync_seq})",
                        code="PRE_MERGE_SAFETY_BACKUP_STALE",
                    )
                for provider in self._blob_providers:
                    for ref in provider.active_blob_refs(ro_conn):
                        key = (ref.partition, str(ref.sha256))
                        prev = required_blobs.get(key)
                        if prev is not None and prev != ref.size_bytes:
                            raise ValidationError(
                                f"Conflicting {ref.partition} blob size for {ref.sha256} in safety backup DB",
                                code="PRE_MERGE_SAFETY_BACKUP_INVALID",
                            )
                        required_blobs[key] = ref.size_bytes
            finally:
                ro_conn.close()
        except sqlite3.Error as exc:
            raise ValidationError(
                f"Pre-merge safety backup SQLite copy invalid or incomplete: {exc}",
                code="PRE_MERGE_SAFETY_BACKUP_INVALID",
            ) from exc

        verified_entries: list[dict[str, object]] = []
        for partition, sha in sorted(required_blobs.keys()):
            expected_size = required_blobs[(partition, sha)]
            if partition == "media":
                blob_path = bundle_dir / "media" / sha[:2] / sha
            else:
                blob_path = bundle_dir / "session" / "snapshots" / sha[:2] / sha
            if not blob_path.exists() or blob_path.is_symlink() or not blob_path.is_file():
                raise ValidationError(
                    f"Pre-merge safety backup missing active {partition} blob {sha}",
                    code="PRE_MERGE_SAFETY_BACKUP_BLOBS_INCOMPLETE",
                )
            st = blob_path.lstat()
            if not stat_mod.S_ISREG(st.st_mode) or int(st.st_size) != expected_size:
                raise ValidationError(
                    f"Pre-merge safety backup {partition} blob {sha} size mismatch",
                    code="PRE_MERGE_SAFETY_BACKUP_BLOBS_INCOMPLETE",
                )
            with blob_path.open("rb") as bfp:
                actual_sha = hashlib.file_digest(bfp, "sha256").hexdigest()
            if actual_sha != sha:
                raise ValidationError(
                    f"Pre-merge safety backup {partition} blob {sha} SHA-256 mismatch",
                    code="PRE_MERGE_SAFETY_BACKUP_BLOBS_INCOMPLETE",
                )
            verified_entries.append(
                {"partition": partition, "sha256": sha, "size_bytes": expected_size}
            )

        actual_blobs_digest = str(sha256_text(canonical_json_value(verified_entries)))
        if getattr(receipt, "blob_count", None) is not None and receipt.blob_count != len(
            verified_entries
        ):
            raise ValidationError(
                "Pre-merge safety backup blob_count mismatches verified active blobs",
                code="PRE_MERGE_SAFETY_BACKUP_BLOBS_INCOMPLETE",
            )
        if (
            getattr(receipt, "blob_files_digest", None) is not None
            and str(receipt.blob_files_digest) != actual_blobs_digest
        ):
            raise ValidationError(
                "Pre-merge safety backup blob_files_digest mismatches verified active blobs",
                code="PRE_MERGE_SAFETY_BACKUP_BLOBS_INCOMPLETE",
            )


def _load_legacy_file_keystore_entry(
    legacy_root: Path, key_ref: str
) -> tuple[Path, S3KeyMaterial] | None:
    """Read a legacy Phase 3 `.key.json` entry (stripping any legacy admin_seed_b64) for migration."""
    checked = require_identifier(key_ref, "key_ref")
    digest = hashlib.sha256(checked.encode("utf-8")).hexdigest()
    path = legacy_root.expanduser().resolve() / f"{digest}.key.json"
    if path.is_symlink():
        raise DataIntegrityError("Symlink forbidden in legacy key store", code="KEYSTORE_SYMLINK")
    if not path.exists():
        return None
    try:
        obj = cast(dict[str, Any], json.loads(path.read_text(encoding="utf-8")))
        material = S3KeyMaterial(
            vault_id=str(obj["vault_id"]),
            rdk_32b=base64.b64decode(str(obj["rdk_b64"]), validate=True),
            admin_pubkey_32b=base64.b64decode(str(obj["admin_pubkey_b64"]), validate=True),
            local_slot_id=(
                str(obj["local_slot_id"]) if obj.get("local_slot_id") is not None else None
            ),
            device_seed_32b=(
                base64.b64decode(str(obj["device_seed_b64"]), validate=True)
                if obj.get("device_seed_b64") is not None
                else None
            ),
            device_pubkey_32b=(
                base64.b64decode(str(obj["device_pubkey_b64"]), validate=True)
                if obj.get("device_pubkey_b64") is not None
                else None
            ),
        )
        return path, material
    except (OSError, ValueError, KeyError, ValidationError) as exc:
        raise DataIntegrityError(
            f"Legacy key file unreadable or invalid: {exc}",
            code="LEGACY_KEYSTORE_CORRUPT",
        ) from exc


def _wipe_and_unlink_legacy_key_file(path: Path) -> None:
    if not path.exists():
        return
    try:
        size = path.stat().st_size
        if size > 0:
            path.write_bytes(b"\x00" * size)
    except OSError:
        pass
    path.unlink(missing_ok=True)


def _validate_keystore_material_binding(
    *,
    state: S3SyncStateRecord,
    state_store: SqliteS3StateStore,
    staging: LocalS3FileStaging,
    crypto: SyncCryptoPort,
    mat: S3KeyMaterial,
) -> None:
    """Validate operational key material against current S3 state across READY, pre-READY init & slotless restore."""
    if state.vault_id is None or mat.vault_id != state.vault_id:
        raise DataIntegrityError(
            "Key material vault_id mismatches s3_sync_state", code="KEYSTORE_MIGRATION_MISMATCH"
        )
    if state.init_state in ("VAULT_PREPARED", "VAULT_CREATED", "ROSTER_PREPARED", "ROSTER_CREATED"):
        if mat.local_slot_id != state.local_slot_id or mat.device_pubkey_32b is None:
            raise DataIntegrityError(
                "Pre-READY key material missing slot/device binding",
                code="KEYSTORE_MIGRATION_MISMATCH",
            )
        if state.frozen_init_vault_rel_path is None or state.frozen_init_vault_sha256 is None:
            raise DataIntegrityError(
                "Pre-READY state missing frozen vault.json pointer",
                code="KEYSTORE_MIGRATION_MISMATCH",
            )
        vault_raw = staging.read_frozen_file(state.frozen_init_vault_rel_path)
        if vault_raw is None or crypto.sha256_hex(vault_raw) != state.frozen_init_vault_sha256:
            raise DataIntegrityError(
                "Frozen init vault.json missing or corrupted during keystore migration",
                code="KEYSTORE_MIGRATION_MISMATCH",
            )
        vh = VaultHeader.from_bytes(vault_raw)
        if vh.vault_id != mat.vault_id or vh.vault_admin_pubkey_bytes != mat.admin_pubkey_32b:
            raise DataIntegrityError(
                "Key material mismatches frozen init vault.json admin pubkey",
                code="KEYSTORE_MIGRATION_MISMATCH",
            )
        if state.init_state in ("ROSTER_PREPARED", "ROSTER_CREATED"):
            if (
                state.frozen_init_roster_rel_path is None
                or state.frozen_init_roster_sha256 is None
                or state.frozen_init_roster_digest is None
            ):
                raise DataIntegrityError(
                    "ROSTER_PREPARED/ROSTER_CREATED missing frozen roster pointers",
                    code="KEYSTORE_MIGRATION_MISMATCH",
                )
            roster_raw = staging.read_frozen_file(state.frozen_init_roster_rel_path)
            if (
                roster_raw is None
                or crypto.sha256_hex(roster_raw) != state.frozen_init_roster_sha256
            ):
                raise DataIntegrityError(
                    "Frozen init device_roster.lpe missing or corrupted during keystore migration",
                    code="KEYSTORE_MIGRATION_MISMATCH",
                )
            _, plain = crypto.open_lpe2(
                roster_raw,
                vault_id=mat.vault_id,
                rel_key=DEVICE_ROSTER_REL_KEY,
                expected_signer_kind=LPE2_SIGNER_ADMIN,
                expected_signer_slot_id_hex=LPE2_ADMIN_SLOT_BYTES.hex(),
                signer_pubkey_32b=mat.admin_pubkey_32b,
                rdk=mat.rdk_32b,
            )
            roster = DeviceRoster.from_bytes(plain)
            if crypto.sha256_hex(roster.to_canonical_bytes()) != state.frozen_init_roster_digest:
                raise DataIntegrityError(
                    "Frozen init roster digest mismatch during keystore migration",
                    code="KEYSTORE_MIGRATION_MISMATCH",
                )
            entry = roster.device_by_slot(state.local_slot_id or "")
            if entry is None or entry.device_pubkey_b64 != encode_strict_base64(
                mat.device_pubkey_32b
            ):
                raise DataIntegrityError(
                    "Key material device pubkey mismatches frozen genesis roster",
                    code="KEYSTORE_MIGRATION_MISMATCH",
                )
        return

    if state.init_state != "READY":
        raise DataIntegrityError(
            f"Unexpected init_state={state.init_state!r} with key_ref",
            code="KEYSTORE_MIGRATION_MISMATCH",
        )
    cp_pair = state_store.get_roster_checkpoint(state.vault_id)
    if cp_pair is None:
        raise DataIntegrityError(
            "READY state missing s3_roster_checkpoints during keystore migration",
            code="KEYSTORE_MIGRATION_MISMATCH",
        )
    cp = cp_pair[0]
    if state.local_slot_id is None:
        if mat.local_slot_id is not None or mat.device_seed_32b is not None:
            raise DataIntegrityError(
                "Slotless read-only key material must not carry local slot or device seed",
                code="KEYSTORE_MIGRATION_MISMATCH",
            )
        return
    entry = cp.verified_roster.device_by_slot(state.local_slot_id)
    if (
        entry is None
        or mat.local_slot_id != state.local_slot_id
        or mat.device_pubkey_32b is None
        or entry.device_pubkey_b64 != encode_strict_base64(mat.device_pubkey_32b)
    ):
        raise DataIntegrityError(
            "READY key material mismatches s3_roster_checkpoints slot binding",
            code="KEYSTORE_MIGRATION_MISMATCH",
        )


def migrate_legacy_file_keystore_if_needed(
    *,
    db: Database,
    state_store: SqliteS3StateStore,
    os_key_store: S3KeyStorePort,
    legacy_key_dir: Path,
    staging: LocalS3FileStaging,
    crypto: SyncCryptoPort,
    inject_crash_after_state: S3KeyStoreMigrationState | None = None,
) -> S3KeyStoreMigrationState | None:
    """Controlled crash-recoverable 3-state KeyStore migration (COPIED_VERIFIED -> CLEANUP_PENDING -> DONE).

    Never overwrites an already-verified OS store entry with legacy `.key.json`.
    Covers READY, all 4 pre-READY init states (VAULT_PREPARED..ROSTER_CREATED), and slotless restore.
    """
    state = state_store.get_state()
    if state is None or state.key_ref is None or state.init_state == "UNCONFIGURED":
        return None
    key_ref = state.key_ref

    with db.read() as conn:
        mig_row = conn.execute(
            "SELECT value FROM local_meta WHERE key = 's3_keystore_migration_state'"
        ).fetchone()
        mig_state = str(mig_row["value"]) if mig_row is not None else None

    if mig_state == "DONE":
        return "DONE"

    def _persist_state(new_state: S3KeyStoreMigrationState) -> None:
        with db.transaction() as conn:
            conn.execute(
                "INSERT OR REPLACE INTO local_meta(key, value) VALUES ('s3_keystore_migration_state', ?)",
                (new_state,),
            )

    legacy = _load_legacy_file_keystore_entry(legacy_key_dir, key_ref)
    existing_os = os_key_store.load(key_ref)

    if mig_state in ("COPIED_VERIFIED", "CLEANUP_PENDING"):
        if existing_os is None:
            raise S3KeyStoreUnavailableError(
                "OS KeyStore entry missing while resuming pending legacy keystore cleanup"
            )
        _validate_keystore_material_binding(
            state=state, state_store=state_store, staging=staging, crypto=crypto, mat=existing_os
        )
        if mig_state == "COPIED_VERIFIED":
            _persist_state("CLEANUP_PENDING")
            if inject_crash_after_state == "CLEANUP_PENDING":
                raise RuntimeError("Injected crash after CLEANUP_PENDING")
        if legacy is not None:
            _wipe_and_unlink_legacy_key_file(legacy[0])
        _persist_state("DONE")
        return "DONE"

    # Fresh migration check (mig_state is None).
    if existing_os is not None:
        # NEVER overwrite an already-verified OS store entry with legacy `.key.json`!
        _validate_keystore_material_binding(
            state=state, state_store=state_store, staging=staging, crypto=crypto, mat=existing_os
        )
        if legacy is not None:
            _persist_state("CLEANUP_PENDING")
            if inject_crash_after_state == "CLEANUP_PENDING":
                raise RuntimeError("Injected crash after CLEANUP_PENDING")
            _wipe_and_unlink_legacy_key_file(legacy[0])
        _persist_state("DONE")
        return "DONE"

    if legacy is None:
        return None

    legacy_path, legacy_mat = legacy
    _validate_keystore_material_binding(
        state=state, state_store=state_store, staging=staging, crypto=crypto, mat=legacy_mat
    )
    os_key_store.save(key_ref, legacy_mat)
    readback = os_key_store.load(key_ref)
    if readback != legacy_mat:
        raise S3KeyStoreUnavailableError(
            "OS KeyStore read-back verification failed during legacy keystore migration"
        )
    _persist_state("COPIED_VERIFIED")
    if inject_crash_after_state == "COPIED_VERIFIED":
        raise RuntimeError("Injected crash after COPIED_VERIFIED")
    _persist_state("CLEANUP_PENDING")
    if inject_crash_after_state == "CLEANUP_PENDING":
        raise RuntimeError("Injected crash after CLEANUP_PENDING")
    _wipe_and_unlink_legacy_key_file(legacy_path)
    _persist_state("DONE")
    return "DONE"


# ---------------------------------------------------------------------------
# Isolated `.s3-wal/` and `.s3-partial/` File Staging
# ---------------------------------------------------------------------------


class LocalS3FileStaging:
    """Isolated `.s3-wal/` & `.s3-partial/` storage implementing S3WalFileStagingPort."""

    def __init__(self, data_dir: Path) -> None:
        self._root = data_dir.expanduser().resolve()
        self._wal_root = self._root / ".s3-wal"
        self._partial_root = self._root / ".s3-partial"
        self._wal_root.mkdir(parents=True, exist_ok=True)
        self._partial_root.mkdir(parents=True, exist_ok=True)

    @property
    def data_dir(self) -> Path:
        return self._root

    @property
    def wal_root(self) -> Path:
        return self._wal_root

    @property
    def partial_root(self) -> Path:
        return self._partial_root

    def resolve_wal_path(self, rel_path: str) -> Path:
        return self._safe_resolve(self._wal_root, rel_path)

    def remove_partial_dir(self, rel_dir: str) -> None:
        target = self._safe_resolve(self._partial_root, rel_dir)
        if target == self._partial_root:
            return
        if target.exists():
            shutil.rmtree(target, ignore_errors=True)

    def _safe_resolve(self, base: Path, rel_path: str) -> Path:
        cleaned = rel_path.strip().replace("\\", "/")
        if not cleaned or cleaned.startswith("/") or ".." in cleaned.split("/"):
            raise ValidationError(
                f"Unsafe relative staging path: {rel_path!r}", code="INVALID_PATH"
            )
        target = (base / cleaned).resolve()
        if not target.is_relative_to(base):
            raise DataIntegrityError(
                f"Staging path escapes root: {rel_path!r}", code="PATH_TRAVERSAL"
            )
        if target.is_symlink() or target.is_junction():
            raise DataIntegrityError(
                f"Symlink forbidden in staging path: {rel_path!r}", code="SYMLINK_FORBIDDEN"
            )
        return target

    def resolve_partial_path(self, rel_path: str) -> Path:
        return self._safe_resolve(self._partial_root, rel_path)

    def write_frozen_file(self, rel_path: str, data: bytes) -> Sha256Hex:
        target = self._safe_resolve(self._wal_root, rel_path)
        target.parent.mkdir(parents=True, exist_ok=True)
        # Keep atomic replacement in this directory without duplicating the
        # segment filename, which can push an otherwise valid Windows path over MAX_PATH.
        tmp = target.with_name(f".{new_uuid7()}.tmp")
        try:
            with tmp.open("wb") as fp:
                fp.write(data)
                fp.flush()
                os.fsync(fp.fileno())
            os.replace(tmp, target)
        finally:
            tmp.unlink(missing_ok=True)
        return validate_sha256(hashlib.sha256(data).hexdigest())

    def read_frozen_file(self, rel_path: str) -> bytes | None:
        target = self._safe_resolve(self._wal_root, rel_path)
        try:
            with target.open("rb") as fp:
                st = os.fstat(fp.fileno())
                if not stat_mod.S_ISREG(st.st_mode):
                    return None
                return fp.read()
        except FileNotFoundError:
            return None

    def verify_frozen_file(self, rel_path: str, expected_sha256: Sha256Hex) -> bool:
        target = self._safe_resolve(self._wal_root, rel_path)
        try:
            with target.open("rb") as fp:
                st = os.fstat(fp.fileno())
                if not stat_mod.S_ISREG(st.st_mode):
                    return False
                actual = hashlib.file_digest(fp, "sha256").hexdigest()
                return actual == str(expected_sha256)
        except FileNotFoundError:
            return False

    def remove_wal_dir(self, rel_dir: str) -> None:
        target = self._safe_resolve(self._wal_root, rel_dir)
        if target == self._wal_root:
            return
        if target.exists():
            shutil.rmtree(target, ignore_errors=True)

    def stat_partial_file(self, rel_path: str) -> int:
        target = self._safe_resolve(self._partial_root, rel_path)
        try:
            st = target.lstat()
        except FileNotFoundError:
            return 0
        if not stat_mod.S_ISREG(st.st_mode):
            raise DataIntegrityError(
                f"Non-regular partial file: {rel_path!r}", code="PARTIAL_INVALID"
            )
        return int(st.st_size)

    def append_partial_bytes(self, rel_path: str, data: bytes) -> int:
        target = self._safe_resolve(self._partial_root, rel_path)
        target.parent.mkdir(parents=True, exist_ok=True)
        with target.open("ab") as fp:
            st = os.fstat(fp.fileno())
            if not stat_mod.S_ISREG(st.st_mode):
                raise DataIntegrityError(
                    f"Non-regular partial file: {rel_path!r}", code="PARTIAL_INVALID"
                )
            fp.write(data)
            fp.flush()
            return int(st.st_size + len(data))

    def truncate_partial_file(self, rel_path: str, size: int) -> None:
        target = self._safe_resolve(self._partial_root, rel_path)
        if not target.exists():
            return
        with target.open("r+b") as fp:
            fp.truncate(max(0, size))
            fp.flush()

    def delete_partial_file(self, rel_path: str) -> None:
        target = self._safe_resolve(self._partial_root, rel_path)
        target.unlink(missing_ok=True)

    def open_partial_reader(self, rel_path: str) -> BinaryIO:
        target = self._safe_resolve(self._partial_root, rel_path)
        return target.open("rb")

    def open_partial_writer(self, rel_path: str) -> BinaryIO:
        target = self._safe_resolve(self._partial_root, rel_path)
        target.parent.mkdir(parents=True, exist_ok=True)
        return target.open("wb")


# ---------------------------------------------------------------------------
# SqliteS3StateStore (8 Local-Only Tables)
# ---------------------------------------------------------------------------


def _map_state_row(r: sqlite3.Row) -> S3SyncStateRecord:
    return S3SyncStateRecord(
        config_revision=int(r["config_revision"]),
        bucket_fingerprint=(
            Sha256Hex(str(r["bucket_fingerprint"])) if r["bucket_fingerprint"] is not None else None
        ),
        vault_id=str(r["vault_id"]) if r["vault_id"] is not None else None,
        local_slot_id=str(r["local_slot_id"]) if r["local_slot_id"] is not None else None,
        local_role=cast(SyncRole, str(r["local_role"])),
        primary_term=int(r["primary_term"]),
        init_state=cast(S3InitState, str(r["init_state"])),
        key_ref=str(r["key_ref"]) if r["key_ref"] is not None else None,
        local_last_pushed_seq=int(r["local_last_pushed_seq"]),
        local_manifest_generation=int(r["local_manifest_generation"]),
        local_manifest_etag=(
            str(r["local_manifest_etag"]) if r["local_manifest_etag"] is not None else None
        ),
        local_manifest_bytes_sha256=(
            Sha256Hex(str(r["local_manifest_bytes_sha256"]))
            if r["local_manifest_bytes_sha256"] is not None
            else None
        ),
        local_last_commit_id=(
            str(r["local_last_commit_id"]) if r["local_last_commit_id"] is not None else None
        ),
        local_last_commit_digest=(
            Sha256Hex(str(r["local_last_commit_digest"]))
            if r["local_last_commit_digest"] is not None
            else None
        ),
        local_device_name_synced=(
            str(r["local_device_name_synced"])
            if r["local_device_name_synced"] is not None
            else None
        ),
        windows_primary_first_published=bool(int(r["windows_primary_first_published"])),
        frozen_init_vault_rel_path=(
            str(r["frozen_init_vault_rel_path"])
            if r["frozen_init_vault_rel_path"] is not None
            else None
        ),
        frozen_init_vault_sha256=(
            Sha256Hex(str(r["frozen_init_vault_sha256"]))
            if r["frozen_init_vault_sha256"] is not None
            else None
        ),
        frozen_init_roster_rel_path=(
            str(r["frozen_init_roster_rel_path"])
            if r["frozen_init_roster_rel_path"] is not None
            else None
        ),
        frozen_init_roster_sha256=(
            Sha256Hex(str(r["frozen_init_roster_sha256"]))
            if r["frozen_init_roster_sha256"] is not None
            else None
        ),
        frozen_init_roster_digest=(
            Sha256Hex(str(r["frozen_init_roster_digest"]))
            if r["frozen_init_roster_digest"] is not None
            else None
        ),
        frozen_init_roster_etag=(
            str(r["frozen_init_roster_etag"]) if r["frozen_init_roster_etag"] is not None else None
        ),
        read_only_restore_only=bool(int(r["read_only_restore_only"])),
        probe_config_revision=(
            int(r["probe_config_revision"]) if r["probe_config_revision"] is not None else None
        ),
        probe_bucket_fingerprint=(
            Sha256Hex(str(r["probe_bucket_fingerprint"]))
            if r["probe_bucket_fingerprint"] is not None
            else None
        ),
        last_capability_probe_at=(
            UtcTimestamp(str(r["last_capability_probe_at"]))
            if r["last_capability_probe_at"] is not None
            else None
        ),
        capability_report_json=(
            str(r["capability_report_json"]) if r["capability_report_json"] is not None else None
        ),
        remote_halt_reason=(
            str(r["remote_halt_reason"]) if r["remote_halt_reason"] is not None else None
        ),
        backup_status=cast(S3BackupStatus, str(r["backup_status"])),
        updated_at=UtcTimestamp(str(r["updated_at"])),
        handover_freeze_state=cast(S3HandoverFreezeState, str(r["handover_freeze_state"])),
        handover_freeze_ticket_json=(
            str(r["handover_freeze_ticket_json"])
            if r["handover_freeze_ticket_json"] is not None
            else None
        ),
    )


def _map_cursor_row(r: sqlite3.Row) -> S3DeviceCursorRecord:
    return S3DeviceCursorRecord(
        vault_id=str(r["vault_id"]),
        slot_id=str(r["slot_id"]),
        instance_id=InstanceId(str(r["instance_id"])),
        observed_head_kind=cast(S3ObservedHeadKind, str(r["observed_head_kind"])),
        observed_manifest_etag=(
            str(r["observed_manifest_etag"]) if r["observed_manifest_etag"] is not None else None
        ),
        observed_manifest_generation=int(r["observed_manifest_generation"]),
        observed_manifest_digest=(
            Sha256Hex(str(r["observed_manifest_digest"]))
            if r["observed_manifest_digest"] is not None
            else None
        ),
        observed_through_seq=int(r["observed_through_seq"]),
        observed_commit_id=(
            str(r["observed_commit_id"]) if r["observed_commit_id"] is not None else None
        ),
        observed_commit_digest=(
            Sha256Hex(str(r["observed_commit_digest"]))
            if r["observed_commit_digest"] is not None
            else None
        ),
        cached_manifest_json=(
            str(r["cached_manifest_json"]) if r["cached_manifest_json"] is not None else None
        ),
        applied_through_seq=int(r["applied_through_seq"]),
        applied_commit_id=(
            str(r["applied_commit_id"]) if r["applied_commit_id"] is not None else None
        ),
        applied_commit_digest=(
            Sha256Hex(str(r["applied_commit_digest"]))
            if r["applied_commit_digest"] is not None
            else None
        ),
        device_name_cached=(
            str(r["device_name_cached"]) if r["device_name_cached"] is not None else None
        ),
        updated_at=UtcTimestamp(str(r["updated_at"])),
        frozen_manifest_generation=(
            int(r["frozen_manifest_generation"])
            if r["frozen_manifest_generation"] is not None
            else None
        ),
        frozen_manifest_digest=(
            Sha256Hex(str(r["frozen_manifest_digest"]))
            if r["frozen_manifest_digest"] is not None
            else None
        ),
    )


def _map_wal_row(r: sqlite3.Row) -> S3OutboxWalRecord:
    segs_raw = cast(list[Mapping[str, object]], json.loads(str(r["segments_manifest_json"])))
    blobs_raw = cast(list[Mapping[str, object]], json.loads(str(r["required_blobs_json"])))
    return S3OutboxWalRecord(
        wal_id=str(r["wal_id"]),
        vault_id=str(r["vault_id"]),
        bucket_fingerprint=Sha256Hex(str(r["bucket_fingerprint"])),
        slot_id=str(r["slot_id"]),
        primary_term=int(r["primary_term"]),
        wal_kind=cast(S3WalKind, str(r["wal_kind"])),
        is_initial_manifest=bool(int(r["is_initial_manifest"])),
        expected_manifest_etag=(
            str(r["expected_manifest_etag"]) if r["expected_manifest_etag"] is not None else None
        ),
        expected_manifest_bytes_sha256=(
            Sha256Hex(str(r["expected_manifest_bytes_sha256"]))
            if r["expected_manifest_bytes_sha256"] is not None
            else None
        ),
        expected_manifest_generation=int(r["expected_manifest_generation"]),
        target_manifest_generation=int(r["target_manifest_generation"]),
        prev_commit_id=str(r["prev_commit_id"]) if r["prev_commit_id"] is not None else None,
        prev_commit_digest=(
            Sha256Hex(str(r["prev_commit_digest"])) if r["prev_commit_digest"] is not None else None
        ),
        target_commit_id=(
            str(r["target_commit_id"]) if r["target_commit_id"] is not None else None
        ),
        target_commit_digest=(
            Sha256Hex(str(r["target_commit_digest"]))
            if r["target_commit_digest"] is not None
            else None
        ),
        from_seq_exclusive=int(r["from_seq_exclusive"]),
        through_seq_inclusive=int(r["through_seq_inclusive"]),
        frozen_device_name=str(r["frozen_device_name"]),
        frozen_manifest_rel_path=str(r["frozen_manifest_rel_path"]),
        frozen_manifest_bytes_sha256=Sha256Hex(str(r["frozen_manifest_bytes_sha256"])),
        segments=tuple(S3WalSegmentEntry.from_dict(s) for s in segs_raw),
        required_blobs=tuple(S3RequiredBlobDecl.from_dict(b) for b in blobs_raw),
        state=cast(S3WalState, str(r["state"])),
        created_at=UtcTimestamp(str(r["created_at"])),
        updated_at=UtcTimestamp(str(r["updated_at"])),
    )


def _map_blob_task_row(r: sqlite3.Row) -> S3BlobTaskRecord:
    return S3BlobTaskRecord(
        task_id=str(r["task_id"]),
        vault_id=str(r["vault_id"]),
        bucket_fingerprint=Sha256Hex(str(r["bucket_fingerprint"])),
        direction=cast(S3BlobDirection, str(r["direction"])),
        partition=cast(S3BlobPartition, str(r["partition"])),
        plain_sha256=Sha256Hex(str(r["plain_sha256"])),
        expected_size=int(r["expected_size"]),
        blinded_rel_key=str(r["blinded_rel_key"]),
        source_verified_sha256=(
            Sha256Hex(str(r["source_verified_sha256"]))
            if r["source_verified_sha256"] is not None
            else None
        ),
        upload_id=str(r["upload_id"]) if r["upload_id"] is not None else None,
        lpb2_header_b64=str(r["lpb2_header_b64"]) if r["lpb2_header_b64"] is not None else None,
        part_layout_json=str(r["part_layout_json"]) if r["part_layout_json"] is not None else None,
        uploaded_parts_json=str(r["uploaded_parts_json"]),
        remote_etag=str(r["remote_etag"]) if r["remote_etag"] is not None else None,
        staged_rel_path=str(r["staged_rel_path"]) if r["staged_rel_path"] is not None else None,
        bytes_transferred=int(r["bytes_transferred"]),
        state=cast(S3BlobTaskState, str(r["state"])),
        last_error=str(r["last_error"]) if r["last_error"] is not None else None,
        created_at=UtcTimestamp(str(r["created_at"])),
        updated_at=UtcTimestamp(str(r["updated_at"])),
    )


def _map_uploaded_blob_row(r: sqlite3.Row) -> S3UploadedBlobRecord:
    return S3UploadedBlobRecord(
        vault_id=str(r["vault_id"]),
        bucket_fingerprint=Sha256Hex(str(r["bucket_fingerprint"])),
        partition=cast(S3BlobPartition, str(r["partition"])),
        plain_sha256=Sha256Hex(str(r["plain_sha256"])),
        blinded_rel_key=str(r["blinded_rel_key"]),
        plain_size=int(r["plain_size"]),
        ciphertext_size=int(r["ciphertext_size"]),
        remote_etag=str(r["remote_etag"]),
        full_verified=bool(int(r["full_verified"])),
        full_verified_at=(
            UtcTimestamp(str(r["full_verified_at"])) if r["full_verified_at"] is not None else None
        ),
        last_verified_at=UtcTimestamp(str(r["last_verified_at"])),
    )


def _map_backup_verification_row(r: sqlite3.Row) -> S3BackupVerificationRecord:
    return S3BackupVerificationRecord(
        verification_id=str(r["verification_id"]),
        vault_id=str(r["vault_id"]),
        bucket_fingerprint=Sha256Hex(str(r["bucket_fingerprint"])),
        roster_generation=int(r["roster_generation"]),
        roster_digest=Sha256Hex(str(r["roster_digest"])),
        checkpoint_kind=cast(Literal["commit", "snapshot"], str(r["checkpoint_kind"])),
        checkpoint_id=str(r["checkpoint_id"]),
        commit_digest=Sha256Hex(str(r["commit_digest"])),
        slot_checkpoints_json=str(r["slot_checkpoints_json"]),
        history_segments_verified=int(r["history_segments_verified"]),
        history_chain_complete=bool(int(r["history_chain_complete"])),
        required_blobs_digest=Sha256Hex(str(r["required_blobs_digest"])),
        required_blob_count=int(r["required_blob_count"]),
        verified_blob_count=int(r["verified_blob_count"]),
        missing_blob_count=int(r["missing_blob_count"]),
        corrupt_blob_count=int(r["corrupt_blob_count"]),
        missing_blobs_json=str(r["missing_blobs_json"]),
        is_complete=bool(int(r["is_complete"])),
        invalidation_reason=(
            str(r["invalidation_reason"]) if r["invalidation_reason"] is not None else None
        ),
        verified_at=UtcTimestamp(str(r["verified_at"])),
        recovery_proof_kind=cast(S3RecoveryProofKind, str(r["recovery_proof_kind"])),
        snapshot_baseline_ref_json=(
            str(r["snapshot_baseline_ref_json"])
            if r["snapshot_baseline_ref_json"] is not None
            else None
        ),
    )


def _map_restore_state_row(r: sqlite3.Row) -> S3RestoreStateRecord:
    return S3RestoreStateRecord(
        phase=cast(S3RestorePhase, str(r["phase"])),
        vault_id=str(r["vault_id"]) if r["vault_id"] is not None else None,
        bucket_fingerprint=(
            Sha256Hex(str(r["bucket_fingerprint"])) if r["bucket_fingerprint"] is not None else None
        ),
        snapshot_term=int(r["snapshot_term"]) if r["snapshot_term"] is not None else None,
        snapshot_id=str(r["snapshot_id"]) if r["snapshot_id"] is not None else None,
        snapshot_meta_digest=(
            Sha256Hex(str(r["snapshot_meta_digest"]))
            if r["snapshot_meta_digest"] is not None
            else None
        ),
        started_at=UtcTimestamp(str(r["started_at"])) if r["started_at"] is not None else None,
        updated_at=UtcTimestamp(str(r["updated_at"])),
    )


def _map_snapshot_state_row(r: sqlite3.Row) -> S3SnapshotStateRecord:
    return S3SnapshotStateRecord(
        vault_id=str(r["vault_id"]),
        bucket_fingerprint=Sha256Hex(str(r["bucket_fingerprint"])),
        last_published_term=(
            int(r["last_published_term"]) if r["last_published_term"] is not None else None
        ),
        last_published_snapshot_id=(
            str(r["last_published_snapshot_id"])
            if r["last_published_snapshot_id"] is not None
            else None
        ),
        last_published_meta_digest=(
            Sha256Hex(str(r["last_published_meta_digest"]))
            if r["last_published_meta_digest"] is not None
            else None
        ),
        last_published_latest_etag=(
            str(r["last_published_latest_etag"])
            if r["last_published_latest_etag"] is not None
            else None
        ),
        last_published_local_seq=(
            int(r["last_published_local_seq"])
            if r["last_published_local_seq"] is not None
            else None
        ),
        last_published_at=(
            UtcTimestamp(str(r["last_published_at"]))
            if r["last_published_at"] is not None
            else None
        ),
        last_restored_term=(
            int(r["last_restored_term"]) if r["last_restored_term"] is not None else None
        ),
        last_restored_snapshot_id=(
            str(r["last_restored_snapshot_id"])
            if r["last_restored_snapshot_id"] is not None
            else None
        ),
        last_restored_meta_digest=(
            Sha256Hex(str(r["last_restored_meta_digest"]))
            if r["last_restored_meta_digest"] is not None
            else None
        ),
        last_restored_at=(
            UtcTimestamp(str(r["last_restored_at"])) if r["last_restored_at"] is not None else None
        ),
        updated_at=UtcTimestamp(str(r["updated_at"])),
    )


def _map_snapshot_publish_intent_row(r: sqlite3.Row) -> S3SnapshotPublishIntentRecord:
    parts_raw = cast(list[Mapping[str, object]], json.loads(str(r["frozen_parts_manifest_json"])))
    pref_json = r["prev_snapshot_ref_json"]
    pref = (
        SnapshotAuthorizedRef.from_dict(cast(Mapping[str, object], json.loads(str(pref_json))))
        if pref_json is not None
        else None
    )
    return S3SnapshotPublishIntentRecord(
        intent_id=str(r["intent_id"]),
        vault_id=str(r["vault_id"]),
        bucket_fingerprint=Sha256Hex(str(r["bucket_fingerprint"])),
        primary_term=int(r["primary_term"]),
        snapshot_id=str(r["snapshot_id"]),
        roster_generation=int(r["roster_generation"]),
        roster_digest=Sha256Hex(str(r["roster_digest"])),
        expected_current_term_latest_etag=(
            str(r["expected_current_term_latest_etag"])
            if r["expected_current_term_latest_etag"] is not None
            else None
        ),
        prev_snapshot_ref=pref,
        target_meta_digest=Sha256Hex(str(r["target_meta_digest"])),
        target_local_seq=int(r["target_local_seq"]),
        frozen_dir_rel_path=str(r["frozen_dir_rel_path"]),
        frozen_parts=tuple(S3FrozenSnapshotPartEntry.from_dict(p) for p in parts_raw),
        frozen_meta_sha256=Sha256Hex(str(r["frozen_meta_sha256"])),
        frozen_latest_sha256=Sha256Hex(str(r["frozen_latest_sha256"])),
        state=cast(S3SnapshotPublishIntentState, str(r["state"])),
        created_at=UtcTimestamp(str(r["created_at"])),
        updated_at=UtcTimestamp(str(r["updated_at"])),
    )


def _map_handover_intent_row(r: sqlite3.Row) -> S3HandoverIntentRecord:
    return S3HandoverIntentRecord(
        intent_id=str(r["intent_id"]),
        vault_id=str(r["vault_id"]),
        bucket_fingerprint=Sha256Hex(str(r["bucket_fingerprint"])),
        config_revision=int(r["config_revision"]),
        initiator_instance_id=InstanceId(str(r["initiator_instance_id"])),
        mode=cast(S3HandoverMode, str(r["mode"])),
        restore_mode=cast(S3HandoverRestoreMode, str(r["restore_mode"])),
        pre_merge_backup_id=(
            str(r["pre_merge_backup_id"]) if r["pre_merge_backup_id"] is not None else None
        ),
        from_slot_id=str(r["from_slot_id"]),
        to_slot_id=str(r["to_slot_id"]),
        from_term=int(r["from_term"]),
        to_term=int(r["to_term"]),
        expected_prev_roster_generation=int(r["expected_prev_roster_generation"]),
        expected_prev_roster_digest=Sha256Hex(str(r["expected_prev_roster_digest"])),
        expected_prev_roster_etag=str(r["expected_prev_roster_etag"]),
        target_roster_generation=int(r["target_roster_generation"]),
        target_roster_digest=Sha256Hex(str(r["target_roster_digest"])),
        frozen_next_roster_rel_path=str(r["frozen_next_roster_rel_path"]),
        frozen_next_roster_sha256=Sha256Hex(str(r["frozen_next_roster_sha256"])),
        key_ref=str(r["key_ref"]),
        state=cast(S3HandoverIntentState, str(r["state"])),
        created_at=UtcTimestamp(str(r["created_at"])),
        updated_at=UtcTimestamp(str(r["updated_at"])),
    )


class SqliteS3StateStore:
    """Explicit-SQL persistence for all 8 local-only Phase 3 S3 state/WAL/blob/backup tables."""

    def __init__(self, db: Database) -> None:
        self._db = db

    def _now(self) -> str:
        return str(format_utc_us(self._db.clock.now_utc()))

    # ---- Cross-context Narrow Hooks ----

    def is_snapshot_upload_pinned_in_tx(self, conn: sqlite3.Connection, sha256: str) -> bool:
        """Check whether an active S3 upload lease (wal_staging/wal/snapshot) pins this snapshot."""
        row = conn.execute(
            """SELECT 1 FROM s3_blob_pins
               WHERE direction = 'upload'
                 AND partition = 'session_snapshot'
                 AND plain_sha256 = ?
                 AND state = 'active'
               LIMIT 1""",
            (sha256,),
        ).fetchone()
        return row is not None

    def active_destination_keys(self) -> tuple[str, ...]:
        """Return active S3 outbox destination keys when vault is READY and unhalted."""
        with self._db.read() as conn:
            row = conn.execute(
                """SELECT vault_id FROM s3_sync_state
                   WHERE id = 1
                     AND init_state = 'READY'
                     AND remote_halt_reason IS NULL
                     AND read_only_restore_only = 0
                     AND vault_id IS NOT NULL"""
            ).fetchone()
        if row is None:
            return ()
        return (f"s3:{row['vault_id']}",)

    # ---- State Reads & Configuration ----

    def get_state_in_tx(self, conn: sqlite3.Connection) -> S3SyncStateRecord | None:
        row = conn.execute("SELECT * FROM s3_sync_state WHERE id = 1").fetchone()
        return _map_state_row(row) if row is not None else None

    def _require_state_in_tx(self, conn: sqlite3.Connection) -> S3SyncStateRecord:
        st = self.get_state_in_tx(conn)
        if st is None:
            raise DataIntegrityError(
                "Expected s3_sync_state row after write", code="S3_STATE_MISSING"
            )
        return st

    def get_state(self) -> S3SyncStateRecord | None:
        with self._db.read() as conn:
            return self.get_state_in_tx(conn)

    def configure_bucket(
        self,
        config: S3Config,
        *,
        local_role: SyncRole = "windows_primary",
    ) -> S3SyncStateRecord:
        """Bind or update endpoint/bucket/prefix; invalidates prior capability probe."""
        fp = str(compute_bucket_fingerprint(config))
        now = self._now()
        with self._db.transaction() as conn:
            existing = self.get_state_in_tx(conn)
            if existing is None:
                conn.execute(
                    """INSERT INTO s3_sync_state (
                           id, config_revision, bucket_fingerprint, local_role,
                           init_state, read_only_restore_only, backup_status, updated_at
                       ) VALUES (1, 1, ?, ?, 'UNCONFIGURED', 1, 'unconfigured', ?)""",
                    (fp, local_role, now),
                )
            else:
                if (
                    existing.init_state != "UNCONFIGURED"
                    and existing.bucket_fingerprint is not None
                    and str(existing.bucket_fingerprint) != fp
                ):
                    raise ConflictError(
                        "Cannot switch bucket/endpoint while an active S3 vault state exists; "
                        "reset state explicitly first",
                        code="S3_BUCKET_SWITCH_REQUIRES_RESET",
                    )
                new_rev = existing.config_revision + 1
                conn.execute(
                    """UPDATE s3_sync_state
                       SET config_revision = ?,
                           bucket_fingerprint = ?,
                           local_role = ?,
                           read_only_restore_only = 1,
                           probe_config_revision = NULL,
                           probe_bucket_fingerprint = NULL,
                           last_capability_probe_at = NULL,
                           capability_report_json = NULL,
                           updated_at = ?
                       WHERE id = 1""",
                    (new_rev, fp, local_role, now),
                )
            return self._require_state_in_tx(conn)

    def record_capability_probe(
        self,
        *,
        config_revision: int,
        bucket_fingerprint: Sha256Hex,
        report: S3CapabilityReport,
    ) -> S3SyncStateRecord:
        now = self._now()
        report_json = json.dumps(
            {
                "writable": report.writable,
                "read_only_restore_only": report.read_only_restore_only,
                "put_if_none_match_supported": report.put_if_none_match_supported,
                "concurrent_create_race_safe": report.concurrent_create_race_safe,
                "put_if_match_supported": report.put_if_match_supported,
                "range_if_match_supported": report.range_if_match_supported,
                "multipart_if_none_match_supported": report.multipart_if_none_match_supported,
                "failed_checks": list(report.failed_checks),
                "detail": report.detail,
            },
            ensure_ascii=False,
            separators=(",", ":"),
        )
        with self._db.transaction() as conn:
            st = self.get_state_in_tx(conn)
            if st is None:
                raise ConflictError("S3 bucket is not configured", code="S3_NOT_CONFIGURED")
            if st.config_revision != config_revision or st.bucket_fingerprint != bucket_fingerprint:
                raise ConflictError(
                    "Capability probe does not match current S3 configuration revision/bucket",
                    code="S3_PROBE_STALE",
                )
            read_only = 0 if (report.writable and not report.read_only_restore_only) else 1
            if (
                read_only == 0
                and st.init_state != "UNCONFIGURED"
                and (st.local_slot_id is None or st.key_ref is None)
            ):
                # Read-only restore vault without bound local slot remains read-only.
                read_only = 1
            conn.execute(
                """UPDATE s3_sync_state
                   SET read_only_restore_only = ?,
                       probe_config_revision = ?,
                       probe_bucket_fingerprint = ?,
                       last_capability_probe_at = ?,
                       capability_report_json = ?,
                       updated_at = ?
                   WHERE id = 1""",
                (read_only, config_revision, str(bucket_fingerprint), now, report_json, now),
            )
            return self._require_state_in_tx(conn)

    # ---- 6-State Atomic Vault Initialization & Existing Vault Join ----

    def save_vault_prepared(
        self,
        *,
        vault_id: str,
        local_slot_id: str,
        local_role: SyncRole,
        key_ref: str,
        frozen_init_vault_rel_path: str,
        frozen_init_vault_sha256: Sha256Hex,
    ) -> S3SyncStateRecord:
        require_hex32(vault_id, "vault_id")
        require_hex32(local_slot_id, "local_slot_id")
        now = self._now()
        with self._db.transaction() as conn:
            st = self.get_state_in_tx(conn)
            if st is None or st.init_state != "UNCONFIGURED":
                raise ConflictError(
                    "Vault initialization requires UNCONFIGURED state",
                    code="INVALID_INIT_STATE",
                )
            if st.read_only_restore_only:
                raise ConflictError(
                    "Bucket capability probe must pass before creating a vault",
                    code="S3_READ_ONLY_BUCKET",
                )
            conn.execute(
                """UPDATE s3_sync_state
                   SET vault_id = ?,
                       local_slot_id = ?,
                       local_role = ?,
                       primary_term = 1,
                       init_state = 'VAULT_PREPARED',
                       key_ref = ?,
                       frozen_init_vault_rel_path = ?,
                       frozen_init_vault_sha256 = ?,
                       remote_halt_reason = NULL,
                       backup_status = 'unconfigured',
                       updated_at = ?
                   WHERE id = 1""",
                (
                    vault_id,
                    local_slot_id,
                    local_role,
                    key_ref,
                    frozen_init_vault_rel_path,
                    str(frozen_init_vault_sha256),
                    now,
                ),
            )
            return self._require_state_in_tx(conn)

    def mark_vault_created(self, *, vault_id: str) -> S3SyncStateRecord:
        now = self._now()
        with self._db.transaction() as conn:
            st = self.get_state_in_tx(conn)
            if st is None or st.vault_id != vault_id or st.init_state != "VAULT_PREPARED":
                raise ConflictError("Expected VAULT_PREPARED state", code="INVALID_INIT_STATE")
            conn.execute(
                """UPDATE s3_sync_state
                   SET init_state = 'VAULT_CREATED', updated_at = ?
                   WHERE id = 1""",
                (now,),
            )
            return self._require_state_in_tx(conn)

    def save_roster_prepared(
        self,
        *,
        vault_id: str,
        frozen_init_roster_rel_path: str,
        frozen_init_roster_sha256: Sha256Hex,
        frozen_init_roster_digest: Sha256Hex,
    ) -> S3SyncStateRecord:
        now = self._now()
        with self._db.transaction() as conn:
            st = self.get_state_in_tx(conn)
            if st is None or st.vault_id != vault_id or st.init_state != "VAULT_CREATED":
                raise ConflictError("Expected VAULT_CREATED state", code="INVALID_INIT_STATE")
            conn.execute(
                """UPDATE s3_sync_state
                   SET init_state = 'ROSTER_PREPARED',
                       frozen_init_roster_rel_path = ?,
                       frozen_init_roster_sha256 = ?,
                       frozen_init_roster_digest = ?,
                       updated_at = ?
                   WHERE id = 1""",
                (
                    frozen_init_roster_rel_path,
                    str(frozen_init_roster_sha256),
                    str(frozen_init_roster_digest),
                    now,
                ),
            )
            return self._require_state_in_tx(conn)

    def mark_roster_created(self, *, vault_id: str, roster_etag: str) -> S3SyncStateRecord:
        now = self._now()
        with self._db.transaction() as conn:
            st = self.get_state_in_tx(conn)
            if st is None or st.vault_id != vault_id or st.init_state != "ROSTER_PREPARED":
                raise ConflictError("Expected ROSTER_PREPARED state", code="INVALID_INIT_STATE")
            conn.execute(
                """UPDATE s3_sync_state
                   SET init_state = 'ROSTER_CREATED',
                       frozen_init_roster_etag = ?,
                       updated_at = ?
                   WHERE id = 1""",
                (roster_etag, now),
            )
            return self._require_state_in_tx(conn)

    def complete_init_ready_atomic(
        self,
        *,
        vault_id: str,
        checkpoint: RosterCheckpoint,
        roster_etag: str | None,
        outbox_store: SyncPublishOutboxStore,
        adapters: Sequence[SqliteSyncTableAdapter],
        local_role: SyncRole,
    ) -> S3SyncStateRecord:
        """Atomically transition ROSTER_CREATED -> READY + checkpoint + outbox rescan."""
        now = self._now()
        with self._db.transaction() as conn:
            st = self.get_state_in_tx(conn)
            if (
                st is None
                or st.vault_id != vault_id
                or st.bucket_fingerprint is None
                or st.init_state != "ROSTER_CREATED"
            ):
                raise ConflictError("Expected ROSTER_CREATED state", code="INVALID_INIT_STATE")
            self.upsert_roster_checkpoint_in_tx(
                conn,
                vault_id=vault_id,
                bucket_fingerprint=st.bucket_fingerprint,
                checkpoint=checkpoint,
                roster_etag=roster_etag,
                now=now,
            )
            outbox_store.rescan_destination_in_tx(
                conn,
                f"s3:{vault_id}",
                since_seq=0,
                target_peer_id=InstanceId(f"s3#{vault_id}"),
                publish_role=local_role,
                adapters=adapters,
            )
            conn.execute(
                """UPDATE s3_sync_state
                   SET init_state = 'READY',
                       frozen_init_vault_rel_path = NULL,
                       frozen_init_roster_rel_path = NULL,
                       backup_status = 'unconfigured',
                       updated_at = ?
                   WHERE id = 1""",
                (now,),
            )
            return self._require_state_in_tx(conn)

    def complete_join_ready_atomic(
        self,
        *,
        vault_id: str,
        local_slot_id: str | None,
        local_role: SyncRole,
        primary_term: int,
        key_ref: str,
        read_only_restore_only: bool,
        checkpoint: RosterCheckpoint,
        roster_etag: str | None,
        restore_mode: bool,
        outbox_store: SyncPublishOutboxStore,
        adapters: Sequence[SqliteSyncTableAdapter],
    ) -> S3SyncStateRecord:
        now = self._now()
        with self._db.transaction() as conn:
            st = self.get_state_in_tx(conn)
            if st is None or st.bucket_fingerprint is None:
                raise ConflictError("S3 bucket is not configured", code="S3_NOT_CONFIGURED")
            if st.init_state != "UNCONFIGURED":
                raise ConflictError(
                    "Cannot join a vault while S3 state is not UNCONFIGURED",
                    code="INVALID_INIT_STATE",
                )
            effective_ro = (
                1
                if (read_only_restore_only or st.read_only_restore_only or local_slot_id is None)
                else 0
            )
            conn.execute(
                """UPDATE s3_sync_state
                   SET vault_id = ?,
                       local_slot_id = ?,
                       local_role = ?,
                       primary_term = ?,
                       init_state = 'READY',
                       key_ref = ?,
                       read_only_restore_only = ?,
                       remote_halt_reason = NULL,
                       backup_status = 'unconfigured',
                       updated_at = ?
                   WHERE id = 1""",
                (
                    vault_id,
                    local_slot_id,
                    local_role,
                    primary_term,
                    key_ref,
                    effective_ro,
                    now,
                ),
            )
            self.upsert_roster_checkpoint_in_tx(
                conn,
                vault_id=vault_id,
                bucket_fingerprint=st.bucket_fingerprint,
                checkpoint=checkpoint,
                roster_etag=roster_etag,
                now=now,
            )
            if restore_mode:
                self.set_restore_state_in_tx(
                    conn,
                    phase="awaiting_snapshot",
                    vault_id=vault_id,
                    bucket_fingerprint=st.bucket_fingerprint,
                    snapshot_ref=None,
                    now=now,
                )
            elif effective_ro == 0:
                outbox_store.rescan_destination_in_tx(
                    conn,
                    f"s3:{vault_id}",
                    since_seq=0,
                    target_peer_id=InstanceId(f"s3#{vault_id}"),
                    publish_role=local_role,
                    adapters=adapters,
                )
            return self._require_state_in_tx(conn)

    def clear_restoring_bootstrap_state(self) -> None:
        now = self._now()
        with self._db.transaction() as conn:
            self.set_restore_state_in_tx(
                conn,
                phase="idle",
                vault_id=None,
                bucket_fingerprint=None,
                snapshot_ref=None,
                now=now,
            )

    def get_bootstrap_state(self) -> str | None:
        with self._db.read() as conn:
            return self.get_local_meta_in_tx(conn, "bootstrap_state")

    def get_restore_state_in_tx(self, conn: sqlite3.Connection) -> S3RestoreStateRecord | None:
        row = conn.execute("SELECT * FROM s3_restore_state WHERE id = 1").fetchone()
        return _map_restore_state_row(row) if row is not None else None

    def get_restore_state(self) -> S3RestoreStateRecord | None:
        with self._db.read() as conn:
            return self.get_restore_state_in_tx(conn)

    def set_restore_state_in_tx(
        self,
        conn: sqlite3.Connection,
        *,
        phase: S3RestorePhase,
        vault_id: str | None,
        bucket_fingerprint: Sha256Hex | None,
        snapshot_ref: SnapshotAuthorizedRef | None,
        now: str,
    ) -> S3RestoreStateRecord:
        existing = self.get_restore_state_in_tx(conn)
        if phase == "idle":
            conn.execute("DELETE FROM local_meta WHERE key = 'bootstrap_state'")
            conn.execute(
                """INSERT INTO s3_restore_state (
                       id, phase, vault_id, bucket_fingerprint,
                       snapshot_term, snapshot_id, snapshot_meta_digest,
                       started_at, updated_at
                   ) VALUES (1, 'idle', NULL, NULL, NULL, NULL, NULL, NULL, ?)
                   ON CONFLICT(id) DO UPDATE SET
                       phase = 'idle',
                       vault_id = NULL,
                       bucket_fingerprint = NULL,
                       snapshot_term = NULL,
                       snapshot_id = NULL,
                       snapshot_meta_digest = NULL,
                       started_at = NULL,
                       updated_at = excluded.updated_at""",
                (now,),
            )
        else:
            if vault_id is None or bucket_fingerprint is None:
                raise ValidationError(
                    f"restore phase {phase!r} requires vault_id & bucket_fingerprint",
                    code="INVALID_RESTORE_STATE",
                )
            started_at = (
                str(existing.started_at)
                if existing is not None and existing.started_at is not None
                else now
            )
            conn.execute(
                "INSERT OR REPLACE INTO local_meta(key, value) VALUES ('bootstrap_state', 'restoring')"
            )
            snap_term = snapshot_ref.primary_term if snapshot_ref is not None else None
            snap_id = snapshot_ref.snapshot_id if snapshot_ref is not None else None
            snap_dig = str(snapshot_ref.meta_digest) if snapshot_ref is not None else None
            if phase == "awaiting_snapshot":
                snap_term = None
                snap_id = None
                snap_dig = None
            conn.execute(
                """INSERT INTO s3_restore_state (
                       id, phase, vault_id, bucket_fingerprint,
                       snapshot_term, snapshot_id, snapshot_meta_digest,
                       started_at, updated_at
                   ) VALUES (1, ?, ?, ?, ?, ?, ?, ?, ?)
                   ON CONFLICT(id) DO UPDATE SET
                       phase = excluded.phase,
                       vault_id = excluded.vault_id,
                       bucket_fingerprint = excluded.bucket_fingerprint,
                       snapshot_term = excluded.snapshot_term,
                       snapshot_id = excluded.snapshot_id,
                       snapshot_meta_digest = excluded.snapshot_meta_digest,
                       started_at = excluded.started_at,
                       updated_at = excluded.updated_at""",
                (
                    phase,
                    vault_id,
                    str(bucket_fingerprint),
                    snap_term,
                    snap_id,
                    snap_dig,
                    started_at,
                    now,
                ),
            )
        row = conn.execute("SELECT * FROM s3_restore_state WHERE id = 1").fetchone()
        if row is None:
            raise DataIntegrityError(
                "Expected s3_restore_state row after upsert", code="RESTORE_STATE_MISSING"
            )
        return _map_restore_state_row(row)

    def set_restore_state_atomic(
        self,
        *,
        phase: S3RestorePhase,
        vault_id: str | None = None,
        bucket_fingerprint: Sha256Hex | None = None,
        snapshot_ref: SnapshotAuthorizedRef | None = None,
    ) -> S3RestoreStateRecord:
        now = self._now()
        with self._db.transaction() as conn:
            return self.set_restore_state_in_tx(
                conn,
                phase=phase,
                vault_id=vault_id,
                bucket_fingerprint=bucket_fingerprint,
                snapshot_ref=snapshot_ref,
                now=now,
            )

    def set_handover_freeze_state(
        self,
        freeze_state: S3HandoverFreezeState,
        *,
        ticket_json: str | None = None,
    ) -> S3SyncStateRecord:
        now = self._now()
        with self._db.transaction() as conn:
            st = self.get_state_in_tx(conn)
            if st is None:
                raise ConflictError("S3 state missing", code="S3_NOT_CONFIGURED")
            conn.execute(
                """UPDATE s3_sync_state
                   SET handover_freeze_state = ?,
                       handover_freeze_ticket_json = ?,
                       updated_at = ?
                   WHERE id = 1""",
                (freeze_state, ticket_json, now),
            )
            return self._require_state_in_tx(conn)

    # ---- Snapshot State & Publish Intents ----

    def get_snapshot_state_in_tx(
        self, conn: sqlite3.Connection, vault_id: str
    ) -> S3SnapshotStateRecord | None:
        row = conn.execute(
            "SELECT * FROM s3_snapshot_state WHERE vault_id = ?", (vault_id,)
        ).fetchone()
        return _map_snapshot_state_row(row) if row is not None else None

    def get_snapshot_state(self, vault_id: str) -> S3SnapshotStateRecord | None:
        with self._db.read() as conn:
            return self.get_snapshot_state_in_tx(conn, vault_id)

    def get_active_snapshot_publish_intent(
        self, vault_id: str
    ) -> S3SnapshotPublishIntentRecord | None:
        with self._db.read() as conn:
            row = conn.execute(
                """SELECT * FROM s3_snapshot_publish_intents
                   WHERE vault_id = ? AND state NOT IN ('CONFIRMED', 'ABANDONED')""",
                (vault_id,),
            ).fetchone()
        return _map_snapshot_publish_intent_row(row) if row is not None else None

    def register_snapshot_publish_intent_atomic(
        self, intent: S3SnapshotPublishIntentRecord
    ) -> S3SnapshotPublishIntentRecord:
        now = self._now()
        parts_json = json.dumps(
            [p.to_dict() for p in intent.frozen_parts], ensure_ascii=False, separators=(",", ":")
        )
        pref_json = (
            canonical_json_value(intent.prev_snapshot_ref.to_dict())
            if intent.prev_snapshot_ref is not None
            else None
        )
        with self._db.transaction() as conn:
            existing = conn.execute(
                """SELECT intent_id FROM s3_snapshot_publish_intents
                   WHERE vault_id = ? AND state NOT IN ('CONFIRMED', 'ABANDONED')""",
                (intent.vault_id,),
            ).fetchone()
            if existing is not None:
                raise ConflictError(
                    "Another active snapshot publish intent already exists for this vault",
                    code="SNAPSHOT_INTENT_OCCUPIED",
                )
            conn.execute(
                """INSERT INTO s3_snapshot_publish_intents (
                       intent_id, vault_id, bucket_fingerprint, primary_term,
                       snapshot_id, roster_generation, roster_digest,
                       expected_current_term_latest_etag, prev_snapshot_ref_json,
                       target_meta_digest, target_local_seq, frozen_dir_rel_path,
                       frozen_parts_manifest_json, frozen_meta_sha256, frozen_latest_sha256,
                       state, created_at, updated_at
                   ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'PREPARED', ?, ?)""",
                (
                    intent.intent_id,
                    intent.vault_id,
                    str(intent.bucket_fingerprint),
                    intent.primary_term,
                    intent.snapshot_id,
                    intent.roster_generation,
                    str(intent.roster_digest),
                    intent.expected_current_term_latest_etag,
                    pref_json,
                    str(intent.target_meta_digest),
                    intent.target_local_seq,
                    intent.frozen_dir_rel_path,
                    parts_json,
                    str(intent.frozen_meta_sha256),
                    str(intent.frozen_latest_sha256),
                    now,
                    now,
                ),
            )
            row = conn.execute(
                "SELECT * FROM s3_snapshot_publish_intents WHERE intent_id = ?",
                (intent.intent_id,),
            ).fetchone()
            if row is None:
                raise DataIntegrityError(
                    "Expected snapshot publish intent row after insert",
                    code="SNAPSHOT_INTENT_MISSING",
                )
            return _map_snapshot_publish_intent_row(row)

    def update_snapshot_publish_intent_state(
        self, intent_id: str, state: S3SnapshotPublishIntentState
    ) -> None:
        now = self._now()
        with self._db.transaction() as conn:
            conn.execute(
                "UPDATE s3_snapshot_publish_intents SET state = ?, updated_at = ? WHERE intent_id = ?",
                (state, now, intent_id),
            )

    def confirm_snapshot_publish_intent_atomic(
        self,
        *,
        intent: S3SnapshotPublishIntentRecord,
        latest_etag: str,
    ) -> S3SnapshotStateRecord:
        now = self._now()
        with self._db.transaction() as conn:
            conn.execute(
                "UPDATE s3_snapshot_publish_intents SET state = 'CONFIRMED', updated_at = ? WHERE intent_id = ?",
                (now, intent.intent_id),
            )
            conn.execute(
                """INSERT INTO s3_snapshot_state (
                       vault_id, bucket_fingerprint,
                       last_published_term, last_published_snapshot_id,
                       last_published_meta_digest, last_published_latest_etag,
                       last_published_local_seq, last_published_at,
                       updated_at
                   ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                   ON CONFLICT(vault_id) DO UPDATE SET
                       bucket_fingerprint = excluded.bucket_fingerprint,
                       last_published_term = excluded.last_published_term,
                       last_published_snapshot_id = excluded.last_published_snapshot_id,
                       last_published_meta_digest = excluded.last_published_meta_digest,
                       last_published_latest_etag = excluded.last_published_latest_etag,
                       last_published_local_seq = excluded.last_published_local_seq,
                       last_published_at = excluded.last_published_at,
                       updated_at = excluded.updated_at""",
                (
                    intent.vault_id,
                    str(intent.bucket_fingerprint),
                    intent.primary_term,
                    intent.snapshot_id,
                    str(intent.target_meta_digest),
                    latest_etag,
                    intent.target_local_seq,
                    now,
                    now,
                ),
            )
            st = self.get_snapshot_state_in_tx(conn, intent.vault_id)
            if st is None:
                raise DataIntegrityError(
                    "Expected s3_snapshot_state after confirm", code="SNAPSHOT_STATE_MISSING"
                )
            return st

    # ---- Handover Intents ----

    def get_active_handover_intent(self, vault_id: str) -> S3HandoverIntentRecord | None:
        with self._db.read() as conn:
            row = conn.execute(
                """SELECT * FROM s3_handover_intents
                   WHERE vault_id = ? AND state NOT IN ('COMPLETED', 'SUPERSEDED', 'ABORTED')""",
                (vault_id,),
            ).fetchone()
        return _map_handover_intent_row(row) if row is not None else None

    def register_handover_intent_atomic(
        self, intent: S3HandoverIntentRecord
    ) -> S3HandoverIntentRecord:
        now = self._now()
        with self._db.transaction() as conn:
            existing = conn.execute(
                """SELECT intent_id FROM s3_handover_intents
                   WHERE vault_id = ? AND state NOT IN ('COMPLETED', 'SUPERSEDED', 'ABORTED')""",
                (intent.vault_id,),
            ).fetchone()
            if existing is not None:
                raise ConflictError(
                    "Another active handover intent already exists for this vault",
                    code="HANDOVER_INTENT_OCCUPIED",
                )
            conn.execute(
                """INSERT INTO s3_handover_intents (
                       intent_id, vault_id, bucket_fingerprint, config_revision,
                       initiator_instance_id, mode, restore_mode, pre_merge_backup_id,
                       from_slot_id, to_slot_id, from_term, to_term,
                       expected_prev_roster_generation, expected_prev_roster_digest,
                       expected_prev_roster_etag, target_roster_generation,
                       target_roster_digest, frozen_next_roster_rel_path,
                       frozen_next_roster_sha256, key_ref, state, created_at, updated_at
                   ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'PREPARED', ?, ?)""",
                (
                    intent.intent_id,
                    intent.vault_id,
                    str(intent.bucket_fingerprint),
                    intent.config_revision,
                    str(intent.initiator_instance_id),
                    intent.mode,
                    intent.restore_mode,
                    intent.pre_merge_backup_id,
                    intent.from_slot_id,
                    intent.to_slot_id,
                    intent.from_term,
                    intent.to_term,
                    intent.expected_prev_roster_generation,
                    str(intent.expected_prev_roster_digest),
                    intent.expected_prev_roster_etag,
                    intent.target_roster_generation,
                    str(intent.target_roster_digest),
                    intent.frozen_next_roster_rel_path,
                    str(intent.frozen_next_roster_sha256),
                    intent.key_ref,
                    now,
                    now,
                ),
            )
            row = conn.execute(
                "SELECT * FROM s3_handover_intents WHERE intent_id = ?", (intent.intent_id,)
            ).fetchone()
            if row is None:
                raise DataIntegrityError(
                    "Expected handover intent row after insert", code="HANDOVER_INTENT_MISSING"
                )
            return _map_handover_intent_row(row)

    def update_handover_intent_state(self, intent_id: str, state: S3HandoverIntentState) -> None:
        now = self._now()
        with self._db.transaction() as conn:
            conn.execute(
                "UPDATE s3_handover_intents SET state = ?, updated_at = ? WHERE intent_id = ?",
                (state, now, intent_id),
            )

    def bind_new_primary_after_handover_roster_atomic(
        self,
        *,
        intent: S3HandoverIntentRecord,
        checkpoint: RosterCheckpoint,
        roster_etag: str | None,
        restore_mode: bool,
    ) -> S3SyncStateRecord:
        now = self._now()
        with self._db.transaction() as conn:
            st = self.get_state_in_tx(conn)
            if st is None or st.bucket_fingerprint is None:
                raise ConflictError("S3 bucket is not configured", code="S3_NOT_CONFIGURED")
            conn.execute(
                """UPDATE s3_handover_intents
                   SET state = 'RESTORING', updated_at = ?
                   WHERE intent_id = ?""",
                (now, intent.intent_id),
            )
            conn.execute(
                """UPDATE s3_sync_state
                   SET vault_id = ?,
                       local_slot_id = ?,
                       local_role = 'windows_primary',
                       primary_term = ?,
                       init_state = 'READY',
                       key_ref = ?,
                       local_last_pushed_seq = 0,
                       local_manifest_generation = 0,
                       local_manifest_etag = NULL,
                       local_manifest_bytes_sha256 = NULL,
                       local_last_commit_id = NULL,
                       local_last_commit_digest = NULL,
                       local_device_name_synced = NULL,
                       windows_primary_first_published = 0,
                       read_only_restore_only = 0,
                       remote_halt_reason = NULL,
                       handover_freeze_state = 'none',
                       handover_freeze_ticket_json = NULL,
                       backup_status = 'unconfigured',
                       updated_at = ?
                   WHERE id = 1""",
                (intent.vault_id, intent.to_slot_id, intent.to_term, intent.key_ref, now),
            )
            self.upsert_roster_checkpoint_in_tx(
                conn,
                vault_id=intent.vault_id,
                bucket_fingerprint=st.bucket_fingerprint,
                checkpoint=checkpoint,
                roster_etag=roster_etag,
                now=now,
            )
            if restore_mode:
                self.set_restore_state_in_tx(
                    conn,
                    phase="awaiting_snapshot",
                    vault_id=intent.vault_id,
                    bucket_fingerprint=st.bucket_fingerprint,
                    snapshot_ref=None,
                    now=now,
                )
            return self._require_state_in_tx(conn)

    def complete_handover_intent_atomic(
        self,
        *,
        intent_id: str,
        vault_id: str,
        local_role: SyncRole,
        outbox_store: SyncPublishOutboxStore,
        adapters: Sequence[SqliteSyncTableAdapter],
    ) -> S3SyncStateRecord:
        now = self._now()
        with self._db.transaction() as conn:
            conn.execute(
                "UPDATE s3_handover_intents SET state = 'COMPLETED', updated_at = ? WHERE intent_id = ?",
                (now, intent_id),
            )
            st = self._require_state_in_tx(conn)
            outbox_store.rescan_destination_in_tx(
                conn,
                f"s3:{vault_id}",
                since_seq=st.local_last_pushed_seq,
                target_peer_id=InstanceId(f"s3#{vault_id}"),
                publish_role=local_role,
                adapters=adapters,
            )
            return st

    # ---- Halt & Manual Reset ----

    def set_remote_halt(
        self,
        reason: str,
        *,
        halt_wal_id: str | None = None,
    ) -> None:
        checked = require_identifier(reason, "remote_halt_reason")
        now = self._now()
        with self._db.transaction() as conn:
            st = self.get_state_in_tx(conn)
            if st is None:
                return
            conn.execute(
                """UPDATE s3_sync_state
                   SET remote_halt_reason = ?, backup_status = 'halted', updated_at = ?
                   WHERE id = 1""",
                (checked, now),
            )
            if halt_wal_id is not None:
                conn.execute(
                    """UPDATE s3_outbox_commits
                       SET state = 'HALTED', updated_at = ?
                       WHERE wal_id = ? AND state NOT IN ('CONFIRMED', 'ABANDONED')""",
                    (now, halt_wal_id),
                )
            if st.vault_id is not None:
                self.invalidate_complete_verifications_in_tx(conn, st.vault_id, checked)

    def reset_halted_state_for_rejoin(self) -> list[str]:
        """Explicit user-triggered reset archiving HALTED WALs as ABANDONED and releasing pins."""
        now = self._now()
        wal_dirs_to_remove: list[str] = []
        with self._db.transaction() as conn:
            st = self.get_state_in_tx(conn)
            if st is None:
                return []
            active_wals = conn.execute(
                "SELECT wal_id FROM s3_outbox_commits WHERE state NOT IN ('CONFIRMED', 'ABANDONED')"
            ).fetchall()
            for r in active_wals:
                wid = str(r["wal_id"])
                wal_dirs_to_remove.append(wid)
            conn.execute(
                """UPDATE s3_outbox_commits
                   SET state = 'ABANDONED', updated_at = ?
                   WHERE state NOT IN ('CONFIRMED', 'ABANDONED')""",
                (now,),
            )
            conn.execute(
                """UPDATE s3_blob_pins
                   SET state = 'released', updated_at = ?
                   WHERE state = 'active'""",
                (now,),
            )
            if st.vault_id is not None:
                wal_dirs_to_remove.append(f"init/{st.vault_id}")
                self.invalidate_complete_verifications_in_tx(conn, st.vault_id, "MANUAL_RESET")
            conn.execute(
                """UPDATE s3_sync_state
                   SET vault_id = NULL,
                       local_slot_id = NULL,
                       init_state = 'UNCONFIGURED',
                       key_ref = NULL,
                       local_last_pushed_seq = 0,
                       local_manifest_generation = 0,
                       local_manifest_etag = NULL,
                       local_manifest_bytes_sha256 = NULL,
                       local_last_commit_id = NULL,
                       local_last_commit_digest = NULL,
                       local_device_name_synced = NULL,
                       windows_primary_first_published = 0,
                       frozen_init_vault_rel_path = NULL,
                       frozen_init_vault_sha256 = NULL,
                       frozen_init_roster_rel_path = NULL,
                       frozen_init_roster_sha256 = NULL,
                       frozen_init_roster_digest = NULL,
                       frozen_init_roster_etag = NULL,
                       remote_halt_reason = NULL,
                       backup_status = 'unconfigured',
                       updated_at = ?
                   WHERE id = 1""",
                (now,),
            )
        return wal_dirs_to_remove

    # ---- Roster Checkpoints ----

    def upsert_roster_checkpoint_in_tx(
        self,
        conn: sqlite3.Connection,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        checkpoint: RosterCheckpoint,
        roster_etag: str | None,
        now: str,
    ) -> None:
        # Strict in-transaction monotonic anti-rollback & anti-fork guard.
        existing = conn.execute(
            "SELECT roster_generation, roster_digest FROM s3_roster_checkpoints WHERE vault_id = ?",
            (vault_id,),
        ).fetchone()
        if existing is not None:
            prev_gen = int(existing["roster_generation"])
            prev_dig = str(existing["roster_digest"])
            if checkpoint.roster_generation < prev_gen:
                raise S3TrustError(
                    f"Refusing to regress s3_roster_checkpoints generation {prev_gen} -> {checkpoint.roster_generation}",
                    code="ROSTER_ROLLBACK_DETECTED",
                )
            if (
                checkpoint.roster_generation == prev_gen
                and str(checkpoint.roster_digest) != prev_dig
            ):
                raise S3TrustError(
                    f"Refusing same-generation roster checkpoint fork at gen={prev_gen}",
                    code="ROSTER_FORK_DETECTED",
                )

        canonical_json = checkpoint.verified_roster.to_canonical_bytes().decode("utf-8")
        conn.execute(
            """INSERT INTO s3_roster_checkpoints (
                   vault_id, bucket_fingerprint, roster_generation, roster_digest,
                   primary_term, active_primary_slot_id, verified_roster_json,
                   roster_etag, updated_at
               ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
               ON CONFLICT(vault_id) DO UPDATE SET
                   bucket_fingerprint = excluded.bucket_fingerprint,
                   roster_generation = excluded.roster_generation,
                   roster_digest = excluded.roster_digest,
                   primary_term = excluded.primary_term,
                   active_primary_slot_id = excluded.active_primary_slot_id,
                   verified_roster_json = excluded.verified_roster_json,
                   roster_etag = excluded.roster_etag,
                   updated_at = excluded.updated_at""",
            (
                vault_id,
                str(bucket_fingerprint),
                checkpoint.roster_generation,
                str(checkpoint.roster_digest),
                checkpoint.primary_term,
                checkpoint.active_primary_slot_id,
                canonical_json,
                roster_etag,
                now,
            ),
        )

    def get_roster_checkpoint(self, vault_id: str) -> tuple[RosterCheckpoint, str | None] | None:
        with self._db.read() as conn:
            row = conn.execute(
                "SELECT * FROM s3_roster_checkpoints WHERE vault_id = ?",
                (vault_id,),
            ).fetchone()
        if row is None:
            return None
        roster = DeviceRoster.from_bytes(str(row["verified_roster_json"]).encode("utf-8"))
        cp = RosterCheckpoint(
            vault_id=str(row["vault_id"]),
            roster_generation=int(row["roster_generation"]),
            roster_digest=Sha256Hex(str(row["roster_digest"])),
            primary_term=int(row["primary_term"]),
            active_primary_slot_id=str(row["active_primary_slot_id"]),
            verified_roster=roster,
        )
        etag = str(row["roster_etag"]) if row["roster_etag"] is not None else None
        return cp, etag

    def save_roster_checkpoint(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        checkpoint: RosterCheckpoint,
        roster_etag: str | None,
    ) -> None:
        now = self._now()
        with self._db.transaction() as conn:
            self.upsert_roster_checkpoint_in_tx(
                conn,
                vault_id=vault_id,
                bucket_fingerprint=bucket_fingerprint,
                checkpoint=checkpoint,
                roster_etag=roster_etag,
                now=now,
            )

    # ---- Device Cursors ----

    def get_device_cursor(self, vault_id: str, slot_id: str) -> S3DeviceCursorRecord | None:
        with self._db.read() as conn:
            row = conn.execute(
                "SELECT * FROM s3_device_cursors WHERE vault_id = ? AND slot_id = ?",
                (vault_id, slot_id),
            ).fetchone()
        return _map_cursor_row(row) if row is not None else None

    def list_device_cursors(self, vault_id: str) -> list[S3DeviceCursorRecord]:
        with self._db.read() as conn:
            rows = conn.execute(
                "SELECT * FROM s3_device_cursors WHERE vault_id = ? ORDER BY slot_id ASC",
                (vault_id,),
            ).fetchall()
        return [_map_cursor_row(r) for r in rows]

    def save_observed_manifest(
        self,
        *,
        vault_id: str,
        slot_id: str,
        instance_id: InstanceId,
        manifest_etag: str,
        manifest_generation: int,
        manifest_digest: Sha256Hex,
        through_seq: int,
        last_commit_id: str | None,
        last_commit_digest: Sha256Hex | None,
        cached_manifest_json: str,
        device_name: str,
    ) -> S3DeviceCursorRecord:
        now = self._now()
        with self._db.transaction() as conn:
            conn.execute(
                """INSERT INTO s3_device_cursors (
                       vault_id, slot_id, instance_id, observed_head_kind,
                       observed_manifest_etag, observed_manifest_generation,
                       observed_manifest_digest, observed_through_seq,
                       observed_commit_id, observed_commit_digest,
                       cached_manifest_json, applied_through_seq,
                       applied_commit_id, applied_commit_digest,
                       device_name_cached, updated_at
                   ) VALUES (?, ?, ?, 'manifest', ?, ?, ?, ?, ?, ?, ?, 0, NULL, NULL, ?, ?)
                   ON CONFLICT(vault_id, slot_id) DO UPDATE SET
                       instance_id = excluded.instance_id,
                       observed_head_kind = 'manifest',
                       observed_manifest_etag = excluded.observed_manifest_etag,
                       observed_manifest_generation = excluded.observed_manifest_generation,
                       observed_manifest_digest = excluded.observed_manifest_digest,
                       observed_through_seq = excluded.observed_through_seq,
                       observed_commit_id = excluded.observed_commit_id,
                       observed_commit_digest = excluded.observed_commit_digest,
                       cached_manifest_json = excluded.cached_manifest_json,
                       device_name_cached = excluded.device_name_cached,
                       updated_at = excluded.updated_at""",
                (
                    vault_id,
                    slot_id,
                    str(instance_id),
                    manifest_etag,
                    manifest_generation,
                    str(manifest_digest),
                    through_seq,
                    last_commit_id,
                    str(last_commit_digest) if last_commit_digest is not None else None,
                    cached_manifest_json,
                    device_name,
                    now,
                ),
            )
            row = conn.execute(
                "SELECT * FROM s3_device_cursors WHERE vault_id = ? AND slot_id = ?",
                (vault_id, slot_id),
            ).fetchone()
            if row is None:
                raise DataIntegrityError(
                    "Expected s3_device_cursors row after upsert", code="CURSOR_MISSING"
                )
            return _map_cursor_row(row)

    def save_observed_final_checkpoint(
        self,
        *,
        vault_id: str,
        slot_id: str,
        instance_id: InstanceId,
        through_seq: int,
        last_commit_id: str | None,
        last_commit_digest: Sha256Hex | None,
        frozen_manifest_generation: int | None = None,
        frozen_manifest_digest: Sha256Hex | None = None,
        device_name: str | None = None,
    ) -> S3DeviceCursorRecord:
        """Register an authenticated retired/revoked final_checkpoint with atomic paired frozen manifest metadata."""
        now = self._now()
        if frozen_manifest_generation is not None:
            if frozen_manifest_generation < 0:
                raise S3TrustError(
                    "frozen_manifest_generation must be >= 0", code="INVALID_FROZEN_HEAD"
                )
            if frozen_manifest_generation == 0 and frozen_manifest_digest is not None:
                raise S3TrustError(
                    "frozen_manifest_generation=0 requires frozen_manifest_digest=None",
                    code="INVALID_FROZEN_HEAD",
                )
            if frozen_manifest_generation >= 1 and frozen_manifest_digest is None:
                raise S3TrustError(
                    "frozen_manifest_generation>=1 requires frozen_manifest_digest",
                    code="INVALID_FROZEN_HEAD",
                )
        elif frozen_manifest_digest is not None:
            raise S3TrustError(
                "frozen_manifest_digest cannot be set without frozen_manifest_generation",
                code="INVALID_FROZEN_HEAD",
            )

        with self._db.transaction() as conn:
            existing = conn.execute(
                "SELECT * FROM s3_device_cursors WHERE vault_id = ? AND slot_id = ?",
                (vault_id, slot_id),
            ).fetchone()

            # Compute atomic paired (frozen_manifest_generation, frozen_manifest_digest) from one source.
            eff_gen: int
            eff_dig: str | None
            eff_name: str | None = device_name
            if frozen_manifest_generation is not None:
                eff_gen = frozen_manifest_generation
                eff_dig = (
                    str(frozen_manifest_digest) if frozen_manifest_digest is not None else None
                )
            elif existing is not None:
                if (
                    str(existing["observed_head_kind"]) in ("manifest", "snapshot")
                    and int(existing["observed_manifest_generation"]) >= 1
                    and existing["observed_manifest_digest"] is not None
                ):
                    eff_gen = int(existing["observed_manifest_generation"])
                    eff_dig = str(existing["observed_manifest_digest"])
                elif (
                    existing["frozen_manifest_generation"] is not None
                    and int(existing["frozen_manifest_generation"]) >= 1
                    and existing["frozen_manifest_digest"] is not None
                ):
                    eff_gen = int(existing["frozen_manifest_generation"])
                    eff_dig = str(existing["frozen_manifest_digest"])
                else:
                    eff_gen = 0
                    eff_dig = None
                if eff_name is None and existing["device_name_cached"] is not None:
                    eff_name = str(existing["device_name_cached"])
            else:
                eff_gen = 0
                eff_dig = None

            if (
                existing is not None
                and eff_name is None
                and existing["device_name_cached"] is not None
            ):
                eff_name = str(existing["device_name_cached"])

            conn.execute(
                """INSERT INTO s3_device_cursors (
                       vault_id, slot_id, instance_id, observed_head_kind,
                       observed_manifest_etag, observed_manifest_generation,
                       observed_manifest_digest, observed_through_seq,
                       observed_commit_id, observed_commit_digest,
                       cached_manifest_json, frozen_manifest_generation,
                       frozen_manifest_digest, applied_through_seq,
                       applied_commit_id, applied_commit_digest,
                       device_name_cached, updated_at
                   ) VALUES (?, ?, ?, 'final_checkpoint', NULL, 0, NULL, ?, ?, ?, NULL, ?, ?, 0, NULL, NULL, ?, ?)
                   ON CONFLICT(vault_id, slot_id) DO UPDATE SET
                       instance_id = excluded.instance_id,
                       observed_head_kind = 'final_checkpoint',
                       observed_manifest_etag = NULL,
                       observed_manifest_generation = 0,
                       observed_manifest_digest = NULL,
                       cached_manifest_json = NULL,
                       frozen_manifest_generation = excluded.frozen_manifest_generation,
                       frozen_manifest_digest = excluded.frozen_manifest_digest,
                       observed_through_seq = excluded.observed_through_seq,
                       observed_commit_id = excluded.observed_commit_id,
                       observed_commit_digest = excluded.observed_commit_digest,
                       device_name_cached = excluded.device_name_cached,
                       updated_at = excluded.updated_at""",
                (
                    vault_id,
                    slot_id,
                    str(instance_id),
                    through_seq,
                    last_commit_id,
                    str(last_commit_digest) if last_commit_digest is not None else None,
                    eff_gen,
                    eff_dig,
                    eff_name,
                    now,
                ),
            )
            row = conn.execute(
                "SELECT * FROM s3_device_cursors WHERE vault_id = ? AND slot_id = ?",
                (vault_id, slot_id),
            ).fetchone()
            if row is None:
                raise DataIntegrityError(
                    "Expected s3_device_cursors row after upsert", code="CURSOR_MISSING"
                )
            return _map_cursor_row(row)

    def update_applied_cursor_in_tx(
        self,
        conn: sqlite3.Connection,
        *,
        vault_id: str,
        slot_id: str,
        applied_through_seq: int,
        applied_commit_id: str,
        applied_commit_digest: Sha256Hex,
    ) -> None:
        now = self._now()
        cur = conn.execute(
            """UPDATE s3_device_cursors
               SET applied_through_seq = ?,
                   applied_commit_id = ?,
                   applied_commit_digest = ?,
                   updated_at = ?
               WHERE vault_id = ? AND slot_id = ?""",
            (
                applied_through_seq,
                applied_commit_id,
                str(applied_commit_digest),
                now,
                vault_id,
                slot_id,
            ),
        )
        if cur.rowcount != 1:
            raise DataIntegrityError(
                f"Expected observed s3_device_cursors row before updating applied head for {slot_id}",
                code="CURSOR_MISSING",
            )

    # ---- WAL Commits & Staging Pins ----

    def get_active_wal(self, vault_id: str, slot_id: str) -> S3OutboxWalRecord | None:
        with self._db.read() as conn:
            row = conn.execute(
                """SELECT * FROM s3_outbox_commits
                   WHERE vault_id = ? AND slot_id = ?
                     AND state NOT IN ('CONFIRMED', 'ABANDONED')""",
                (vault_id, slot_id),
            ).fetchone()
        return _map_wal_row(row) if row is not None else None

    def acquire_wal_staging_pins(
        self,
        *,
        vault_id: str,
        wal_id: str,
        blobs: Sequence[S3RequiredBlobDecl],
    ) -> None:
        if not blobs:
            return
        now = self._now()
        with self._db.transaction() as conn:
            for b in blobs:
                conn.execute(
                    """INSERT INTO s3_blob_pins (
                           pin_id, vault_id, direction, partition, plain_sha256,
                           expected_size, owner_kind, owner_id, ref_version,
                           local_sync_seq, state, created_at, updated_at
                       ) VALUES (?, ?, 'upload', ?, ?, ?, 'wal_staging', ?, ?, NULL, 'active', ?, ?)
                       ON CONFLICT(vault_id, direction, partition, plain_sha256, owner_kind, owner_id)
                       DO UPDATE SET
                           expected_size = excluded.expected_size,
                           ref_version = excluded.ref_version,
                           state = 'active',
                           updated_at = excluded.updated_at""",
                    (
                        new_uuid7(),
                        vault_id,
                        b.partition,
                        str(b.sha256),
                        b.size_bytes,
                        wal_id,
                        b.ref_version,
                        now,
                        now,
                    ),
                )

    def release_wal_staging_pins(self, *, vault_id: str, wal_id: str) -> None:
        now = self._now()
        with self._db.transaction() as conn:
            conn.execute(
                """UPDATE s3_blob_pins
                   SET state = 'released', updated_at = ?
                   WHERE vault_id = ? AND direction = 'upload'
                     AND owner_kind = 'wal_staging' AND owner_id = ? AND state = 'active'""",
                (now, vault_id, wal_id),
            )

    def cleanup_orphan_wal_staging_pins(self, vault_id: str) -> int:
        now = self._now()
        with self._db.transaction() as conn:
            cur = conn.execute(
                """UPDATE s3_blob_pins
                   SET state = 'released', updated_at = ?
                   WHERE vault_id = ? AND direction = 'upload'
                     AND owner_kind = 'wal_staging' AND state = 'active'""",
                (now, vault_id),
            )
            return cur.rowcount

    def register_prepared_wal_atomic(
        self,
        *,
        wal: S3OutboxWalRecord,
        blinded_keys_by_sha: Mapping[Sha256Hex, str],
        expected_pushed_seq: int,
        expected_manifest_generation: int,
        expected_manifest_etag: str | None,
    ) -> S3OutboxWalRecord:
        """Atomically verify state stability, promote wal_staging pins -> wal, upsert tasks & WAL."""
        now = self._now()
        segs_json = json.dumps(
            [s.to_dict() for s in wal.segments], ensure_ascii=False, separators=(",", ":")
        )
        blobs_json = json.dumps(
            [b.to_dict() for b in wal.required_blobs], ensure_ascii=False, separators=(",", ":")
        )
        with self._db.transaction() as conn:
            st = self.get_state_in_tx(conn)
            if (
                st is None
                or st.vault_id != wal.vault_id
                or st.local_slot_id != wal.slot_id
                or st.init_state != "READY"
                or st.remote_halt_reason is not None
                or st.local_last_pushed_seq != expected_pushed_seq
                or st.local_manifest_generation != expected_manifest_generation
                or st.local_manifest_etag != expected_manifest_etag
            ):
                raise ConflictError(
                    "Local S3 sync state changed concurrently while freezing WAL",
                    code="WAL_STATE_DRIFT",
                )
            existing_wal = conn.execute(
                """SELECT wal_id FROM s3_outbox_commits
                   WHERE vault_id = ? AND slot_id = ?
                     AND state NOT IN ('CONFIRMED', 'ABANDONED')""",
                (wal.vault_id, wal.slot_id),
            ).fetchone()
            if existing_wal is not None:
                raise ConflictError(
                    "Another active WAL already occupies this device slot",
                    code="WAL_SLOT_OCCUPIED",
                )

            # Promote wal_staging upload pins -> formal wal pins in the same transaction.
            conn.execute(
                """UPDATE s3_blob_pins
                   SET owner_kind = 'wal', updated_at = ?
                   WHERE vault_id = ? AND direction = 'upload'
                     AND owner_kind = 'wal_staging' AND owner_id = ? AND state = 'active'""",
                (now, wal.vault_id, wal.wal_id),
            )
            for b in wal.required_blobs:
                rel_key = blinded_keys_by_sha[b.sha256]
                self.upsert_blob_task_in_tx(
                    conn,
                    vault_id=wal.vault_id,
                    bucket_fingerprint=wal.bucket_fingerprint,
                    direction="upload",
                    partition=b.partition,
                    plain_sha256=b.sha256,
                    expected_size=b.size_bytes,
                    blinded_rel_key=rel_key,
                    reactivate_if_failed_or_corrupt=True,
                    now=now,
                )

            conn.execute(
                """INSERT INTO s3_outbox_commits (
                       wal_id, vault_id, bucket_fingerprint, slot_id, primary_term,
                       wal_kind, is_initial_manifest, expected_manifest_etag,
                       expected_manifest_bytes_sha256, expected_manifest_generation,
                       target_manifest_generation, prev_commit_id, prev_commit_digest,
                       target_commit_id, target_commit_digest,
                       from_seq_exclusive, through_seq_inclusive, frozen_device_name,
                       frozen_manifest_rel_path, frozen_manifest_bytes_sha256,
                       segments_manifest_json, required_blobs_json, state,
                       created_at, updated_at
                   ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'PREPARED', ?, ?)""",
                (
                    wal.wal_id,
                    wal.vault_id,
                    str(wal.bucket_fingerprint),
                    wal.slot_id,
                    wal.primary_term,
                    wal.wal_kind,
                    1 if wal.is_initial_manifest else 0,
                    wal.expected_manifest_etag,
                    (
                        str(wal.expected_manifest_bytes_sha256)
                        if wal.expected_manifest_bytes_sha256 is not None
                        else None
                    ),
                    wal.expected_manifest_generation,
                    wal.target_manifest_generation,
                    wal.prev_commit_id,
                    str(wal.prev_commit_digest) if wal.prev_commit_digest is not None else None,
                    wal.target_commit_id,
                    str(wal.target_commit_digest) if wal.target_commit_digest is not None else None,
                    wal.from_seq_exclusive,
                    wal.through_seq_inclusive,
                    wal.frozen_device_name,
                    wal.frozen_manifest_rel_path,
                    str(wal.frozen_manifest_bytes_sha256),
                    segs_json,
                    blobs_json,
                    now,
                    now,
                ),
            )
            row = conn.execute(
                "SELECT * FROM s3_outbox_commits WHERE wal_id = ?", (wal.wal_id,)
            ).fetchone()
            if row is None:
                raise DataIntegrityError(
                    "Expected s3_outbox_commits row after insert", code="WAL_MISSING"
                )
            return _map_wal_row(row)

    def update_wal_state(self, wal_id: str, state: S3WalState) -> None:
        now = self._now()
        with self._db.transaction() as conn:
            conn.execute(
                "UPDATE s3_outbox_commits SET state = ?, updated_at = ? WHERE wal_id = ?",
                (state, now, wal_id),
            )

    def confirm_wal_atomic(
        self,
        *,
        wal: S3OutboxWalRecord,
        remote_etag: str,
        outbox_store: SyncPublishOutboxStore,
        halt_reason_after: str | None = None,
    ) -> S3SyncStateRecord:
        """Atomically confirm WAL, advance s3_sync_state, release WAL pins & trim outbox."""
        now = self._now()
        with self._db.transaction() as conn:
            st = self.get_state_in_tx(conn)
            if st is None or st.vault_id != wal.vault_id:
                raise ConflictError("S3 state missing during WAL confirm", code="S3_STATE_MISSING")
            first_pub = (
                1
                if (
                    st.windows_primary_first_published
                    or (st.local_role == "windows_primary" and wal.wal_kind == "data")
                )
                else 0
            )
            new_status: S3BackupStatus = (
                "halted" if halt_reason_after is not None else "metadata_published"
            )
            conn.execute(
                """UPDATE s3_sync_state
                   SET local_last_pushed_seq = ?,
                       local_manifest_generation = ?,
                       local_manifest_etag = ?,
                       local_manifest_bytes_sha256 = ?,
                       local_last_commit_id = ?,
                       local_last_commit_digest = ?,
                       local_device_name_synced = ?,
                       windows_primary_first_published = ?,
                       remote_halt_reason = COALESCE(?, remote_halt_reason),
                       backup_status = ?,
                       updated_at = ?
                   WHERE id = 1""",
                (
                    wal.through_seq_inclusive,
                    wal.target_manifest_generation,
                    remote_etag,
                    str(wal.frozen_manifest_bytes_sha256),
                    wal.target_commit_id,
                    str(wal.target_commit_digest) if wal.target_commit_digest is not None else None,
                    wal.frozen_device_name,
                    first_pub,
                    halt_reason_after,
                    new_status,
                    now,
                ),
            )
            conn.execute(
                "UPDATE s3_outbox_commits SET state = 'CONFIRMED', updated_at = ? WHERE wal_id = ?",
                (now, wal.wal_id),
            )
            conn.execute(
                """UPDATE s3_blob_pins
                   SET state = 'released', updated_at = ?
                   WHERE vault_id = ? AND direction = 'upload'
                     AND owner_kind IN ('wal', 'wal_staging') AND owner_id = ? AND state = 'active'""",
                (now, wal.vault_id, wal.wal_id),
            )
            if wal.through_seq_inclusive > 0:
                outbox_store.confirm_through_seq_in_tx(
                    conn, f"s3:{wal.vault_id}", wal.through_seq_inclusive
                )
            self.invalidate_complete_verifications_in_tx(
                conn, wal.vault_id, halt_reason_after or "NEW_PUBLISH_COMMITTED"
            )
            return self._require_state_in_tx(conn)

    # ---- Blob Tasks, Pins & Uploaded Cache ----

    def upsert_blob_task_in_tx(
        self,
        conn: sqlite3.Connection,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        direction: S3BlobDirection,
        partition: S3BlobPartition,
        plain_sha256: Sha256Hex,
        expected_size: int,
        blinded_rel_key: str,
        reactivate_if_failed_or_corrupt: bool = True,
        reactivate_if_installed: bool = False,
        now: str | None = None,
    ) -> S3BlobTaskRecord:
        ts = now or self._now()
        existing = conn.execute(
            """SELECT * FROM s3_blob_tasks
               WHERE vault_id = ? AND bucket_fingerprint = ?
                 AND direction = ? AND partition = ? AND plain_sha256 = ?""",
            (vault_id, str(bucket_fingerprint), direction, partition, str(plain_sha256)),
        ).fetchone()
        if existing is None:
            tid = new_uuid7()
            conn.execute(
                """INSERT INTO s3_blob_tasks (
                       task_id, vault_id, bucket_fingerprint, direction, partition,
                       plain_sha256, expected_size, blinded_rel_key,
                       uploaded_parts_json, bytes_transferred, state, created_at, updated_at
                   ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, '[]', 0, 'pending', ?, ?)""",
                (
                    tid,
                    vault_id,
                    str(bucket_fingerprint),
                    direction,
                    partition,
                    str(plain_sha256),
                    expected_size,
                    blinded_rel_key,
                    ts,
                    ts,
                ),
            )
            row = conn.execute("SELECT * FROM s3_blob_tasks WHERE task_id = ?", (tid,)).fetchone()
            if row is None:
                raise DataIntegrityError(
                    "Expected s3_blob_tasks row after insert", code="BLOB_TASK_MISSING"
                )
            return _map_blob_task_row(row)

        cur_state = str(existing["state"])
        should_reactivate = (
            cur_state == "obsolete"
            or (reactivate_if_failed_or_corrupt and cur_state in ("failed", "corrupt"))
            or (reactivate_if_installed and cur_state == "installed")
        )
        if should_reactivate:
            conn.execute(
                """UPDATE s3_blob_tasks
                   SET expected_size = ?,
                       blinded_rel_key = ?,
                       state = 'pending',
                       remote_etag = NULL,
                       staged_rel_path = NULL,
                       bytes_transferred = 0,
                       last_error = NULL,
                       updated_at = ?
                   WHERE task_id = ?""",
                (expected_size, blinded_rel_key, ts, str(existing["task_id"])),
            )
            row = conn.execute(
                "SELECT * FROM s3_blob_tasks WHERE task_id = ?", (str(existing["task_id"]),)
            ).fetchone()
            if row is None:
                raise DataIntegrityError(
                    "Expected s3_blob_tasks row after update", code="BLOB_TASK_MISSING"
                )
            return _map_blob_task_row(row)
        return _map_blob_task_row(existing)

    def get_blob_task(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        direction: S3BlobDirection,
        partition: S3BlobPartition,
        plain_sha256: Sha256Hex,
    ) -> S3BlobTaskRecord | None:
        with self._db.read() as conn:
            row = conn.execute(
                """SELECT * FROM s3_blob_tasks
                   WHERE vault_id = ? AND bucket_fingerprint = ?
                     AND direction = ? AND partition = ? AND plain_sha256 = ?""",
                (vault_id, str(bucket_fingerprint), direction, partition, str(plain_sha256)),
            ).fetchone()
        return _map_blob_task_row(row) if row is not None else None

    def list_blob_tasks(
        self,
        vault_id: str,
        *,
        direction: S3BlobDirection | None = None,
        states: Sequence[S3BlobTaskState] | None = None,
    ) -> list[S3BlobTaskRecord]:
        sql = "SELECT * FROM s3_blob_tasks WHERE vault_id = ?"
        params: list[object] = [vault_id]
        if direction is not None:
            sql += " AND direction = ?"
            params.append(direction)
        if states:
            placeholders = ",".join("?" for _ in states)
            sql += f" AND state IN ({placeholders})"
            params.extend(states)
        sql += " ORDER BY created_at ASC, task_id ASC"
        with self._db.read() as conn:
            rows = conn.execute(sql, params).fetchall()
        return [_map_blob_task_row(r) for r in rows]

    def update_blob_task(
        self,
        task_id: str,
        *,
        state: S3BlobTaskState | None = None,
        source_verified_sha256: Sha256Hex | object | None = ...,
        upload_id: str | object | None = ...,
        lpb2_header_b64: str | object | None = ...,
        part_layout_json: str | object | None = ...,
        uploaded_parts_json: str | None = None,
        remote_etag: str | object | None = ...,
        staged_rel_path: str | object | None = ...,
        bytes_transferred: int | None = None,
        last_error: str | object | None = ...,
    ) -> None:
        sets: list[str] = ["updated_at = ?"]
        params: list[object] = [self._now()]
        if state is not None:
            sets.append("state = ?")
            params.append(state)
        if source_verified_sha256 is not ...:
            sets.append("source_verified_sha256 = ?")
            params.append(
                str(source_verified_sha256) if source_verified_sha256 is not None else None
            )
        if upload_id is not ...:
            sets.append("upload_id = ?")
            params.append(upload_id)
        if lpb2_header_b64 is not ...:
            sets.append("lpb2_header_b64 = ?")
            params.append(lpb2_header_b64)
        if part_layout_json is not ...:
            sets.append("part_layout_json = ?")
            params.append(part_layout_json)
        if uploaded_parts_json is not None:
            sets.append("uploaded_parts_json = ?")
            params.append(uploaded_parts_json)
        if remote_etag is not ...:
            sets.append("remote_etag = ?")
            params.append(remote_etag)
        if staged_rel_path is not ...:
            sets.append("staged_rel_path = ?")
            params.append(staged_rel_path)
        if bytes_transferred is not None:
            sets.append("bytes_transferred = ?")
            params.append(bytes_transferred)
        if last_error is not ...:
            sets.append("last_error = ?")
            params.append(last_error)
        params.append(task_id)
        with self._db.transaction() as conn:
            conn.execute(
                f"UPDATE s3_blob_tasks SET {', '.join(sets)} WHERE task_id = ?",  # noqa: S608
                params,
            )

    def sync_download_tasks_for_winning_refs_in_tx(
        self,
        conn: sqlite3.Connection,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        changed_by_table: Mapping[str, frozenset[str]],
        winning_refs: Sequence[ActiveBlobRef],
        blinded_key_fn: Any,
    ) -> None:
        """Create/refresh download tasks & pins ONLY for LWW-winning active rows; release obsolete."""
        now = self._now()
        winning_by_owner: dict[str, set[tuple[str, str]]] = {}
        for ref in winning_refs:
            owner_id = f"{ref.owner_table}:{ref.owner_pk}"
            winning_by_owner.setdefault(owner_id, set()).add((ref.partition, str(ref.sha256)))

        # Release download pins for any touched business owner whose winning SHA changed or deleted.
        for tbl, pks in changed_by_table.items():
            for pk in pks:
                owner_id = f"{tbl}:{pk}"
                active_pairs = winning_by_owner.get(owner_id, set())
                rows = conn.execute(
                    """SELECT pin_id, partition, plain_sha256 FROM s3_blob_pins
                       WHERE vault_id = ? AND direction = 'download'
                         AND owner_kind = 'business_row' AND owner_id = ? AND state = 'active'""",
                    (vault_id, owner_id),
                ).fetchall()
                for r in rows:
                    if (str(r["partition"]), str(r["plain_sha256"])) not in active_pairs:
                        conn.execute(
                            "UPDATE s3_blob_pins SET state = 'released', updated_at = ? WHERE pin_id = ?",
                            (now, str(r["pin_id"])),
                        )

        for ref in winning_refs:
            owner_id = f"{ref.owner_table}:{ref.owner_pk}"
            rel_key = str(blinded_key_fn(ref.sha256))
            self.upsert_blob_task_in_tx(
                conn,
                vault_id=vault_id,
                bucket_fingerprint=bucket_fingerprint,
                direction="download",
                partition=ref.partition,
                plain_sha256=ref.sha256,
                expected_size=ref.size_bytes,
                blinded_rel_key=rel_key,
                reactivate_if_failed_or_corrupt=True,
                now=now,
            )
            conn.execute(
                """INSERT INTO s3_blob_pins (
                       pin_id, vault_id, direction, partition, plain_sha256,
                       expected_size, owner_kind, owner_id, ref_version,
                       local_sync_seq, state, created_at, updated_at
                   ) VALUES (?, ?, 'download', ?, ?, ?, 'business_row', ?, ?, ?, 'active', ?, ?)
                   ON CONFLICT(vault_id, direction, partition, plain_sha256, owner_kind, owner_id)
                   DO UPDATE SET
                       expected_size = excluded.expected_size,
                       ref_version = excluded.ref_version,
                       local_sync_seq = excluded.local_sync_seq,
                       state = 'active',
                       updated_at = excluded.updated_at""",
                (
                    new_uuid7(),
                    vault_id,
                    ref.partition,
                    str(ref.sha256),
                    ref.size_bytes,
                    owner_id,
                    ref.ref_version,
                    ref.local_sync_seq,
                    now,
                    now,
                ),
            )

    def release_download_pins_for_blob(
        self,
        *,
        vault_id: str,
        partition: S3BlobPartition,
        plain_sha256: Sha256Hex,
    ) -> None:
        now = self._now()
        with self._db.transaction() as conn:
            conn.execute(
                """UPDATE s3_blob_pins
                   SET state = 'released', updated_at = ?
                   WHERE vault_id = ? AND direction = 'download'
                     AND partition = ? AND plain_sha256 = ? AND state = 'active'""",
                (now, vault_id, partition, str(plain_sha256)),
            )

    def upsert_uploaded_blob(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        partition: S3BlobPartition,
        plain_sha256: Sha256Hex,
        blinded_rel_key: str,
        plain_size: int,
        ciphertext_size: int,
        remote_etag: str,
        full_verified: bool,
    ) -> None:
        now = self._now()
        fv = 1 if full_verified else 0
        fv_at = now if full_verified else None
        with self._db.transaction() as conn:
            conn.execute(
                """INSERT INTO s3_uploaded_blobs (
                       vault_id, bucket_fingerprint, partition, plain_sha256,
                       blinded_rel_key, plain_size, ciphertext_size, remote_etag,
                       full_verified, full_verified_at, last_verified_at
                   ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                   ON CONFLICT(vault_id, bucket_fingerprint, partition, plain_sha256) DO UPDATE SET
                       blinded_rel_key = excluded.blinded_rel_key,
                       plain_size = excluded.plain_size,
                       ciphertext_size = excluded.ciphertext_size,
                       remote_etag = excluded.remote_etag,
                       full_verified = CASE
                           WHEN excluded.remote_etag != s3_uploaded_blobs.remote_etag THEN excluded.full_verified
                           WHEN excluded.full_verified = 1 THEN 1
                           ELSE s3_uploaded_blobs.full_verified
                       END,
                       full_verified_at = CASE
                           WHEN excluded.remote_etag != s3_uploaded_blobs.remote_etag THEN excluded.full_verified_at
                           WHEN excluded.full_verified = 1 THEN excluded.full_verified_at
                           ELSE s3_uploaded_blobs.full_verified_at
                       END,
                       last_verified_at = excluded.last_verified_at""",
                (
                    vault_id,
                    str(bucket_fingerprint),
                    partition,
                    str(plain_sha256),
                    blinded_rel_key,
                    plain_size,
                    ciphertext_size,
                    remote_etag,
                    fv,
                    fv_at,
                    now,
                ),
            )

    def get_uploaded_blob(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        partition: S3BlobPartition,
        plain_sha256: Sha256Hex,
    ) -> S3UploadedBlobRecord | None:
        with self._db.read() as conn:
            row = conn.execute(
                """SELECT * FROM s3_uploaded_blobs
                   WHERE vault_id = ? AND bucket_fingerprint = ?
                     AND partition = ? AND plain_sha256 = ?""",
                (vault_id, str(bucket_fingerprint), partition, str(plain_sha256)),
            ).fetchone()
        return _map_uploaded_blob_row(row) if row is not None else None

    # ---- Backup Completeness Verifications ----

    def on_local_sync_seq_committed_in_tx(
        self,
        conn: sqlite3.Connection,
        prev_seq: int,
        last_seq: int,
    ) -> None:
        """Invalidate any backup_complete certification when local business writes commit."""
        if last_seq <= prev_seq:
            return
        self.on_sync_mutation_in_tx(conn, "LOCAL_WRITE_COMMITTED")

    def on_sync_mutation_in_tx(self, conn: sqlite3.Connection, reason: str) -> None:
        """Invalidate active backup_complete certifications inside the mutating SQLite tx."""
        row = conn.execute(
            "SELECT vault_id FROM s3_sync_state WHERE id = 1 AND vault_id IS NOT NULL"
        ).fetchone()
        if row is not None:
            self.invalidate_complete_verifications_in_tx(conn, str(row["vault_id"]), reason)

    def invalidate_complete_verifications_in_tx(
        self,
        conn: sqlite3.Connection,
        vault_id: str,
        reason: str,
    ) -> None:
        """Atomically clear is_complete=0 alongside invalidation_reason (satisfies DDL CHECK)."""
        conn.execute(
            """UPDATE s3_backup_verifications
               SET is_complete = 0, invalidation_reason = ?
               WHERE vault_id = ? AND is_complete = 1""",
            (reason, vault_id),
        )
        conn.execute(
            """UPDATE s3_sync_state
               SET backup_status = CASE
                   WHEN backup_status = 'backup_complete' THEN 'metadata_published'
                   ELSE backup_status
               END,
               updated_at = ?
               WHERE id = 1 AND vault_id = ? AND remote_halt_reason IS NULL""",
            (self._now(), vault_id),
        )

    def record_backup_verification_in_tx(
        self,
        conn: sqlite3.Connection,
        *,
        record: S3BackupVerificationRecord,
        new_backup_status: S3BackupStatus,
    ) -> None:
        conn.execute(
            """INSERT INTO s3_backup_verifications (
                   verification_id, vault_id, bucket_fingerprint,
                   roster_generation, roster_digest,
                   checkpoint_kind, checkpoint_id, commit_digest,
                   slot_checkpoints_json, recovery_proof_kind,
                   snapshot_baseline_ref_json, history_segments_verified,
                   history_chain_complete, required_blobs_digest,
                   required_blob_count, verified_blob_count,
                   missing_blob_count, corrupt_blob_count,
                   missing_blobs_json, is_complete, invalidation_reason, verified_at
               ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            (
                record.verification_id,
                record.vault_id,
                str(record.bucket_fingerprint),
                record.roster_generation,
                str(record.roster_digest),
                record.checkpoint_kind,
                record.checkpoint_id,
                str(record.commit_digest),
                record.slot_checkpoints_json,
                record.recovery_proof_kind,
                record.snapshot_baseline_ref_json,
                record.history_segments_verified,
                1 if record.history_chain_complete else 0,
                str(record.required_blobs_digest),
                record.required_blob_count,
                record.verified_blob_count,
                record.missing_blob_count,
                record.corrupt_blob_count,
                record.missing_blobs_json,
                1 if record.is_complete else 0,
                record.invalidation_reason,
                str(record.verified_at),
            ),
        )
        conn.execute(
            """UPDATE s3_sync_state
               SET backup_status = ?, updated_at = ?
               WHERE id = 1 AND vault_id = ?""",
            (new_backup_status, str(record.verified_at), record.vault_id),
        )

    def get_latest_backup_verification(self, vault_id: str) -> S3BackupVerificationRecord | None:
        with self._db.read() as conn:
            row = conn.execute(
                """SELECT * FROM s3_backup_verifications
                   WHERE vault_id = ?
                   ORDER BY verified_at DESC, verification_id DESC
                   LIMIT 1""",
                (vault_id,),
            ).fetchone()
        return _map_backup_verification_row(row) if row is not None else None

    def update_backup_status(self, status: S3BackupStatus) -> None:
        with self._db.transaction() as conn:
            conn.execute(
                "UPDATE s3_sync_state SET backup_status = ?, updated_at = ? WHERE id = 1",
                (status, self._now()),
            )

    def count_unresolved_deferred_in_tx(self, conn: sqlite3.Connection) -> int:
        row = conn.execute(
            "SELECT COUNT(*) FROM sync_deferred_rows WHERE status IN ('pending', 'quarantined')"
        ).fetchone()
        return int(row[0]) if row is not None else 0

    def count_pending_outbox_in_tx(self, conn: sqlite3.Connection, destination_key: str) -> int:
        row = conn.execute(
            "SELECT COUNT(*) FROM sync_publish_outbox WHERE destination_key = ?",
            (destination_key,),
        ).fetchone()
        return int(row[0]) if row is not None else 0

    def count_active_wals_in_tx(self, conn: sqlite3.Connection, vault_id: str) -> int:
        row = conn.execute(
            """SELECT COUNT(*) FROM s3_outbox_commits
               WHERE vault_id = ? AND state NOT IN ('CONFIRMED', 'ABANDONED')""",
            (vault_id,),
        ).fetchone()
        return int(row[0]) if row is not None else 0

    def count_pending_blob_tasks_in_tx(
        self,
        conn: sqlite3.Connection,
        vault_id: str,
        *,
        direction: S3BlobDirection | None = None,
    ) -> int:
        if direction is None:
            row = conn.execute(
                """SELECT COUNT(*) FROM s3_blob_tasks
                   WHERE vault_id = ? AND state NOT IN ('verified', 'installed', 'obsolete')""",
                (vault_id,),
            ).fetchone()
        else:
            row = conn.execute(
                """SELECT COUNT(*) FROM s3_blob_tasks
                   WHERE vault_id = ? AND direction = ?
                     AND state NOT IN ('verified', 'installed', 'obsolete')""",
                (vault_id, direction),
            ).fetchone()
        return int(row[0]) if row is not None else 0

    def reconcile_download_tasks_with_active_refs_in_tx(
        self,
        conn: sqlite3.Connection,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        active_refs: Sequence[ActiveBlobRef],
        blinded_key_fn: Callable[[Sha256Hex], str],
        has_verified_fn: Callable[[S3BlobPartition, Sha256Hex, int], bool] | None = None,
    ) -> tuple[int, list[str]]:
        """Reconcile ALL download tasks & pins with currently active DB blob refs (obsolete & reactivate)."""
        now = self._now()
        active_pairs: set[tuple[str, str]] = {(r.partition, str(r.sha256)) for r in active_refs}
        active_owner_pairs: set[tuple[str, str, str]] = {
            (r.partition, str(r.sha256), f"{r.owner_table}:{r.owner_pk}") for r in active_refs
        }
        stale_partials: list[str] = []

        # 1. Release download pins for owners/hashes that are no longer actively referenced.
        pin_rows = conn.execute(
            """SELECT pin_id, partition, plain_sha256, owner_id FROM s3_blob_pins
               WHERE vault_id = ? AND direction = 'download'
                 AND owner_kind = 'business_row' AND state = 'active'""",
            (vault_id,),
        ).fetchall()
        for pr in pin_rows:
            if (
                str(pr["partition"]),
                str(pr["plain_sha256"]),
                str(pr["owner_id"]),
            ) not in active_owner_pairs:
                conn.execute(
                    "UPDATE s3_blob_pins SET state = 'released', updated_at = ? WHERE pin_id = ?",
                    (now, str(pr["pin_id"])),
                )

        # 2. Mark unreferenced non-installed/non-obsolete download tasks as 'obsolete'.
        obsoleted = 0
        dl_rows = conn.execute(
            """SELECT task_id, partition, plain_sha256, state, staged_rel_path
               FROM s3_blob_tasks
               WHERE vault_id = ? AND bucket_fingerprint = ? AND direction = 'download'""",
            (vault_id, str(bucket_fingerprint)),
        ).fetchall()
        for dr in dl_rows:
            pair = (str(dr["partition"]), str(dr["plain_sha256"]))
            state = str(dr["state"])
            if pair not in active_pairs and state not in ("installed", "obsolete"):
                if dr["staged_rel_path"] is not None:
                    stale_partials.append(str(dr["staged_rel_path"]))
                conn.execute(
                    """UPDATE s3_blob_tasks
                       SET state = 'obsolete',
                           remote_etag = NULL,
                           staged_rel_path = NULL,
                           bytes_transferred = 0,
                           last_error = NULL,
                           updated_at = ?
                       WHERE task_id = ?""",
                    (now, str(dr["task_id"])),
                )
                obsoleted += 1

        # 3. Ensure every active ref has an active pin and non-obsolete task (reactivating in place!).
        for ref in active_refs:
            owner_id = f"{ref.owner_table}:{ref.owner_pk}"
            rel_key = str(blinded_key_fn(ref.sha256))
            on_disk = (
                has_verified_fn(ref.partition, ref.sha256, ref.size_bytes)
                if has_verified_fn is not None
                else True
            )
            existing = conn.execute(
                """SELECT state, staged_rel_path FROM s3_blob_tasks
                   WHERE vault_id = ? AND bucket_fingerprint = ?
                     AND direction = 'download' AND partition = ? AND plain_sha256 = ?""",
                (vault_id, str(bucket_fingerprint), ref.partition, str(ref.sha256)),
            ).fetchone()
            if (
                existing is not None
                and str(existing["state"]) in ("obsolete", "failed", "corrupt")
                and existing["staged_rel_path"] is not None
            ):
                stale_partials.append(str(existing["staged_rel_path"]))
            if existing is None and has_verified_fn is not None and on_disk:
                # Locally authored or already-verified physical blob on disk: no download task needed.
                continue
            self.upsert_blob_task_in_tx(
                conn,
                vault_id=vault_id,
                bucket_fingerprint=bucket_fingerprint,
                direction="download",
                partition=ref.partition,
                plain_sha256=ref.sha256,
                expected_size=ref.size_bytes,
                blinded_rel_key=rel_key,
                reactivate_if_failed_or_corrupt=True,
                reactivate_if_installed=(not on_disk),
                now=now,
            )
            conn.execute(
                """INSERT INTO s3_blob_pins (
                       pin_id, vault_id, direction, partition, plain_sha256,
                       expected_size, owner_kind, owner_id, ref_version,
                       local_sync_seq, state, created_at, updated_at
                   ) VALUES (?, ?, 'download', ?, ?, ?, 'business_row', ?, ?, ?, 'active', ?, ?)
                   ON CONFLICT(vault_id, direction, partition, plain_sha256, owner_kind, owner_id)
                   DO UPDATE SET
                       expected_size = excluded.expected_size,
                       ref_version = excluded.ref_version,
                       local_sync_seq = excluded.local_sync_seq,
                       state = 'active',
                       updated_at = excluded.updated_at""",
                (
                    new_uuid7(),
                    vault_id,
                    ref.partition,
                    str(ref.sha256),
                    ref.size_bytes,
                    owner_id,
                    ref.ref_version,
                    ref.local_sync_seq,
                    now,
                    now,
                ),
            )
        return obsoleted, stale_partials

    def list_active_upload_pins_for_wal_in_tx(
        self,
        conn: sqlite3.Connection,
        vault_id: str,
        wal_id: str,
    ) -> list[tuple[S3BlobPartition, Sha256Hex, int]]:
        rows = conn.execute(
            """SELECT partition, plain_sha256, expected_size FROM s3_blob_pins
               WHERE vault_id = ? AND direction = 'upload'
                 AND owner_kind IN ('wal_staging', 'wal') AND owner_id = ? AND state = 'active'""",
            (vault_id, wal_id),
        ).fetchall()
        return [
            (
                cast(S3BlobPartition, str(r["partition"])),
                Sha256Hex(str(r["plain_sha256"])),
                int(r["expected_size"]),
            )
            for r in rows
        ]

    def get_local_meta_in_tx(self, conn: sqlite3.Connection, key: str) -> str | None:
        row = conn.execute("SELECT value FROM local_meta WHERE key = ?", (key,)).fetchone()
        return str(row["value"]) if row is not None else None

    def current_sync_seq_in_tx(self, conn: sqlite3.Connection) -> int:
        val = self.get_local_meta_in_tx(conn, "current_sync_seq")
        return int(val) if val is not None else 0

    def active_download_blob_pairs(
        self,
        vault_id: str,
        *,
        states: Iterable[S3BlobTaskState] = ("pending", "in_progress", "failed", "verified"),
    ) -> list[S3BlobTaskRecord]:
        return self.list_blob_tasks(vault_id, direction="download", states=tuple(states))


class _SqliteSnapshotRestoreVerifierSession:
    """Isolated Pass-1 ciphertext-staged snapshot verifier backed by temp `verify_index.db`."""

    def __init__(
        self,
        *,
        staging: LocalS3FileStaging,
        sync_store: SqliteSyncStore,
        vault_id: str,
        snapshot_id: str,
    ) -> None:
        self._staging = staging
        self._sync_store = sync_store
        self._vault_id = vault_id
        self._snapshot_id = snapshot_id
        self._session_id = new_uuid7()
        self._rel_dir = f"snapshot-restore/{self._session_id}"
        self._root = staging.resolve_partial_path(self._rel_dir)
        self._parts_dir = self._root / "parts"
        self._parts_dir.mkdir(parents=True, exist_ok=True)
        self._db_path = self._root / "verify_index.db"
        self._conn = sqlite3.connect(str(self._db_path), isolation_level=None)
        self._conn.row_factory = sqlite3.Row
        self._conn.executescript(
            """
            PRAGMA synchronous = OFF;
            PRAGMA journal_mode = MEMORY;
            CREATE TABLE seen_rows (
                table_name TEXT NOT NULL,
                pk         TEXT NOT NULL,
                PRIMARY KEY (table_name, pk)
            );
            CREATE TABLE seen_types (
                type_pk TEXT PRIMARY KEY NOT NULL
            );
            CREATE TABLE seen_accepted (
                type_pk TEXT PRIMARY KEY NOT NULL
            );
            CREATE TABLE seen_blobs (
                partition  TEXT NOT NULL,
                sha256     TEXT NOT NULL,
                size_bytes INTEGER NOT NULL,
                PRIMARY KEY (partition, sha256)
            );
            CREATE TABLE row_blobs (
                partition  TEXT NOT NULL,
                sha256     TEXT NOT NULL,
                size_bytes INTEGER NOT NULL,
                PRIMARY KEY (partition, sha256)
            );
            CREATE TABLE seen_tables (
                table_name TEXT PRIMARY KEY NOT NULL
            );
            """
        )
        self._parts_seen: set[int] = set()
        self._closed = False

    @property
    def staging_rel_dir(self) -> str:
        return self._rel_dir

    def _part_path(self, part_index: int) -> Path:
        return self._parts_dir / f"{part_index:06d}.lpe"

    def stage_part_ciphertext(self, part_index: int, envelope_bytes: bytes) -> str:
        target = self._part_path(part_index)
        tmp = target.with_name(f".{new_uuid7()}.tmp")
        try:
            with tmp.open("wb") as fp:
                fp.write(envelope_bytes)
                fp.flush()
            os.replace(tmp, target)
        finally:
            tmp.unlink(missing_ok=True)
        return f"{self._rel_dir}/parts/{part_index:06d}.lpe"

    def read_staged_part_ciphertext(self, part_index: int) -> bytes:
        target = self._part_path(part_index)
        if not target.is_file() or target.is_symlink():
            raise S3TrustError(
                f"Staged snapshot ciphertext part {part_index} missing",
                code="SNAPSHOT_STAGED_PART_MISSING",
            )
        return target.read_bytes()

    def record_verified_part(self, part_index: int, payload: SnapshotPartPayload) -> None:
        if part_index in self._parts_seen:
            raise S3TrustError(
                f"Duplicate snapshot part index {part_index}", code="SNAPSHOT_PART_DUPLICATE"
            )
        self._conn.execute("BEGIN")
        try:
            for tbl_name, rows in payload.tables.items():
                self._conn.execute(
                    "INSERT OR IGNORE INTO seen_tables(table_name) VALUES (?)", (tbl_name,)
                )
                for row in rows:
                    try:
                        self._conn.execute(
                            "INSERT INTO seen_rows(table_name, pk) VALUES (?, ?)",
                            (tbl_name, row.pk),
                        )
                    except sqlite3.IntegrityError as exc:
                        raise S3TrustError(
                            f"Duplicate row ({tbl_name}, {row.pk}) across snapshot parts",
                            code="SNAPSHOT_DUPLICATE_ROW",
                        ) from exc
                    if tbl_name == "custom_record_types":
                        self._conn.execute(
                            "INSERT OR IGNORE INTO seen_types(type_pk) VALUES (?)", (row.pk,)
                        )
                    for ref in self._sync_store.extract_blob_refs_from_row(row):
                        prev = self._conn.execute(
                            "SELECT size_bytes FROM row_blobs WHERE partition = ? AND sha256 = ?",
                            (ref.partition, str(ref.sha256)),
                        ).fetchone()
                        if prev is not None:
                            if int(prev["size_bytes"]) != ref.size_bytes:
                                raise S3TrustError(
                                    f"Conflicting size_bytes for blob {ref.sha256} inside snapshot rows",
                                    code="SNAPSHOT_BLOB_SIZE_CONFLICT",
                                )
                        else:
                            self._conn.execute(
                                "INSERT INTO row_blobs(partition, sha256, size_bytes) VALUES (?, ?, ?)",
                                (ref.partition, str(ref.sha256), ref.size_bytes),
                            )

            for acc in payload.accepted_mobile_type_creations:
                try:
                    self._conn.execute(
                        "INSERT INTO seen_accepted(type_pk) VALUES (?)", (acc.type_pk,)
                    )
                except sqlite3.IntegrityError as exc:
                    raise S3TrustError(
                        f"Duplicate accepted_mobile_type_creations for {acc.type_pk}",
                        code="SNAPSHOT_DUPLICATE_ACCEPTED",
                    ) from exc

            for blob in payload.required_blobs:
                prev = self._conn.execute(
                    "SELECT size_bytes FROM seen_blobs WHERE partition = ? AND sha256 = ?",
                    (blob.partition, str(blob.sha256)),
                ).fetchone()
                if prev is not None:
                    if int(prev["size_bytes"]) != blob.size_bytes:
                        raise S3TrustError(
                            f"Conflicting required_blobs size for {blob.sha256}",
                            code="SNAPSHOT_BLOB_SIZE_CONFLICT",
                        )
                else:
                    self._conn.execute(
                        "INSERT INTO seen_blobs(partition, sha256, size_bytes) VALUES (?, ?, ?)",
                        (blob.partition, str(blob.sha256), blob.size_bytes),
                    )
            self._conn.execute("COMMIT")
            self._parts_seen.add(part_index)
        except BaseException:
            if self._conn.in_transaction:
                self._conn.execute("ROLLBACK")
            raise

    def finalize_and_verify_meta(
        self,
        *,
        meta: SnapshotMeta,
        registered_tables: frozenset[str],
    ) -> SnapshotRestoreVerificationSummary:
        if self._parts_seen != set(range(meta.part_count)):
            raise S3TrustError(
                "Snapshot parts incomplete before commit", code="SNAPSHOT_PARTS_INCOMPLETE"
            )
        unknown_tables = [
            str(r["table_name"])
            for r in self._conn.execute("SELECT table_name FROM seen_tables").fetchall()
            if str(r["table_name"]) not in registered_tables
        ]
        if unknown_tables:
            raise S3TrustError(
                f"Snapshot contains unregistered tables: {unknown_tables}",
                code="UNKNOWN_SYNC_TABLE",
            )
        total_rows = int(self._conn.execute("SELECT COUNT(*) FROM seen_rows").fetchone()[0])
        if total_rows != meta.total_row_count:
            raise S3TrustError(
                f"Snapshot row count {total_rows} != meta.total_row_count {meta.total_row_count}",
                code="SNAPSHOT_COUNT_MISMATCH",
            )
        acc_count = int(self._conn.execute("SELECT COUNT(*) FROM seen_accepted").fetchone()[0])
        if acc_count != meta.accepted_mobile_type_creations_count:
            raise S3TrustError(
                f"Snapshot accepted creations count {acc_count} != meta {meta.accepted_mobile_type_creations_count}",
                code="SNAPSHOT_COUNT_MISMATCH",
            )
        orphan_acc = self._conn.execute(
            """SELECT a.type_pk FROM seen_accepted a
               LEFT JOIN seen_types t ON t.type_pk = a.type_pk
               WHERE t.type_pk IS NULL LIMIT 1"""
        ).fetchone()
        if orphan_acc is not None:
            raise S3TrustError(
                f"Snapshot accepted creation {orphan_acc['type_pk']} missing from custom_record_types",
                code="ORPHAN_ACCEPTED_TYPE_CREATION",
            )
        missing_row_blob = self._conn.execute(
            """SELECT rb.partition, rb.sha256, rb.size_bytes
               FROM row_blobs rb
               LEFT JOIN seen_blobs sb
                 ON sb.partition = rb.partition AND sb.sha256 = rb.sha256
               WHERE sb.sha256 IS NULL OR sb.size_bytes <> rb.size_bytes
               LIMIT 1"""
        ).fetchone()
        if missing_row_blob is not None:
            raise S3TrustError(
                f"Snapshot omits or mismatches required_blob ({missing_row_blob['partition']}, {missing_row_blob['sha256']})",
                code="SNAPSHOT_REQUIRED_BLOBS_MISMATCH",
            )
        blob_rows = self._conn.execute(
            "SELECT partition, sha256, size_bytes FROM seen_blobs ORDER BY partition ASC, sha256 ASC"
        ).fetchall()
        all_blobs = tuple(
            SnapshotRequiredBlob(
                partition=cast(S3BlobPartition, str(r["partition"])),
                sha256=Sha256Hex(str(r["sha256"])),
                size_bytes=int(r["size_bytes"]),
            )
            for r in blob_rows
        )
        if len(all_blobs) != meta.required_blob_count:
            raise S3TrustError(
                f"Snapshot required_blob_count {len(all_blobs)} != meta {meta.required_blob_count}",
                code="SNAPSHOT_REQUIRED_BLOBS_MISMATCH",
            )
        actual_blobs_digest = compute_snapshot_required_blobs_digest(all_blobs)
        if actual_blobs_digest != meta.required_blobs_digest:
            raise S3TrustError(
                "Snapshot required_blobs_digest mismatches meta.required_blobs_digest",
                code="SNAPSHOT_REQUIRED_BLOBS_MISMATCH",
            )
        return SnapshotRestoreVerificationSummary(
            total_rows=total_rows,
            accepted_creations_count=acc_count,
            required_blob_count=len(all_blobs),
            required_blobs_digest=actual_blobs_digest,
            part_count=meta.part_count,
        )

    def close_and_cleanup(self) -> None:
        if not self._closed:
            self._closed = True
            try:
                self._conn.close()
            finally:
                self._staging.remove_partial_dir(self._rel_dir)


def _swap_dir_step(
    *,
    src_dir: Path,
    live_dir: Path,
    backup_dir: Path,
) -> None:
    """Crash-recoverable directory swap step: live -> backup, src -> live."""
    if backup_dir.exists() and not live_dir.exists() and src_dir.exists():
        # Crashed after moving live -> backup, before moving src -> live.
        live_dir.parent.mkdir(parents=True, exist_ok=True)
        os.replace(src_dir, live_dir)
        return
    if live_dir.exists() and src_dir.exists():
        backup_dir.parent.mkdir(parents=True, exist_ok=True)
        if backup_dir.exists():
            shutil.rmtree(backup_dir, ignore_errors=True)
        os.replace(live_dir, backup_dir)
        os.replace(src_dir, live_dir)
    elif src_dir.exists() and not live_dir.exists():
        live_dir.parent.mkdir(parents=True, exist_ok=True)
        os.replace(src_dir, live_dir)


def _swap_db_file_step(
    *,
    src_db: Path,
    live_db: Path,
    backup_db: Path,
) -> None:
    """Crash-recoverable SQLite file swap removing stale WAL/SHM sidecars cleanly."""
    for suffix in ("-wal", "-shm"):
        Path(f"{live_db}{suffix}").unlink(missing_ok=True)
        Path(f"{src_db}{suffix}").unlink(missing_ok=True)
    if backup_db.exists() and not live_db.exists() and src_db.exists():
        os.replace(src_db, live_db)
        return
    if live_db.exists() and src_db.exists():
        backup_db.parent.mkdir(parents=True, exist_ok=True)
        if backup_db.exists():
            backup_db.unlink(missing_ok=True)
        os.replace(live_db, backup_db)
        os.replace(src_db, live_db)
    elif src_db.exists() and not live_db.exists():
        live_db.parent.mkdir(parents=True, exist_ok=True)
        os.replace(src_db, live_db)


class SqliteS3EngineBackend:
    """Concrete S3EngineBackendPort composing Database + SqliteSyncStore + SqliteS3StateStore."""

    def __init__(
        self,
        *,
        db: Database,
        sync_store: SqliteSyncStore,
        state_store: SqliteS3StateStore,
        outbox_store: SyncPublishOutboxStore,
        staging: LocalS3FileStaging | None = None,
        snapshot_copy_consistency_checks: Sequence[Callable[[sqlite3.Connection], str | None]] = (),
        has_verified_blob_fn: Callable[[S3BlobPartition, Sha256Hex, int], bool] | None = None,
        on_database_reopened: Callable[[InstanceId], None] | None = None,
        pre_merge_verifier: Any = None,
    ) -> None:
        self._db = db
        self._sync_store = sync_store
        self._state_store = state_store
        self._outbox_store = outbox_store
        self._staging = staging
        self._snapshot_copy_consistency_checks = tuple(snapshot_copy_consistency_checks)
        self._has_verified_blob_fn = has_verified_blob_fn
        self._on_database_reopened = on_database_reopened
        self._pre_merge_verifier = pre_merge_verifier

    @property
    def instance_id(self) -> InstanceId:
        return self._sync_store.instance_id

    @property
    def registered_tables(self) -> frozenset[str]:
        return self._sync_store.registered_tables

    def current_sync_seq(self) -> int:
        return self._sync_store.current_sync_seq()

    def get_state(self) -> S3SyncStateRecord | None:
        return self._state_store.get_state()

    def configure_bucket(self, config: S3Config, *, local_role: SyncRole) -> S3SyncStateRecord:
        return self._state_store.configure_bucket(config, local_role=local_role)

    def record_capability_probe(
        self,
        *,
        config_revision: int,
        bucket_fingerprint: Sha256Hex,
        report: S3CapabilityReport,
    ) -> S3SyncStateRecord:
        return self._state_store.record_capability_probe(
            config_revision=config_revision,
            bucket_fingerprint=bucket_fingerprint,
            report=report,
        )

    def save_vault_prepared(
        self,
        *,
        vault_id: str,
        local_slot_id: str,
        local_role: SyncRole,
        key_ref: str,
        frozen_init_vault_rel_path: str,
        frozen_init_vault_sha256: Sha256Hex,
    ) -> S3SyncStateRecord:
        return self._state_store.save_vault_prepared(
            vault_id=vault_id,
            local_slot_id=local_slot_id,
            local_role=local_role,
            key_ref=key_ref,
            frozen_init_vault_rel_path=frozen_init_vault_rel_path,
            frozen_init_vault_sha256=frozen_init_vault_sha256,
        )

    def mark_vault_created(self, *, vault_id: str) -> S3SyncStateRecord:
        return self._state_store.mark_vault_created(vault_id=vault_id)

    def save_roster_prepared(
        self,
        *,
        vault_id: str,
        frozen_init_roster_rel_path: str,
        frozen_init_roster_sha256: Sha256Hex,
        frozen_init_roster_digest: Sha256Hex,
    ) -> S3SyncStateRecord:
        return self._state_store.save_roster_prepared(
            vault_id=vault_id,
            frozen_init_roster_rel_path=frozen_init_roster_rel_path,
            frozen_init_roster_sha256=frozen_init_roster_sha256,
            frozen_init_roster_digest=frozen_init_roster_digest,
        )

    def mark_roster_created(self, *, vault_id: str, roster_etag: str) -> S3SyncStateRecord:
        return self._state_store.mark_roster_created(vault_id=vault_id, roster_etag=roster_etag)

    def complete_init_ready_atomic(
        self,
        *,
        vault_id: str,
        checkpoint: RosterCheckpoint,
        roster_etag: str | None,
        local_role: SyncRole,
    ) -> S3SyncStateRecord:
        return self._state_store.complete_init_ready_atomic(
            vault_id=vault_id,
            checkpoint=checkpoint,
            roster_etag=roster_etag,
            outbox_store=self._outbox_store,
            adapters=self._sync_store.registered_adapters,
            local_role=local_role,
        )

    def complete_join_ready_atomic(
        self,
        *,
        vault_id: str,
        local_slot_id: str | None,
        local_role: SyncRole,
        primary_term: int,
        key_ref: str,
        read_only_restore_only: bool,
        checkpoint: RosterCheckpoint,
        roster_etag: str | None,
        restore_mode: bool,
    ) -> S3SyncStateRecord:
        return self._state_store.complete_join_ready_atomic(
            vault_id=vault_id,
            local_slot_id=local_slot_id,
            local_role=local_role,
            primary_term=primary_term,
            key_ref=key_ref,
            read_only_restore_only=read_only_restore_only,
            checkpoint=checkpoint,
            roster_etag=roster_etag,
            restore_mode=restore_mode,
            outbox_store=self._outbox_store,
            adapters=self._sync_store.registered_adapters,
        )

    def clear_restoring_bootstrap_state(self) -> None:
        self._state_store.clear_restoring_bootstrap_state()

    def set_remote_halt(self, reason: str, *, halt_wal_id: str | None = None) -> None:
        self._state_store.set_remote_halt(reason, halt_wal_id=halt_wal_id)

    def reset_halted_state_for_rejoin(self) -> list[str]:
        return self._state_store.reset_halted_state_for_rejoin()

    def get_roster_checkpoint(self, vault_id: str) -> tuple[RosterCheckpoint, str | None] | None:
        return self._state_store.get_roster_checkpoint(vault_id)

    def save_roster_checkpoint(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        checkpoint: RosterCheckpoint,
        roster_etag: str | None,
    ) -> None:
        self._state_store.save_roster_checkpoint(
            vault_id=vault_id,
            bucket_fingerprint=bucket_fingerprint,
            checkpoint=checkpoint,
            roster_etag=roster_etag,
        )

    def get_device_cursor(self, vault_id: str, slot_id: str) -> S3DeviceCursorRecord | None:
        return self._state_store.get_device_cursor(vault_id, slot_id)

    def list_device_cursors(self, vault_id: str) -> list[S3DeviceCursorRecord]:
        return self._state_store.list_device_cursors(vault_id)

    def save_observed_manifest(
        self,
        *,
        vault_id: str,
        slot_id: str,
        instance_id: InstanceId,
        manifest_etag: str,
        manifest_generation: int,
        manifest_digest: Sha256Hex,
        through_seq: int,
        last_commit_id: str | None,
        last_commit_digest: Sha256Hex | None,
        cached_manifest_json: str,
        device_name: str,
    ) -> S3DeviceCursorRecord:
        return self._state_store.save_observed_manifest(
            vault_id=vault_id,
            slot_id=slot_id,
            instance_id=instance_id,
            manifest_etag=manifest_etag,
            manifest_generation=manifest_generation,
            manifest_digest=manifest_digest,
            through_seq=through_seq,
            last_commit_id=last_commit_id,
            last_commit_digest=last_commit_digest,
            cached_manifest_json=cached_manifest_json,
            device_name=device_name,
        )

    def save_observed_final_checkpoint(
        self,
        *,
        vault_id: str,
        slot_id: str,
        instance_id: InstanceId,
        through_seq: int,
        last_commit_id: str | None,
        last_commit_digest: Sha256Hex | None,
        frozen_manifest_generation: int | None = None,
        frozen_manifest_digest: Sha256Hex | None = None,
        device_name: str | None = None,
    ) -> S3DeviceCursorRecord:
        return self._state_store.save_observed_final_checkpoint(
            vault_id=vault_id,
            slot_id=slot_id,
            instance_id=instance_id,
            through_seq=through_seq,
            last_commit_id=last_commit_id,
            last_commit_digest=last_commit_digest,
            frozen_manifest_generation=frozen_manifest_generation,
            frozen_manifest_digest=frozen_manifest_digest,
            device_name=device_name,
        )

    def get_bootstrap_state(self) -> str | None:
        return self._state_store.get_bootstrap_state()

    def get_restore_state(self) -> S3RestoreStateRecord | None:
        return self._state_store.get_restore_state()

    def set_restore_state_atomic(
        self,
        *,
        phase: S3RestorePhase,
        vault_id: str | None = None,
        bucket_fingerprint: Sha256Hex | None = None,
        snapshot_ref: SnapshotAuthorizedRef | None = None,
    ) -> S3RestoreStateRecord:
        return self._state_store.set_restore_state_atomic(
            phase=phase,
            vault_id=vault_id,
            bucket_fingerprint=bucket_fingerprint,
            snapshot_ref=snapshot_ref,
        )

    def set_handover_freeze_state(
        self,
        freeze_state: S3HandoverFreezeState,
        *,
        ticket_json: str | None = None,
    ) -> S3SyncStateRecord:
        return self._state_store.set_handover_freeze_state(freeze_state, ticket_json=ticket_json)

    def get_snapshot_state(self, vault_id: str) -> S3SnapshotStateRecord | None:
        return self._state_store.get_snapshot_state(vault_id)

    def get_active_snapshot_publish_intent(
        self, vault_id: str
    ) -> S3SnapshotPublishIntentRecord | None:
        return self._state_store.get_active_snapshot_publish_intent(vault_id)

    def register_snapshot_publish_intent_atomic(
        self, intent: S3SnapshotPublishIntentRecord
    ) -> S3SnapshotPublishIntentRecord:
        return self._state_store.register_snapshot_publish_intent_atomic(intent)

    def update_snapshot_publish_intent_state(
        self, intent_id: str, state: S3SnapshotPublishIntentState
    ) -> None:
        self._state_store.update_snapshot_publish_intent_state(intent_id, state)

    def confirm_snapshot_publish_intent_atomic(
        self,
        *,
        intent: S3SnapshotPublishIntentRecord,
        latest_etag: str,
    ) -> S3SnapshotStateRecord:
        return self._state_store.confirm_snapshot_publish_intent_atomic(
            intent=intent, latest_etag=latest_etag
        )

    def _require_staging(self) -> LocalS3FileStaging:
        if self._staging is None:
            raise DataIntegrityError(
                "LocalS3FileStaging is required for Phase 4 snapshot/rebuild operations",
                code="STAGING_NOT_CONFIGURED",
            )
        return self._staging

    def capture_lock_free_snapshot_copy(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        expected_roster_generation: int,
        expected_roster_digest: Sha256Hex,
        expected_primary_term: int,
        expected_local_slot_id: str,
        expected_local_device_name: str,
        expected_local_manifest_digest: Sha256Hex | None,
        roster_entries_by_slot: Mapping[str, Any],
        timeout_seconds: float = 30.0,
        max_restarts: int = 10,
    ) -> SnapshotCopyCaptureResult:
        """Create bounded SQLite Online Backup copy and execute ALL 7 in-copy safety checks."""
        staging = self._require_staging()
        copy_id = new_uuid7()
        rel_path = f"snapshot-copy/{copy_id}.db"
        dest_path = staging.resolve_wal_path(rel_path)
        dest_path.parent.mkdir(parents=True, exist_ok=True)
        try:
            self._db.backup_to_file(
                dest_path,
                timeout_seconds=timeout_seconds,
                max_restarts=max_restarts,
            )
            ro_conn = sqlite3.connect(
                f"file:{dest_path.as_posix()}?mode=ro",
                uri=True,
                isolation_level=None,
            )
            ro_conn.row_factory = sqlite3.Row
            try:
                ro_conn.execute("PRAGMA query_only = ON;")
                st_row = ro_conn.execute("SELECT * FROM s3_sync_state WHERE id = 1").fetchone()
                if st_row is None:
                    raise ConflictError(
                        "Snapshot copy missing s3_sync_state", code="SNAPSHOT_COPY_INCONSISTENT"
                    )
                st = _map_state_row(st_row)
                cur_seq = self._state_store.current_sync_seq_in_tx(ro_conn)

                # In-copy check 1: identity, term, halt, published seq & synced device name.
                if (
                    st.init_state != "READY"
                    or st.vault_id != vault_id
                    or st.bucket_fingerprint != bucket_fingerprint
                    or st.local_slot_id != expected_local_slot_id
                    or st.local_role != "windows_primary"
                    or st.primary_term != expected_primary_term
                    or st.remote_halt_reason is not None
                ):
                    raise ConflictError(
                        "Snapshot copy state drifted from active primary binding",
                        code="SNAPSHOT_COPY_INCONSISTENT",
                    )
                if st.local_last_pushed_seq != cur_seq:
                    raise ConflictError(
                        f"Snapshot copy has unpublished local writes ({st.local_last_pushed_seq} < {cur_seq})",
                        code="SNAPSHOT_UNPUBLISHED_LOCAL_CHANGES",
                    )
                if (
                    st.local_manifest_generation >= 1
                    and st.local_device_name_synced != expected_local_device_name
                ):
                    raise ConflictError(
                        "Snapshot copy local device name is not yet published",
                        code="SNAPSHOT_UNPUBLISHED_LOCAL_CHANGES",
                    )
                if st.local_manifest_generation >= 1 and expected_local_manifest_digest is None:
                    raise ConflictError(
                        "Snapshot copy requires verified local manifest digest",
                        code="SNAPSHOT_COPY_INCONSISTENT",
                    )

                # In-copy check 2: roster checkpoint exact match.
                rc_row = ro_conn.execute(
                    "SELECT roster_generation, roster_digest FROM s3_roster_checkpoints WHERE vault_id = ?",
                    (vault_id,),
                ).fetchone()
                if (
                    rc_row is None
                    or int(rc_row["roster_generation"]) != expected_roster_generation
                    or str(rc_row["roster_digest"]) != str(expected_roster_digest)
                ):
                    raise ConflictError(
                        "Snapshot copy roster checkpoint drifted",
                        code="SNAPSHOT_COPY_INCONSISTENT",
                    )

                # In-copy checks 3, 4, 5: zero active WALs, zero pending outbox, zero deferred rows.
                if self._state_store.count_active_wals_in_tx(ro_conn, vault_id) > 0:
                    raise ConflictError(
                        "Snapshot copy has active unconfirmed WAL",
                        code="SNAPSHOT_ACTIVE_WAL_PENDING",
                    )
                if self._state_store.count_pending_outbox_in_tx(ro_conn, f"s3:{vault_id}") > 0:
                    raise ConflictError(
                        "Snapshot copy has pending S3 outbox rows",
                        code="SNAPSHOT_OUTBOX_PENDING",
                    )
                if self._state_store.count_unresolved_deferred_in_tx(ro_conn) > 0:
                    raise ConflictError(
                        "Snapshot copy has unresolved deferred rows",
                        code="SNAPSHOT_DEFERRED_ROWS_PENDING",
                    )

                # In-copy check 6: OCP side-effect consistency predicates (e.g., mirror outbox & chat installs).
                for check_fn in self._snapshot_copy_consistency_checks:
                    reason = check_fn(ro_conn)
                    if reason is not None:
                        raise ConflictError(
                            f"Snapshot copy failed side-effect consistency check: {reason}",
                            code=reason,
                        )

                # In-copy check 7: zero pending/failed/corrupt download blob tasks for active refs.
                active_refs = self._sync_store.active_blob_refs_on_conn(ro_conn)
                active_pairs = {(r.partition, str(r.sha256)) for r in active_refs}
                dl_rows = ro_conn.execute(
                    """SELECT partition, plain_sha256, state FROM s3_blob_tasks
                       WHERE vault_id = ? AND bucket_fingerprint = ? AND direction = 'download'
                         AND state NOT IN ('installed', 'obsolete')""",
                    (vault_id, str(bucket_fingerprint)),
                ).fetchall()
                for dr in dl_rows:
                    if (str(dr["partition"]), str(dr["plain_sha256"])) in active_pairs:
                        raise ConflictError(
                            "Snapshot copy has unfinished active blob download tasks",
                            code="SNAPSHOT_BLOBS_DOWNLOAD_PENDING",
                        )

                # Build complete covered_checkpoints covering EVERY slot in the verified roster.
                cursor_rows = {
                    str(r["slot_id"]): _map_cursor_row(r)
                    for r in ro_conn.execute(
                        "SELECT * FROM s3_device_cursors WHERE vault_id = ?", (vault_id,)
                    ).fetchall()
                }
                covered: list[SnapshotCoveredCheckpoint] = []
                for slot_id in sorted(roster_entries_by_slot.keys()):
                    entry = cast(RosterDeviceEntry, roster_entries_by_slot[slot_id])
                    if slot_id == expected_local_slot_id:
                        if st.local_manifest_generation >= 1:
                            covered.append(
                                SnapshotCoveredCheckpoint(
                                    slot_id=slot_id,
                                    instance_id=entry.instance_id,
                                    role=entry.role,
                                    head_kind="manifest",
                                    manifest_generation=st.local_manifest_generation,
                                    manifest_digest=expected_local_manifest_digest,
                                    through_seq=st.local_last_pushed_seq,
                                    commit_id=st.local_last_commit_id,
                                    commit_digest=st.local_last_commit_digest,
                                    device_name=st.local_device_name_synced
                                    or expected_local_device_name,
                                    proof_kind=None,
                                )
                            )
                        else:
                            covered.append(
                                SnapshotCoveredCheckpoint(
                                    slot_id=slot_id,
                                    instance_id=entry.instance_id,
                                    role=entry.role,
                                    head_kind="none",
                                    manifest_generation=0,
                                    manifest_digest=None,
                                    through_seq=0,
                                    commit_id=None,
                                    commit_digest=None,
                                    device_name=expected_local_device_name,
                                    proof_kind=None,
                                )
                            )
                        continue

                    cur = cursor_rows.get(slot_id)
                    if entry.status == "active":
                        if cur is None or cur.observed_head_kind == "none":
                            covered.append(
                                SnapshotCoveredCheckpoint(
                                    slot_id=slot_id,
                                    instance_id=entry.instance_id,
                                    role=entry.role,
                                    head_kind="none",
                                    manifest_generation=0,
                                    manifest_digest=None,
                                    through_seq=0,
                                    commit_id=None,
                                    commit_digest=None,
                                    device_name=cur.device_name_cached if cur is not None else None,
                                    proof_kind=None,
                                )
                            )
                        else:
                            if (
                                cur.applied_through_seq != cur.observed_through_seq
                                or cur.applied_commit_id != cur.observed_commit_id
                                or cur.applied_commit_digest != cur.observed_commit_digest
                            ):
                                raise ConflictError(
                                    f"Snapshot copy has unapplied remote commits for active slot {slot_id}",
                                    code="SNAPSHOT_UNCONSUMED_REMOTE_COMMITS",
                                )
                            if (
                                cur.observed_manifest_generation < 1
                                or cur.observed_manifest_digest is None
                            ):
                                raise ConflictError(
                                    f"Active slot {slot_id} cursor lacks manifest generation/digest",
                                    code="SNAPSHOT_COPY_INCONSISTENT",
                                )
                            covered.append(
                                SnapshotCoveredCheckpoint(
                                    slot_id=slot_id,
                                    instance_id=entry.instance_id,
                                    role=entry.role,
                                    head_kind="manifest",
                                    manifest_generation=cur.observed_manifest_generation,
                                    manifest_digest=cur.observed_manifest_digest,
                                    through_seq=cur.applied_through_seq,
                                    commit_id=cur.applied_commit_id,
                                    commit_digest=cur.applied_commit_digest,
                                    device_name=cur.device_name_cached,
                                    proof_kind=None,
                                )
                            )
                    else:
                        fc = entry.effective_final_checkpoint
                        fh = entry.final_head
                        target_seq = fc.through_seq if fc is not None else 0
                        target_cid = fc.last_commit_id if fc is not None else None
                        target_cdig = fc.last_commit_digest if fc is not None else None
                        if target_seq >= 1 and (
                            cur is None
                            or cur.applied_through_seq != target_seq
                            or cur.applied_commit_id != target_cid
                            or cur.applied_commit_digest != target_cdig
                        ):
                            raise ConflictError(
                                f"Snapshot copy has not consumed frozen final_checkpoint for slot {slot_id}",
                                code="SNAPSHOT_UNCONSUMED_REMOTE_COMMITS",
                            )
                        f_gen = (
                            fh.last_manifest_generation
                            if fh is not None
                            else (
                                cur.frozen_manifest_generation
                                if cur is not None and cur.frozen_manifest_generation is not None
                                else 0
                            )
                        )
                        f_dig = (
                            fh.last_manifest_digest
                            if fh is not None
                            else (
                                cur.frozen_manifest_digest
                                if cur is not None and f_gen >= 1
                                else None
                            )
                        )
                        f_name = (
                            fh.device_name
                            if fh is not None and fh.device_name is not None
                            else (cur.device_name_cached if cur is not None else None)
                        )
                        covered.append(
                            SnapshotCoveredCheckpoint(
                                slot_id=slot_id,
                                instance_id=entry.instance_id,
                                role=entry.role,
                                head_kind="final_checkpoint",
                                manifest_generation=f_gen,
                                manifest_digest=f_dig,
                                through_seq=target_seq,
                                commit_id=target_cid,
                                commit_digest=target_cdig,
                                device_name=f_name,
                                proof_kind=fh.proof_kind if fh is not None else None,
                            )
                        )

                # Export ALL 19 synced tables, accepted creations & physical deduplicated blobs.
                exported_tables = self._sync_store.export_all_snapshot_tables_on_conn(ro_conn)
                total_rows = sum(len(rows) for rows in exported_tables.values())
                acc_records = self._sync_store.list_all_accepted_creations_on_conn(ro_conn)
                acc_wire = tuple(
                    S3AcceptedCreationWire(
                        type_pk=r.type_pk,
                        creator_instance_id=r.creator_instance_id,
                        event_digest=r.event_digest,
                        accepted_at=r.accepted_at,
                    )
                    for r in acc_records
                )
                phys_blobs: dict[tuple[S3BlobPartition, str], SnapshotRequiredBlob] = {}
                for ref in active_refs:
                    pkey = (ref.partition, str(ref.sha256))
                    prev_b = phys_blobs.get(pkey)
                    if prev_b is not None and prev_b.size_bytes != ref.size_bytes:
                        raise DataIntegrityError(
                            f"Conflicting size_bytes for active blob {ref.sha256}",
                            code="SNAPSHOT_BLOB_SIZE_CONFLICT",
                        )
                    phys_blobs[pkey] = SnapshotRequiredBlob(
                        partition=ref.partition,
                        sha256=ref.sha256,
                        size_bytes=ref.size_bytes,
                    )
                ordered_blobs = tuple(phys_blobs[k] for k in sorted(phys_blobs.keys()))

                return SnapshotCopyCaptureResult(
                    vault_id=vault_id,
                    bucket_fingerprint=bucket_fingerprint,
                    local_slot_id=expected_local_slot_id,
                    primary_term=expected_primary_term,
                    roster_generation=expected_roster_generation,
                    roster_digest=expected_roster_digest,
                    local_sync_seq=cur_seq,
                    local_device_name=expected_local_device_name,
                    local_manifest_generation=st.local_manifest_generation,
                    local_manifest_etag=st.local_manifest_etag,
                    local_last_commit_id=st.local_last_commit_id,
                    local_last_commit_digest=st.local_last_commit_digest,
                    tables=exported_tables,
                    accepted_creations=acc_wire,
                    required_blobs=ordered_blobs,
                    covered_checkpoints=tuple(covered),
                    total_row_count=total_rows,
                    snapshot_copy_rel_path=rel_path,
                )
            finally:
                ro_conn.close()
        except BaseException:
            dest_path.unlink(missing_ok=True)
            raise

    def cleanup_snapshot_copy_file(self, rel_path: str) -> None:
        if self._staging is None:
            return
        try:
            p = self._staging.resolve_wal_path(rel_path)
            p.unlink(missing_ok=True)
        except OSError:
            return

    def begin_snapshot_restore_verification(
        self,
        *,
        vault_id: str,
        snapshot_id: str,
    ) -> _SqliteSnapshotRestoreVerifierSession:
        staging = self._require_staging()
        return _SqliteSnapshotRestoreVerifierSession(
            staging=staging,
            sync_store=self._sync_store,
            vault_id=vault_id,
            snapshot_id=snapshot_id,
        )

    def apply_staged_snapshot_atomic(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        signer_slot_id: str,
        signer_instance_id: InstanceId,
        meta: SnapshotMeta,
        meta_digest: Sha256Hex,
        local_slot_id: str | None,
        decrypt_part_fn: Callable[[int], SnapshotPartPayload],
        blinded_key_fn: Callable[[Sha256Hex], str],
        restore_mode: bool,
        advance_restore_state: bool = True,
    ) -> BatchApplyResult:
        """Pass-2 atomic snapshot application: re-decrypts staged ciphertext parts inside ONE tx."""
        now_str = str(format_utc_us(self._db.clock.now_utc()))
        ctx = SyncApplyContext(
            peer_instance_id=signer_instance_id,
            trusted_role="windows_primary",
            channel_peer_id=InstanceId(f"s3#{vault_id}"),
            source_scope=f"s3:{vault_id}",
            source_actor_id=signer_slot_id,
            commit_id=meta.snapshot_id,
            restore_mode=restore_mode,
        )

        # Decrypt parts strictly from staged signed ciphertext (zero plaintext ever written to disk!).
        # Apply custom_record_types + accepted_mobile_type_creations FIRST across all parts,
        # then remaining tables in deterministic apply_order!
        type_rows: list[SyncRow] = []
        accepted_records: list[AcceptedMobileTypeCreationRecord] = []
        remaining_by_table: dict[str, list[SyncRow]] = {}
        for part_idx in range(meta.part_count):
            part_payload = decrypt_part_fn(part_idx)
            for acc in part_payload.accepted_mobile_type_creations:
                accepted_records.append(
                    AcceptedMobileTypeCreationRecord(
                        type_pk=acc.type_pk,
                        creator_instance_id=acc.creator_instance_id,
                        event_digest=acc.event_digest,
                        accepted_at=acc.accepted_at,
                    )
                )
            for tbl_name, rows in part_payload.tables.items():
                if tbl_name == "custom_record_types":
                    type_rows.extend(rows)
                else:
                    remaining_by_table.setdefault(tbl_name, []).extend(rows)

        combined_tables: dict[str, Sequence[SyncRow]] = {}
        if type_rows:
            combined_tables["custom_record_types"] = tuple(type_rows)
        for tbl_name, rows in remaining_by_table.items():
            combined_tables[tbl_name] = tuple(rows)

        stale_partials: list[str] = []
        with self._db.transaction() as conn:
            res = self._sync_store.apply_snapshot_in_tx(
                conn,
                tables=combined_tables,
                accepted_creation_records=tuple(accepted_records),
                apply_context=ctx,
            )
            if restore_mode and (res.deferred_count > 0 or res.quarantined_count > 0):
                raise S3TrustError(
                    f"Empty-DB snapshot restore produced {res.deferred_count} deferred / "
                    f"{res.quarantined_count} quarantined rows",
                    code="SNAPSHOT_INCONSISTENT_DEFERRED_ROWS",
                )

            # Advance s3_device_cursors and sync_inbound_watermarks for EVERY covered slot.
            for cov in meta.covered_checkpoints:
                if local_slot_id is not None and cov.slot_id == local_slot_id:
                    continue
                if cov.head_kind == "none":
                    continue
                existing_cur = conn.execute(
                    "SELECT * FROM s3_device_cursors WHERE vault_id = ? AND slot_id = ?",
                    (vault_id, cov.slot_id),
                ).fetchone()
                # Preserve existing higher-gen device name if already cached.
                prev_gen = 0
                if existing_cur is not None:
                    prev_gen = max(
                        int(existing_cur["observed_manifest_generation"]),
                        int(existing_cur["frozen_manifest_generation"] or 0),
                    )
                eff_name = cov.device_name
                if (
                    existing_cur is not None
                    and existing_cur["device_name_cached"] is not None
                    and (eff_name is None or prev_gen > cov.manifest_generation)
                ):
                    eff_name = str(existing_cur["device_name_cached"])

                if cov.head_kind == "manifest":
                    keep_existing_obs = (
                        not restore_mode
                        and existing_cur is not None
                        and str(existing_cur["observed_head_kind"]) == "manifest"
                        and (
                            int(existing_cur["observed_through_seq"]) > cov.through_seq
                            or int(existing_cur["observed_manifest_generation"])
                            > cov.manifest_generation
                        )
                    )
                    obs_head = "manifest" if keep_existing_obs else "snapshot"
                    obs_etag = (
                        existing_cur["observed_manifest_etag"]
                        if keep_existing_obs and existing_cur is not None
                        else None
                    )
                    obs_gen = (
                        int(existing_cur["observed_manifest_generation"])
                        if keep_existing_obs and existing_cur is not None
                        else cov.manifest_generation
                    )
                    obs_dig = (
                        existing_cur["observed_manifest_digest"]
                        if keep_existing_obs and existing_cur is not None
                        else (str(cov.manifest_digest) if cov.manifest_digest is not None else None)
                    )
                    obs_seq = (
                        int(existing_cur["observed_through_seq"])
                        if keep_existing_obs and existing_cur is not None
                        else cov.through_seq
                    )
                    obs_cid = (
                        existing_cur["observed_commit_id"]
                        if keep_existing_obs and existing_cur is not None
                        else cov.commit_id
                    )
                    obs_cdig = (
                        existing_cur["observed_commit_digest"]
                        if keep_existing_obs and existing_cur is not None
                        else (str(cov.commit_digest) if cov.commit_digest is not None else None)
                    )
                    obs_cached = (
                        existing_cur["cached_manifest_json"]
                        if keep_existing_obs and existing_cur is not None
                        else None
                    )
                    conn.execute(
                        """INSERT INTO s3_device_cursors (
                               vault_id, slot_id, instance_id, observed_head_kind,
                               observed_manifest_etag, observed_manifest_generation,
                               observed_manifest_digest, observed_through_seq,
                               observed_commit_id, observed_commit_digest,
                               cached_manifest_json, frozen_manifest_generation,
                               frozen_manifest_digest, applied_through_seq,
                               applied_commit_id, applied_commit_digest,
                               device_name_cached, updated_at
                           ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL, ?, ?, ?, ?, ?)
                           ON CONFLICT(vault_id, slot_id) DO UPDATE SET
                               instance_id = excluded.instance_id,
                               observed_head_kind = excluded.observed_head_kind,
                               observed_manifest_etag = excluded.observed_manifest_etag,
                               observed_manifest_generation = excluded.observed_manifest_generation,
                               observed_manifest_digest = excluded.observed_manifest_digest,
                               observed_through_seq = excluded.observed_through_seq,
                               observed_commit_id = excluded.observed_commit_id,
                               observed_commit_digest = excluded.observed_commit_digest,
                               cached_manifest_json = excluded.cached_manifest_json,
                               frozen_manifest_generation = NULL,
                               frozen_manifest_digest = NULL,
                               applied_through_seq = excluded.applied_through_seq,
                               applied_commit_id = excluded.applied_commit_id,
                               applied_commit_digest = excluded.applied_commit_digest,
                               device_name_cached = excluded.device_name_cached,
                               updated_at = excluded.updated_at""",
                        (
                            vault_id,
                            cov.slot_id,
                            str(cov.instance_id),
                            obs_head,
                            obs_etag,
                            obs_gen,
                            obs_dig,
                            obs_seq,
                            obs_cid,
                            obs_cdig,
                            obs_cached,
                            cov.through_seq,
                            cov.commit_id,
                            str(cov.commit_digest) if cov.commit_digest is not None else None,
                            eff_name,
                            now_str,
                        ),
                    )
                else:  # final_checkpoint
                    conn.execute(
                        """INSERT INTO s3_device_cursors (
                               vault_id, slot_id, instance_id, observed_head_kind,
                               observed_manifest_etag, observed_manifest_generation,
                               observed_manifest_digest, observed_through_seq,
                               observed_commit_id, observed_commit_digest,
                               cached_manifest_json, frozen_manifest_generation,
                               frozen_manifest_digest, applied_through_seq,
                               applied_commit_id, applied_commit_digest,
                               device_name_cached, updated_at
                           ) VALUES (?, ?, ?, 'final_checkpoint', NULL, 0, NULL, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, ?)
                           ON CONFLICT(vault_id, slot_id) DO UPDATE SET
                               instance_id = excluded.instance_id,
                               observed_head_kind = 'final_checkpoint',
                               observed_manifest_etag = NULL,
                               observed_manifest_generation = 0,
                               observed_manifest_digest = NULL,
                               cached_manifest_json = NULL,
                               frozen_manifest_generation = excluded.frozen_manifest_generation,
                               frozen_manifest_digest = excluded.frozen_manifest_digest,
                               observed_through_seq = excluded.observed_through_seq,
                               observed_commit_id = excluded.observed_commit_id,
                               observed_commit_digest = excluded.observed_commit_digest,
                               applied_through_seq = excluded.applied_through_seq,
                               applied_commit_id = excluded.applied_commit_id,
                               applied_commit_digest = excluded.applied_commit_digest,
                               device_name_cached = excluded.device_name_cached,
                               updated_at = excluded.updated_at""",
                        (
                            vault_id,
                            cov.slot_id,
                            str(cov.instance_id),
                            cov.through_seq,
                            cov.commit_id,
                            str(cov.commit_digest) if cov.commit_digest is not None else None,
                            cov.manifest_generation,
                            str(cov.manifest_digest) if cov.manifest_digest is not None else None,
                            cov.through_seq,
                            cov.commit_id,
                            str(cov.commit_digest) if cov.commit_digest is not None else None,
                            eff_name,
                            now_str,
                        ),
                    )
                recompute_inbound_watermark_in_tx(
                    conn,
                    source_scope=f"s3:{vault_id}",
                    source_actor_id=cov.slot_id,
                    received_seq=cov.through_seq,
                    now=now_str,
                )

            # Record last_restored_* in s3_snapshot_state.
            conn.execute(
                """INSERT INTO s3_snapshot_state (
                       vault_id, bucket_fingerprint,
                       last_restored_term, last_restored_snapshot_id,
                       last_restored_meta_digest, last_restored_at, updated_at
                   ) VALUES (?, ?, ?, ?, ?, ?, ?)
                   ON CONFLICT(vault_id) DO UPDATE SET
                       bucket_fingerprint = excluded.bucket_fingerprint,
                       last_restored_term = excluded.last_restored_term,
                       last_restored_snapshot_id = excluded.last_restored_snapshot_id,
                       last_restored_meta_digest = excluded.last_restored_meta_digest,
                       last_restored_at = excluded.last_restored_at,
                       updated_at = excluded.updated_at""",
                (
                    vault_id,
                    str(bucket_fingerprint),
                    meta.primary_term,
                    meta.snapshot_id,
                    str(meta_digest),
                    now_str,
                    now_str,
                ),
            )

            # Reconcile ALL active refs into download tasks & pins.
            active_refs = self._sync_store.active_blob_refs_on_conn(conn)
            _, stale_partials = self._state_store.reconcile_download_tasks_with_active_refs_in_tx(
                conn,
                vault_id=vault_id,
                bucket_fingerprint=bucket_fingerprint,
                active_refs=active_refs,
                blinded_key_fn=blinded_key_fn,
                has_verified_fn=self._has_verified_blob_fn,
            )

            if advance_restore_state:
                self._state_store.set_restore_state_in_tx(
                    conn,
                    phase="snapshot_applied_catching_up",
                    vault_id=vault_id,
                    bucket_fingerprint=bucket_fingerprint,
                    snapshot_ref=SnapshotAuthorizedRef(
                        primary_term=meta.primary_term,
                        snapshot_id=meta.snapshot_id,
                        meta_digest=meta_digest,
                    ),
                    now=now_str,
                )

            self._state_store.invalidate_complete_verifications_in_tx(
                conn, vault_id, "SNAPSHOT_APPLIED"
            )

        if self._staging is not None:
            for sp in stale_partials:
                self._staging.delete_partial_file(sp)
        return res

    def reconcile_download_tasks_with_active_refs(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        blinded_key_fn: Callable[[Sha256Hex], str],
    ) -> int:
        stale_partials: list[str] = []
        with self._db.transaction() as conn:
            active_refs = self._sync_store.active_blob_refs_on_conn(conn)
            obsoleted, stale_partials = (
                self._state_store.reconcile_download_tasks_with_active_refs_in_tx(
                    conn,
                    vault_id=vault_id,
                    bucket_fingerprint=bucket_fingerprint,
                    active_refs=active_refs,
                    blinded_key_fn=blinded_key_fn,
                    has_verified_fn=self._has_verified_blob_fn,
                )
            )
        if self._staging is not None:
            for sp in stale_partials:
                self._staging.delete_partial_file(sp)
        return obsoleted

    def count_unresolved_deferred(self) -> int:
        with self._db.read() as conn:
            return self._state_store.count_unresolved_deferred_in_tx(conn)

    def evaluate_restore_completion_atomic(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        all_slots_caught_up: bool,
        side_effects_completed: bool,
        running_sessions_count: int,
        download_blobs_enabled: bool,
    ) -> tuple[bool, str | None]:
        """Enforce ALL 7 bootstrap restore completion conditions before clearing restoring state."""
        now_str = str(format_utc_us(self._db.clock.now_utc()))
        with self._db.transaction() as conn:
            st = self._state_store.get_state_in_tx(conn)
            rs = self._state_store.get_restore_state_in_tx(conn)
            if st is None or st.init_state != "READY":
                return False, "NOT_READY"
            if st.remote_halt_reason is not None:
                return False, st.remote_halt_reason
            if rs is None or rs.phase != "snapshot_applied_catching_up":
                return False, "RESTORE_PHASE_NOT_CATCHING_UP"
            if not all_slots_caught_up:
                return False, "REMOTE_SLOTS_NOT_CAUGHT_UP"
            if self._state_store.count_unresolved_deferred_in_tx(conn) > 0:
                return False, "DEFERRED_ROWS_PENDING"
            if self._state_store.count_active_wals_in_tx(conn, vault_id) > 0:
                return False, "ACTIVE_WAL_PENDING"
            if not download_blobs_enabled:
                return False, "BLOBS_DOWNLOAD_DISABLED"
            pending_dl = conn.execute(
                """SELECT COUNT(*) FROM s3_blob_tasks
                   WHERE vault_id = ? AND bucket_fingerprint = ?
                     AND direction = 'download'
                     AND state NOT IN ('installed', 'obsolete')""",
                (vault_id, str(bucket_fingerprint)),
            ).fetchone()
            if pending_dl is not None and int(pending_dl[0]) > 0:
                return False, "ACTIVE_BLOBS_NOT_INSTALLED"
            active_refs = self._sync_store.active_blob_refs_on_conn(conn)
            for ref in active_refs:
                dl_row = conn.execute(
                    """SELECT state FROM s3_blob_tasks
                       WHERE vault_id = ? AND bucket_fingerprint = ?
                         AND direction = 'download' AND partition = ? AND plain_sha256 = ?""",
                    (vault_id, str(bucket_fingerprint), ref.partition, str(ref.sha256)),
                ).fetchone()
                if self._has_verified_blob_fn is not None:
                    if not self._has_verified_blob_fn(ref.partition, ref.sha256, ref.size_bytes):
                        return False, "ACTIVE_BLOBS_MISSING_ON_DISK"
                    if dl_row is not None and str(dl_row["state"]) != "installed":
                        return False, "ACTIVE_BLOBS_NOT_INSTALLED"
                elif dl_row is None or str(dl_row["state"]) != "installed":
                    return False, "ACTIVE_BLOBS_NOT_INSTALLED"
            if not side_effects_completed:
                return False, "SIDE_EFFECTS_PENDING"
            if running_sessions_count > 0:
                return False, "ACTIVE_CHAT_SESSION_RUNNING"

            self._state_store.set_restore_state_in_tx(
                conn,
                phase="idle",
                vault_id=None,
                bucket_fingerprint=None,
                snapshot_ref=None,
                now=now_str,
            )
            if st.local_slot_id is not None and not st.read_only_restore_only:
                self._outbox_store.rescan_destination_in_tx(
                    conn,
                    f"s3:{vault_id}",
                    since_seq=st.local_last_pushed_seq,
                    target_peer_id=InstanceId(f"s3#{vault_id}"),
                    publish_role=st.local_role,
                    adapters=self._sync_store.registered_adapters,
                )
            return True, None

    def get_active_handover_intent(self, vault_id: str) -> S3HandoverIntentRecord | None:
        return self._state_store.get_active_handover_intent(vault_id)

    def register_handover_intent_atomic(
        self, intent: S3HandoverIntentRecord
    ) -> S3HandoverIntentRecord:
        return self._state_store.register_handover_intent_atomic(intent)

    def update_handover_intent_state(self, intent_id: str, state: S3HandoverIntentState) -> None:
        self._state_store.update_handover_intent_state(intent_id, state)

    def bind_new_primary_after_handover_roster_atomic(
        self,
        *,
        intent: S3HandoverIntentRecord,
        checkpoint: RosterCheckpoint,
        roster_etag: str | None,
        restore_mode: bool,
    ) -> S3SyncStateRecord:
        return self._state_store.bind_new_primary_after_handover_roster_atomic(
            intent=intent,
            checkpoint=checkpoint,
            roster_etag=roster_etag,
            restore_mode=restore_mode,
        )

    def complete_handover_intent_atomic(
        self,
        *,
        intent_id: str,
        vault_id: str,
        local_role: SyncRole,
    ) -> S3SyncStateRecord:
        return self._state_store.complete_handover_intent_atomic(
            intent_id=intent_id,
            vault_id=vault_id,
            local_role=local_role,
            outbox_store=self._outbox_store,
            adapters=self._sync_store.registered_adapters,
        )

    def recover_incomplete_freeze_on_startup(self) -> tuple[bool, list[str]]:
        """Recover crashed rebuild journals & incomplete preparing_retirement/preparing_handover freezes."""
        cleaned: list[str] = []
        unfroze = False
        staging = self._staging
        if staging is not None:
            # 1. Recover any pending divergence-rebuild journal.
            journal_path = staging.resolve_wal_path("divergence-rebuild/active_rebuild.json")
            if journal_path.is_file():
                jobj = cast(dict[str, Any], json.loads(journal_path.read_text(encoding="utf-8")))
                jstate = str(jobj.get("state", ""))
                rebuild_id = str(jobj.get("rebuild_id", ""))
                staged_dir = staging.resolve_wal_path(f"divergence-rebuild/{rebuild_id}/staged")
                backup_dir = staging.resolve_wal_path(f"divergence-rebuild/{rebuild_id}/old_live")
                if jstate == "swapping":
                    self._finish_divergence_swap_steps(
                        staging=staging,
                        staged_dir=staged_dir,
                        backup_dir=backup_dir,
                        journal_path=journal_path,
                        jobj=jobj,
                    )
                    cleaned.append(f"divergence-rebuild/{rebuild_id}")
                elif jstate == "completed":
                    if backup_dir.exists():
                        shutil.rmtree(backup_dir, ignore_errors=True)
                    journal_path.unlink(missing_ok=True)
                    cleaned.append(f"divergence-rebuild/{rebuild_id}")
                else:
                    # Crashed before swap began: discard partial staging & journal, unfreeze original DB.
                    staging.remove_wal_dir(f"divergence-rebuild/{rebuild_id}")
                    journal_path.unlink(missing_ok=True)
                    cleaned.append(f"divergence-rebuild/{rebuild_id}")

            # 2. Prune orphan snapshot-copy & snapshot-restore staging dirs.
            snap_copy_dir = staging.resolve_wal_path("snapshot-copy")
            if snap_copy_dir.is_dir():
                shutil.rmtree(snap_copy_dir, ignore_errors=True)
                cleaned.append("snapshot-copy")
            snap_restore_dir = staging.resolve_partial_path("snapshot-restore")
            if snap_restore_dir.is_dir():
                shutil.rmtree(snap_restore_dir, ignore_errors=True)
                cleaned.append("snapshot-restore")

        # 3. Revert incomplete preparing_retirement or preparing_handover (NEVER frozen_for_retirement!).
        st = self._state_store.get_state()
        if (
            st is not None
            and st.handover_freeze_state in ("preparing_retirement", "preparing_handover")
            and st.handover_freeze_ticket_json is None
        ):
            self._state_store.set_handover_freeze_state("none", ticket_json=None)
            unfroze = True
        return unfroze, cleaned

    def _finish_divergence_swap_steps(
        self,
        *,
        staging: LocalS3FileStaging,
        staged_dir: Path,
        backup_dir: Path,
        journal_path: Path,
        jobj: dict[str, Any],
    ) -> None:
        """Execute crash-recoverable step-by-step swap of DB + media + session/snapshots + session/chat."""
        live_data = staging.data_dir
        live_db = Path(self._db.db_path)
        self._db.close()
        try:
            _swap_db_file_step(
                src_db=staged_dir / "lifeprism.db",
                live_db=live_db,
                backup_db=backup_dir / "lifeprism.db",
            )
            _swap_dir_step(
                src_dir=staged_dir / "media",
                live_dir=live_data / "media",
                backup_dir=backup_dir / "media",
            )
            _swap_dir_step(
                src_dir=staged_dir / "session" / "snapshots",
                live_dir=live_data / "session" / "snapshots",
                backup_dir=backup_dir / "session" / "snapshots",
            )
            _swap_dir_step(
                src_dir=staged_dir / "session" / "chat",
                live_dir=live_data / "session" / "chat",
                backup_dir=backup_dir / "session" / "chat",
            )
            jobj["state"] = "completed"
            jobj["completed_at"] = str(format_utc_us(self._db.clock.now_utc()))
            tmp_j = journal_path.with_suffix(".tmp")
            tmp_j.write_text(
                json.dumps(jobj, sort_keys=True, separators=(",", ":")), encoding="utf-8"
            )
            os.replace(tmp_j, journal_path)
        finally:
            self._db.reopen()
        if self._on_database_reopened is not None:
            self._on_database_reopened(self._db.instance_id)

    def run_isolated_divergence_rebuild(
        self,
        *,
        pre_merge_receipt: PreMergeSafetyBackupReceipt,
        rebuild_executor: Callable[
            ..., tuple[S3SnapshotRestoreReport, RosterCheckpoint, str | None]
        ],
        replacement_slot_id: str | None = None,
        replacement_device_seed_32b: bytes | None = None,
        replacement_device_pubkey_32b: bytes | None = None,
        verify_own_slot_remote_fn: Callable[
            [RosterCheckpoint, str, InstanceId],
            tuple[
                bool,
                int,
                str | None,
                Sha256Hex | None,
                int,
                str | None,
                Sha256Hex | None,
                str | None,
            ],
        ],
    ) -> S3DivergenceRejoinReport:
        """Isolated slotless read-only rebuild + quarantine archive + step-by-step atomic swap."""
        _ = (replacement_device_seed_32b, replacement_device_pubkey_32b)
        if self._db.db_path == ":memory:":
            raise ValidationError(
                "Isolated historical divergence rebuild requires a file-backed database",
                code="DIVERGENCE_REBUILD_REQUIRES_FILE_DB",
            )
        staging = self._require_staging()
        st = self._state_store.get_state()
        if st is None or st.vault_id is None or st.bucket_fingerprint is None:
            raise ConflictError("S3 state missing for divergence rebuild", code="S3_NOT_CONFIGURED")
        cp_pair = self._state_store.get_roster_checkpoint(st.vault_id)
        if cp_pair is None:
            raise ConflictError(
                "Missing s3_roster_checkpoints anti-rollback anchor",
                code="ROSTER_CHECKPOINT_MISSING",
            )
        old_cp, old_cp_etag = cp_pair
        old_instance_id = self._db.instance_id
        old_current_sync_seq = self._db.current_sync_seq()
        old_local_slot_id = st.local_slot_id
        old_local_role = st.local_role
        old_key_ref = st.key_ref
        old_bucket_fp = st.bucket_fingerprint
        old_vault_id = st.vault_id
        old_config_rev = st.config_revision
        old_probe_rev = st.probe_config_revision
        old_probe_fp = st.probe_bucket_fingerprint
        old_probe_at = st.last_capability_probe_at
        old_cap_json = st.capability_report_json
        old_ro_flag = st.read_only_restore_only

        # 1. Freeze writes on original DB FIRST!
        self._state_store.set_handover_freeze_state("preparing_handover", ticket_json=None)
        old_current_sync_seq = self._db.current_sync_seq()

        # 2. Verify blob-complete PreMergeSafetyBackupReceipt against frozen original DB.
        if self._pre_merge_verifier is None:
            raise ValidationError(
                "Pre-merge safety backup verifier is required for divergence rebuild",
                code="PRE_MERGE_SAFETY_BACKUP_REQUIRED",
            )
        self._pre_merge_verifier.verify_receipt(
            pre_merge_receipt,
            expected_instance_id=old_instance_id,
            expected_sync_seq=old_current_sync_seq,
        )

        # 3. Persist durable rebuild journal BEFORE starting isolated rebuild.
        rebuild_id = new_uuid7()
        rebuild_rel_dir = f"divergence-rebuild/{rebuild_id}"
        staged_dir = staging.resolve_wal_path(f"{rebuild_rel_dir}/staged")
        backup_dir = staging.resolve_wal_path(f"{rebuild_rel_dir}/old_live")
        staged_dir.mkdir(parents=True, exist_ok=True)
        (staged_dir / "media").mkdir(parents=True, exist_ok=True)
        (staged_dir / "session" / "snapshots").mkdir(parents=True, exist_ok=True)
        (staged_dir / "session" / "chat").mkdir(parents=True, exist_ok=True)
        journal_path = staging.resolve_wal_path("divergence-rebuild/active_rebuild.json")
        journal_path.parent.mkdir(parents=True, exist_ok=True)
        jobj: dict[str, Any] = {
            "rebuild_id": rebuild_id,
            "state": "restoring",
            "old_instance_id": str(old_instance_id),
            "old_local_slot_id": old_local_slot_id,
            "old_current_sync_seq": old_current_sync_seq,
            "pre_merge_backup_id": pre_merge_receipt.backup_id,
            "started_at": str(format_utc_us(self._db.clock.now_utc())),
        }
        tmp_j = journal_path.with_suffix(".tmp")
        tmp_j.write_text(json.dumps(jobj, sort_keys=True, separators=(",", ":")), encoding="utf-8")
        os.replace(tmp_j, journal_path)

        # 4. Run caller-supplied isolated slotless read-only restore into staged_dir.
        restore_report, latest_cp, latest_etag = rebuild_executor(
            staged_dir=staged_dir,
            vault_id=old_vault_id,
            bucket_fingerprint=old_bucket_fp,
            seed_roster_checkpoint=old_cp,
            seed_roster_etag=old_cp_etag,
        )
        if not restore_report.restore_completed:
            raise ConflictError(
                f"Isolated divergence rebuild did not reach complete restore: {restore_report.incomplete_reason}",
                code="DIVERGENCE_REBUILD_INCOMPLETE",
            )

        # 5. Diff preserved diverged original DB vs rebuild.db -> read-only quarantine archive (ZERO auto-reimport!).
        rebuild_db_path = staged_dir / "lifeprism.db"
        quarantine_rel = f"divergence-archives/{rebuild_id}/diverged_rows.json"
        quarantine_path = staging.resolve_wal_path(quarantine_rel)
        quarantine_path.parent.mkdir(parents=True, exist_ok=True)

        quarantined_rows: list[dict[str, object]] = []
        with self._db.read() as orig_conn:
            orig_tables = self._sync_store.export_all_snapshot_tables_on_conn(orig_conn)
        reb_ro = sqlite3.connect(
            f"file:{rebuild_db_path.as_posix()}?mode=ro", uri=True, isolation_level=None
        )
        reb_ro.row_factory = sqlite3.Row
        try:
            reb_ro.execute("PRAGMA query_only = ON;")
            reb_tables = self._sync_store.export_all_snapshot_tables_on_conn(reb_ro)
        finally:
            reb_ro.close()

        for tbl_name in sorted(orig_tables.keys()):
            reb_by_pk = {r.pk: r for r in reb_tables.get(tbl_name, ())}
            for orig_row in orig_tables[tbl_name]:
                reb_row = reb_by_pk.get(orig_row.pk)
                if reb_row is None or (
                    orig_row.payload != reb_row.payload
                    or orig_row.created_at != reb_row.created_at
                    or orig_row.updated_at != reb_row.updated_at
                    or orig_row.updated_by != reb_row.updated_by
                    or orig_row.deleted_at != reb_row.deleted_at
                ):
                    quarantined_rows.append(
                        {
                            "table": orig_row.table,
                            "pk": orig_row.pk,
                            "created_at": str(orig_row.created_at),
                            "updated_at": str(orig_row.updated_at),
                            "updated_by": str(orig_row.updated_by),
                            "deleted_at": (
                                str(orig_row.deleted_at)
                                if orig_row.deleted_at is not None
                                else None
                            ),
                            "received_from_peer": (
                                str(orig_row.received_from_peer)
                                if orig_row.received_from_peer is not None
                                else None
                            ),
                            "sync_seq": orig_row.sync_seq,
                            "payload": dict(orig_row.payload),
                            "diff_kind": "missing_in_authorized"
                            if reb_row is None
                            else "value_diverged",
                        }
                    )
        quarantine_payload = {
            "rebuild_id": rebuild_id,
            "vault_id": old_vault_id,
            "source_instance_id": str(old_instance_id),
            "pre_merge_backup_id": pre_merge_receipt.backup_id,
            "created_at": str(format_utc_us(self._db.clock.now_utc())),
            "quarantined_row_count": len(quarantined_rows),
            "rows": quarantined_rows,
        }
        quarantine_path.write_text(canonical_json_value(quarantine_payload), encoding="utf-8")

        # 6. Re-verify own slot & finalize rebuild.db metadata (instance_id, MAX sync_seq, clear old LAN baselines).
        restored_own_slot = False
        bound_slot_id: str | None = None
        bound_manifest_gen = 0
        bound_manifest_etag: str | None = None
        bound_manifest_sha: Sha256Hex | None = None
        bound_pushed_seq = 0
        bound_commit_id: str | None = None
        bound_commit_dig: Sha256Hex | None = None
        bound_dev_name: str | None = None
        bound_key_ref: str | None = old_key_ref
        bound_ro = 1 if old_ro_flag else 0

        if old_local_slot_id is not None:
            (
                still_active,
                rem_gen,
                rem_etag,
                rem_sha,
                rem_seq,
                rem_cid,
                rem_cdig,
                rem_dname,
            ) = verify_own_slot_remote_fn(latest_cp, old_local_slot_id, old_instance_id)
            if still_active:
                restored_own_slot = True
                bound_slot_id = old_local_slot_id
                bound_manifest_gen = rem_gen
                bound_manifest_etag = rem_etag
                bound_manifest_sha = rem_sha
                bound_pushed_seq = rem_seq
                bound_commit_id = rem_cid
                bound_commit_dig = rem_cdig
                bound_dev_name = rem_dname

        if not restored_own_slot and replacement_slot_id is not None:
            bound_slot_id = replacement_slot_id
            bound_key_ref = f"vault:{old_vault_id}:slot:{replacement_slot_id}"
            bound_ro = 0
        elif not restored_own_slot:
            bound_slot_id = None
            bound_key_ref = f"vault:{old_vault_id}:readonly"
            bound_ro = 1

        now_str = str(format_utc_us(self._db.clock.now_utc()))
        reb_rw = sqlite3.connect(str(rebuild_db_path), isolation_level=None)
        reb_rw.row_factory = sqlite3.Row
        try:
            reb_rw.execute("PRAGMA foreign_keys = ON;")
            reb_rw.execute("BEGIN IMMEDIATE")
            reb_seq_row = reb_rw.execute(
                "SELECT value FROM local_meta WHERE key = 'current_sync_seq'"
            ).fetchone()
            rebuild_seq = int(reb_seq_row["value"]) if reb_seq_row is not None else 0
            final_seq = max(rebuild_seq, bound_pushed_seq, old_current_sync_seq)

            # Restore original instance_id & monotonic MAX current_sync_seq.
            reb_rw.execute(
                "INSERT OR REPLACE INTO local_meta(key, value) VALUES ('instance_id', ?)",
                (str(old_instance_id),),
            )
            reb_rw.execute(
                "INSERT OR REPLACE INTO local_meta(key, value) VALUES ('current_sync_seq', ?)",
                (str(final_seq),),
            )
            reb_rw.execute("DELETE FROM local_meta WHERE key = 'bootstrap_state'")
            reb_rw.execute(
                """INSERT INTO s3_restore_state (
                       id, phase, vault_id, bucket_fingerprint,
                       snapshot_term, snapshot_id, snapshot_meta_digest,
                       started_at, updated_at
                   ) VALUES (1, 'idle', NULL, NULL, NULL, NULL, NULL, NULL, ?)
                   ON CONFLICT(id) DO UPDATE SET
                       phase = 'idle',
                       vault_id = NULL,
                       bucket_fingerprint = NULL,
                       snapshot_term = NULL,
                       snapshot_id = NULL,
                       snapshot_meta_digest = NULL,
                       started_at = NULL,
                       updated_at = excluded.updated_at""",
                (now_str,),
            )

            # Remove own slot from s3_device_cursors & invalidate legacy LAN sync baselines.
            if bound_slot_id is not None:
                reb_rw.execute(
                    "DELETE FROM s3_device_cursors WHERE vault_id = ? AND slot_id = ?",
                    (old_vault_id, bound_slot_id),
                )
            reb_rw.execute("DELETE FROM sync_peer_cursors")
            reb_rw.execute("DELETE FROM sync_inbound_watermarks WHERE source_scope LIKE 'lan_%'")
            reb_rw.execute(
                "DELETE FROM sync_publish_outbox WHERE destination_key = ?",
                (f"s3:{old_vault_id}",),
            )

            first_pub = 1 if (old_local_role == "windows_primary" and bound_pushed_seq > 0) else 0
            reb_rw.execute(
                """INSERT INTO s3_sync_state (
                       id, config_revision, bucket_fingerprint, vault_id,
                       local_slot_id, local_role, primary_term, init_state,
                       key_ref, local_last_pushed_seq, local_manifest_generation,
                       local_manifest_etag, local_manifest_bytes_sha256,
                       local_last_commit_id, local_last_commit_digest,
                       local_device_name_synced, windows_primary_first_published,
                       read_only_restore_only, probe_config_revision,
                       probe_bucket_fingerprint, last_capability_probe_at,
                       capability_report_json, remote_halt_reason,
                       handover_freeze_state, handover_freeze_ticket_json,
                       backup_status, updated_at
                   ) VALUES (
                       1, ?, ?, ?, ?, ?, ?, 'READY',
                       ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, 'none', NULL, 'unconfigured', ?
                   )
                   ON CONFLICT(id) DO UPDATE SET
                       config_revision = excluded.config_revision,
                       bucket_fingerprint = excluded.bucket_fingerprint,
                       vault_id = excluded.vault_id,
                       local_slot_id = excluded.local_slot_id,
                       local_role = excluded.local_role,
                       primary_term = excluded.primary_term,
                       init_state = 'READY',
                       key_ref = excluded.key_ref,
                       local_last_pushed_seq = excluded.local_last_pushed_seq,
                       local_manifest_generation = excluded.local_manifest_generation,
                       local_manifest_etag = excluded.local_manifest_etag,
                       local_manifest_bytes_sha256 = excluded.local_manifest_bytes_sha256,
                       local_last_commit_id = excluded.local_last_commit_id,
                       local_last_commit_digest = excluded.local_last_commit_digest,
                       local_device_name_synced = excluded.local_device_name_synced,
                       windows_primary_first_published = excluded.windows_primary_first_published,
                       read_only_restore_only = excluded.read_only_restore_only,
                       probe_config_revision = excluded.probe_config_revision,
                       probe_bucket_fingerprint = excluded.probe_bucket_fingerprint,
                       last_capability_probe_at = excluded.last_capability_probe_at,
                       capability_report_json = excluded.capability_report_json,
                       remote_halt_reason = NULL,
                       handover_freeze_state = 'none',
                       handover_freeze_ticket_json = NULL,
                       backup_status = 'unconfigured',
                       updated_at = excluded.updated_at""",
                (
                    old_config_rev,
                    str(old_bucket_fp),
                    old_vault_id,
                    bound_slot_id,
                    old_local_role,
                    latest_cp.primary_term,
                    bound_key_ref,
                    bound_pushed_seq,
                    bound_manifest_gen,
                    bound_manifest_etag,
                    str(bound_manifest_sha) if bound_manifest_sha is not None else None,
                    bound_commit_id,
                    str(bound_commit_dig) if bound_commit_dig is not None else None,
                    bound_dev_name,
                    first_pub,
                    bound_ro,
                    old_probe_rev,
                    str(old_probe_fp) if old_probe_fp is not None else None,
                    str(old_probe_at) if old_probe_at is not None else None,
                    old_cap_json,
                    now_str,
                ),
            )
            self._state_store.upsert_roster_checkpoint_in_tx(
                reb_rw,
                vault_id=old_vault_id,
                bucket_fingerprint=old_bucket_fp,
                checkpoint=latest_cp,
                roster_etag=latest_etag,
                now=now_str,
            )
            reb_rw.execute("COMMIT")
            # Truncate WAL so rebuild.db is a single self-contained file before swap.
            reb_rw.execute("PRAGMA wal_checkpoint(TRUNCATE);")
        except BaseException:
            if reb_rw.in_transaction:
                reb_rw.execute("ROLLBACK")
            raise
        finally:
            reb_rw.close()

        # 7. Mark journal 'swapping' and execute atomic swap + Database reopen!
        jobj["state"] = "swapping"
        jobj["quarantine_rel_path"] = quarantine_rel
        tmp_j = journal_path.with_suffix(".tmp")
        tmp_j.write_text(json.dumps(jobj, sort_keys=True, separators=(",", ":")), encoding="utf-8")
        os.replace(tmp_j, journal_path)

        self._finish_divergence_swap_steps(
            staging=staging,
            staged_dir=staged_dir,
            backup_dir=backup_dir,
            journal_path=journal_path,
            jobj=jobj,
        )
        # Clean up backup & journal after successful reopen!
        shutil.rmtree(backup_dir, ignore_errors=True)
        staging.remove_wal_dir(rebuild_rel_dir)
        journal_path.unlink(missing_ok=True)

        return S3DivergenceRejoinReport(
            rebuild_id=rebuild_id,
            quarantine_archive_rel_path=quarantine_rel,
            quarantined_row_count=len(quarantined_rows),
            restored_own_slot=restored_own_slot,
            local_slot_id=bound_slot_id,
            restored_manifest_generation=bound_manifest_gen,
            current_sync_seq=final_seq,
            restore_report=restore_report,
        )

    def get_active_wal(self, vault_id: str, slot_id: str) -> S3OutboxWalRecord | None:
        return self._state_store.get_active_wal(vault_id, slot_id)

    def capture_publish_snapshot(
        self,
        *,
        vault_id: str,
        since_seq: int,
        publish_role: SyncRole,
        segment_soft_budget_bytes: int,
    ) -> PublishSnapshotBundle:
        """Capture bounded publish pages on an independent read-only MVCC SQLite connection."""
        target_peer = InstanceId(f"s3#{vault_id}")
        slices: list[PublishSegmentSlice] = []
        all_blobs: dict[tuple[S3BlobPartition, str, str], S3RequiredBlobDecl] = {}

        with self._db.open_readonly_snapshot() as ro_conn:
            upper_seq = self._state_store.current_sync_seq_in_tx(ro_conn)
            if upper_seq <= since_seq:
                return PublishSnapshotBundle(upper_seq=upper_seq, slices=(), all_required_blobs=())

            cursor_seq = since_seq
            while cursor_seq < upper_seq:
                page = self._sync_store.get_changes_page_on_conn(
                    ro_conn,
                    cursor_seq,
                    target_peer,
                    upper_seq=upper_seq,
                    max_bytes=segment_soft_budget_bytes,
                    for_push=True,
                    publish_role=publish_role,
                )
                seg_through = page.batch.max_seq
                if seg_through <= cursor_seq:
                    seg_through = upper_seq

                accepted_wire: tuple[S3AcceptedCreationWire, ...] = ()
                if publish_role == "windows_primary" and page.batch.tables:
                    acc_records = self._sync_store.list_accepted_creations_for_tables_on_conn(
                        ro_conn, page.batch.tables
                    )
                    accepted_wire = tuple(
                        S3AcceptedCreationWire(
                            type_pk=r.type_pk,
                            creator_instance_id=r.creator_instance_id,
                            event_digest=r.event_digest,
                            accepted_at=r.accepted_at,
                        )
                        for r in acc_records
                    )

                seg_blobs_map: dict[tuple[S3BlobPartition, str, str], S3RequiredBlobDecl] = {}
                for rows in page.batch.tables.values():
                    for row in rows:
                        for ref in self._sync_store.extract_blob_refs_from_row(row):
                            decl = S3RequiredBlobDecl(
                                partition=ref.partition,
                                sha256=ref.sha256,
                                size_bytes=ref.size_bytes,
                                ref_version=ref.ref_version,
                            )
                            key = (decl.partition, str(decl.sha256), decl.ref_version)
                            seg_blobs_map[key] = decl
                            all_blobs[key] = decl

                slices.append(
                    PublishSegmentSlice(
                        from_seq_exclusive=cursor_seq,
                        through_seq=seg_through,
                        page=page,
                        accepted_creations=accepted_wire,
                        required_blobs=tuple(
                            seg_blobs_map[k] for k in sorted(seg_blobs_map.keys())
                        ),
                    )
                )
                cursor_seq = seg_through
                if not page.has_more:
                    break

        return PublishSnapshotBundle(
            upper_seq=upper_seq,
            slices=tuple(slices),
            all_required_blobs=tuple(all_blobs[k] for k in sorted(all_blobs.keys())),
        )

    def acquire_wal_staging_pins(
        self,
        *,
        vault_id: str,
        wal_id: str,
        blobs: Sequence[S3RequiredBlobDecl],
    ) -> None:
        self._state_store.acquire_wal_staging_pins(vault_id=vault_id, wal_id=wal_id, blobs=blobs)

    def release_wal_staging_pins(self, *, vault_id: str, wal_id: str) -> None:
        self._state_store.release_wal_staging_pins(vault_id=vault_id, wal_id=wal_id)

    def cleanup_orphan_wal_staging_pins(self, vault_id: str) -> int:
        return self._state_store.cleanup_orphan_wal_staging_pins(vault_id)

    def register_prepared_wal_atomic(
        self,
        *,
        wal: S3OutboxWalRecord,
        blinded_keys_by_sha: Mapping[Sha256Hex, str],
        expected_pushed_seq: int,
        expected_manifest_generation: int,
        expected_manifest_etag: str | None,
    ) -> S3OutboxWalRecord:
        return self._state_store.register_prepared_wal_atomic(
            wal=wal,
            blinded_keys_by_sha=blinded_keys_by_sha,
            expected_pushed_seq=expected_pushed_seq,
            expected_manifest_generation=expected_manifest_generation,
            expected_manifest_etag=expected_manifest_etag,
        )

    def update_wal_state(self, wal_id: str, state: S3WalState) -> None:
        self._state_store.update_wal_state(wal_id, state)

    def confirm_wal_atomic(
        self,
        *,
        wal: S3OutboxWalRecord,
        remote_etag: str,
        halt_reason_after: str | None = None,
    ) -> S3SyncStateRecord:
        return self._state_store.confirm_wal_atomic(
            wal=wal,
            remote_etag=remote_etag,
            outbox_store=self._outbox_store,
            halt_reason_after=halt_reason_after,
        )

    def extract_blob_refs_from_row(self, row: SyncRow) -> tuple[S3RequiredBlobDecl, ...]:
        return tuple(
            S3RequiredBlobDecl(
                partition=r.partition,
                sha256=r.sha256,
                size_bytes=r.size_bytes,
                ref_version=r.ref_version,
            )
            for r in self._sync_store.extract_blob_refs_from_row(row)
        )

    def active_blob_refs(self) -> tuple[S3RequiredBlobDecl, ...]:
        return tuple(
            S3RequiredBlobDecl(
                partition=r.partition,
                sha256=r.sha256,
                size_bytes=r.size_bytes,
                ref_version=r.ref_version,
            )
            for r in self._sync_store.active_blob_refs()
        )

    def apply_remote_segment_atomic(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        slot_id: str,
        signer_instance_id: InstanceId,
        trusted_role: SyncRole,
        segment: DeviceSegmentPayload,
        commit_digest: Sha256Hex,
        blinded_key_fn: Callable[[Sha256Hex], str],
        restore_mode: bool = False,
    ) -> BatchApplyResult:
        """Apply one verified S3 segment in a SINGLE outer SQLite transaction (no drain/post-hooks)."""
        batch = SyncChangesBatch(
            from_instance_id=signer_instance_id,
            max_seq=segment.through_seq,
            tables=dict(segment.tables),
            creation_proofs=segment.creation_proofs,
            dependency_hints=segment.dependency_hints,
        )
        ctx = SyncApplyContext(
            peer_instance_id=signer_instance_id,
            trusted_role=trusted_role,
            channel_peer_id=InstanceId(f"s3#{vault_id}"),
            source_scope=f"s3:{vault_id}",
            source_actor_id=slot_id,
            commit_id=segment.commit_id,
            creation_proofs={p.type_pk: p for p in segment.creation_proofs},
            dependency_hints={(h.table, h.pk): h for h in segment.dependency_hints},
            restore_mode=restore_mode,
        )
        accepted_records = tuple(
            AcceptedMobileTypeCreationRecord(
                type_pk=a.type_pk,
                creator_instance_id=a.creator_instance_id,
                event_digest=a.event_digest,
                accepted_at=a.accepted_at,
            )
            for a in segment.accepted_mobile_type_creations
        )
        with self._db.transaction() as conn:
            res = self._sync_store.apply_batch_in_tx(
                conn,
                batch,
                advance_pull_cursor=False,
                apply_context=ctx,
                accepted_creation_records=accepted_records,
            )
            if res.changed_keys_by_table:
                winning_refs = self._sync_store.active_blob_refs_for_changed_in_tx(
                    conn, res.changed_keys_by_table
                )
                self._state_store.sync_download_tasks_for_winning_refs_in_tx(
                    conn,
                    vault_id=vault_id,
                    bucket_fingerprint=bucket_fingerprint,
                    changed_by_table=res.changed_keys_by_table,
                    winning_refs=winning_refs,
                    blinded_key_fn=blinded_key_fn,
                )
            self._state_store.update_applied_cursor_in_tx(
                conn,
                vault_id=vault_id,
                slot_id=slot_id,
                applied_through_seq=segment.through_seq,
                applied_commit_id=segment.commit_id,
                applied_commit_digest=commit_digest,
            )
            if res.mutated > 0 or res.deferred_count > 0 or res.quarantined_count > 0:
                self._state_store.invalidate_complete_verifications_in_tx(
                    conn, vault_id, "REMOTE_SEGMENT_APPLIED"
                )
            return res

    def drain_deferred_rows(
        self,
        *,
        depends_on_filter: Mapping[str, frozenset[str]] | None = None,
    ) -> BatchApplyResult:
        return self._sync_store.drain_deferred_rows(depends_on_filter=depends_on_filter)

    def get_blob_task(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        direction: S3BlobDirection,
        partition: S3BlobPartition,
        plain_sha256: Sha256Hex,
    ) -> S3BlobTaskRecord | None:
        return self._state_store.get_blob_task(
            vault_id=vault_id,
            bucket_fingerprint=bucket_fingerprint,
            direction=direction,
            partition=partition,
            plain_sha256=plain_sha256,
        )

    def list_blob_tasks(
        self,
        vault_id: str,
        *,
        direction: S3BlobDirection | None = None,
        states: Sequence[S3BlobTaskState] | None = None,
    ) -> list[S3BlobTaskRecord]:
        return self._state_store.list_blob_tasks(vault_id, direction=direction, states=states)

    def update_blob_task(
        self,
        task_id: str,
        *,
        state: S3BlobTaskState | None = None,
        source_verified_sha256: Sha256Hex | object | None = ...,
        upload_id: str | object | None = ...,
        lpb2_header_b64: str | object | None = ...,
        part_layout_json: str | object | None = ...,
        uploaded_parts_json: str | None = None,
        remote_etag: str | object | None = ...,
        staged_rel_path: str | object | None = ...,
        bytes_transferred: int | None = None,
        last_error: str | object | None = ...,
    ) -> None:
        self._state_store.update_blob_task(
            task_id,
            state=state,
            source_verified_sha256=source_verified_sha256,
            upload_id=upload_id,
            lpb2_header_b64=lpb2_header_b64,
            part_layout_json=part_layout_json,
            uploaded_parts_json=uploaded_parts_json,
            remote_etag=remote_etag,
            staged_rel_path=staged_rel_path,
            bytes_transferred=bytes_transferred,
            last_error=last_error,
        )

    def release_download_pins_for_blob(
        self,
        *,
        vault_id: str,
        partition: S3BlobPartition,
        plain_sha256: Sha256Hex,
    ) -> None:
        self._state_store.release_download_pins_for_blob(
            vault_id=vault_id, partition=partition, plain_sha256=plain_sha256
        )

    def upsert_uploaded_blob(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        partition: S3BlobPartition,
        plain_sha256: Sha256Hex,
        blinded_rel_key: str,
        plain_size: int,
        ciphertext_size: int,
        remote_etag: str,
        full_verified: bool,
    ) -> None:
        self._state_store.upsert_uploaded_blob(
            vault_id=vault_id,
            bucket_fingerprint=bucket_fingerprint,
            partition=partition,
            plain_sha256=plain_sha256,
            blinded_rel_key=blinded_rel_key,
            plain_size=plain_size,
            ciphertext_size=ciphertext_size,
            remote_etag=remote_etag,
            full_verified=full_verified,
        )

    def get_uploaded_blob(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        partition: S3BlobPartition,
        plain_sha256: Sha256Hex,
    ) -> S3UploadedBlobRecord | None:
        return self._state_store.get_uploaded_blob(
            vault_id=vault_id,
            bucket_fingerprint=bucket_fingerprint,
            partition=partition,
            plain_sha256=plain_sha256,
        )

    def finalize_backup_verification_atomic(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        mode: BackupVerifyMode,
        start_seq: int,
        roster_generation: int,
        roster_digest: Sha256Hex,
        active_primary_slot_id: str,
        checkpoint_kind: Literal["commit", "snapshot"],
        checkpoint_id: str,
        commit_digest: Sha256Hex,
        slot_checkpoints_json: str,
        recovery_proof_kind: S3RecoveryProofKind,
        snapshot_baseline_ref_json: str | None,
        history_segments_verified: int,
        history_chain_complete: bool,
        frozen_required_blobs_digest: Sha256Hex,
        required_blob_count: int,
        verified_blob_count: int,
        missing_blob_count: int,
        corrupt_blob_count: int,
        missing_blobs_json: str,
        unconsumed_remote_commits: bool,
        remote_drifted_during_verify: bool,
        side_effects_report: SideEffectReconcileReport,
        running_sessions_now: int,
        failure_reason: str | None,
    ) -> tuple[S3BackupVerificationRecord, S3BackupStatus]:
        """Final short write tx re-checking ALL local invariants before certifying backup_complete."""
        now_ts = format_utc_us(self._db.clock.now_utc())
        with self._db.transaction() as conn:
            st = self._state_store.get_state_in_tx(conn)
            cur_seq = self._state_store.current_sync_seq_in_tx(conn)
            pending_outbox = self._state_store.count_pending_outbox_in_tx(conn, f"s3:{vault_id}")
            active_wals = self._state_store.count_active_wals_in_tx(conn, vault_id)
            unresolved_deferred = self._state_store.count_unresolved_deferred_in_tx(conn)

            cur_refs = self._sync_store.active_blob_refs_on_conn(conn)
            cur_decls = [
                {
                    "partition": r.partition,
                    "ref_version": r.ref_version,
                    "sha256": str(r.sha256),
                    "size_bytes": r.size_bytes,
                }
                for r in cur_refs
            ]
            recomputed_blobs_digest = sha256_text(canonical_json_value(cur_decls))

            # Check primary first-publish or snapshot baseline condition.
            snap_st = self._state_store.get_snapshot_state_in_tx(conn, vault_id)
            primary_published_ok = False
            if st is not None:
                if st.local_role == "windows_primary":
                    primary_published_ok = bool(
                        st.windows_primary_first_published
                        or checkpoint_kind == "snapshot"
                        or (snap_st is not None and snap_st.last_published_term is not None)
                    )
                else:
                    primary_cursor = conn.execute(
                        """SELECT applied_through_seq FROM s3_device_cursors
                           WHERE vault_id = ? AND slot_id = ?""",
                        (vault_id, active_primary_slot_id),
                    ).fetchone()
                    primary_published_ok = bool(
                        (
                            primary_cursor is not None
                            and int(primary_cursor["applied_through_seq"]) >= 1
                        )
                        or (snap_st is not None and snap_st.last_restored_term is not None)
                        or recovery_proof_kind == "snapshot_baseline"
                    )

            recovery_proof_ok = (
                history_chain_complete
                if recovery_proof_kind == "genesis_chain"
                else (
                    snapshot_baseline_ref_json is not None
                    and len(snapshot_baseline_ref_json.strip()) > 2
                )
            )

            has_unpublished_local = False
            if st is not None and st.local_last_pushed_seq != cur_seq:
                if st.local_last_pushed_seq > cur_seq:
                    has_unpublished_local = True
                else:
                    unpub_page = self._sync_store.get_changes_page_on_conn(
                        conn,
                        since_seq=st.local_last_pushed_seq,
                        target_peer_id=InstanceId(f"s3#{vault_id}"),
                        upper_seq=cur_seq,
                        publish_role=st.local_role,
                    )
                    has_unpublished_local = any(
                        bool(rows) for rows in unpub_page.batch.tables.values()
                    )

            invalidation: str | None = failure_reason
            if invalidation is None:
                if st is None or st.init_state != "READY":
                    invalidation = "NOT_READY"
                elif st.remote_halt_reason is not None:
                    invalidation = st.remote_halt_reason
                elif mode != "certify":
                    invalidation = "PATROL_ONLY"
                elif (
                    side_effects_report.status != "completed"
                    or side_effects_report.remaining_count > 0
                ):
                    invalidation = "SIDE_EFFECTS_PENDING"
                elif running_sessions_now > 0:
                    invalidation = "ACTIVE_CHAT_SESSION_RUNNING"
                elif remote_drifted_during_verify:
                    invalidation = "REMOTE_STATE_CHANGED_DURING_VERIFY"
                elif unconsumed_remote_commits:
                    invalidation = "UNCONSUMED_REMOTE_COMMITS"
                elif cur_seq != start_seq:
                    invalidation = "LOCAL_WRITE_DURING_VERIFY"
                elif has_unpublished_local:
                    invalidation = "UNPUBLISHED_LOCAL_SEQ"
                elif pending_outbox > 0:
                    invalidation = "OUTBOX_PENDING"
                elif active_wals > 0:
                    invalidation = "ACTIVE_WAL_PENDING"
                elif unresolved_deferred > 0:
                    invalidation = "DEFERRED_ROWS_PENDING"
                elif not primary_published_ok:
                    invalidation = "PRIMARY_FIRST_PUBLISH_REQUIRED"
                elif recomputed_blobs_digest != frozen_required_blobs_digest:
                    invalidation = "REQUIRED_BLOBS_CHANGED_DURING_VERIFY"
                elif not recovery_proof_ok:
                    invalidation = "HISTORY_CHAIN_INCOMPLETE"
                elif (
                    verified_blob_count != required_blob_count
                    or missing_blob_count != 0
                    or corrupt_blob_count != 0
                ):
                    invalidation = "BLOBS_INCOMPLETE_OR_CORRUPT"

            is_complete = invalidation is None
            if st is None or st.init_state != "READY":
                new_status: S3BackupStatus = "unconfigured"
            elif st.remote_halt_reason is not None:
                new_status = "halted"
            elif is_complete:
                new_status = "backup_complete"
            elif missing_blob_count > 0 or corrupt_blob_count > 0:
                new_status = "blobs_pending"
            elif (
                verified_blob_count == required_blob_count
                and required_blob_count >= 0
                and recovery_proof_ok
            ):
                new_status = "blobs_verified"
            else:
                new_status = "metadata_published"

            record = S3BackupVerificationRecord(
                verification_id=new_uuid7(),
                vault_id=vault_id,
                bucket_fingerprint=bucket_fingerprint,
                roster_generation=roster_generation,
                roster_digest=roster_digest,
                checkpoint_kind=checkpoint_kind,
                checkpoint_id=checkpoint_id,
                commit_digest=commit_digest,
                slot_checkpoints_json=slot_checkpoints_json,
                history_segments_verified=history_segments_verified,
                history_chain_complete=history_chain_complete,
                required_blobs_digest=frozen_required_blobs_digest,
                required_blob_count=required_blob_count,
                verified_blob_count=verified_blob_count,
                missing_blob_count=missing_blob_count,
                corrupt_blob_count=corrupt_blob_count,
                missing_blobs_json=missing_blobs_json,
                is_complete=is_complete,
                invalidation_reason=invalidation,
                verified_at=now_ts,
                recovery_proof_kind=recovery_proof_kind,
                snapshot_baseline_ref_json=snapshot_baseline_ref_json,
            )
            self._state_store.record_backup_verification_in_tx(
                conn, record=record, new_backup_status=new_status
            )
            return record, new_status

    def get_latest_backup_verification(self, vault_id: str) -> S3BackupVerificationRecord | None:
        return self._state_store.get_latest_backup_verification(vault_id)

    def update_backup_status(self, status: S3BackupStatus) -> None:
        self._state_store.update_backup_status(status)
