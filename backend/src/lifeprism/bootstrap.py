from __future__ import annotations

import socket
import sqlite3
import sys
import threading
import time
from collections.abc import Callable, Mapping
from contextlib import AbstractContextManager, nullcontext
from dataclasses import dataclass, field
from pathlib import Path
from types import TracebackType
from typing import Any, Literal, Self

from lifeprism.contexts.activity.infra import ActivityRepository, ActivitySyncAdapter
from lifeprism.contexts.activity.infra.classification import ClassificationSyncAdapter
from lifeprism.contexts.activity.infra.worker import ClassificationWorker
from lifeprism.contexts.chat.application import ChatHistory, ChatSettingsPort
from lifeprism.contexts.chat.application.monitor import ChatMonitor
from lifeprism.contexts.chat.infra import LocalChatSettingsStore, SqliteChatHistory
from lifeprism.contexts.chat.infra.documents import AgentDocuments
from lifeprism.contexts.chat.infra.monitor import SqliteChatMonitor
from lifeprism.contexts.chat.infra.record_actions import RecordActions
from lifeprism.contexts.chat.infra.session_files import SessionFiles, safe_dir
from lifeprism.contexts.chat.infra.sync_adapter import SessionSyncAdapter
from lifeprism.contexts.commitments.application import CommitmentService
from lifeprism.contexts.commitments.infra import (
    CommitmentSyncAdapter,
    SqliteCommitmentRepository,
)
from lifeprism.contexts.custom_records.application.service import RecordsService
from lifeprism.contexts.custom_records.infra.sqlite import (
    RecordsRepository,
    RecordsSyncAdapter,
    backfill_accepted_mobile_type_creations,
)
from lifeprism.contexts.diary.application import (
    DiaryMirrorService,
    DiaryMirrorSyncBridge,
    DiaryService,
)
from lifeprism.contexts.diary.domain import MirrorHealthSnapshot
from lifeprism.contexts.diary.infra import (
    DiaryConflictSyncAdapter,
    DiarySyncAdapter,
    LocalDiaryFileStore,
    SqliteDiaryConflictRepository,
    SqliteDiaryMirrorOutboxRepository,
    SqliteDiaryMirrorStateRepository,
    SqliteDiaryRepository,
)
from lifeprism.contexts.habits.application import HabitService
from lifeprism.contexts.habits.infra import HabitRepository, HabitSyncAdapter
from lifeprism.contexts.media.application import MediaService
from lifeprism.contexts.media.infra import (
    LocalBlobStore,
    MediaSyncAdapter,
    SqliteMediaRepository,
)
from lifeprism.contexts.mood.application import MoodService
from lifeprism.contexts.mood.infra import (
    MoodEntrySyncAdapter,
    MoodFactorSyncAdapter,
    MoodWordSyncAdapter,
    SqliteMoodRepository,
)
from lifeprism.contexts.sync.application import (
    DeviceIdentityService,
    ObjectSyncEngine,
    PairingService,
    SyncCoordinator,
    SyncEngine,
)
from lifeprism.contexts.sync.application.auto_scheduler import AutoSyncScheduler
from lifeprism.contexts.sync.domain import (
    DEFAULT_BLOB_CHUNK_BYTES,
    DEFAULT_CHANGES_PAGE_BYTES,
    DEFAULT_MAX_BLOB_BYTES,
    DEFAULT_MAX_CLOCK_SKEW_SECONDS,
    MAX_CHANGES_PAYLOAD_BYTES,
    MAX_PULL_PAGES_PER_ROUND,
    MAX_PUSH_PAGES_PER_ROUND,
    PostSyncHookPort,
    PreSyncHookPort,
)
from lifeprism.contexts.sync.domain.s3_models import (
    S3_SNAPSHOT_PART_SOFT_BUDGET_BYTES,
    RosterCheckpoint,
)
from lifeprism.contexts.sync.domain.s3_ports import AppendOnlyObjectStorePort, SyncCryptoPort
from lifeprism.contexts.sync.domain.s3_wal import (
    S3_SEGMENT_SOFT_BUDGET_BYTES,
    PreMergeBackupVerifierPort,
    S3KeyMaterial,
    S3KeyStorePort,
    S3SnapshotRestoreReport,
    SideEffectReconcileReport,
    SideEffectReconcileStatus,
)
from lifeprism.contexts.sync.infra import (
    FailClosedPreMergeBackupVerifier,
    InMemoryS3KeyStore,
    LocalFileS3KeyStore,
    LocalS3FileStaging,
    SqliteKnownDeviceRepository,
    SqlitePairedPeerRepository,
    SqliteS3EngineBackend,
    SqliteS3StateStore,
    SqliteSyncStore,
    SyncPublishOutboxStore,
    WindowsDpapiS3KeyStore,
    migrate_legacy_file_keystore_if_needed,
)
from lifeprism.contexts.sync.infra.safety_backup import SafetyBackup
from lifeprism.contexts.time_blocks.application import TimeBlockService
from lifeprism.contexts.time_blocks.infra import (
    SqliteTimeBlockRepository,
    TimeBlockSyncAdapter,
)
from lifeprism.contexts.values.application import ValuesService
from lifeprism.contexts.values.infra import (
    CoreValueSyncAdapter,
    SqliteValuesRepository,
    ValueFilamentSyncAdapter,
    ValueScenarioSyncAdapter,
)
from lifeprism.infra.config import AppPaths, DataDirLock, Settings
from lifeprism.infra.db import BlobPartition, Database
from lifeprism.infra.llm import Gateway, ModelService, WindowsVault, provider_api_base
from lifeprism.infra.preferences import Preferences
from lifeprism.infra.provider_transfer import ProviderTransfers
from lifeprism.infra.s3_transfer import S3Transfers
from lifeprism.infra.sync_requests import SyncRequests
from lifeprism.infra.sync_revisions import SyncRevisions
from lifeprism.personal_transfer import PersonalTransfers
from lifeprism.shared import (
    ClockPort,
    InstanceId,
    LocalDate,
    Sha256Hex,
    SyncRole,
    ValidationError,
    format_utc_us,
)

