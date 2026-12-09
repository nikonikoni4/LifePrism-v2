from __future__ import annotations

import logging
import threading
import time
from collections.abc import Callable
from dataclasses import dataclass, field
from types import TracebackType
from typing import Self

from lifeprism.contexts.diary.application import DiaryMirrorService, DiaryService
from lifeprism.contexts.diary.infra import (
    LocalDiaryFileStore,
    SqliteDiaryConflictRepository,
    SqliteDiaryMirrorStateRepository,
    SqliteDiaryRepository,
)
from lifeprism.contexts.media.application import MediaService
from lifeprism.contexts.media.infra import LocalBlobStore, SqliteMediaRepository
from lifeprism.contexts.sync.application import SyncEngine
from lifeprism.contexts.sync.domain import DEFAULT_MAX_BLOB_BYTES
from lifeprism.contexts.sync.infra import SqliteSyncStore
from lifeprism.infra.config import Settings
from lifeprism.infra.db import Database
from lifeprism.shared import ClockPort, InstanceId, LocalDate

_LOGGER = logging.getLogger(__name__)


class _DiaryMirrorSyncHook:
    """Thread-safe pre/post-sync bridge to Windows .md mirroring with per-date fault retention.

    Implements both PreSyncHookPort (fast-path reconcile_all before reading local sync deltas)
    and PostSyncHookPort (reconcile changed dates right after incoming diary mutations commit).
    Unresolved per-date errors remain visible until that specific date reconciles cleanly.
    """

    def __init__(self, mirror: DiaryMirrorService) -> None:
        self._mirror = mirror
        self._lock = threading.Lock()
        self._errors: dict[LocalDate, str] = {}

    def snapshot_errors(self) -> dict[LocalDate, str]:
        with self._lock:
            return dict(self._errors)

    def before_sync_read(self) -> None:
        report = self._mirror.reconcile_all(force=False)
        with self._lock:
            for ok_date in report.actions:
                self._errors.pop(ok_date, None)
            for err_date, msg in report.errors.items():
                self._errors[err_date] = msg
                _LOGGER.warning("Pre-sync mirror reconcile failed for %s: %s", err_date, msg)

    def on_diary_dates_changed(self, dates: frozenset[LocalDate]) -> None:
        for diary_date in sorted(dates):
            try:
                self._mirror.reconcile_date(str(diary_date))
            except (OSError, UnicodeDecodeError, ValueError) as exc:
                msg = f"{type(exc).__name__}: {exc}"
                with self._lock:
                    self._errors[diary_date] = msg
                _LOGGER.warning("Post-sync mirror reconcile failed for %s: %s", diary_date, msg)
            else:
                with self._lock:
                    self._errors.pop(diary_date, None)


@dataclass(slots=True)
class AppContainer:
    """Single explicit composition root for the LifePrism backend (zero global singletons)."""

    settings: Settings
    db: Database
    diary_service: DiaryService
    diary_mirror: DiaryMirrorService | None
    diary_files: LocalDiaryFileStore | None
    media_service: MediaService
    blob_store: LocalBlobStore
    sync_store: SqliteSyncStore
    sync_engine: SyncEngine
    _mirror_hook: _DiaryMirrorSyncHook | None = None
    _close_lock: threading.Lock = field(default_factory=threading.Lock)
    _closed: bool = False

    @property
    def instance_id(self) -> InstanceId:
        return self.db.instance_id

    @property
    def last_mirror_hook_errors(self) -> dict[LocalDate, str]:
        if self._mirror_hook is None:
            return {}
        return self._mirror_hook.snapshot_errors()

    @classmethod
    def build(
        cls,
        settings: Settings,
        *,
        clock: ClockPort | None = None,
        enable_diary_mirror: bool = True,
        reconcile_before_sync: bool = True,
        max_blob_bytes: int = DEFAULT_MAX_BLOB_BYTES,
        retry_sleep: Callable[[float], None] = time.sleep,
    ) -> AppContainer:
        """Assemble all repositories, services, and ports cleanly from Settings."""
        settings.paths.ensure_dirs()
        db = Database(
            settings.paths.db_path,
            device_prefix=settings.device_prefix,
            clock=clock,
            allow_real_user_data=settings.allow_real_user_data,
        )
        try:
            diary_repo = SqliteDiaryRepository(db)
            conflict_repo = SqliteDiaryConflictRepository(db)

            diary_files: LocalDiaryFileStore | None = None
            diary_mirror: DiaryMirrorService | None = None
            mirror_hook: _DiaryMirrorSyncHook | None = None
            if enable_diary_mirror:
                mirror_state_repo = SqliteDiaryMirrorStateRepository(db)
                diary_files = LocalDiaryFileStore(
                    settings.paths.diary_dir,
                    retry_sleep=retry_sleep,
                )
                diary_mirror = DiaryMirrorService(
                    diary_repo=diary_repo,
                    conflict_repo=conflict_repo,
                    mirror_state_repo=mirror_state_repo,
                    file_store=diary_files,
                    uow=db,
                    clock=db.clock,
                    instance_id=db.instance_id,
                )
                mirror_hook = _DiaryMirrorSyncHook(diary_mirror)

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
            )

            sync_store = SqliteSyncStore(db)
            sync_engine = SyncEngine(
                store=sync_store,
                uow=db,
                blobs=blob_store,
                pre_sync_hook=mirror_hook if reconcile_before_sync else None,
                post_sync_hook=mirror_hook,
                max_blob_bytes=max_blob_bytes,
            )
            return cls(
                settings=settings,
                db=db,
                diary_service=diary_service,
                diary_mirror=diary_mirror,
                diary_files=diary_files,
                media_service=media_service,
                blob_store=blob_store,
                sync_store=sync_store,
                sync_engine=sync_engine,
                _mirror_hook=mirror_hook,
            )
        except BaseException:
            db.close()
            raise

    def close(self) -> None:
        with self._close_lock:
            if not self._closed:
                # Only mark closed AFTER db.close() succeeds so active-tx errors never leak DB.
                self.db.close()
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
