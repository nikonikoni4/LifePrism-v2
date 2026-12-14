from __future__ import annotations

import threading
from dataclasses import replace
from datetime import timedelta

from lifeprism.contexts.diary.domain import (
    EXTERNAL_MD_SOURCE,
    DiaryConflictCopy,
    DiaryConflictRepository,
    DiaryEntry,
    DiaryFileStore,
    DiaryMirrorOutboxRepository,
    DiaryMirrorState,
    DiaryMirrorStateRepository,
    DiaryRepository,
    DiskDiaryFile,
    MirrorAction,
    MirrorHealthSnapshot,
    MirrorInvalidTargetError,
    MirrorOutboxOpType,
    MirrorOutboxTask,
    MirrorOutcome,
    MirrorReconcileReport,
    MirrorReconcileResult,
    decide_mirror_action,
    normalize_diary_content,
    safe_disk_mtime_utc,
)
from lifeprism.shared import (
    ClockPort,
    InstanceId,
    LocalDate,
    UnitOfWork,
    UtcTimestamp,
    ValidationError,
    format_utc_us,
    new_uuid7,
    parse_local_date,
    sha256_text,
)

_MAX_DRAIN_ITERATIONS = 12
_MAX_RETRY_BACKOFF_SECONDS = 60


def _classify_io_error(exc: OSError | UnicodeDecodeError) -> tuple[str, str, bool]:
    """Return (error_code, safe_public_message, needs_review) with zero path/content leaks."""
    if isinstance(exc, MirrorInvalidTargetError):
        return (
            "MIRROR_INVALID_TARGET",
            "MirrorInvalidTargetError: Mirror target path is not a regular file; manual review required.",
            True,
        )
    if isinstance(exc, UnicodeDecodeError):
        return (
            "MIRROR_INVALID_UTF8",
            "UnicodeDecodeError: External Markdown file is not valid UTF-8; original bytes preserved.",
            False,
        )
    if isinstance(exc, PermissionError):
        return (
            "MIRROR_FILE_LOCKED",
            "PermissionError: Markdown file is temporarily locked; will retry automatically.",
            False,
        )
    return (
        "MIRROR_IO_ERROR",
        f"{type(exc).__name__}: Markdown mirror I/O error; will retry automatically.",
        False,
    )


def _parse_backup_date(filename: str) -> LocalDate | None:
    if not filename.endswith(".bak"):
        return None
    prefix = filename.split(".", 1)[0]
    try:
        return parse_local_date(prefix)
    except ValueError:
        return None


