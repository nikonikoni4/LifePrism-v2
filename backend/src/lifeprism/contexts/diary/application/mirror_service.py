from __future__ import annotations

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
    MirrorReconcileReport,
    decide_mirror_action,
    safe_disk_mtime_utc,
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
    All read-decide-write state transitions execute inside UnitOfWork.transaction() to prevent
    concurrent TOCTOU lost updates and DVV causal history erasure.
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
        file_size: int,
        content_hash: str,
        exists: bool,
    ) -> None:
        self._mirror_states.save(
            DiaryMirrorState(
                diary_date=diary_date,
                file_mtime_ns=mtime_ns,
                file_size=file_size,
                last_mirrored_hash=content_hash,
                mirrored_exists=exists,
                last_synced_at=format_utc_us(self._clock.now_utc()),
            )
        )

    def reconcile_date(self, diary_date: str, *, force: bool = False) -> MirrorAction:
        """Reconcile one day's SQLite diary row and Windows .md mirror file atomically.

        When force=False, uses (mtime_ns, file_size) + DB hash fast-path to skip reading bytes.
        Pass force=True on startup/manual full checks to detect same-tick same-size disk edits.
        """
        try:
            valid_date = parse_local_date(diary_date)
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_DATE") from exc

        # Fast-path (read-only): skip reading file bytes when mtime, size, and DB hash all match.
        if not force:
            db_entry_fast = self._diaries.get(valid_date)
            db_active_fast = db_entry_fast is not None and not db_entry_fast.is_deleted
            db_hash_fast = (
                db_entry_fast.content_hash if (db_entry_fast is not None and db_active_fast) else ""
            )
            mirror_state_fast = self._mirror_states.get(valid_date)
            disk_stat = self._files.stat(valid_date)
            if (
                mirror_state_fast is not None
                and mirror_state_fast.mirrored_exists
                and disk_stat is not None
                and disk_stat.mtime_ns == mirror_state_fast.file_mtime_ns
                and disk_stat.file_size == mirror_state_fast.file_size
                and db_active_fast == mirror_state_fast.mirrored_exists
                and db_hash_fast == mirror_state_fast.last_mirrored_hash
            ):
                return "noop"

        disk_file = self._files.read(valid_date)

        # Read fresh DB/mirror state and apply decision inside a single write transaction so
        # concurrent save_diary / LAN sync commits can never be overwritten without conflict logic.
        with self._uow.transaction():
            db_entry = self._diaries.get(valid_date)
            mirror_state = self._mirror_states.get(valid_date)
            now_utc = self._clock.now_utc()
            action = decide_mirror_action(
                db_entry=db_entry,
                disk_file=disk_file,
                mirror_state=mirror_state,
                now_utc=now_utc,
            )

            if action == "noop":
                if (
                    disk_file.exists
                    and mirror_state is not None
                    and (
                        disk_file.mtime_ns != mirror_state.file_mtime_ns
                        or disk_file.file_size != mirror_state.file_size
                    )
                ):
                    self._save_state(
                        valid_date,
                        mtime_ns=disk_file.mtime_ns,
                        file_size=disk_file.file_size,
                        content_hash=disk_file.content_hash,
                        exists=True,
                    )
                return "noop"

            if action in {"db_to_file", "db_edit_beats_file_delete"}:
                if db_entry is None:
                    raise RuntimeError(f"Expected active DB diary for {valid_date}")
                written = self._files.write_atomic(valid_date, db_entry.content_md)
                self._save_state(
                    valid_date,
                    mtime_ns=written.mtime_ns,
                    file_size=written.file_size,
                    content_hash=db_entry.content_hash,
                    exists=True,
                )
                return action

            if action == "db_delete_to_file":
                self._files.remove_if_exists(valid_date)
                self._save_state(
                    valid_date,
                    mtime_ns=0,
                    file_size=0,
                    content_hash="",
                    exists=False,
                )
                return action

            if action == "aligned_same_content":
                self._save_state(
                    valid_date,
                    mtime_ns=disk_file.mtime_ns,
                    file_size=disk_file.file_size,
                    content_hash=disk_file.content_hash,
                    exists=disk_file.exists,
                )
                return action

            if action in {"file_to_db", "external_edit_beats_delete"}:
                disk_dt = safe_disk_mtime_utc(disk_file.mtime_ns, now_utc=now_utc)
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
                    file_size=disk_file.file_size,
                    content_hash=disk_file.content_hash,
                    exists=True,
                )
                return action

            if action == "file_delete_to_db":
                if db_entry is not None and not db_entry.is_deleted:
                    deleted = db_entry.soft_delete(
                        now_utc=now_utc,
                        actor=self._instance_id,
                    )
                    self._diaries.save(deleted)
                self._save_state(
                    valid_date,
                    mtime_ns=0,
                    file_size=0,
                    content_hash="",
                    exists=False,
                )
                return action

            if db_entry is None:
                raise RuntimeError(
                    f"Expected existing DB diary for mirror conflict on {valid_date}"
                )
            disk_dt = safe_disk_mtime_utc(disk_file.mtime_ns, now_utc=now_utc)

            if action == "conflict_file_wins":
                conflict = DiaryConflictCopy.create(
                    diary_date=valid_date,
                    content_md=db_entry.content_md,
                    source_device=db_entry.updated_by,
                    source_updated_at=db_entry.updated_at,
                )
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
                    file_size=disk_file.file_size,
                    content_hash=disk_file.content_hash,
                    exists=True,
                )
                return action

            # conflict_db_wins: preserve DB entry's original DVV dot so peers don't spawn ghost
            # copies. Keeping write_atomic + _save_state inside this transaction guarantees full
            # rollback on PermissionError and prevents runaway VV/sync_seq increments on retry.
            disk_ts = format_utc_us(disk_dt)
            conflict = DiaryConflictCopy.create(
                diary_date=valid_date,
                content_md=disk_file.content_md,
                source_device=EXTERNAL_MD_SOURCE,
                source_updated_at=disk_ts,
            )
            already_saved = self._conflicts.get(conflict.id) is not None
            if already_saved:
                winner = db_entry
            else:
                winner = db_entry.absorb_external_conflict_db_wins(actor=self._instance_id)
                self._diaries.save(winner)
                self._conflicts.save(conflict)
            written = self._files.write_atomic(valid_date, winner.content_md)
            self._save_state(
                valid_date,
                mtime_ns=written.mtime_ns,
                file_size=written.file_size,
                content_hash=winner.content_hash,
                exists=True,
            )
            return action

    def reconcile_all(self, *, force: bool = False) -> MirrorReconcileReport:
        """Reconcile all known diary dates, isolating per-date IO/encoding errors."""
        dates = sorted(set(self._diaries.list_all_dates()) | set(self._files.list_dates()))
        actions: dict[LocalDate, MirrorAction] = {}
        errors: dict[LocalDate, str] = {}
        for d in dates:
            try:
                actions[d] = self.reconcile_date(str(d), force=force)
            except (OSError, UnicodeDecodeError) as exc:
                errors[d] = f"{type(exc).__name__}: {exc}"
        return MirrorReconcileReport(actions=actions, errors=errors)
