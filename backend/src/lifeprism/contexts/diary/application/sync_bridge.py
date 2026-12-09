from __future__ import annotations

import logging
import threading
from collections.abc import Mapping

from lifeprism.contexts.diary.domain import DiaryMirrorReconcilerPort, MirrorAction
from lifeprism.shared import LocalDate, parse_local_date

_LOGGER = logging.getLogger(__name__)
_DIARY_TABLE = "diary"
_DB_MUTATING_ACTIONS: frozenset[MirrorAction] = frozenset(
    {
        "file_to_db",
        "file_delete_to_db",
        "external_edit_beats_delete",
        "conflict_file_wins",
        "conflict_db_wins",
    }
)


class DiaryMirrorSyncBridge:
    """Diary-owned pre/post-sync bridge for Windows .md mirroring with per-date fault retention.

    Implements shared PreSyncHookPort and PostSyncHookPort structurally while keeping all
    diary-specific mirror state, locking, and error handling inside the diary context.
    """

    def __init__(self, mirror: DiaryMirrorReconcilerPort) -> None:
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

    def on_sync_applied(
        self,
        changed_keys_by_table: Mapping[str, frozenset[str]],
    ) -> bool:
        raw_dates = changed_keys_by_table.get(_DIARY_TABLE)
        if not raw_dates:
            return False

        mutated_db = False
        for raw_date in sorted(raw_dates):
            diary_date = parse_local_date(raw_date)
            try:
                action = self._mirror.reconcile_date(str(diary_date))
            except (OSError, UnicodeDecodeError, ValueError) as exc:
                msg = f"{type(exc).__name__}: {exc}"
                with self._lock:
                    self._errors[diary_date] = msg
                _LOGGER.warning("Post-sync mirror reconcile failed for %s: %s", diary_date, msg)
            else:
                with self._lock:
                    self._errors.pop(diary_date, None)
                if action in _DB_MUTATING_ACTIONS:
                    mutated_db = True
        return mutated_db
