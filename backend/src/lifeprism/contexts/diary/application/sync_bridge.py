from __future__ import annotations

import logging
from collections.abc import Mapping

from lifeprism.contexts.diary.domain import DiaryMirrorReconcilerPort
from lifeprism.shared import LocalDate, parse_local_date

_LOGGER = logging.getLogger(__name__)
_DIARY_TABLE = "diary"


class DiaryMirrorSyncBridge:
    """Diary-owned pre/post-sync bridge delegating all error state to durable mirror outbox.

    Implements shared PreSyncHookPort and PostSyncHookPort structurally while keeping all
    diary-specific mirror state, locking, and error handling inside the diary context.
    """

    def __init__(self, mirror: DiaryMirrorReconcilerPort) -> None:
        self._mirror = mirror

    def snapshot_errors(self) -> dict[LocalDate, str]:
        return dict(self._mirror.health_snapshot().errors)

    def before_sync_read(self) -> None:
        report = self._mirror.reconcile_all(force=False)
        for err_date, msg in report.errors.items():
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
            res = self._mirror.reconcile_date_detailed(str(diary_date), force=False)
            if res.mirror.status != "synced":
                _LOGGER.warning(
                    "Post-sync mirror reconcile pending/review for %s [%s]: %s",
                    diary_date,
                    res.mirror.error_code,
                    res.mirror.error,
                )
            if res.mutated_sync_data:
                mutated_db = True
        return mutated_db