BlobInstallOutcome = Literal["installed", "deferred", "obsolete"]


@dataclass(slots=True)
class _SyncBlobs:
    """Route the common chunk protocol and explicit-partition S3 installs to disjoint stores."""

    media: LocalBlobStore
    snapshots: LocalBlobStore
    files: SessionFiles
    revisions: SyncRevisions
    db: Database

    def _store(self, sha: Sha256Hex) -> LocalBlobStore:
        return self.snapshots if self.files.owns(sha) else self.media

    def _store_for_partition(self, partition: BlobPartition) -> LocalBlobStore:
        return self.snapshots if partition == "session_snapshot" else self.media

    def has_verified(self, sha256: Sha256Hex, *, expected_size: int | None = None) -> bool:
        return self._store(sha256).has_verified(sha256, expected_size=expected_size)

    def has_verified_in_partition(
        self,
        partition: BlobPartition,
        sha256: Sha256Hex,
        *,
        expected_size: int | None = None,
    ) -> bool:
        return self._store_for_partition(partition).has_verified(
            sha256, expected_size=expected_size
        )

    def verified_source_path(
        self,
        partition: BlobPartition,
        sha256: Sha256Hex,
        *,
        expected_size: int,
    ) -> Path | None:
        store = self._store_for_partition(partition)
        if not store.has_verified(sha256, expected_size=expected_size):
            return None
        return store.path_for(sha256)

    def read_verified_chunk(
        self, sha256: Sha256Hex, *, offset: int, length: int, expected_size: int
    ) -> bytes | None:
        return self._store(sha256).read_verified_chunk(
            sha256, offset=offset, length=length, expected_size=expected_size
        )

    def partial_size(self, sha256: Sha256Hex) -> int:
        return self._store(sha256).partial_size(sha256)

    def reset_partial_if_oversized(self, sha256: Sha256Hex, *, expected_size: int) -> int:
        return self._store(sha256).reset_partial_if_oversized(sha256, expected_size=expected_size)

    def write_chunk(
        self, sha256: Sha256Hex, *, offset: int, data: bytes, expected_total_size: int | None = None
    ) -> int:
        return self._store(sha256).write_chunk(
            sha256, offset=offset, data=data, expected_total_size=expected_total_size
        )

    def finalize_partial(
        self,
        sha256: Sha256Hex,
        *,
        expected_total_size: int,
        commit_permit_factory: Callable[[], AbstractContextManager[None]] | None = None,
    ) -> Sha256Hex:
        store = self._store(sha256)
        if store is self.snapshots:
            # Complete all expensive read-only validation BEFORE acquiring the single continuous
            # commit permit spanning snapshot replace + live JSONL replace + SQLite COMMIT.
            part = store.verify_partial(sha256, expected_total_size=expected_total_size)
            if part is not None and part.exists():
                try:
                    self.files.validate_staged_snapshot(part, sha256)
                except ValidationError:
                    store.abort_partial(sha256)
                    raise
            permit_ctx = (
                commit_permit_factory() if commit_permit_factory is not None else nullcontext()
            )
            with permit_ctx:
                result = store.finalize_partial(sha256, expected_total_size=expected_total_size)
                try:
                    self.files.received(result)
                except ValidationError:
                    self.files.discard_uninstalled_snapshot(result)
                    raise
            return result

        result = store.finalize_partial(
            sha256,
            expected_total_size=expected_total_size,
            commit_permit_factory=commit_permit_factory,
        )
        self.revisions.on_media_available()
        return result

    def install_staged_blob(
        self,
        staged_path: Path,
        *,
        partition: BlobPartition,
        expected_sha256: Sha256Hex,
        expected_size: int,
        ref_version: str | None = None,
    ) -> BlobInstallOutcome:
        """Install a verified S3 plaintext staged file strictly into its explicit partition."""
        _ = ref_version
        with self.db.read() as conn:
            if partition == "session_snapshot":
                active_row = conn.execute(
                    """SELECT 1 FROM chat_session_files
                       WHERE sha256 = ? AND size_bytes = ? AND deleted_at IS NULL LIMIT 1""",
                    (str(expected_sha256), expected_size),
                ).fetchone()
            else:
                active_row = conn.execute(
                    """SELECT 1 FROM media_attachments
                       WHERE sha256 = ? AND size_bytes = ? AND deleted_at IS NULL LIMIT 1""",
                    (str(expected_sha256), expected_size),
                ).fetchone()
        if active_row is None:
            return "obsolete"

        if partition == "session_snapshot":
            self.files.validate_staged_snapshot(staged_path, expected_sha256)
            installed_sha = self.snapshots.install_staged_file(
                staged_path,
                expected_sha256=expected_sha256,
                expected_size=expected_size,
            )
            try:
                return self.files.received_with_status(installed_sha)
            except ValidationError:
                self.files.discard_uninstalled_snapshot(installed_sha)
                raise

        self.media.install_staged_file(
            staged_path,
            expected_sha256=expected_sha256,
            expected_size=expected_size,
        )
        self.revisions.on_media_available()
        return "installed"

    def abort_partial(self, sha256: Sha256Hex) -> None:
        self._store(sha256).abort_partial(sha256)


