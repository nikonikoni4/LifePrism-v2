from __future__ import annotations

from dataclasses import dataclass

from lifeprism.contexts.diary.domain import (
    DiaryConflictCopy,
    DiaryConflictRepository,
    DiaryEntry,
    DiaryMirrorPort,
    DiaryRepository,
    MirrorOutcome,
    normalize_diary_content,
)
from lifeprism.shared import (
    ClockPort,
    ExpectedVersion,
    InstanceId,
    LocalDate,
    NotFoundError,
    ResourceState,
    UnitOfWork,
    UtcTimestamp,
    ValidationError,
    VersionSnapshot,
    parse_local_date,
    verify_expected_version,
)


@dataclass(frozen=True, slots=True)
class DiarySnapshot:
    """Authoritative three-state diary baseline snapshot for local reads and OCC."""

    date: LocalDate
    instance_id: InstanceId
    resource_state: ResourceState
    sync_seq: int
    entry: DiaryEntry | None = None
    deleted_at: UtcTimestamp | None = None

    def to_expected_version(self) -> ExpectedVersion:
        return ExpectedVersion(
            instance_id=self.instance_id,
            state=self.resource_state,
            sync_seq=self.sync_seq,
        )

    def to_version_snapshot(self) -> VersionSnapshot:
        return VersionSnapshot(
            resource_type="diary",
            resource_id=str(self.date),
            instance_id=self.instance_id,
            state=self.resource_state,
            sync_seq=self.sync_seq,
            deleted_at=self.deleted_at,
            latest=self.entry,
        )


@dataclass(frozen=True, slots=True)
class DiarySaveResult:
    """Result of save_diary separating committed diary entity from non-fatal mirror outcome."""

    entry: DiaryEntry
    mirror: MirrorOutcome


_DISABLED_MIRROR = MirrorOutcome(status="disabled")


@dataclass(frozen=True, slots=True)
class DiaryDeleteResult:
    """Explicit diary delete outcome separating whether deletion occurred, final state, and mirror."""

    date: LocalDate
    deleted: bool
    resource_state: ResourceState
    sync_seq: int
    instance_id: InstanceId
    deleted_at: UtcTimestamp | None = None
    mirror: MirrorOutcome = _DISABLED_MIRROR


