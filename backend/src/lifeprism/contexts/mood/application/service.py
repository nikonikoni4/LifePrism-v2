from __future__ import annotations

from collections.abc import Sequence

from lifeprism.contexts.mood.domain import (
    DEFAULT_MOOD_FACTORS_PRESETS,
    DEFAULT_MOOD_WORDS_PRESETS,
    MoodEntry,
    MoodFactor,
    MoodMediaCleanupPort,
    MoodRepository,
    MoodWord,
    normalize_lexicon_name,
    normalize_occurred_at,
)
from lifeprism.shared import (
    ClockPort,
    ConflictError,
    InstanceId,
    NotFoundError,
    UnitOfWork,
    ValidationError,
    require_identifier,
    require_valid_utf8,
)

_WORDS_SEEDED_META_KEY = "mood_words_seeded"
_FACTORS_SEEDED_META_KEY = "mood_factors_seeded"


class _UnsetType:
    pass


UNSET = _UnsetType()


class MoodService:
    """Application service for subjective mood records and decoupled personal lexicons."""

    def __init__(
        self,
        *,
        repo: MoodRepository,
        uow: UnitOfWork,
        clock: ClockPort,
        instance_id: InstanceId,
        media_cleanup: MoodMediaCleanupPort | None = None,
    ) -> None:
        self._repo = repo
        self._uow = uow
        self._clock = clock
        self._instance_id = instance_id
        self._media_cleanup = media_cleanup

    # ==================== Mood Entries ====================

    def list_entries(
        self,
        *,
        start_time: str | None = None,
        end_time: str | None = None,
        keyword: str | None = None,
        mood_word: str | None = None,
        factor: str | None = None,
    ) -> list[MoodEntry]:
        now = self._clock.now_utc()
        try:
            clean_start = (
                normalize_occurred_at(start_time, fallback_utc=now)
                if start_time is not None
                else None
            )
            clean_end = (
                normalize_occurred_at(end_time, fallback_utc=now) if end_time is not None else None
            )
            clean_keyword = (
                require_valid_utf8(keyword, "keyword").strip().lower()
                if keyword is not None
                else ""
            )
            clean_word = (
                require_valid_utf8(mood_word, "mood_word").strip() if mood_word is not None else ""
            )
            clean_factor = (
                require_valid_utf8(factor, "factor").strip() if factor is not None else ""
            )
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MOOD_QUERY") from exc

        if clean_start is not None and clean_end is not None and str(clean_start) > str(clean_end):
            raise ValidationError(
                "start_time must be earlier than or equal to end_time",
                code="INVALID_MOOD_QUERY",
            )

        items = self._repo.list_entries(
            start_time=clean_start,
            end_time=clean_end,
            include_deleted=False,
        )
        if not clean_keyword and not clean_word and not clean_factor:
            return items

        filtered: list[MoodEntry] = []
        for entry in items:
            if clean_word and clean_word not in entry.mood_words:
                continue
            if clean_factor and clean_factor not in entry.factors:
                continue
            if clean_keyword:
                haystack_hit = (
                    clean_keyword in entry.content.lower()
                    or any(clean_keyword in w.lower() for w in entry.mood_words)
                    or any(clean_keyword in f.lower() for f in entry.factors)
                )
                if not haystack_hit:
                    continue
            filtered.append(entry)
        return filtered

    def get_entry(self, entry_id: str) -> MoodEntry | None:
        try:
            checked_id = require_identifier(entry_id, "entry_id")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MOOD_ENTRY_ID") from exc
        entry = self._repo.get_entry(checked_id)
        if entry is None or entry.is_deleted:
            return None
        return entry

    def create_entry(
        self,
        *,
        score: int,
        mood_words: Sequence[str] = (),
        factors: Sequence[str] = (),
        content: str = "",
        occurred_at: str | None = None,
        entry_id: str | None = None,
    ) -> MoodEntry:
        try:
            candidate = MoodEntry.create(
                score=score,
                mood_words=mood_words,
                factors=factors,
                content=content,
                occurred_at=occurred_at,
                now_utc=self._clock.now_utc(),
                actor=self._instance_id,
                entry_id=entry_id,
            )
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MOOD_ENTRY") from exc

        with self._uow.transaction():
            if entry_id is not None and self._repo.get_entry(candidate.id) is not None:
                raise ConflictError(
                    f"Mood entry already exists: {candidate.id}",
                    code="DUPLICATE_MOOD_ENTRY_ID",
                )
            return self._repo.save_entry(candidate)

    def update_entry(
        self,
        entry_id: str,
        *,
        score: int | _UnsetType = UNSET,
        mood_words: Sequence[str] | _UnsetType = UNSET,
        factors: Sequence[str] | _UnsetType = UNSET,
        content: str | _UnsetType = UNSET,
        occurred_at: str | _UnsetType = UNSET,
    ) -> MoodEntry:
        try:
            checked_id = require_identifier(entry_id, "entry_id")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MOOD_ENTRY_ID") from exc

        with self._uow.transaction():
            existing = self._repo.get_entry(checked_id)
            if existing is None or existing.is_deleted:
                raise NotFoundError(f"Mood entry not found: {checked_id}")
            try:
                updated = existing.update(
                    score=None if isinstance(score, _UnsetType) else score,
                    mood_words=None if isinstance(mood_words, _UnsetType) else mood_words,
                    factors=None if isinstance(factors, _UnsetType) else factors,
                    content=None if isinstance(content, _UnsetType) else content,
                    occurred_at=None if isinstance(occurred_at, _UnsetType) else occurred_at,
                    now_utc=self._clock.now_utc(),
                    actor=self._instance_id,
                )
            except ValueError as exc:
                raise ValidationError(str(exc), code="INVALID_MOOD_ENTRY") from exc
            if updated is existing:
                return existing
            return self._repo.save_entry(updated)

    def delete_entry(self, entry_id: str) -> bool:
        """Soft-delete mood entry and cascade soft-delete any attached mood_entry media atomically."""
        try:
            checked_id = require_identifier(entry_id, "entry_id")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MOOD_ENTRY_ID") from exc

        with self._uow.transaction():
            existing = self._repo.get_entry(checked_id)
            if existing is None or existing.is_deleted:
                return False
            deleted = existing.soft_delete(
                now_utc=self._clock.now_utc(),
                actor=self._instance_id,
            )
            self._repo.save_entry(deleted)
            if self._media_cleanup is not None:
                self._media_cleanup.delete_for_owner("mood_entry", checked_id)
            return True

    # ==================== Mood Words Lexicon ====================

    def _ensure_default_words_seeded(self) -> None:
        if self._repo.get_seed_flag(_WORDS_SEEDED_META_KEY) == "1":
            return
        with self._uow.transaction():
            if self._repo.get_seed_flag(_WORDS_SEEDED_META_KEY) == "1":
                return
            if self._repo.count_all_words() == 0:
                for (
                    word_id,
                    name,
                    icon,
                    color,
                    suggested_score,
                    sort_order,
                ) in DEFAULT_MOOD_WORDS_PRESETS:
                    self._repo.save_word(
                        MoodWord.preset(
                            word_id=word_id,
                            name=name,
                            icon=icon,
                            color=color,
                            suggested_score=suggested_score,
                            sort_order=sort_order,
                        )
                    )
            self._repo.set_seed_flag(_WORDS_SEEDED_META_KEY, "1")

    def list_words(self, *, seed_defaults: bool = True) -> list[MoodWord]:
        if seed_defaults:
            self._ensure_default_words_seeded()
        return self._repo.list_words(include_deleted=False)

    def create_word(
        self,
        *,
        name: str,
        icon: str = "Sparkles",
        color: str = "#94a3b8",
        suggested_score: int = 50,
        sort_order: int | None = None,
        word_id: str | None = None,
    ) -> MoodWord:
        self._ensure_default_words_seeded()
        try:
            clean_name = normalize_lexicon_name(name, "name")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MOOD_WORD") from exc

        with self._uow.transaction():
            active = self._repo.list_words(include_deleted=False)
            if any(item.name == clean_name for item in active):
                raise ConflictError(
                    f"Mood word already exists: {clean_name}",
                    code="DUPLICATE_MOOD_WORD",
                )
            resolved_order = (
                sort_order
                if sort_order is not None
                else (max((item.sort_order for item in active), default=-1) + 1)
            )
            try:
                candidate = MoodWord.create(
                    name=clean_name,
                    icon=icon,
                    color=color,
                    suggested_score=suggested_score,
                    sort_order=resolved_order,
                    now_utc=self._clock.now_utc(),
                    actor=self._instance_id,
                    word_id=word_id,
                )
            except ValueError as exc:
                raise ValidationError(str(exc), code="INVALID_MOOD_WORD") from exc
            if word_id is not None and self._repo.get_word(candidate.id) is not None:
                raise ConflictError(
                    f"Mood word ID already exists: {candidate.id}",
                    code="DUPLICATE_MOOD_WORD_ID",
                )
            return self._repo.save_word(candidate)

    def update_word(
        self,
        word_id: str,
        *,
        name: str | _UnsetType = UNSET,
        icon: str | _UnsetType = UNSET,
        color: str | _UnsetType = UNSET,
        suggested_score: int | _UnsetType = UNSET,
        sort_order: int | _UnsetType = UNSET,
    ) -> MoodWord:
        try:
            checked_id = require_identifier(word_id, "word_id")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MOOD_WORD_ID") from exc

        with self._uow.transaction():
            existing = self._repo.get_word(checked_id)
            if existing is None or existing.is_deleted:
                raise NotFoundError(f"Mood word not found: {checked_id}")
            next_name = None if isinstance(name, _UnsetType) else name
            if next_name is not None:
                try:
                    clean_name = normalize_lexicon_name(next_name, "name")
                except ValueError as exc:
                    raise ValidationError(str(exc), code="INVALID_MOOD_WORD") from exc
                active = self._repo.list_words(include_deleted=False)
                if any(item.id != checked_id and item.name == clean_name for item in active):
                    raise ConflictError(
                        f"Mood word already exists: {clean_name}",
                        code="DUPLICATE_MOOD_WORD",
                    )
            try:
                updated = existing.update(
                    name=next_name,
                    icon=None if isinstance(icon, _UnsetType) else icon,
                    color=None if isinstance(color, _UnsetType) else color,
                    suggested_score=(
                        None if isinstance(suggested_score, _UnsetType) else suggested_score
                    ),
                    sort_order=None if isinstance(sort_order, _UnsetType) else sort_order,
                    now_utc=self._clock.now_utc(),
                    actor=self._instance_id,
                )
            except ValueError as exc:
                raise ValidationError(str(exc), code="INVALID_MOOD_WORD") from exc
            if updated is existing:
                return existing
            return self._repo.save_word(updated)

    def reorder_words(self, ordered_ids: Sequence[str]) -> list[MoodWord]:
        try:
            checked_ids = [require_identifier(item, "word_id") for item in ordered_ids]
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MOOD_WORD_ID") from exc
        if len(set(checked_ids)) != len(checked_ids):
            raise ValidationError("Duplicate word IDs in reorder list", code="INVALID_REORDER")

        with self._uow.transaction():
            active = self._repo.list_words(include_deleted=False)
            active_by_id = {item.id: item for item in active}
            now = self._clock.now_utc()
            rank = 0
            seen: set[str] = set()
            for wid in checked_ids:
                item = active_by_id.get(wid)
                if item is None:
                    raise NotFoundError(f"Mood word not found: {wid}")
                seen.add(wid)
                updated = item.update(sort_order=rank, now_utc=now, actor=self._instance_id)
                if updated is not item:
                    self._repo.save_word(updated)
                rank += 1
            for item in active:
                if item.id in seen:
                    continue
                updated = item.update(sort_order=rank, now_utc=now, actor=self._instance_id)
                if updated is not item:
                    self._repo.save_word(updated)
                rank += 1
            return self._repo.list_words(include_deleted=False)

    def delete_word(self, word_id: str) -> bool:
        """Zero-blocking soft-delete of a mood word (never mutates historical mood entries)."""
        try:
            checked_id = require_identifier(word_id, "word_id")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MOOD_WORD_ID") from exc

        with self._uow.transaction():
            existing = self._repo.get_word(checked_id)
            if existing is None or existing.is_deleted:
                return False
            deleted = existing.soft_delete(
                now_utc=self._clock.now_utc(),
                actor=self._instance_id,
            )
            self._repo.save_word(deleted)
            return True

    # ==================== Mood Factors Lexicon ====================

    def _ensure_default_factors_seeded(self) -> None:
        if self._repo.get_seed_flag(_FACTORS_SEEDED_META_KEY) == "1":
            return
        with self._uow.transaction():
            if self._repo.get_seed_flag(_FACTORS_SEEDED_META_KEY) == "1":
                return
            if self._repo.count_all_factors() == 0:
                for factor_id, name, sort_order in DEFAULT_MOOD_FACTORS_PRESETS:
                    self._repo.save_factor(
                        MoodFactor.preset(
                            factor_id=factor_id,
                            name=name,
                            sort_order=sort_order,
                        )
                    )
            self._repo.set_seed_flag(_FACTORS_SEEDED_META_KEY, "1")

    def list_factors(self, *, seed_defaults: bool = True) -> list[MoodFactor]:
        if seed_defaults:
            self._ensure_default_factors_seeded()
        return self._repo.list_factors(include_deleted=False)

    def create_factor(
        self,
        *,
        name: str,
        sort_order: int | None = None,
        factor_id: str | None = None,
    ) -> MoodFactor:
        self._ensure_default_factors_seeded()
        try:
            clean_name = normalize_lexicon_name(name, "name")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MOOD_FACTOR") from exc

        with self._uow.transaction():
            active = self._repo.list_factors(include_deleted=False)
            if any(item.name == clean_name for item in active):
                raise ConflictError(
                    f"Mood factor already exists: {clean_name}",
                    code="DUPLICATE_MOOD_FACTOR",
                )
            resolved_order = (
                sort_order
                if sort_order is not None
                else (max((item.sort_order for item in active), default=-1) + 1)
            )
            try:
                candidate = MoodFactor.create(
                    name=clean_name,
                    sort_order=resolved_order,
                    now_utc=self._clock.now_utc(),
                    actor=self._instance_id,
                    factor_id=factor_id,
                )
            except ValueError as exc:
                raise ValidationError(str(exc), code="INVALID_MOOD_FACTOR") from exc
            if factor_id is not None and self._repo.get_factor(candidate.id) is not None:
                raise ConflictError(
                    f"Mood factor ID already exists: {candidate.id}",
                    code="DUPLICATE_MOOD_FACTOR_ID",
                )
            return self._repo.save_factor(candidate)

    def update_factor(
        self,
        factor_id: str,
        *,
        name: str | _UnsetType = UNSET,
        sort_order: int | _UnsetType = UNSET,
    ) -> MoodFactor:
        try:
            checked_id = require_identifier(factor_id, "factor_id")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MOOD_FACTOR_ID") from exc

        with self._uow.transaction():
            existing = self._repo.get_factor(checked_id)
            if existing is None or existing.is_deleted:
                raise NotFoundError(f"Mood factor not found: {checked_id}")
            next_name = None if isinstance(name, _UnsetType) else name
            if next_name is not None:
                try:
                    clean_name = normalize_lexicon_name(next_name, "name")
                except ValueError as exc:
                    raise ValidationError(str(exc), code="INVALID_MOOD_FACTOR") from exc
                active = self._repo.list_factors(include_deleted=False)
                if any(item.id != checked_id and item.name == clean_name for item in active):
                    raise ConflictError(
                        f"Mood factor already exists: {clean_name}",
                        code="DUPLICATE_MOOD_FACTOR",
                    )
            try:
                updated = existing.update(
                    name=next_name,
                    sort_order=None if isinstance(sort_order, _UnsetType) else sort_order,
                    now_utc=self._clock.now_utc(),
                    actor=self._instance_id,
                )
            except ValueError as exc:
                raise ValidationError(str(exc), code="INVALID_MOOD_FACTOR") from exc
            if updated is existing:
                return existing
            return self._repo.save_factor(updated)

    def reorder_factors(self, ordered_ids: Sequence[str]) -> list[MoodFactor]:
        try:
            checked_ids = [require_identifier(item, "factor_id") for item in ordered_ids]
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MOOD_FACTOR_ID") from exc
        if len(set(checked_ids)) != len(checked_ids):
            raise ValidationError("Duplicate factor IDs in reorder list", code="INVALID_REORDER")

        with self._uow.transaction():
            active = self._repo.list_factors(include_deleted=False)
            active_by_id = {item.id: item for item in active}
            now = self._clock.now_utc()
            rank = 0
            seen: set[str] = set()
            for fid in checked_ids:
                item = active_by_id.get(fid)
                if item is None:
                    raise NotFoundError(f"Mood factor not found: {fid}")
                seen.add(fid)
                updated = item.update(sort_order=rank, now_utc=now, actor=self._instance_id)
                if updated is not item:
                    self._repo.save_factor(updated)
                rank += 1
            for item in active:
                if item.id in seen:
                    continue
                updated = item.update(sort_order=rank, now_utc=now, actor=self._instance_id)
                if updated is not item:
                    self._repo.save_factor(updated)
                rank += 1
            return self._repo.list_factors(include_deleted=False)

    def delete_factor(self, factor_id: str) -> bool:
        """Zero-blocking soft-delete of an impact factor (never mutates historical mood entries)."""
        try:
            checked_id = require_identifier(factor_id, "factor_id")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MOOD_FACTOR_ID") from exc

        with self._uow.transaction():
            existing = self._repo.get_factor(checked_id)
            if existing is None or existing.is_deleted:
                return False
            deleted = existing.soft_delete(
                now_utc=self._clock.now_utc(),
                actor=self._instance_id,
            )
            self._repo.save_factor(deleted)
            return True
