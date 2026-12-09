from __future__ import annotations

import logging
import time
from collections.abc import Callable
from dataclasses import dataclass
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
from lifeprism.contexts.sync.infra import SqliteSyncStore
from lifeprism.infra.config import Settings
from lifeprism.infra.db import Database
from lifeprism.shared import ClockPort, InstanceId, LocalDate

_LOGGER = logging.getLogger(__name__)


class _DiaryMirrorPostSyncHook:
    """Bridges SyncEngine diary mutations to Windows .md mirroring with per-date fault isolation."""

    def __init__(self, mirror: DiaryMirrorService) -> None:
        self._mirror = mirror
        self.last_errors: dict[LocalDate, str] = {}

    def on_diary_dates_changed(self, dates: frozenset[LocalDate]) -> None:
        errors: dict[LocalDate, str] = {}
        for diary_date in sorted(dates):
            try:
                self._mirror.reconcile_date(str(diary_date))
            except (OSError, UnicodeDecodeError) as exc:
                msg = f"{type(exc).__name__}: {exc}"
                errors[diary_date] = msg
                _LOGGER.warning("Post-sync mirror reconcile failed for %s: %s", diary_date, msg)
        self.last_errors = errors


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
    _mirror_hook: _DiaryMirrorPostSyncHook | None = None
    _closed: bool = False

    @property
    def instance_id(self) -> InstanceId:
        return self.db.instance_id

    @property
    def last_mirror_hook_errors(self) -> dict[LocalDate, str]:
        if self._mirror_hook is None:
            return {}
        return dict(self._mirror_hook.last_errors)

    @classmethod
    def build(
        cls,
        settings: Settings,
        *,
        clock: ClockPort | None = None,
        enable_diary_mirror: bool = True,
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
            mirror_hook: _DiaryMirrorPostSyncHook | None = None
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
                mirror_hook = _DiaryMirrorPostSyncHook(diary_mirror)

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
                post_sync_hook=mirror_hook,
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
        if not self._closed:
            self._closed = True
            self.db.close()

    def __enter__(self) -> Self:
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc: BaseException | None,
        tb: TracebackType | None,
    ) -> None:
        self.close()