class DiaryService:
    """Stateless diary application service (explicit constructor DI, zero FastAPI/SQLite deps)."""

    def __init__(
        self,
        *,
        diary_repo: DiaryRepository,
        conflict_repo: DiaryConflictRepository,
        uow: UnitOfWork,
        clock: ClockPort,
        instance_id: InstanceId,
        mirror_service: DiaryMirrorPort | None = None,
    ) -> None:
        self._diaries = diary_repo
        self._conflicts = conflict_repo
        self._uow = uow
        self._clock = clock
        self._instance_id = instance_id
        self._mirror = mirror_service

    @property
    def instance_id(self) -> InstanceId:
        return self._instance_id

    def _build_snapshot(self, valid_date: LocalDate, existing: DiaryEntry | None) -> DiarySnapshot:
        if existing is None:
            return DiarySnapshot(
                date=valid_date,
                instance_id=self._instance_id,
                resource_state="absent",
                sync_seq=0,
                entry=None,
                deleted_at=None,
            )
        if existing.is_deleted:
            return DiarySnapshot(
                date=valid_date,
                instance_id=self._instance_id,
                resource_state="deleted",
                sync_seq=existing.sync_seq,
                entry=None,
                deleted_at=existing.deleted_at,
            )
        return DiarySnapshot(
            date=valid_date,
            instance_id=self._instance_id,
            resource_state="active",
            sync_seq=existing.sync_seq,
            entry=existing,
            deleted_at=None,
        )

    def get_diary_snapshot(self, diary_date: str) -> DiarySnapshot:
        """Fetch three-state diary baseline snapshot (pure read, zero implicit write side effects)."""
        try:
            valid_date = parse_local_date(diary_date)
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_DATE") from exc
        existing = self._diaries.get(valid_date)
        return self._build_snapshot(valid_date, existing)

    def get_diary(self, diary_date: str) -> DiaryEntry | None:
        """Fetch an active diary entry by date (pure read, zero implicit write side effects)."""
        return self.get_diary_snapshot(diary_date).entry

    def save_diary(
        self,
        diary_date: str,
        content_md: str,
        *,
        expected: ExpectedVersion,
        defer_drain: bool = False,
    ) -> DiarySaveResult:
        """Create, update, or recreate a day's diary under strict local OCC + Transactional Outbox.

        - Instance identity and three-state baseline (absent/active/deleted + sync_seq) are verified
          atomically inside the write transaction before any mutation or sync_seq allocation.
        - Matched baseline with unchanged normalized active content returns immediately with zero
          DB, sync_seq, VV/HLC, or filesystem mirror side effects (reporting current persisted
          mirror status read-only).
        - On actual mutation, mirror intent is enqueued atomically in the SAME SQLite transaction;
          post-commit disk failures are non-fatal and returned in result.mirror.
        """
        try:
            valid_date = parse_local_date(diary_date)
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_DATE") from exc

        normalized = normalize_diary_content(content_md)
        try:
            normalized.encode("utf-8")
        except UnicodeEncodeError as exc:
            raise ValidationError(
                "Diary content must be valid UTF-8 (unpaired surrogates are forbidden)",
                code="INVALID_UTF8_CONTENT",
            ) from exc

        mutated = False
        with self._uow.transaction():
            existing = self._diaries.get(valid_date)
            actual = self._build_snapshot(valid_date, existing).to_version_snapshot()
            verify_expected_version(expected=expected, actual=actual)

            if (
                existing is not None
                and not existing.is_deleted
                and existing.content_md == normalized
            ):
                saved = existing
            else:
                now = self._clock.now_utc()
                updated = (
                    DiaryEntry.create(
                        diary_date=str(valid_date),
                        content_md=normalized,
                        now_utc=now,
                        actor=self._instance_id,
                    )
                    if existing is None
                    else existing.edit(
                        content_md=normalized,
                        now_utc=now,
                        actor=self._instance_id,
                    )
                )
                saved = self._diaries.save(updated)
                if self._mirror is not None:
                    self._mirror.enqueue_reconcile(str(valid_date), saved.sync_seq)
                mutated = True

        if self._mirror is None:
            return DiarySaveResult(entry=saved, mirror=MirrorOutcome(status="disabled"))

        # A caller owning an outer transaction must drain the outbox only after commit.
        if defer_drain or not mutated:
            return DiarySaveResult(
                entry=saved,
                mirror=self._mirror.get_date_status(str(valid_date)),
            )

        drain_res = self._mirror.drain_date(str(valid_date))
        final_entry = saved
        if drain_res.mutated_sync_data:
            refreshed = self._diaries.get(valid_date)
            if refreshed is not None and not refreshed.is_deleted:
                final_entry = refreshed
        return DiarySaveResult(entry=final_entry, mirror=drain_res.mirror)

    def delete_diary(
        self,
        diary_date: str,
        *,
        expected: ExpectedVersion,
    ) -> DiaryDeleteResult:
        """Soft-delete an active diary entry under strict local OCC + Transactional Outbox.

        - Matching an absent(0) or deleted(N) baseline succeeds idempotently with deleted=False and
          zero DB, sync_seq, or mirror side effects (reporting current persisted mirror status).
        - Matching an active(N) baseline soft-deletes the row and enqueues mirror intent in the
          same transaction; post-commit mirror IO errors are non-fatal and surfaced in result.mirror.
        """
        try:
            valid_date = parse_local_date(diary_date)
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_DATE") from exc

        with self._uow.transaction():
            existing = self._diaries.get(valid_date)
            actual_snap = self._build_snapshot(valid_date, existing)
            verify_expected_version(expected=expected, actual=actual_snap.to_version_snapshot())
            if existing is None or existing.is_deleted:
                mirror_outcome = (
                    self._mirror.get_date_status(str(valid_date))
                    if self._mirror is not None
                    else MirrorOutcome(status="disabled")
                )
                return DiaryDeleteResult(
                    date=valid_date,
                    deleted=False,
                    resource_state=actual_snap.resource_state,
                    sync_seq=actual_snap.sync_seq,
                    instance_id=self._instance_id,
                    deleted_at=actual_snap.deleted_at,
                    mirror=mirror_outcome,
                )
            deleted_entry = existing.soft_delete(
                now_utc=self._clock.now_utc(),
                actor=self._instance_id,
            )
            saved_deleted = self._diaries.save(deleted_entry)
            if self._mirror is not None:
                self._mirror.enqueue_reconcile(str(valid_date), saved_deleted.sync_seq)

        if self._mirror is None:
            return DiaryDeleteResult(
                date=valid_date,
                deleted=True,
                resource_state="deleted",
                sync_seq=saved_deleted.sync_seq,
                instance_id=self._instance_id,
                deleted_at=saved_deleted.deleted_at,
                mirror=MirrorOutcome(status="disabled"),
            )

        drain_res = self._mirror.drain_date(str(valid_date))
        after = self._diaries.get(valid_date)
        after_snap = self._build_snapshot(valid_date, after)
        was_deleted = drain_res.action != "external_edit_beats_delete" and (
            after is None or after.is_deleted
        )
        return DiaryDeleteResult(
            date=valid_date,
            deleted=was_deleted,
            resource_state=after_snap.resource_state,
            sync_seq=after_snap.sync_seq,
            instance_id=self._instance_id,
            deleted_at=after_snap.deleted_at,
            mirror=drain_res.mirror,
        )

    def list_diaries(
        self,
        *,
        start_date: str | None = None,
        end_date: str | None = None,
        keyword: str | None = None,
    ) -> list[DiaryEntry]:
        """List active diary entries filtered by inclusive date bounds and optional keyword."""
        try:
            parsed_start = parse_local_date(start_date) if start_date is not None else None
            parsed_end = parse_local_date(end_date) if end_date is not None else None
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_DATE") from exc

        if parsed_start is not None and parsed_end is not None and parsed_start > parsed_end:
            raise ValidationError(
                f"start_date ({parsed_start}) must be <= end_date ({parsed_end})",
                code="INVALID_DATE_RANGE",
            )
        cleaned_keyword = keyword.strip() if keyword is not None else None
        if cleaned_keyword == "":
            cleaned_keyword = None

        return self._diaries.list_range(
            start_date=parsed_start,
            end_date=parsed_end,
            keyword=cleaned_keyword,
            include_deleted=False,
        )

    def list_conflicts(
        self,
        *,
        diary_date: str | None = None,
        unresolved_only: bool = False,
    ) -> list[DiaryConflictCopy]:
        try:
            parsed_date = parse_local_date(diary_date) if diary_date is not None else None
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_DATE") from exc
        return self._conflicts.list_by_date(parsed_date, unresolved_only=unresolved_only)

    def resolve_conflict(self, conflict_id: str) -> DiaryConflictCopy:
        """Unidirectional, irreversible idempotent state transition (exempt from edit OCC)."""
        with self._uow.transaction():
            existing = self._conflicts.get(conflict_id)
            if existing is None or existing.deleted_at is not None:
                raise NotFoundError(f"Diary conflict copy not found: {conflict_id}")
            if existing.is_resolved:
                return existing
            resolved = existing.resolve(
                now_utc=self._clock.now_utc(),
                actor=self._instance_id,
            )
            return self._conflicts.save(resolved)