class DiaryMirrorService:
    """Crash-safe Windows .md <-> SQLite bidirectional SSOT mirror using Transactional Outbox.

    Invariants:
      1. Never performs irreversible filesystem write/delete inside an uncommitted SQLite tx.
      2. Serializes all mirror work per LocalDate via a per-date lock acquired BEFORE any DB tx.
      3. Separates latest demand (desired_diary_sync_seq) from active execution plan (op_id,
         phase, backup_filename, conflict_id) so new writes never overwrite recovery evidence.
      4. Captures existing files into private same-volume backups and publishes via
         rename_no_replace (M2+), pausing in NEEDS_REVIEW whenever safety cannot be proven.
    """

    def __init__(
        self,
        *,
        diary_repo: DiaryRepository,
        conflict_repo: DiaryConflictRepository,
        mirror_state_repo: DiaryMirrorStateRepository,
        outbox_repo: DiaryMirrorOutboxRepository,
        file_store: DiaryFileStore,
        uow: UnitOfWork,
        clock: ClockPort,
        instance_id: InstanceId,
    ) -> None:
        self._diaries = diary_repo
        self._conflicts = conflict_repo
        self._mirror_states = mirror_state_repo
        self._outbox = outbox_repo
        self._files = file_store
        self._uow = uow
        self._clock = clock
        self._instance_id = instance_id
        self._locks_guard = threading.Lock()
        self._date_locks: dict[LocalDate, threading.Lock] = {}

    def _date_lock(self, diary_date: LocalDate) -> threading.Lock:
        with self._locks_guard:
            lock = self._date_locks.get(diary_date)
            if lock is None:
                lock = threading.Lock()
                self._date_locks[diary_date] = lock
            return lock

    def _now_ts(self) -> UtcTimestamp:
        return format_utc_us(self._clock.now_utc())

    def _next_retry_ts(self, attempts: int) -> UtcTimestamp:
        delay = min(_MAX_RETRY_BACKOFF_SECONDS, 2 * (2 ** min(max(attempts - 1, 0), 5)))
        return format_utc_us(self._clock.now_utc() + timedelta(seconds=delay))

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
                last_synced_at=self._now_ts(),
            )
        )

    def _outcome_from_task(self, task: MirrorOutboxTask | None) -> MirrorOutcome:
        if task is None:
            return MirrorOutcome(status="synced")
        if task.phase == "NEEDS_REVIEW":
            return MirrorOutcome(
                status="needs_review",
                error_code=task.last_error_code or "MIRROR_NEEDS_REVIEW",
                error=task.last_error or "Markdown mirror requires manual review.",
            )
        return MirrorOutcome(
            status="pending_retry",
            error_code=task.last_error_code,
            error=task.last_error,
        )

    def _record_error_on_task(
        self,
        diary_date: LocalDate,
        *,
        task: MirrorOutboxTask | None,
        error_code: str,
        error_msg: str,
        needs_review: bool,
        backup_filename: str | None = None,
    ) -> MirrorOutcome:
        now_ts = self._now_ts()
        with self._uow.transaction():
            current = self._outbox.get(diary_date)
            base = current if current is not None else task
            if base is None:
                db_entry = self._diaries.get(diary_date)
                desired = db_entry.sync_seq if db_entry is not None else 0
                attempts = 1
                updated = MirrorOutboxTask(
                    diary_date=diary_date,
                    desired_diary_sync_seq=desired,
                    phase="NEEDS_REVIEW" if needs_review else "RECONCILE",
                    backup_filename=backup_filename,
                    attempts=attempts,
                    last_error_code=error_code,
                    last_error=error_msg,
                    next_retry_at=None if needs_review else self._next_retry_ts(attempts),
                    created_at=now_ts,
                    updated_at=now_ts,
                )
            else:
                attempts = base.attempts + 1
                updated = replace(
                    base,
                    phase="NEEDS_REVIEW" if needs_review else base.phase,
                    backup_filename=(
                        backup_filename if backup_filename is not None else base.backup_filename
                    ),
                    attempts=attempts,
                    last_error_code=error_code,
                    last_error=error_msg,
                    next_retry_at=None if needs_review else self._next_retry_ts(attempts),
                    updated_at=now_ts,
                )
            self._outbox.save(updated)
        return self._outcome_from_task(updated)

    def _reset_to_reconcile(
        self,
        task: MirrorOutboxTask,
        *,
        clear_absorbed: bool,
        clear_backup: bool = True,
    ) -> None:
        now_ts = self._now_ts()
        with self._uow.transaction():
            fresh = self._outbox.get(task.diary_date) or task
            reset = replace(
                fresh,
                phase="RECONCILE",
                op_id=None,
                op_type=None,
                source_action=None,
                target_diary_sync_seq=None,
                target_content_md="",
                target_content_hash="",
                expected_disk_exists=False,
                expected_disk_content_hash="",
                expected_disk_raw_sha256="",
                expected_disk_mtime_ns=0,
                expected_disk_size=0,
                source_updated_at=None,
                conflict_id=None,
                backup_filename=None if clear_backup else fresh.backup_filename,
                absorbed_disk_raw_sha256="" if clear_absorbed else fresh.absorbed_disk_raw_sha256,
                absorbed_disk_content_hash=(
                    "" if clear_absorbed else fresh.absorbed_disk_content_hash
                ),
                absorbed_source_updated_at=(
                    None if clear_absorbed else fresh.absorbed_source_updated_at
                ),
                absorbed_conflict_id=None if clear_absorbed else fresh.absorbed_conflict_id,
                attempts=0,
                last_error_code=None,
                last_error=None,
                next_retry_at=None,
                updated_at=now_ts,
            )
            self._outbox.save(reset)

    def _set_task_phase(
        self,
        task: MirrorOutboxTask,
        phase: str,
        *,
        clear_backup_ref: bool = False,
        clear_absorbed: bool = False,
    ) -> MirrorOutboxTask:
        now_ts = self._now_ts()
        with self._uow.transaction():
            fresh = self._outbox.get(task.diary_date) or task
            if phase == "CAPTURED":
                updated = replace(
                    fresh,
                    phase="CAPTURED",
                    last_error_code=None,
                    last_error=None,
                    next_retry_at=None,
                    updated_at=now_ts,
                )
            elif phase == "APPLIED":
                updated = replace(
                    fresh,
                    phase="APPLIED",
                    backup_filename=None if clear_backup_ref else fresh.backup_filename,
                    last_error_code=None,
                    last_error=None,
                    next_retry_at=None,
                    updated_at=now_ts,
                )
            elif phase == "CLEANUP_PENDING":
                updated = replace(
                    fresh,
                    phase="CLEANUP_PENDING",
                    absorbed_disk_raw_sha256=(
                        "" if clear_absorbed else fresh.absorbed_disk_raw_sha256
                    ),
                    absorbed_disk_content_hash=(
                        "" if clear_absorbed else fresh.absorbed_disk_content_hash
                    ),
                    absorbed_source_updated_at=(
                        None if clear_absorbed else fresh.absorbed_source_updated_at
                    ),
                    absorbed_conflict_id=None if clear_absorbed else fresh.absorbed_conflict_id,
                    last_error_code=None,
                    last_error=None,
                    next_retry_at=None,
                    updated_at=now_ts,
                )
            else:
                raise ValueError(f"Unsupported phase transition target: {phase!r}")
            self._outbox.save(updated)
            return updated

    def enqueue_reconcile(self, diary_date: str, diary_sync_seq: int) -> None:
        """Persist mirror demand inside caller's active DB transaction (never acquires date lock)."""
        try:
            valid_date = parse_local_date(diary_date)
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_DATE") from exc
        self._outbox.enqueue_reconcile(valid_date, diary_sync_seq, self._now_ts())

    def get_date_status(self, diary_date: str) -> MirrorOutcome:
        """Pure read of persisted mirror status for one date (zero disk/DB side effects)."""
        try:
            valid_date = parse_local_date(diary_date)
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_DATE") from exc
        return self._outcome_from_task(self._outbox.get(valid_date))

    def drain_date(self, diary_date: str) -> MirrorReconcileResult:
        """Execute pending outbox work for one date post-commit (non-fatal on disk IO errors)."""
        return self.reconcile_date_detailed(diary_date, force=False)

    def reconcile_date(self, diary_date: str, *, force: bool = False) -> MirrorAction:
        """Reconcile one date, raising OSError/UnicodeDecodeError if mirror could not complete."""
        res, raw_exc = self._reconcile_date_internal(diary_date, force=force)
        if raw_exc is not None:
            raise raw_exc
        return res.action

    def reconcile_date_detailed(
        self,
        diary_date: str,
        *,
        force: bool = False,
    ) -> MirrorReconcileResult:
        """Reconcile one date, persisting IO/UTF-8 errors into Outbox without raising."""
        res, _ = self._reconcile_date_internal(diary_date, force=force)
        return res

    def _reconcile_date_internal(
        self,
        diary_date: str,
        *,
        force: bool,
    ) -> tuple[MirrorReconcileResult, OSError | UnicodeDecodeError | None]:
        try:
            valid_date = parse_local_date(diary_date)
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_DATE") from exc

        with self._date_lock(valid_date):
            return self._process_date_locked(valid_date, force=force)

    def _can_skip_via_fast_path(self, valid_date: LocalDate) -> bool:
        db_entry_fast = self._diaries.get(valid_date)
        db_active_fast = db_entry_fast is not None and not db_entry_fast.is_deleted
        db_hash_fast = (
            db_entry_fast.content_hash if (db_entry_fast is not None and db_active_fast) else ""
        )
        mirror_state_fast = self._mirror_states.get(valid_date)
        disk_stat = self._files.stat(valid_date)
        return (
            mirror_state_fast is not None
            and mirror_state_fast.mirrored_exists
            and disk_stat is not None
            and disk_stat.mtime_ns == mirror_state_fast.file_mtime_ns
            and disk_stat.file_size == mirror_state_fast.file_size
            and db_active_fast == mirror_state_fast.mirrored_exists
            and db_hash_fast == mirror_state_fast.last_mirrored_hash
        )

    def _process_date_locked(
        self,
        valid_date: LocalDate,
        *,
        force: bool,
    ) -> tuple[MirrorReconcileResult, OSError | UnicodeDecodeError | None]:
        existing_task = self._outbox.get(valid_date)
        if existing_task is None and not force:
            try:
                if self._can_skip_via_fast_path(valid_date):
                    return (
                        MirrorReconcileResult(
                            action="noop",
                            mutated_sync_data=False,
                            mirror=MirrorOutcome(status="synced"),
                        ),
                        None,
                    )
            except (OSError, UnicodeDecodeError) as exc:
                code, msg, needs_review = _classify_io_error(exc)
                outcome = self._record_error_on_task(
                    valid_date,
                    task=None,
                    error_code=code,
                    error_msg=msg,
                    needs_review=needs_review,
                )
                return MirrorReconcileResult("noop", False, outcome), exc

        last_action: MirrorAction = "noop"
        any_sync_mutation = False

        for _ in range(_MAX_DRAIN_ITERATIONS):
            task = self._outbox.get(valid_date)

            if task is not None and task.phase == "NEEDS_REVIEW":
                if not force:
                    return (
                        MirrorReconcileResult(
                            action=last_action,
                            mutated_sync_data=any_sync_mutation,
                            mirror=self._outcome_from_task(task),
                        ),
                        None,
                    )
                # Manual force=True check: only exit NEEDS_REVIEW if backup is absent/cleaned and
                # target is now readable without error.
                if task.backup_filename is not None:
                    bak_check = self._files.read_backup(task.backup_filename)
                    if bak_check.exists:
                        return (
                            MirrorReconcileResult(
                                action=last_action,
                                mutated_sync_data=any_sync_mutation,
                                mirror=self._outcome_from_task(task),
                            ),
                            None,
                        )
                self._reset_to_reconcile(task, clear_absorbed=False, clear_backup=True)
                continue

            if task is None or task.phase == "RECONCILE":
                done, last_action, mutated, outcome, err = self._step_reconcile(
                    valid_date, task, last_action
                )
                any_sync_mutation = any_sync_mutation or mutated
                if err is not None:
                    return MirrorReconcileResult(last_action, any_sync_mutation, outcome), err
                if done:
                    return MirrorReconcileResult(last_action, any_sync_mutation, outcome), None
                continue

            if task.phase == "PREPARED":
                outcome, err = self._step_prepared(valid_date, task)
                if err is not None or outcome is not None:
                    final_outcome = outcome or self._outcome_from_task(self._outbox.get(valid_date))
                    return (
                        MirrorReconcileResult(last_action, any_sync_mutation, final_outcome),
                        err,
                    )
                continue

            if task.phase == "CAPTURED":
                outcome, err = self._step_captured(valid_date, task)
                if err is not None or outcome is not None:
                    final_outcome = outcome or self._outcome_from_task(self._outbox.get(valid_date))
                    return (
                        MirrorReconcileResult(last_action, any_sync_mutation, final_outcome),
                        err,
                    )
                continue

            if task.phase == "APPLIED":
                done, outcome, err = self._step_applied(valid_date, task)
                if err is not None:
                    return MirrorReconcileResult(last_action, any_sync_mutation, outcome), err
                if done:
                    return MirrorReconcileResult(last_action, any_sync_mutation, outcome), None
                continue

            if task.phase == "CLEANUP_PENDING":
                done, outcome, err = self._step_cleanup_pending(valid_date, task)
                if err is not None:
                    return MirrorReconcileResult(last_action, any_sync_mutation, outcome), err
                if done:
                    return MirrorReconcileResult(last_action, any_sync_mutation, outcome), None
                continue

        # Bounded iteration cap reached (e.g. external process spamming continuous concurrent edits)
        outcome = self._record_error_on_task(
            valid_date,
            task=self._outbox.get(valid_date),
            error_code="MIRROR_CONTENTION_RETRY",
            error_msg="External editor is actively modifying the file; mirror will retry shortly.",
            needs_review=False,
        )
        return MirrorReconcileResult(last_action, any_sync_mutation, outcome), None

    def _step_reconcile(
        self,
        valid_date: LocalDate,
        task: MirrorOutboxTask | None,
        prev_action: MirrorAction,
    ) -> tuple[bool, MirrorAction, bool, MirrorOutcome, OSError | UnicodeDecodeError | None]:
        try:
            disk_file = self._files.read(valid_date)
        except (OSError, UnicodeDecodeError) as exc:
            code, msg, needs_review = _classify_io_error(exc)
            outcome = self._record_error_on_task(
                valid_date,
                task=task,
                error_code=code,
                error_msg=msg,
                needs_review=needs_review,
            )
            return True, prev_action, False, outcome, exc

        with self._uow.transaction():
            fresh_task = self._outbox.get(valid_date)
            if fresh_task is not None and fresh_task.phase != "RECONCILE":
                return False, prev_action, False, MirrorOutcome(status="synced"), None

            db_entry = self._diaries.get(valid_date)
            mirror_state = self._mirror_states.get(valid_date)
            now_utc = self._clock.now_utc()
            now_ts = format_utc_us(now_utc)
            db_sync_seq = db_entry.sync_seq if db_entry is not None else 0
            desired_seq = (
                max(fresh_task.desired_diary_sync_seq, db_sync_seq)
                if fresh_task is not None
                else db_sync_seq
            )

            # Reuse already-absorbed external file observation so retries or newer DB saves
            # never re-import an already-captured conflict copy or double-bump VV.
            already_absorbed_disk = (
                fresh_task is not None
                and fresh_task.absorbed_conflict_id is not None
                and disk_file.exists
                and (
                    (
                        fresh_task.absorbed_disk_raw_sha256 != ""
                        and disk_file.raw_sha256 == fresh_task.absorbed_disk_raw_sha256
                    )
                    or disk_file.content_hash == fresh_task.absorbed_disk_content_hash
                )
            )
            if already_absorbed_disk:
                if db_entry is not None and not db_entry.is_deleted:
                    if db_entry.content_hash == disk_file.content_hash:
                        action: MirrorAction = "aligned_same_content"
                    else:
                        action = "conflict_db_wins"
                else:
                    action = "db_delete_to_file"
            else:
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
                if fresh_task is not None:
                    more = self._outbox.finish_or_requeue(
                        valid_date,
                        op_id=fresh_task.op_id,
                        processed_desired_seq=desired_seq,
                        now_utc=now_ts,
                    )
                    return not more, "noop", False, MirrorOutcome(status="synced"), None
                return True, "noop", False, MirrorOutcome(status="synced"), None

            if action == "aligned_same_content":
                self._save_state(
                    valid_date,
                    mtime_ns=disk_file.mtime_ns,
                    file_size=disk_file.file_size,
                    content_hash=disk_file.content_hash,
                    exists=disk_file.exists,
                )
                more = False
                if fresh_task is not None:
                    more = self._outbox.finish_or_requeue(
                        valid_date,
                        op_id=fresh_task.op_id,
                        processed_desired_seq=desired_seq,
                        now_utc=now_ts,
                    )
                return not more, action, False, MirrorOutcome(status="synced"), None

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
                saved = self._diaries.save(updated)
                self._save_state(
                    valid_date,
                    mtime_ns=disk_file.mtime_ns,
                    file_size=disk_file.file_size,
                    content_hash=disk_file.content_hash,
                    exists=True,
                )
                more = False
                if fresh_task is not None:
                    more = self._outbox.finish_or_requeue(
                        valid_date,
                        op_id=fresh_task.op_id,
                        processed_desired_seq=max(desired_seq, saved.sync_seq),
                        now_utc=now_ts,
                    )
                return not more, action, True, MirrorOutcome(status="synced"), None

            if action == "file_delete_to_db":
                mutated = False
                final_seq = desired_seq
                if db_entry is not None and not db_entry.is_deleted:
                    deleted = db_entry.soft_delete(now_utc=now_utc, actor=self._instance_id)
                    saved_del = self._diaries.save(deleted)
                    final_seq = max(desired_seq, saved_del.sync_seq)
                    mutated = True
                self._save_state(
                    valid_date,
                    mtime_ns=0,
                    file_size=0,
                    content_hash="",
                    exists=False,
                )
                more = False
                if fresh_task is not None:
                    more = self._outbox.finish_or_requeue(
                        valid_date,
                        op_id=fresh_task.op_id,
                        processed_desired_seq=final_seq,
                        now_utc=now_ts,
                    )
                return not more, action, mutated, MirrorOutcome(status="synced"), None

            if action == "conflict_file_wins":
                if db_entry is None:
                    raise RuntimeError(
                        f"Expected existing DB diary for mirror conflict on {valid_date}"
                    )
                disk_dt = safe_disk_mtime_utc(disk_file.mtime_ns, now_utc=now_utc)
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
                saved_winner = self._diaries.save(winner)
                if self._conflicts.get(conflict.id) is None:
                    self._conflicts.save(conflict)
                self._save_state(
                    valid_date,
                    mtime_ns=disk_file.mtime_ns,
                    file_size=disk_file.file_size,
                    content_hash=disk_file.content_hash,
                    exists=True,
                )
                more = False
                if fresh_task is not None:
                    more = self._outbox.finish_or_requeue(
                        valid_date,
                        op_id=fresh_task.op_id,
                        processed_desired_seq=max(desired_seq, saved_winner.sync_seq),
                        now_utc=now_ts,
                    )
                return not more, action, True, MirrorOutcome(status="synced"), None

            # Disk-mutating actions: persist conflict evidence (if conflict_db_wins) + PREPARED
            # outbox plan atomically inside SQLite BEFORE touching any disk file.
            mutated = False
            source_ts: UtcTimestamp | None = None
            conflict_id: str | None = None
            absorbed_raw = fresh_task.absorbed_disk_raw_sha256 if fresh_task is not None else ""
            absorbed_content = (
                fresh_task.absorbed_disk_content_hash if fresh_task is not None else ""
            )
            absorbed_ts = fresh_task.absorbed_source_updated_at if fresh_task is not None else None
            absorbed_cid = fresh_task.absorbed_conflict_id if fresh_task is not None else None

            if action == "conflict_db_wins":
                if db_entry is None:
                    raise RuntimeError(
                        f"Expected existing DB diary for mirror conflict on {valid_date}"
                    )
                if absorbed_ts is not None and absorbed_content == disk_file.content_hash:
                    source_ts = absorbed_ts
                else:
                    disk_dt = safe_disk_mtime_utc(disk_file.mtime_ns, now_utc=now_utc)
                    source_ts = format_utc_us(disk_dt)
                conflict = DiaryConflictCopy.create(
                    diary_date=valid_date,
                    content_md=disk_file.content_md,
                    source_device=EXTERNAL_MD_SOURCE,
                    source_updated_at=source_ts,
                )
                conflict_id = conflict.id
                if self._conflicts.get(conflict.id) is None:
                    winner = db_entry.absorb_external_conflict_db_wins(actor=self._instance_id)
                    target_entry = self._diaries.save(winner)
                    self._conflicts.save(conflict)
                    mutated = True
                else:
                    target_entry = db_entry
                absorbed_raw = disk_file.raw_sha256
                absorbed_content = disk_file.content_hash
                absorbed_ts = source_ts
                absorbed_cid = conflict.id
            elif action in {"db_to_file", "db_edit_beats_file_delete"}:
                if db_entry is None or db_entry.is_deleted:
                    raise RuntimeError(f"Expected active DB diary for {valid_date}")
                target_entry = db_entry
            else:
                # db_delete_to_file
                target_entry = db_entry

            op_id = new_uuid7()
            op_type: MirrorOutboxOpType = "delete" if action == "db_delete_to_file" else "write"
            target_seq = target_entry.sync_seq if target_entry is not None else 0
            target_content_md = (
                target_entry.content_md if (op_type == "write" and target_entry is not None) else ""
            )
            target_content_hash = (
                target_entry.content_hash
                if (op_type == "write" and target_entry is not None)
                else ""
            )
            backup_filename = f"{valid_date}.{op_id}.bak" if disk_file.exists else None
            prepared = MirrorOutboxTask(
                diary_date=valid_date,
                desired_diary_sync_seq=max(desired_seq, target_seq),
                phase="PREPARED",
                op_id=op_id,
                op_type=op_type,
                source_action=action,
                target_diary_sync_seq=target_seq,
                target_content_md=target_content_md,
                target_content_hash=target_content_hash,
                expected_disk_exists=disk_file.exists,
                expected_disk_content_hash=disk_file.content_hash,
                expected_disk_raw_sha256=disk_file.raw_sha256,
                expected_disk_mtime_ns=disk_file.mtime_ns,
                expected_disk_size=disk_file.file_size,
                source_updated_at=source_ts,
                conflict_id=conflict_id,
                backup_filename=backup_filename,
                absorbed_disk_raw_sha256=absorbed_raw,
                absorbed_disk_content_hash=absorbed_content,
                absorbed_source_updated_at=absorbed_ts,
                absorbed_conflict_id=absorbed_cid,
                attempts=0,
                last_error_code=None,
                last_error=None,
                next_retry_at=None,
                created_at=fresh_task.created_at if fresh_task is not None else now_ts,
                updated_at=now_ts,
            )
            self._outbox.save(prepared)
            return False, action, mutated, MirrorOutcome(status="synced"), None

    def _step_prepared(
        self,
        valid_date: LocalDate,
        task: MirrorOutboxTask,
    ) -> tuple[MirrorOutcome | None, OSError | UnicodeDecodeError | None]:
        # 1. Always check whether capture already happened before a prior crash!
        if task.backup_filename is not None:
            try:
                bak = self._files.read_backup(task.backup_filename)
            except (OSError, UnicodeDecodeError) as exc:
                code, msg, needs_review = _classify_io_error(exc)
                return (
                    self._record_error_on_task(
                        valid_date,
                        task=task,
                        error_code=code,
                        error_msg=msg,
                        needs_review=needs_review,
                    ),
                    exc,
                )
            if bak.exists:
                self._set_task_phase(task, "CAPTURED")
                return None, None

        # 2. Check create-publish / absent-delete crash recovery BEFORE staleness reset:
        #    if B was already published to disk when no backup was needed (expected_disk_exists=False)
        #    and DB later moved B -> C, we MUST acknowledge B via APPLIED first so RECONCILE
        #    mirrors C cleanly instead of misclassifying B as an external conflict!
        live: DiskDiaryFile | None = None
        if not task.expected_disk_exists:
            try:
                live = self._files.read(valid_date)
            except (OSError, UnicodeDecodeError) as exc:
                code, msg, needs_review = _classify_io_error(exc)
                return (
                    self._record_error_on_task(
                        valid_date,
                        task=task,
                        error_code=code,
                        error_msg=msg,
                        needs_review=needs_review,
                    ),
                    exc,
                )
            if (
                task.op_type == "write"
                and live.exists
                and live.content_hash == task.target_content_hash
            ):
                self._set_task_phase(task, "APPLIED", clear_backup_ref=True)
                return None, None
            if task.op_type == "delete" and not live.exists:
                self._set_task_phase(task, "APPLIED", clear_backup_ref=True)
                return None, None

        # 3. No backup exists and no create-publish landed -> safe to re-plan if DB moved ahead
        cur_db = self._diaries.get(valid_date)
        cur_seq = cur_db.sync_seq if cur_db is not None else 0
        if task.target_diary_sync_seq is not None and (
            cur_seq != task.target_diary_sync_seq
            or task.desired_diary_sync_seq > task.target_diary_sync_seq
        ):
            self._reset_to_reconcile(task, clear_absorbed=False, clear_backup=True)
            return None, None

        # 4. True content check of live target (never stat fast-path during execution/recovery)
        if live is None:
            try:
                live = self._files.read(valid_date)
            except (OSError, UnicodeDecodeError) as exc:
                code, msg, needs_review = _classify_io_error(exc)
                return (
                    self._record_error_on_task(
                        valid_date,
                        task=task,
                        error_code=code,
                        error_msg=msg,
                        needs_review=needs_review,
                    ),
                    exc,
                )

        # Detect external changes after Phase 1 read BEFORE touching disk!
        if live.exists != task.expected_disk_exists:
            self._reset_to_reconcile(task, clear_absorbed=True, clear_backup=True)
            return None, None
        if live.exists and live.content_hash != task.expected_disk_content_hash:
            if task.op_type == "write" and live.content_hash == task.target_content_hash:
                # Disk already equals target content without our backup -> acknowledge cleanly
                self._set_task_phase(task, "APPLIED", clear_backup_ref=True)
                return None, None
            self._reset_to_reconcile(task, clear_absorbed=True, clear_backup=True)
            return None, None

        # 4a. Existing target -> capture actual file to private backup via rename_no_replace
        if task.expected_disk_exists:
            if task.backup_filename is None:
                raise RuntimeError(f"PREPARED task for {valid_date} missing backup_filename")
            try:
                captured = self._files.capture_target_to_backup(valid_date, task.backup_filename)
            except FileExistsError:
                self._set_task_phase(task, "CAPTURED")
                return None, None
            except (OSError, UnicodeDecodeError) as exc:
                code, msg, needs_review = _classify_io_error(exc)
                return (
                    self._record_error_on_task(
                        valid_date,
                        task=task,
                        error_code=code,
                        error_msg=msg,
                        needs_review=needs_review,
                    ),
                    exc,
                )
            if not captured:
                # Target vanished right before capture -> re-evaluate from scratch
                self._reset_to_reconcile(task, clear_absorbed=True, clear_backup=True)
                return None, None
            self._set_task_phase(task, "CAPTURED")
            return None, None

        # 4b. Target absent + write -> stage complete .tmp and publish via rename_no_replace
        if task.op_type == "write":
            staged_name: str | None = None
            try:
                staged_name, _ = self._files.write_staged_temp(valid_date, task.target_content_md)
                self._files.publish_staged_no_replace(valid_date, staged_name)
                staged_name = None
            except FileExistsError:
                if staged_name is not None:
                    self._files.cleanup_staged_temp(valid_date, staged_name)
                # External editor concurrently created target -> NEVER overwrite; re-reconcile!
                self._reset_to_reconcile(task, clear_absorbed=True, clear_backup=True)
                return None, None
            except (OSError, UnicodeDecodeError) as exc:
                if staged_name is not None:
                    self._files.cleanup_staged_temp(valid_date, staged_name)
                code, msg, needs_review = _classify_io_error(exc)
                return (
                    self._record_error_on_task(
                        valid_date,
                        task=task,
                        error_code=code,
                        error_msg=msg,
                        needs_review=needs_review,
                    ),
                    exc,
                )
            self._set_task_phase(task, "APPLIED", clear_backup_ref=True)
            return None, None

        # Target absent + delete -> already absent
        self._set_task_phase(task, "APPLIED", clear_backup_ref=True)
        return None, None

    def _step_captured(
        self,
        valid_date: LocalDate,
        task: MirrorOutboxTask,
    ) -> tuple[MirrorOutcome | None, OSError | UnicodeDecodeError | None]:
        if task.backup_filename is None:
            outcome = self._record_error_on_task(
                valid_date,
                task=task,
                error_code="MIRROR_BACKUP_MISSING",
                error_msg="Captured mirror task is missing backup metadata; manual review required.",
                needs_review=True,
            )
            return outcome, None

        try:
            bak = self._files.read_backup(task.backup_filename)
        except (OSError, UnicodeDecodeError) as exc:
            code, msg, needs_review = _classify_io_error(exc)
            return (
                self._record_error_on_task(
                    valid_date,
                    task=task,
                    error_code=code,
                    error_msg=msg,
                    needs_review=needs_review,
                ),
                exc,
            )

        if not bak.exists:
            outcome = self._record_error_on_task(
                valid_date,
                task=task,
                error_code="MIRROR_BACKUP_MISSING",
                error_msg="Captured mirror backup is missing before completion; manual review required.",
                needs_review=True,
            )
            return outcome, None

        try:
            bak_text = normalize_diary_content(bak.raw_bytes.decode("utf-8-sig"))
        except UnicodeDecodeError as exc:
            outcome = self._record_error_on_task(
                valid_date,
                task=task,
                error_code="MIRROR_BACKUP_CORRUPT",
                error_msg="UnicodeDecodeError: Captured backup bytes are not valid UTF-8; raw backup preserved for review.",
                needs_review=True,
            )
            return outcome, exc
        bak_content_hash = str(sha256_text(bak_text))

        backup_matches_expected = (
            task.expected_disk_raw_sha256 != "" and bak.raw_sha256 == task.expected_disk_raw_sha256
        ) or (bak_content_hash == task.expected_disk_content_hash)

        try:
            live_stat = self._files.stat(valid_date)
        except (OSError, UnicodeDecodeError) as exc:
            code, msg, needs_review = _classify_io_error(exc)
            return (
                self._record_error_on_task(
                    valid_date,
                    task=task,
                    error_code=code,
                    error_msg=msg,
                    needs_review=needs_review,
                ),
                exc,
            )

        # Case A: Backup caught a last-instant external edit written right before capture!
        if not backup_matches_expected:
            if live_stat is None:
                try:
                    self._files.restore_backup_no_replace(valid_date, task.backup_filename)
                except FileExistsError:
                    # Target appeared simultaneously -> both target and unexpected backup exist!
                    outcome = self._record_error_on_task(
                        valid_date,
                        task=task,
                        error_code="MIRROR_CONFLICTING_BACKUP",
                        error_msg="Both target file and captured backup contain unexpected external edits; manual review required.",
                        needs_review=True,
                    )
                    return outcome, None
                except (OSError, UnicodeDecodeError) as exc:
                    code, msg, needs_review = _classify_io_error(exc)
                    return (
                        self._record_error_on_task(
                            valid_date,
                            task=task,
                            error_code=code,
                            error_msg=msg,
                            needs_review=needs_review,
                        ),
                        exc,
                    )
                self._reset_to_reconcile(task, clear_absorbed=True, clear_backup=True)
                return None, None

            # Both target and unexpected backup exist -> NEVER discard either!
            outcome = self._record_error_on_task(
                valid_date,
                task=task,
                error_code="MIRROR_CONFLICTING_BACKUP",
                error_msg="Both target file and captured backup contain unexpected external edits; manual review required.",
                needs_review=True,
            )
            return outcome, None

        # Case B: Backup matches expected old content, AND target already exists on disk!
        if live_stat is not None:
            try:
                live = self._files.read(valid_date)
            except (OSError, UnicodeDecodeError) as exc:
                code, msg, needs_review = _classify_io_error(exc)
                return (
                    self._record_error_on_task(
                        valid_date,
                        task=task,
                        error_code=code,
                        error_msg=msg,
                        needs_review=needs_review,
                    ),
                    exc,
                )

            if task.op_type == "write" and live.content_hash == task.target_content_hash:
                # Crash recovery: publish succeeded before DB recorded APPLIED!
                self._set_task_phase(task, "APPLIED")
                return None, None

            # External editor created a BRAND-NEW file in the gap after target -> backup!
            # Verify expected content in backup is already preserved (conflict copy or old baseline),
            # then clean up backup and re-reconcile so the brand-new target is preserved!
            if task.source_action == "conflict_db_wins" and (
                task.conflict_id is None or self._conflicts.get(task.conflict_id) is None
            ):
                outcome = self._record_error_on_task(
                    valid_date,
                    task=task,
                    error_code="MIRROR_CONFLICT_EVIDENCE_MISSING",
                    error_msg="Expected conflict copy evidence missing during recovery; backup preserved for review.",
                    needs_review=True,
                )
                return outcome, None

            try:
                self._files.delete_backup(task.backup_filename)
            except (OSError, UnicodeDecodeError) as exc:
                code, msg, needs_review = _classify_io_error(exc)
                return (
                    self._record_error_on_task(
                        valid_date,
                        task=task,
                        error_code=code,
                        error_msg=msg,
                        needs_review=needs_review,
                    ),
                    exc,
                )
            self._reset_to_reconcile(task, clear_absorbed=True, clear_backup=True)
            return None, None

        # Case C: Backup verified == expected, and target slot is currently empty.
        # Check if task became stale before publishing -> restore backup cleanly and re-decide!
        cur_db = self._diaries.get(valid_date)
        cur_seq = cur_db.sync_seq if cur_db is not None else 0
        if task.target_diary_sync_seq is not None and (
            cur_seq != task.target_diary_sync_seq
            or task.desired_diary_sync_seq > task.target_diary_sync_seq
        ):
            try:
                self._files.restore_backup_no_replace(valid_date, task.backup_filename)
            except FileExistsError:
                # External editor recreated target simultaneously -> let next CAPTURED iteration handle it
                return None, None
            except (OSError, UnicodeDecodeError) as exc:
                code, msg, needs_review = _classify_io_error(exc)
                return (
                    self._record_error_on_task(
                        valid_date,
                        task=task,
                        error_code=code,
                        error_msg=msg,
                        needs_review=needs_review,
                    ),
                    exc,
                )
            self._reset_to_reconcile(task, clear_absorbed=False, clear_backup=True)
            return None, None

        if task.op_type == "delete":
            self._set_task_phase(task, "APPLIED")
            return None, None

        # Publish target content via rename_no_replace (NEVER os.replace!)
        staged_name: str | None = None
        try:
            staged_name, _ = self._files.write_staged_temp(valid_date, task.target_content_md)
            self._files.publish_staged_no_replace(valid_date, staged_name)
            staged_name = None
        except FileExistsError:
            if staged_name is not None:
                self._files.cleanup_staged_temp(valid_date, staged_name)
            # External editor created a new file in the gap -> loop re-enters CAPTURED Case B
            # and preserves the new external file without overwriting!
            return None, None
        except (OSError, UnicodeDecodeError) as exc:
            if staged_name is not None:
                self._files.cleanup_staged_temp(valid_date, staged_name)
            code, msg, needs_review = _classify_io_error(exc)
            return (
                self._record_error_on_task(
                    valid_date,
                    task=task,
                    error_code=code,
                    error_msg=msg,
                    needs_review=needs_review,
                ),
                exc,
            )
        self._set_task_phase(task, "APPLIED")
        return None, None

    def _step_applied(
        self,
        valid_date: LocalDate,
        task: MirrorOutboxTask,
    ) -> tuple[bool, MirrorOutcome, OSError | UnicodeDecodeError | None]:
        # Acknowledge our published disk version in mirror_state FIRST (so even if DB already moved
        # ahead from B -> C, B is recognized as our own published baseline and never misclassified
        # as an external edit!).
        if task.op_type == "write":
            try:
                live = self._files.read(valid_date)
            except (OSError, UnicodeDecodeError) as exc:
                code, msg, needs_review = _classify_io_error(exc)
                return (
                    True,
                    self._record_error_on_task(
                        valid_date,
                        task=task,
                        error_code=code,
                        error_msg=msg,
                        needs_review=needs_review,
                    ),
                    exc,
                )
            if live.exists and live.content_hash == task.target_content_hash:
                state_mtime_ns = live.mtime_ns
                state_size = live.file_size
            else:
                # File was modified or removed AFTER we published target_content_hash: record
                # mtime_ns=0/size=0 so fast-path never hides the post-publish external change.
                state_mtime_ns = 0
                state_size = 0
            state_hash = task.target_content_hash
            state_exists = True
        else:
            state_mtime_ns = 0
            state_size = 0
            state_hash = ""
            state_exists = False

        now_ts = self._now_ts()
        processed_seq = task.target_diary_sync_seq or 0
        with self._uow.transaction():
            self._save_state(
                valid_date,
                mtime_ns=state_mtime_ns,
                file_size=state_size,
                content_hash=state_hash,
                exists=state_exists,
            )
            if task.backup_filename is not None:
                fresh = self._outbox.get(valid_date) or task
                cleanup_task = replace(
                    fresh,
                    phase="CLEANUP_PENDING",
                    absorbed_disk_raw_sha256="",
                    absorbed_disk_content_hash="",
                    absorbed_source_updated_at=None,
                    absorbed_conflict_id=None,
                    last_error_code=None,
                    last_error=None,
                    next_retry_at=None,
                    updated_at=now_ts,
                )
                self._outbox.save(cleanup_task)
                return False, MirrorOutcome(status="synced"), None

            more = self._outbox.finish_or_requeue(
                valid_date,
                op_id=task.op_id,
                processed_desired_seq=processed_seq,
                now_utc=now_ts,
            )
            return not more, MirrorOutcome(status="synced"), None

    def _step_cleanup_pending(
        self,
        valid_date: LocalDate,
        task: MirrorOutboxTask,
    ) -> tuple[bool, MirrorOutcome, OSError | UnicodeDecodeError | None]:
        if task.backup_filename is not None:
            try:
                self._files.delete_backup(task.backup_filename)
            except (OSError, UnicodeDecodeError) as exc:
                code, msg, needs_review = _classify_io_error(exc)
                return (
                    True,
                    self._record_error_on_task(
                        valid_date,
                        task=task,
                        error_code=code,
                        error_msg=msg,
                        needs_review=needs_review,
                    ),
                    exc,
                )

        now_ts = self._now_ts()
        processed_seq = task.target_diary_sync_seq or 0
        with self._uow.transaction():
            more = self._outbox.finish_or_requeue(
                valid_date,
                op_id=task.op_id,
                processed_desired_seq=processed_seq,
                now_utc=now_ts,
            )
        return not more, MirrorOutcome(status="synced"), None

    def recover_pending(self) -> MirrorReconcileReport:
        """Startup recovery: drain all persisted outbox tasks and quarantine unattributable backups."""
        actions: dict[LocalDate, MirrorAction] = {}
        errors: dict[LocalDate, str] = {}

        for task in self._outbox.list_all():
            res = self.reconcile_date_detailed(str(task.diary_date), force=False)
            if res.mirror.status == "synced":
                actions[task.diary_date] = res.action
            elif res.mirror.error is not None:
                errors[task.diary_date] = res.mirror.error

        # Inspect remaining backup files for unattributable orphans (NEVER blindly delete!)
        active_backups = {
            t.backup_filename for t in self._outbox.list_all() if t.backup_filename is not None
        }
        for filename in self._files.list_backups():
            if filename in active_backups:
                continue
            parsed_date = _parse_backup_date(filename)
            if parsed_date is None:
                continue
            with self._date_lock(parsed_date):
                current = self._outbox.get(parsed_date)
                if current is not None and current.backup_filename == filename:
                    continue
                if current is not None:
                    continue
                outcome = self._record_error_on_task(
                    parsed_date,
                    task=None,
                    error_code="MIRROR_ORPHAN_BACKUP",
                    error_msg="Unattributable mirror backup file detected; preserved for manual review.",
                    needs_review=True,
                    backup_filename=filename,
                )
                if outcome.error is not None:
                    errors[parsed_date] = outcome.error

        return MirrorReconcileReport(actions=actions, errors=errors)

    def retry_due(self) -> MirrorReconcileReport:
        """Retry all pending outbox tasks whose backoff deadline has elapsed."""
        actions: dict[LocalDate, MirrorAction] = {}
        errors: dict[LocalDate, str] = {}
        for task in self._outbox.list_due(self._now_ts()):
            res = self.reconcile_date_detailed(str(task.diary_date), force=False)
            if res.mirror.status == "synced":
                actions[task.diary_date] = res.action
            elif res.mirror.error is not None:
                errors[task.diary_date] = res.mirror.error
        return MirrorReconcileReport(actions=actions, errors=errors)

    def health_snapshot(self) -> MirrorHealthSnapshot:
        """Return unified durable mirror health status across all local/sync/recovery paths."""
        tasks = self._outbox.list_all()
        pending_count = 0
        review_count = 0
        errors: dict[LocalDate, str] = {}
        referenced_backups: set[str] = set()

        for task in tasks:
            if task.backup_filename is not None:
                referenced_backups.add(task.backup_filename)
            if task.phase == "NEEDS_REVIEW":
                review_count += 1
            else:
                pending_count += 1
            if task.last_error is not None:
                errors[task.diary_date] = task.last_error

        for filename in self._files.list_backups():
            if filename not in referenced_backups:
                review_count += 1
                parsed_date = _parse_backup_date(filename)
                if parsed_date is not None and parsed_date not in errors:
                    errors[parsed_date] = (
                        "Unattributable mirror backup file detected; preserved for manual review."
                    )

        return MirrorHealthSnapshot(
            pending_count=pending_count,
            review_count=review_count,
            errors=errors,
        )

    def reconcile_all(self, *, force: bool = False) -> MirrorReconcileReport:
        """Reconcile all known diary dates (DB, disk, and pending outbox), isolating IO errors."""
        outbox_dates = {t.diary_date for t in self._outbox.list_all()}
        dates = sorted(
            set(self._diaries.list_all_dates()) | set(self._files.list_dates()) | outbox_dates
        )
        actions: dict[LocalDate, MirrorAction] = {}
        errors: dict[LocalDate, str] = {}
        for d in dates:
            res = self.reconcile_date_detailed(str(d), force=force)
            if res.mirror.status == "synced":
                actions[d] = res.action
            elif res.mirror.error is not None:
                errors[d] = res.mirror.error
        return MirrorReconcileReport(actions=actions, errors=errors)
