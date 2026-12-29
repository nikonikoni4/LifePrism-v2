from __future__ import annotations

import threading
import time
from collections.abc import Callable
from dataclasses import dataclass, field
from types import TracebackType
from typing import Self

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
from lifeprism.contexts.custom_records.infra.sqlite import RecordsRepository, RecordsSyncAdapter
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
from lifeprism.contexts.sync.application import PairingService, SyncEngine
from lifeprism.contexts.sync.domain import (
    DEFAULT_BLOB_CHUNK_BYTES,
    DEFAULT_CHANGES_PAGE_BYTES,
    DEFAULT_MAX_BLOB_BYTES,
    DEFAULT_MAX_CLOCK_SKEW_SECONDS,
    MAX_CHANGES_PAYLOAD_BYTES,
    MAX_PULL_PAGES_PER_ROUND,
    MAX_PUSH_PAGES_PER_ROUND,
)
from lifeprism.contexts.sync.infra import SqlitePairedPeerRepository, SqliteSyncStore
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
from lifeprism.infra.config import DataDirLock, Settings
from lifeprism.infra.db import Database
from lifeprism.infra.llm import Gateway, ModelService, WindowsVault, provider_api_base
from lifeprism.infra.preferences import Preferences
from lifeprism.infra.provider_transfer import ProviderTransfers
from lifeprism.infra.sync_requests import SyncRequests
from lifeprism.infra.sync_revisions import SyncRevisions
from lifeprism.shared import ClockPort, InstanceId, LocalDate, Sha256Hex, ValidationError


@dataclass(slots=True)
class _SyncBlobs:
    """Route the common chunk protocol to disjoint media and private session stores."""

    media: LocalBlobStore
    snapshots: LocalBlobStore
    files: SessionFiles
    revisions: SyncRevisions

    def _store(self, sha: Sha256Hex) -> LocalBlobStore:
        return self.snapshots if self.files.owns(sha) else self.media

    def has_verified(self, sha256: Sha256Hex, *, expected_size: int | None = None) -> bool:
        return self._store(sha256).has_verified(sha256, expected_size=expected_size)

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

    def finalize_partial(self, sha256: Sha256Hex, *, expected_total_size: int) -> Sha256Hex:
        store = self._store(sha256)
        result = store.finalize_partial(sha256, expected_total_size=expected_total_size)
        if store is self.snapshots:
            try:
                self.files.received(result)
            except ValidationError:
                self.files.discard_uninstalled_snapshot(result)
                raise
        else:
            self.revisions.on_media_available()
        return result

    def abort_partial(self, sha256: Sha256Hex) -> None:
        self._store(sha256).abort_partial(sha256)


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
    provider_transfers: ProviderTransfers
    sync_requests: SyncRequests
    sync_revisions: SyncRevisions
    chat: ChatHistory
    chat_monitor: ChatMonitor
    record_actions: RecordActions
    chat_settings: ChatSettingsPort
    blob_store: LocalBlobStore
    sync_store: SqliteSyncStore
    sync_engine: SyncEngine
    pairing_service: PairingService
    _data_dir_lock: DataDirLock
    _mirror_bridge: DiaryMirrorSyncBridge | None = None
    _close_lock: threading.Lock = field(default_factory=threading.Lock)
    _closed: bool = False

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
                    RecordsSyncAdapter("custom_record_types"),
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
                hard_payload_limit_bytes=hard_payload_limit_bytes,
            )
            sync_revisions = SyncRevisions()
            sync_engine = SyncEngine(
                store=sync_store,
                uow=db,
                clock=db.clock,
                blobs=_SyncBlobs(blob_store, snapshots, files, sync_revisions),
                pre_sync_hooks=(mirror_bridge, documents)
                if mirror_bridge is not None and reconcile_before_sync
                else (documents,),
                post_sync_hooks=(sync_revisions, mirror_bridge, files, documents)
                if mirror_bridge is not None
                else (sync_revisions, files, documents),
                max_blob_bytes=max_blob_bytes,
                blob_chunk_bytes=blob_chunk_bytes,
                max_clock_skew_seconds=max_clock_skew_seconds,
                pull_page_max_bytes=pull_page_max_bytes,
                push_batch_max_bytes=push_batch_max_bytes,
                max_pull_pages_per_round=max_pull_pages_per_round,
                max_push_pages_per_round=max_push_pages_per_round,
            )
            pairing_repo = SqlitePairedPeerRepository(db)
            pairing_service = PairingService(
                repo=pairing_repo,
                uow=db,
                clock=db.clock,
                host_instance_id=db.instance_id,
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
                    RecordsRepository(db), db, db.clock, db.instance_id, media_service
                ),
                blob_store=blob_store,
                sync_store=sync_store,
                sync_engine=sync_engine,
                pairing_service=pairing_service,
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
