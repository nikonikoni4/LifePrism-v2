from __future__ import annotations

from lifeprism.contexts.diary.domain import (
    DiaryConflictCopy,
    DiaryConflictRepository,
    DiaryEntry,
    DiaryMirrorPort,
    DiaryRepository,
    normalize_diary_content,
)
from lifeprism.shared import (
    ClockPort,
    InstanceId,
    NotFoundError,
    UnitOfWork,
    ValidationError,
    parse_local_date,
)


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

    def get_diary(self, diary_date: str) -> DiaryEntry | None:
        """Fetch an active diary entry by date (pure read, zero implicit write side effects)."""
        try:
            valid_date = parse_local_date(diary_date)
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_DATE") from exc
        entry = self._diaries.get(valid_date)
        if entry is None or entry.is_deleted:
            return None
        return entry

    def save_diary(self, diary_date: str, content_md: str) -> DiaryEntry:
        """Create or update a day's diary entry in DB, then reconcile optional Windows .md mirror.

        Idempotent on unchanged active content: repeated autosaves with identical normalized text
        do not bump VV, dot, updated_at, or sync_seq (preventing false sync conflicts).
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

        with self._uow.transaction():
            existing = self._diaries.get(valid_date)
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
            self._mirror.reconcile_date(str(valid_date))
            refreshed = self._diaries.get(valid_date)
            if refreshed is not None and not refreshed.is_deleted:
                return refreshed
        return saved

    def delete_diary(self, diary_date: str) -> bool:
        """Soft-delete an active diary entry.

        Returns True only if the entry actually ends in the deleted state (returns False if the
        entry did not exist, was already deleted, or was immediately resurrected by an unreconciled
        external .md edit under zero-data-loss mirror rules).
        """
        try:
            valid_date = parse_local_date(diary_date)
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_DATE") from exc

        with self._uow.transaction():
            existing = self._diaries.get(valid_date)
            if existing is None or existing.is_deleted:
                return False
            deleted = existing.soft_delete(
                now_utc=self._clock.now_utc(),
                actor=self._instance_id,
            )
            self._diaries.save(deleted)

        if self._mirror is not None:
            action = self._mirror.reconcile_date(str(valid_date))
            if action == "external_edit_beats_delete":
                return False
            after = self._diaries.get(valid_date)
            return after is None or after.is_deleted
        return True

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