@dataclass(slots=True)
class _S3PartitionBlobStoreAdapter:
    """Explicit-partition S3 blob port backed by `_SyncBlobs`, `LocalS3FileStaging`, and `SessionFiles`."""

    sync_blobs: _SyncBlobs
    staging: LocalS3FileStaging
    files: SessionFiles

    def has_verified_in_partition(
        self,
        partition: BlobPartition,
        sha256: Sha256Hex,
        *,
        expected_size: int | None = None,
    ) -> bool:
        return self.sync_blobs.has_verified_in_partition(
            partition, sha256, expected_size=expected_size
        )

    def open_verified_source_reader(
        self,
        partition: BlobPartition,
        sha256: Sha256Hex,
        *,
        expected_size: int,
    ) -> Any | None:
        src = self.sync_blobs.verified_source_path(partition, sha256, expected_size=expected_size)
        if src is None:
            return None
        return src.open("rb")

    def read_verified_source_slice(
        self,
        partition: BlobPartition,
        sha256: Sha256Hex,
        *,
        expected_size: int,
        offset: int,
        length: int,
    ) -> bytes | None:
        store = (
            self.sync_blobs.snapshots if partition == "session_snapshot" else self.sync_blobs.media
        )
        return store.read_verified_chunk(
            sha256, offset=offset, length=length, expected_size=expected_size
        )

    def install_staged_partial(
        self,
        *,
        partition: BlobPartition,
        staged_rel_path: str,
        expected_sha256: Sha256Hex,
        expected_size: int,
        ref_version: str | None = None,
    ) -> BlobInstallOutcome:
        staged_path = self.staging.resolve_partial_path(staged_rel_path)
        return self.sync_blobs.install_staged_blob(
            staged_path,
            partition=partition,
            expected_sha256=expected_sha256,
            expected_size=expected_size,
            ref_version=ref_version,
        )

    def validate_session_snapshot_partial(self, staged_rel_path: str) -> None:
        staged_path = self.staging.resolve_partial_path(staged_rel_path)
        self.files.validate_jsonl_file(staged_path)


@dataclass(slots=True)
class _RuntimeSideEffectReconcilerAdapter:
    """Runtime-safe online side-effect reconciler (NEVER invokes offline SessionFiles.recover())."""

    files: SessionFiles
    diary_mirror: DiaryMirrorService | None
    documents: AgentDocuments
    sync_store: SqliteSyncStore
    post_sync_hooks: tuple[PostSyncHookPort, ...]

    def count_running_sessions(self) -> int:
        return self.files.count_running_sessions()

    def reconcile_online(self) -> SideEffectReconcileReport:
        _installed_chat, deferred_chat, failed_chat, running_sessions = (
            self.files.reconcile_pending_installs_online()
        )
        diary_pending = 0
        diary_review = 0
        if self.diary_mirror is not None:
            self.diary_mirror.retry_due()
            health = self.diary_mirror.health_snapshot()
            diary_pending = health.pending_count
            diary_review = health.review_count
        self.documents.reconcile()
        self.sync_store.drain_deferred_rows()

        failed_total = failed_chat + diary_review
        deferred_total = deferred_chat + running_sessions + diary_pending
        remaining_total = failed_total + deferred_total
        status: SideEffectReconcileStatus
        if failed_total > 0:
            status = "failed"
        elif deferred_total > 0:
            status = "deferred"
        else:
            status = "completed"
        return SideEffectReconcileReport(
            status=status,
            remaining_count=remaining_total,
            deferred_count=deferred_total,
            failed_count=failed_total,
            running_sessions_count=running_sessions,
        )

    def run_post_sync_hooks(self, changed_keys_by_table: Mapping[str, frozenset[str]]) -> bool:
        mutated = False
        for hook in self.post_sync_hooks:
            if hook.on_sync_applied(changed_keys_by_table):
                mutated = True
        return mutated


