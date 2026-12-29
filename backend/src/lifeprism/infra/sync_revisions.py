"""Process-local invalidation counters for committed incoming data, independent of requests."""

import threading
from collections.abc import Mapping

_SCOPES = {
    "diary": "diary",
    "diary_conflict_copies": "conflicts",
    "media_attachments": "media",
    "mood_entries": "mood",
    "mood_words": "mood",
    "mood_factors": "mood",
    "core_values": "values",
    "value_scenarios": "values",
    "value_filaments": "values",
    "commitments": "commitments",
    "custom_record_types": "records",
    "custom_records": "records",
    "time_blocks": "time_blocks",
    "habit_facts": "habits",
}


class SyncRevisions:
    """One counter per desktop scope. No record identifiers or content leave this hook."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._counters: dict[str, int] = {}

    def snapshot(self) -> dict[str, int]:
        with self._lock:
            return self._counters.copy()

    def _advance(self, scopes: set[str]) -> None:
        with self._lock:
            for scope in scopes:
                self._counters[scope] = self._counters.get(scope, 0) + 1

    def on_sync_applied(self, changed_keys_by_table: Mapping[str, frozenset[str]]) -> bool:
        self._advance(
            {
                _SCOPES[table]
                for table, keys in changed_keys_by_table.items()
                if keys and table in _SCOPES
            }
        )
        return False  # Invalidations never generate new replicated changes.

    def on_media_available(self) -> None:
        self._advance({"media"})
