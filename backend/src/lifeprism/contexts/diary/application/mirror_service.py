from __future__ import annotations

from datetime import UTC, datetime

from lifeprism.contexts.diary.domain import (
    EXTERNAL_MD_SOURCE,
    DiaryConflictCopy,
    DiaryConflictRepository,
    DiaryEntry,
    DiaryFileStore,
    DiaryMirrorState,
    DiaryMirrorStateRepository,
    DiaryRepository,
    MirrorAction,
    decide_mirror_action,
)
from lifeprism.shared import (
    ClockPort,
    InstanceId,
    LocalDate,
    UnitOfWork,
    ValidationError,
    format_utc_us,
    parse_local_date,
)


class DiaryMirrorService:
    """Application orchestrator for Windows .md <-> SQLite bidirectional SSOT mirror.

    Depends exclusively on domain ports and shared primitives (zero sqlite3/filesystem imports).
    """

    def __init__(
        self,
        *,
        diary_repo: DiaryRepository,
        conflict_repo: DiaryConflictRepository,
        mirror_state_repo: DiaryMirrorStateRepository,
        file_store: DiaryFileStore,
        uow: UnitOfWork,
        clock: ClockPort,
        instance_id: InstanceId,
    ) -> None:
        self._diaries = diary_repo
        self._conflicts = conflict_repo
        self._mirror_states = mirror_state_repo
        self._files = file_store
        self._uow = uow
        self._clock = clock
        self._instance_id = instance_id

    def _save_state(
        self,
        diary_date: LocalDate,
        *,
        mtime_ns: int,
        content_hash: str,
        exists: bool,
    ) -> None:
        self._mirror_states.save(
            DiaryMirrorState(
                diary_date=diary_date,
                file_mtime_ns=mtime_ns,
                last_mirrored_hash=content_hash,
                mirrored_exists=exists,
                last_synced_at=format_utc_us(self._clock.now_utc()),
            )
        )

    def reconcile_date(self, diary_date: str) -> MirrorAction:
        try:
            valid_date = parse_local_date(diary_date)
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_DATE") from exc

        db_entry = self._diaries.get(valid_date)
        db_active = db_entry is not None and not db_entry.is_deleted
        db_hash = db_entry.content_hash if (db_entry is not None and db_active) else ""
        mirror_state = self._mirror_states.get(valid_date)

        # Fast-path: skip reading file bytes when mtime & DB hash match baseline
        disk_mtime_ns = self._files.stat_mtime_ns(valid_date)
        if (
            mirror_state is not None
            and mirror_state.mirrored_exists
            and disk_mtime_ns is not None
            and disk_mtime_ns == mirror_state.file_mtime_ns
            and db_active == mirror_state.mirrored_exists
            and db_hash == mirror_state.last_mirrored_hash
        ):
            return "noop"

        disk_file = self._files.read(valid_date)
        action = decide_mirror_action(
            db_entry=db_entry,
            disk_file=disk_file,
            mirror_state=mirror_state,
        )

        if action == "noop":
            if (
                disk_file.exists
                and mirror_state is not None
                and disk_file.mtime_ns != mirror_state.file_mtime_ns
            ):
                self._save_state(
                    valid_date,
                    mtime_ns=disk_file.mtime_ns,
                    content_hash=disk_file.content_hash,
                    exists=True,
                )
            return "noop"

        if action in {"db_to_file", "db_edit_beats_file_delete"}:
            if db_entry is None:
                raise RuntimeError(f"Expected active DB diary for {valid_date}")
            new_mtime = self._files.write_atomic(valid_date, db_entry.content_md)
            self._save_state(
                valid_date,
                mtime_ns=new_mtime,
                content_hash=db_entry.content_hash,
                exists=True,
            )
            return action

        if action == "db_delete_to_file":
            self._files.remove_if_exists(valid_date)
            self._save_state(valid_date, mtime_ns=0, content_hash="", exists=False)
            return action

        if action == "aligned_same_content":
            self._save_state(
                valid_date,
                mtime_ns=disk_file.mtime_ns,
                content_hash=disk_file.content_hash,
                exists=disk_file.exists,
            )
            return action

        if action in {"file_to_db", "external_edit_beats_delete"}:
            disk_dt = datetime.fromtimestamp(disk_file.mtime_ns / 1_000_000_000, tz=UTC)
            with self._uow.transaction():
                updated = (
                    DiaryEntry.create(
                        diary_date=str(valid_date),
                        content_md=disk_file.content_md,
                        now_utc=disk_dt,
                        actor=self._instance_id,
                    )
                    if db_entry is None
                    else db_entry.edit(
                        content_md=disk_file.content_md,
                        now_utc=disk_dt,
                        actor=self._instance_id,
                    )
                )
                self._diaries.save(updated)
                self._save_state(
                    valid_date,
                    mtime_ns=disk_file.mtime_ns,
                    content_hash=disk_file.content_hash,
                    exists=True,
                )
            return action

        if action == "file_delete_to_db":
            with self._uow.transaction():
                if db_entry is not None and not db_entry.is_deleted:
                    deleted = db_entry.soft_delete(
                        now_utc=self._clock.now_utc(),
                        actor=self._instance_id,
                    )
                    self._diaries.save(deleted)
                self._save_state(valid_date, mtime_ns=0, content_hash="", exists=False)
            return action

        if db_entry is None:
            raise RuntimeError(f"Expected existing DB diary for mirror conflict on {valid_date}")
        disk_dt = datetime.fromtimestamp(disk_file.mtime_ns / 1_000_000_000, tz=UTC)

        if action == "conflict_file_wins":
            conflict = DiaryConflictCopy.create(
                diary_date=valid_date,
                content_md=db_entry.content_md,
                source_device=db_entry.updated_by,
                source_updated_at=db_entry.updated_at,
            )
            with self._uow.transaction():
                winner = db_entry.edit(
                    content_md=disk_file.content_md,
                    now_utc=disk_dt,
                    actor=self._instance_id,
                )
                self._diaries.save(winner)
                if self._conflicts.get(conflict.id) is None:
                    self._conflicts.save(conflict)
                self._save_state(
                    valid_date,
                    mtime_ns=disk_file.mtime_ns,
                    content_hash=disk_file.content_hash,
                    exists=True,
                )
            return action

        # conflict_db_wins: preserve DB entry's original DVV dot so peers don't spawn ghost copies
        disk_ts = format_utc_us(disk_dt)
        conflict = DiaryConflictCopy.create(
            diary_date=valid_date,
            content_md=disk_file.content_md,
            source_device=EXTERNAL_MD_SOURCE,
            source_updated_at=disk_ts,
        )
        with self._uow.transaction():
            winner = db_entry.absorb_external_conflict_db_wins(actor=self._instance_id)
            self._diaries.save(winner)
            if self._conflicts.get(conflict.id) is None:
                self._conflicts.save(conflict)
        new_mtime = self._files.write_atomic(valid_date, winner.content_md)
        self._save_state(
            valid_date,
            mtime_ns=new_mtime,
            content_hash=winner.content_hash,
            exists=True,
        )
        return action

    def reconcile_all(self) -> dict[LocalDate, MirrorAction]:
        dates = sorted(set(self._diaries.list_all_dates()) | set(self._files.list_dates()))
        return {d: self.reconcile_date(str(d)) for d in dates}