@dataclass(slots=True)
class _S3DeviceProfileAdapter:
    """Narrow local/S3 known-device profile adapter backed by `DeviceIdentityService`."""

    device_identity: DeviceIdentityService

    def get_local_device_name(self) -> str:
        return self.device_identity.get_local_profile().device_name

    def record_s3_device_name(
        self,
        *,
        vault_id: str,
        instance_id: InstanceId,
        device_name: str,
        role: SyncRole,
    ) -> None:
        self.device_identity.record_s3_device_name(
            vault_id=vault_id,
            instance_id=instance_id,
            device_name=device_name,
            role=role,
        )


@dataclass(slots=True)
class AppContainer:
    """Single explicit composition root for the LifePrism backend (zero global singletons)."""

    settings: Settings
    db: Database
    diary_service: DiaryService
    diary_mirror: DiaryMirrorService | None
    diary_files: LocalDiaryFileStore | None
    media_service: MediaService
    mood_service: MoodService
    values_service: ValuesService
    commitment_service: CommitmentService
    habit_service: HabitService
    time_block_service: TimeBlockService
    records_service: RecordsService
    activity_repository: ActivityRepository
    classification: ClassificationWorker
    preferences: Preferences
    models: ModelService
    auto_sync: AutoSyncScheduler
    s3_transfers: S3Transfers
    safety_backup: SafetyBackup
    provider_transfers: ProviderTransfers
    sync_requests: SyncRequests
    sync_revisions: SyncRevisions
    chat: ChatHistory
    chat_monitor: ChatMonitor
    record_actions: RecordActions
    chat_settings: ChatSettingsPort
    blob_store: LocalBlobStore
    sync_blobs: _SyncBlobs
    sync_outbox: SyncPublishOutboxStore
    sync_coordinator: SyncCoordinator
    sync_store: SqliteSyncStore
    sync_engine: SyncEngine
    s3_state_store: SqliteS3StateStore
    s3_staging: LocalS3FileStaging
    s3_engine_backend: SqliteS3EngineBackend
    s3_key_store: S3KeyStorePort
    s3_legacy_key_dir: Path
    s3_pre_merge_verifier: FailClosedPreMergeBackupVerifier
    _s3_partition_blobs: _S3PartitionBlobStoreAdapter
    _s3_reconciler: _RuntimeSideEffectReconcilerAdapter
    _s3_device_profile: _S3DeviceProfileAdapter
    _s3_pre_sync_hooks: tuple[PreSyncHookPort, ...]
    pairing_service: PairingService
    device_identity: DeviceIdentityService
    _data_dir_lock: DataDirLock
    personal_transfers: PersonalTransfers = field(default_factory=PersonalTransfers)
    _mirror_bridge: DiaryMirrorSyncBridge | None = None
    _close_lock: threading.Lock = field(default_factory=threading.Lock)
    _closed: bool = False

    def check_storage_sessions(self) -> None:
        # Opening a staged copy marks running turns as interrupted. Only the live
        # instance can say whether it is safe to take or install a backup.
        if self._s3_reconciler.count_running_sessions():
            raise ValidationError("Active session", code="S3_CHANGE_SESSIONS")

    def reconcile_before_storage_change(self) -> None:
        for hook in self._s3_pre_sync_hooks:
            hook.before_sync_read()

    def build_object_sync_engine(
        self,
        store: AppendOnlyObjectStorePort,
        *,
        crypto: SyncCryptoPort,
        key_store: S3KeyStorePort | None = None,
        pre_merge_verifier: PreMergeBackupVerifierPort | None = None,
        segment_soft_budget_bytes: int = S3_SEGMENT_SOFT_BUDGET_BYTES,
        snapshot_part_soft_budget_bytes: int = S3_SNAPSHOT_PART_SOFT_BUDGET_BYTES,
    ) -> ObjectSyncEngine:
        """Construct an ObjectSyncEngine bound to this container's DB, coordinator, and stores."""
        effective_ks = key_store if key_store is not None else self.s3_key_store
        if key_store is None:
            migrate_legacy_file_keystore_if_needed(
                db=self.db,
                state_store=self.s3_state_store,
                os_key_store=effective_ks,
                legacy_key_dir=self.s3_legacy_key_dir,
                staging=self.s3_staging,
                crypto=crypto,
            )

        def _isolated_rebuild_executor(
            *,
            staged_dir: Path,
            vault_id: str,
            bucket_fingerprint: Sha256Hex,
            seed_roster_checkpoint: RosterCheckpoint,
            seed_roster_etag: str | None,
        ) -> tuple[S3SnapshotRestoreReport, RosterCheckpoint, str | None]:
            st = self.s3_state_store.get_state()
            if st is None or st.key_ref is None:
                raise ValidationError(
                    "Missing local S3 key_ref during isolated divergence rebuild",
                    code="KEY_MATERIAL_MISSING",
                )
            cur_keys = effective_ks.load(st.key_ref)
            if cur_keys is None:
                raise ValidationError(
                    "Missing operational keystore entry during isolated divergence rebuild",
                    code="KEY_MATERIAL_MISSING",
                )
            ro_key_ref = f"vault:{vault_id}:readonly-rebuild"
            ro_ks = InMemoryS3KeyStore()
            ro_ks.save(
                ro_key_ref,
                S3KeyMaterial(
                    vault_id=vault_id,
                    rdk_32b=cur_keys.rdk_32b,
                    admin_pubkey_32b=cur_keys.admin_pubkey_32b,
                    local_slot_id=None,
                    device_seed_32b=None,
                    device_pubkey_32b=None,
                ),
            )
            iso_settings = Settings(
                paths=AppPaths(data_dir=staged_dir),
                device_prefix=self.settings.device_prefix,
                allow_real_user_data=self.settings.allow_real_user_data,
            )
            with AppContainer.build(
                iso_settings,
                clock=self.db.clock,
                enable_diary_mirror=False,
                reconcile_before_sync=False,
            ) as iso_container:
                now_str = str(format_utc_us(iso_container.db.clock.now_utc()))
                with iso_container.db.transaction() as iso_conn:
                    iso_conn.execute(
                        """INSERT INTO s3_sync_state (
                               id, config_revision, bucket_fingerprint, vault_id,
                               local_slot_id, local_role, primary_term, init_state,
                               key_ref, read_only_restore_only, backup_status, updated_at
                           ) VALUES (1, 1, ?, ?, NULL, 'mobile_client', ?, 'READY', ?, 1, 'unconfigured', ?)
                           ON CONFLICT(id) DO UPDATE SET
                               bucket_fingerprint = excluded.bucket_fingerprint,
                               vault_id = excluded.vault_id,
                               local_slot_id = NULL,
                               primary_term = excluded.primary_term,
                               init_state = 'READY',
                               key_ref = excluded.key_ref,
                               read_only_restore_only = 1,
                               updated_at = excluded.updated_at""",
                        (
                            str(bucket_fingerprint),
                            vault_id,
                            seed_roster_checkpoint.primary_term,
                            ro_key_ref,
                            now_str,
                        ),
                    )
                    iso_container.s3_state_store.upsert_roster_checkpoint_in_tx(
                        iso_conn,
                        vault_id=vault_id,
                        bucket_fingerprint=bucket_fingerprint,
                        checkpoint=seed_roster_checkpoint,
                        roster_etag=seed_roster_etag,
                        now=now_str,
                    )
                    iso_container.s3_state_store.set_restore_state_in_tx(
                        iso_conn,
                        phase="awaiting_snapshot",
                        vault_id=vault_id,
                        bucket_fingerprint=bucket_fingerprint,
                        snapshot_ref=None,
                        now=now_str,
                    )
                iso_engine = iso_container.build_object_sync_engine(
                    store=store,
                    crypto=crypto,
                    key_store=ro_ks,
                    segment_soft_budget_bytes=segment_soft_budget_bytes,
                    snapshot_part_soft_budget_bytes=snapshot_part_soft_budget_bytes,
                )
                restore_report = iso_engine.restore_from_snapshot(download_blobs=True)
                latest_cp_pair = iso_container.s3_state_store.get_roster_checkpoint(vault_id)
                if latest_cp_pair is None:
                    raise ValidationError(
                        "Isolated rebuild missing verified roster checkpoint",
                        code="ROSTER_CHECKPOINT_MISSING",
                    )
                return restore_report, latest_cp_pair[0], latest_cp_pair[1]

        return ObjectSyncEngine(
            backend=self.s3_engine_backend,
            store=store,
            crypto=crypto,
            coordinator=self.sync_coordinator,
            key_store=effective_ks,
            staging=self.s3_staging,
            partition_blobs=self._s3_partition_blobs,
            reconciler=self._s3_reconciler,
            device_profile=self._s3_device_profile,
            clock=self.db.clock,
            pre_merge_verifier=(
                pre_merge_verifier if pre_merge_verifier is not None else self.s3_pre_merge_verifier
            ),
            pre_sync_hooks=self._s3_pre_sync_hooks,
            segment_soft_budget_bytes=segment_soft_budget_bytes,
            snapshot_part_soft_budget_bytes=snapshot_part_soft_budget_bytes,
            isolated_rebuild_executor=_isolated_rebuild_executor,
        )

    @property
    def instance_id(self) -> InstanceId:
        return self.db.instance_id

    @property
    def is_data_dir_locked(self) -> bool:
        return self._data_dir_lock.is_held

    @property
    def mirror_health_snapshot(self) -> MirrorHealthSnapshot:
        if self.diary_mirror is None:
            return MirrorHealthSnapshot(pending_count=0, review_count=0, errors={})
        return self.diary_mirror.health_snapshot()

    @property
    def last_mirror_hook_errors(self) -> dict[LocalDate, str]:
        return dict(self.mirror_health_snapshot.errors)

    @classmethod
    def build(
        cls,
        settings: Settings,
        *,
        clock: ClockPort | None = None,
        enable_diary_mirror: bool = True,
        reconcile_before_sync: bool = True,
        max_blob_bytes: int = DEFAULT_MAX_BLOB_BYTES,
        blob_chunk_bytes: int = DEFAULT_BLOB_CHUNK_BYTES,
        max_clock_skew_seconds: int | None = DEFAULT_MAX_CLOCK_SKEW_SECONDS,
        pull_page_max_bytes: int = DEFAULT_CHANGES_PAGE_BYTES,
        push_batch_max_bytes: int = DEFAULT_CHANGES_PAGE_BYTES,
        max_pull_pages_per_round: int = MAX_PULL_PAGES_PER_ROUND,
        max_push_pages_per_round: int = MAX_PUSH_PAGES_PER_ROUND,
        hard_payload_limit_bytes: int = MAX_CHANGES_PAYLOAD_BYTES,
        local_sync_role: SyncRole = "windows_primary",
        retry_sleep: Callable[[float], None] = time.sleep,
    ) -> AppContainer:
        """Assemble all repositories, services, sync plugins, and ports cleanly from Settings."""
        settings.paths.ensure_dirs()
        data_dir_lock = DataDirLock.acquire(settings.paths.lock_path)
        db: Database | None = None
        try:
            db = Database(
                settings.paths.db_path,
                device_prefix=settings.device_prefix,
                clock=clock,
                allow_real_user_data=settings.allow_real_user_data,
            )
            diary_repo = SqliteDiaryRepository(db)
            preferences = Preferences(db)
            models = ModelService(preferences, WindowsVault(), Gateway())
            conflict_repo = SqliteDiaryConflictRepository(db)

            diary_files: LocalDiaryFileStore | None = None
            diary_mirror: DiaryMirrorService | None = None
            mirror_bridge: DiaryMirrorSyncBridge | None = None
            if enable_diary_mirror:
                mirror_state_repo = SqliteDiaryMirrorStateRepository(db)
                mirror_outbox_repo = SqliteDiaryMirrorOutboxRepository(db)
                diary_files = LocalDiaryFileStore(
                    settings.paths.diary_dir,
                    backup_dir=settings.paths.mirror_recovery_dir,
                    retry_sleep=retry_sleep,
                )
                diary_mirror = DiaryMirrorService(
                    diary_repo=diary_repo,
                    conflict_repo=conflict_repo,
                    mirror_state_repo=mirror_state_repo,
                    outbox_repo=mirror_outbox_repo,
                    file_store=diary_files,
                    uow=db,
                    clock=db.clock,
                    instance_id=db.instance_id,
                )
                mirror_bridge = DiaryMirrorSyncBridge(diary_mirror)

            diary_service = DiaryService(
                diary_repo=diary_repo,
                conflict_repo=conflict_repo,
                uow=db,
                clock=db.clock,
                instance_id=db.instance_id,
                mirror_service=diary_mirror,
            )

            blob_store = LocalBlobStore(
                settings.paths.media_dir,
                retry_sleep=retry_sleep,
            )
            media_repo = SqliteMediaRepository(db)
            media_service = MediaService(
                media_repo=media_repo,
                blob_store=blob_store,
                uow=db,
                clock=db.clock,
                instance_id=db.instance_id,
                max_blob_bytes=max_blob_bytes,
            )

            mood_repo = SqliteMoodRepository(db)
            mood_service = MoodService(
                repo=mood_repo,
                uow=db,
                clock=db.clock,
                instance_id=db.instance_id,
                media_cleanup=media_service,
            )

            values_repo = SqliteValuesRepository(db)
            values_service = ValuesService(
                repo=values_repo,
                uow=db,
                clock=db.clock,
                instance_id=db.instance_id,
            )
            commitment_repo = SqliteCommitmentRepository(db)
            commitment_service = CommitmentService(
                repo=commitment_repo,
                uow=db,
                clock=db.clock,
                instance_id=db.instance_id,
            )
            time_block_repo = SqliteTimeBlockRepository(db)
            time_block_service = TimeBlockService(
                repo=time_block_repo,
                uow=db,
                clock=db.clock,
                instance_id=db.instance_id,
            )

            # OCP table plugin wiring: each bounded context owns its explicit-SQL sync adapter.
            media_sync_adapter = MediaSyncAdapter()
            root = safe_dir(settings.paths.data_dir / "session")
            snapshots = LocalBlobStore(safe_dir(root / "snapshots"), retry_sleep=retry_sleep)
            files = SessionFiles(db, root, snapshots, max_blob_bytes)
            chat = SqliteChatHistory(db, files)
            session_adapter = SessionSyncAdapter(max_blob_bytes)
            chat_settings = LocalChatSettingsStore(preferences, settings.paths.agent_dir)
            documents = AgentDocuments(db, chat_settings)
            sync_outbox = SyncPublishOutboxStore(db)
            records_types_adapter = RecordsSyncAdapter("custom_record_types")
            sync_store = SqliteSyncStore(
                db,
                adapters=(
                    DiarySyncAdapter(
                        enable_mirror_outbox=enable_diary_mirror,
                        clock=db.clock,
                    ),
                    DiaryConflictSyncAdapter(),
                    MoodEntrySyncAdapter(),
                    MoodWordSyncAdapter(),
                    MoodFactorSyncAdapter(),
                    CoreValueSyncAdapter(),
                    ValueScenarioSyncAdapter(),
                    ValueFilamentSyncAdapter(),
                    CommitmentSyncAdapter(),
                    records_types_adapter,
                    RecordsSyncAdapter("custom_records"),
                    ActivitySyncAdapter(),
                    ClassificationSyncAdapter("activity_categories"),
                    ClassificationSyncAdapter("activity_labels"),
                    TimeBlockSyncAdapter(),
                    HabitSyncAdapter(),
                    media_sync_adapter,
                    session_adapter,
                    documents,
                ),
                blob_providers=(media_sync_adapter, session_adapter),
                accepted_creation_registries=(records_types_adapter,),
                hard_payload_limit_bytes=hard_payload_limit_bytes,
                outbox_store=sync_outbox,
                local_role=local_sync_role,
            )
            s3_state_store = SqliteS3StateStore(db)
            s3_staging = LocalS3FileStaging(settings.paths.data_dir)
            s3_legacy_key_dir = settings.paths.data_dir / ".s3-keys"
            s3_key_store: S3KeyStorePort = (
                WindowsDpapiS3KeyStore(settings.paths.data_dir / ".s3-keys-dpapi")
                if sys.platform == "win32"
                else LocalFileS3KeyStore(s3_legacy_key_dir)
            )
            s3_pre_merge_verifier = FailClosedPreMergeBackupVerifier(
                settings.paths.data_dir / "safety-backups",
                blob_providers=(media_sync_adapter, session_adapter),
            )
            files.set_snapshot_pin_checker(s3_state_store.is_snapshot_upload_pinned_in_tx)
            sync_store.set_outbox_destinations_provider(s3_state_store.active_destination_keys)
            sync_store.set_on_mutated_in_tx(s3_state_store.on_sync_mutation_in_tx)
            db.register_before_commit_sync_seq_hook(sync_store.record_local_sync_seq_outbox_in_tx)
            db.register_before_commit_sync_seq_hook(
                s3_state_store.on_local_sync_seq_committed_in_tx
            )
            sync_revisions = SyncRevisions()
            sync_blobs = _SyncBlobs(blob_store, snapshots, files, sync_revisions, db)
            initial_s3_state = s3_state_store.get_state()
            initial_s3_enabled = bool(
                initial_s3_state is not None
                and initial_s3_state.init_state == "READY"
                and not initial_s3_state.read_only_restore_only
                and initial_s3_state.remote_halt_reason is None
            )
            sync_coordinator = SyncCoordinator(clock=db.clock, s3_enabled=initial_s3_enabled)
            pre_sync_hooks: tuple[PreSyncHookPort, ...] = (
                (mirror_bridge, documents)
                if mirror_bridge is not None and reconcile_before_sync
                else (documents,)
            )
            post_sync_hooks: tuple[PostSyncHookPort, ...] = (
                (sync_revisions, mirror_bridge, files, documents)
                if mirror_bridge is not None
                else (sync_revisions, files, documents)
            )
            sync_engine = SyncEngine(
                store=sync_store,
                uow=db,
                clock=db.clock,
                blobs=sync_blobs,
                pre_sync_hooks=pre_sync_hooks,
                post_sync_hooks=post_sync_hooks,
                max_blob_bytes=max_blob_bytes,
                blob_chunk_bytes=blob_chunk_bytes,
                max_clock_skew_seconds=max_clock_skew_seconds,
                pull_page_max_bytes=pull_page_max_bytes,
                push_batch_max_bytes=push_batch_max_bytes,
                max_pull_pages_per_round=max_pull_pages_per_round,
                max_push_pages_per_round=max_push_pages_per_round,
                local_role=local_sync_role,
                coordinator=sync_coordinator,
            )
            pairing_repo = SqlitePairedPeerRepository(db)
            pairing_service = PairingService(
                repo=pairing_repo,
                uow=db,
                clock=db.clock,
                host_instance_id=db.instance_id,
            )
            try:
                default_host_name: str | None = socket.gethostname()
            except OSError:
                default_host_name = None
            device_identity = DeviceIdentityService(
                repo=SqliteKnownDeviceRepository(db),
                pairing_repo=pairing_repo,
                uow=db,
                clock=db.clock,
                local_instance_id=db.instance_id,
                local_platform="windows",
                default_device_name=default_host_name,
            )

            def _check_diary_mirror_outbox_in_copy(ro_conn: sqlite3.Connection) -> str | None:
                if not enable_diary_mirror:
                    return None
                row = ro_conn.execute(
                    "SELECT COUNT(*) FROM diary_mirror_outbox WHERE status IN ('pending', 'review')"
                ).fetchone()
                return (
                    "DIARY_MIRROR_OUTBOX_PENDING" if row is not None and int(row[0]) > 0 else None
                )

            def _check_chat_snapshots_in_copy(ro_conn: sqlite3.Connection) -> str | None:
                row = ro_conn.execute(
                    """SELECT COUNT(*)
                       FROM chat_session_files f
                       LEFT JOIN chat_sessions s ON s.id = f.id
                       WHERE (f.deleted_at IS NULL AND (s.installed_sha IS NULL OR s.installed_sha <> f.sha256))
                          OR (f.deleted_at IS NOT NULL AND s.installed_sha IS NOT NULL)"""
                ).fetchone()
                return (
                    "CHAT_SNAPSHOT_INSTALL_PENDING" if row is not None and int(row[0]) > 0 else None
                )

            s3_engine_backend = SqliteS3EngineBackend(
                db=db,
                sync_store=sync_store,
                state_store=s3_state_store,
                outbox_store=sync_outbox,
                staging=s3_staging,
                snapshot_copy_consistency_checks=(
                    _check_diary_mirror_outbox_in_copy,
                    _check_chat_snapshots_in_copy,
                ),
                has_verified_blob_fn=lambda p, sha, sz: sync_blobs.has_verified_in_partition(
                    p, sha, expected_size=sz
                ),
                on_database_reopened=device_identity.refresh_local_instance_id,
                pre_merge_verifier=s3_pre_merge_verifier,
            )
            # Startup Phase 4 recovery: finish/discard crashed rebuild journals, prune temp dirs,
            # and revert incomplete preparing_retirement / preparing_handover freezes.
            s3_engine_backend.recover_incomplete_freeze_on_startup()
            # Startup Phase 1 recovery: backfill verifiable legacy mobile type creations and drain
            # any pending deferred rows whose parent type committed before a prior restart.
            known_peer_ids = {
                str(p.peer_instance_id) for p in pairing_repo.list_all(include_revoked=True)
            }
            backfill_accepted_mobile_type_creations(db, known_peer_instance_ids=known_peer_ids)
            sync_store.drain_deferred_rows()

            def _drain_for_type(type_pk: str) -> None:
                sync_store.drain_deferred_rows(
                    depends_on_table="custom_record_types",
                    depends_on_pk=type_pk,
                )

            return cls(
                settings=settings,
                db=db,
                diary_service=diary_service,
                diary_mirror=diary_mirror,
                diary_files=diary_files,
                media_service=media_service,
                mood_service=mood_service,
                values_service=values_service,
                commitment_service=commitment_service,
                habit_service=HabitService(HabitRepository(db), db.clock),
                time_block_service=time_block_service,
                activity_repository=ActivityRepository(db),
                preferences=preferences,
                models=models,
                auto_sync=AutoSyncScheduler(time.monotonic),
                s3_transfers=S3Transfers(),
                safety_backup=SafetyBackup(
                    db,
                    settings.paths.data_dir,
                    s3_pre_merge_verifier,
                    (
                        ("session/chat", "**/*.jsonl"),
                        ("diary", "**/*.md"),
                        ("agent", "AGENTS.md"),
                    ),
                ),
                provider_transfers=ProviderTransfers(
                    clock=db.clock,
                    active=lambda pid: any(p.peer_id == pid for p in pairing_service.list_peers()),
                    snapshot=models.snapshot,
                    read_keys=models.transfer_keys,
                    api_base=provider_api_base,
                ),
                sync_revisions=sync_revisions,
                sync_requests=SyncRequests(
                    clock=db.clock,
                    has_active_peers=lambda: bool(pairing_service.list_peers()),
                    current_sync_seq=sync_store.current_sync_seq,
                ),
                chat=chat,
                chat_monitor=SqliteChatMonitor(db),
                record_actions=RecordActions(db),
                chat_settings=chat_settings,
                classification=ClassificationWorker(
                    preferences,
                    settings.paths.data_dir,
                    lambda prompt, permitted: models.complete(
                        prompt, classification=True, permitted=permitted
                    ),
                ),
                records_service=RecordsService(
                    RecordsRepository(db),
                    db,
                    db.clock,
                    db.instance_id,
                    media_service,
                    on_type_saved=_drain_for_type,
                ),
                blob_store=blob_store,
                sync_blobs=sync_blobs,
                sync_outbox=sync_outbox,
                sync_coordinator=sync_coordinator,
                sync_store=sync_store,
                sync_engine=sync_engine,
                s3_state_store=s3_state_store,
                s3_staging=s3_staging,
                s3_engine_backend=s3_engine_backend,
                s3_key_store=s3_key_store,
                s3_legacy_key_dir=s3_legacy_key_dir,
                s3_pre_merge_verifier=s3_pre_merge_verifier,
                _s3_partition_blobs=_S3PartitionBlobStoreAdapter(
                    sync_blobs=sync_blobs,
                    staging=s3_staging,
                    files=files,
                ),
                _s3_reconciler=_RuntimeSideEffectReconcilerAdapter(
                    files=files,
                    diary_mirror=diary_mirror,
                    documents=documents,
                    sync_store=sync_store,
                    post_sync_hooks=post_sync_hooks,
                ),
                _s3_device_profile=_S3DeviceProfileAdapter(device_identity=device_identity),
                _s3_pre_sync_hooks=pre_sync_hooks,
                pairing_service=pairing_service,
                device_identity=device_identity,
                _data_dir_lock=data_dir_lock,
                _mirror_bridge=mirror_bridge,
            )
        except BaseException:
            if db is not None:
                db.close()
            data_dir_lock.release()
            raise

    def close(self) -> None:
        with self._close_lock:
            if not self._closed:
                # Only mark closed and release dir lock AFTER db.close() succeeds.
                self.auto_sync.stop()
                self.personal_transfers.stop()
                self.classification.stop()
                self.db.close()
                self._data_dir_lock.release()
                self._closed = True

    def __enter__(self) -> Self:
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc: BaseException | None,
        tb: TracebackType | None,
    ) -> None:
        self.close()
