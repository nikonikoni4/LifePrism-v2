from __future__ import annotations

from dataclasses import dataclass
from typing import Protocol

from lifeprism.contexts.diary.domain.entities import (
    DiaryConflictCopy,
    DiaryEntry,
    DiaryMirrorState,
    DiskDiaryFile,
    DiskFileStat,
)
from lifeprism.contexts.diary.domain.mirror_policy import MirrorAction
from lifeprism.shared import LocalDate


@dataclass(frozen=True, slots=True)
class MirrorReconcileReport:
    """Batch reconciliation result isolating per-date IO/encoding errors from healthy dates."""

    actions: dict[LocalDate, MirrorAction]
    errors: dict[LocalDate, str]

    @property
    def has_errors(self) -> bool:
        return bool(self.errors)


class DiaryMirrorPort(Protocol):
    """Narrow port allowing DiaryService to trigger mirror reconciliation without concrete coupling."""

    def reconcile_date(self, diary_date: str, *, force: bool = False) -> MirrorAction: ...


class DiaryMirrorReconcilerPort(DiaryMirrorPort, Protocol):
    """Extended mirror port for pre/post sync bridges needing both batch and per-date reconcile."""

    def reconcile_all(self, *, force: bool = False) -> MirrorReconcileReport: ...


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


class DiaryFileStore(Protocol):
    """Outbound filesystem port for Windows local .md diary files."""

    def stat(self, diary_date: LocalDate) -> DiskFileStat | None: ...

    def read(self, diary_date: LocalDate) -> DiskDiaryFile: ...

    def write_atomic(self, diary_date: LocalDate, content_md: str) -> DiskFileStat: ...

    def remove_if_exists(self, diary_date: LocalDate) -> None: ...

    def list_dates(self) -> list[LocalDate]: ...
