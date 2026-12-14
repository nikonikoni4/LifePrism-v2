from __future__ import annotations

from dataclasses import dataclass
from typing import Protocol

from lifeprism.contexts.diary.domain.entities import (
    BackupFileSnapshot,
    DiaryConflictCopy,
    DiaryEntry,
    DiaryMirrorState,
    DiskDiaryFile,
    DiskFileStat,
    MirrorHealthSnapshot,
    MirrorOutboxTask,
    MirrorOutcome,
)
from lifeprism.contexts.diary.domain.mirror_policy import MirrorAction
from lifeprism.shared import LocalDate, UtcTimestamp


@dataclass(frozen=True, slots=True)
class MirrorReconcileResult:
    """Structured per-date mirror result separating sync-visible DB mutations from disk status."""

    action: MirrorAction
    mutated_sync_data: bool
    mirror: MirrorOutcome


@dataclass(frozen=True, slots=True)
class MirrorReconcileReport:
    """Batch reconciliation result isolating per-date IO/encoding errors from healthy dates."""

    actions: dict[LocalDate, MirrorAction]
    errors: dict[LocalDate, str]

    @property
    def has_errors(self) -> bool:
        return bool(self.errors)


class DiaryMirrorPort(Protocol):
    """Narrow port allowing DiaryService to enqueue durable intents and drain mirrors post-commit."""

    def enqueue_reconcile(self, diary_date: str, diary_sync_seq: int) -> None: ...

    def drain_date(self, diary_date: str) -> MirrorReconcileResult: ...

    def get_date_status(self, diary_date: str) -> MirrorOutcome: ...

    def reconcile_date(self, diary_date: str, *, force: bool = False) -> MirrorAction: ...


class DiaryMirrorReconcilerPort(DiaryMirrorPort, Protocol):
    """Extended mirror port for pre/post sync bridges, HTTP admin, and runtime recovery."""

    def reconcile_date_detailed(
        self, diary_date: str, *, force: bool = False
    ) -> MirrorReconcileResult: ...

    def reconcile_all(self, *, force: bool = False) -> MirrorReconcileReport: ...

    def recover_pending(self) -> MirrorReconcileReport: ...

    def retry_due(self) -> MirrorReconcileReport: ...

    def health_snapshot(self) -> MirrorHealthSnapshot: ...


class DiaryRepository(Protocol):
    """Outbound persistence port for diary entries (defined by domain per DIP)."""

    def get(self, diary_date: LocalDate) -> DiaryEntry | None: ...

    def list_range(
        self,
        *,
        start_date: LocalDate | None = None,
        end_date: LocalDate | None = None,
        keyword: str | None = None,
        include_deleted: bool = False,
    ) -> list[DiaryEntry]: ...

    def list_all_dates(self) -> list[LocalDate]: ...

    def save(self, entry: DiaryEntry) -> DiaryEntry: ...


class DiaryConflictRepository(Protocol):
    """Outbound persistence port for diary_conflict_copies."""

    def get(self, conflict_id: str) -> DiaryConflictCopy | None: ...

    def list_by_date(
        self,
        diary_date: LocalDate | None = None,
        *,
        unresolved_only: bool = False,
    ) -> list[DiaryConflictCopy]: ...

    def save(self, conflict: DiaryConflictCopy) -> DiaryConflictCopy: ...


class DiaryMirrorStateRepository(Protocol):
    """Outbound persistence port for Windows local-only diary_file_mirror_state."""

    def get(self, diary_date: LocalDate) -> DiaryMirrorState | None: ...

    def save(self, state: DiaryMirrorState) -> None: ...


class DiaryMirrorOutboxRepository(Protocol):
    """Outbound persistence port for Windows local-only diary_mirror_outbox."""

    def get(self, diary_date: LocalDate) -> MirrorOutboxTask | None: ...

    def list_all(self) -> list[MirrorOutboxTask]: ...

    def list_due(self, now_utc: UtcTimestamp) -> list[MirrorOutboxTask]: ...

    def enqueue_reconcile(
        self,
        diary_date: LocalDate,
        diary_sync_seq: int,
        now_utc: UtcTimestamp,
    ) -> None: ...

    def save(self, task: MirrorOutboxTask) -> None: ...

    def finish_or_requeue(
        self,
        diary_date: LocalDate,
        *,
        op_id: str | None,
        processed_desired_seq: int,
        now_utc: UtcTimestamp,
    ) -> bool:
        """Delete completed row (return False) or reset to RECONCILE if newer seq arrived (return True)."""
        ...


class DiaryFileStore(Protocol):
    """Outbound filesystem port for Windows local .md diary files (M2+ capture & no-overwrite)."""

    def stat(self, diary_date: LocalDate) -> DiskFileStat | None: ...

    def read(self, diary_date: LocalDate) -> DiskDiaryFile: ...

    def write_staged_temp(
        self, diary_date: LocalDate, content_md: str
    ) -> tuple[str, DiskFileStat]: ...

    def cleanup_staged_temp(self, diary_date: LocalDate, staged_name: str) -> None: ...

    def capture_target_to_backup(self, diary_date: LocalDate, backup_filename: str) -> bool: ...

    def publish_staged_no_replace(
        self, diary_date: LocalDate, staged_name: str
    ) -> DiskFileStat: ...

    def restore_backup_no_replace(
        self, diary_date: LocalDate, backup_filename: str
    ) -> DiskFileStat: ...

    def read_backup(self, backup_filename: str) -> BackupFileSnapshot: ...

    def delete_backup(self, backup_filename: str) -> None: ...

    def list_backups(self) -> list[str]: ...

    def list_dates(self) -> list[LocalDate]: ...
