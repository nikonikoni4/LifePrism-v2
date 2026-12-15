from __future__ import annotations

from typing import Protocol

from lifeprism.contexts.mood.domain.entities import MoodEntry, MoodFactor, MoodWord
from lifeprism.shared import UtcTimestamp


class MoodRepository(Protocol):
    """Outbound persistence port for mood entries, words, and impact factors."""

    def get_entry(self, entry_id: str) -> MoodEntry | None: ...

    def list_entries(
        self,
        *,
        start_time: UtcTimestamp | None = None,
        end_time: UtcTimestamp | None = None,
        include_deleted: bool = False,
    ) -> list[MoodEntry]: ...

    def save_entry(self, entry: MoodEntry) -> MoodEntry: ...

    def get_word(self, word_id: str) -> MoodWord | None: ...

    def list_words(self, *, include_deleted: bool = False) -> list[MoodWord]: ...

    def count_all_words(self) -> int: ...

    def save_word(self, word: MoodWord) -> MoodWord: ...

    def get_factor(self, factor_id: str) -> MoodFactor | None: ...

    def list_factors(self, *, include_deleted: bool = False) -> list[MoodFactor]: ...

    def count_all_factors(self) -> int: ...

    def save_factor(self, factor: MoodFactor) -> MoodFactor: ...

    def get_seed_flag(self, key: str) -> str | None: ...

    def set_seed_flag(self, key: str, value: str) -> None: ...


class MoodMediaCleanupPort(Protocol):
    """Narrow DIP port to soft-delete associated mood_entry media attachments on entry deletion."""

    def delete_for_owner(self, owner_type: str, owner_id: str) -> int: ...
