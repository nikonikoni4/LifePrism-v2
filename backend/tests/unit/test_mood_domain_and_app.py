from __future__ import annotations

from datetime import UTC, datetime, timedelta
from pathlib import Path

import pytest

from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.mood.domain import MoodEntry, MoodFactor, MoodWord
from lifeprism.infra.config import Settings
from lifeprism.shared import ConflictError, InstanceId, NotFoundError, ValidationError


class FakeClock:
    def __init__(self, start: datetime | None = None) -> None:
        self._now = start or datetime(2026, 12, 15, 10, 0, 0, tzinfo=UTC)

    def now_utc(self) -> datetime:
        return self._now

    def advance(self, seconds: int = 1) -> None:
        self._now += timedelta(seconds=seconds)


def test_mood_domain_validation_and_canonical_snapshots() -> None:
    actor = InstanceId("win#a1b2c3d4e5f6")
    now = datetime(2026, 12, 15, 10, 0, 0, tzinfo=UTC)

    entry = MoodEntry.create(
        score=78,
        mood_words=[" 宁静 ", "充实", "宁静"],
        factors=["睡眠", " 运动 ", "睡眠"],
        content="第一行\r\n第二行",
        occurred_at="2026-12-15T18:30:00+08:00",
        now_utc=now,
        actor=actor,
    )
    assert entry.score == 78
    assert entry.mood_words == ("宁静", "充实")
    assert entry.factors == ("睡眠", "运动")
    assert entry.content == "第一行\n第二行"
    assert str(entry.occurred_at) == "2026-12-15T10:30:00.000000Z"
    assert entry.mood_words_json == '["宁静","充实"]'

    with pytest.raises(ValueError, match="between 0 and 100"):
        MoodEntry.create(score=101, now_utc=now, actor=actor)

    with pytest.raises(ValueError, match="between 0 and 100"):
        MoodEntry.create(score=-1, now_utc=now, actor=actor)

    with pytest.raises(ValueError, match="integer"):
        MoodEntry.create(score=True, now_utc=now, actor=actor)

    with pytest.raises(ValueError, match="timezone offset"):
        MoodEntry.create(
            score=50,
            occurred_at="2026-12-15T10:00:00",
            now_utc=now,
            actor=actor,
        )

    word = MoodWord.create(
        name=" 开心 ",
        icon="Sun",
        color="#FED7AA",
        suggested_score=90,
        now_utc=now,
        actor=actor,
    )
    assert word.name == "开心"
    assert word.color == "#fed7aa"

    factor = MoodFactor.create(name=" 运动 ", now_utc=now, actor=actor)
    assert factor.name == "运动"


def test_mood_service_crud_zero_blocking_lexicon_and_media_cascade(tmp_path: Path) -> None:
    clock = FakeClock()
    settings = Settings.for_testing(tmp_path, device_prefix="win")
    with AppContainer.build(settings, clock=clock, enable_diary_mirror=False) as app:
        # 1. Seed defaults lazily on first list; does not re-seed after deleting all
        words = app.mood_service.list_words()
        factors = app.mood_service.list_factors()
        assert len(words) == 7
        assert len(factors) == 18

        # 2. Quick score-only entry works without words/factors/content
        quick = app.mood_service.create_entry(score=65)
        assert quick.score == 65
        assert quick.mood_words == ()
        assert quick.factors == ()
        assert quick.content == ""

        # 3. Pre-allocated ID + media attachment + snapshots
        clock.advance(5)
        pre_id = "mood-prealloc-001"
        att = app.media_service.attach_bytes(
            owner_type="mood_entry",
            owner_id=pre_id,
            data=b"fake-jpeg-bytes",
            media_kind="image",
            ext="jpg",
            mime_type="image/jpeg",
        )
        rich = app.mood_service.create_entry(
            entry_id=pre_id,
            score=82,
            mood_words=["喜悦", "充实"],
            factors=["工作", "健康"],
            content="今天节奏很舒服",
            occurred_at="2026-12-15T09:15:00Z",
        )
        assert rich.id == pre_id

        with pytest.raises(ConflictError):
            app.mood_service.create_entry(entry_id=pre_id, score=50)

        # 4. Zero-blocking lexicon edit/delete never mutates historical entry snapshots
        joy_word = next(w for w in words if w.name == "喜悦")
        work_factor = next(f for f in factors if f.name == "工作")
        updated_factor = app.mood_service.update_factor(work_factor.id, name="深度工作")
        assert updated_factor.name == "深度工作"
        assert app.mood_service.delete_word(joy_word.id) is True
        assert app.mood_service.delete_factor(work_factor.id) is True

        reloaded = app.mood_service.get_entry(pre_id)
        assert reloaded is not None
        assert reloaded.mood_words == ("喜悦", "充实")
        assert reloaded.factors == ("工作", "健康")

        # 5. Reorder mood words & factors
        remaining_words = app.mood_service.list_words()
        reversed_ids = [w.id for w in reversed(remaining_words)]
        reordered_words = app.mood_service.reorder_words(reversed_ids)
        assert [w.id for w in reordered_words] == reversed_ids

        # 6. Keyword / word / factor / time range filters
        assert [e.id for e in app.mood_service.list_entries(keyword="舒服")] == [pre_id]
        assert [e.id for e in app.mood_service.list_entries(mood_word="喜悦")] == [pre_id]
        assert [e.id for e in app.mood_service.list_entries(factor="工作")] == [pre_id]
        assert app.mood_service.list_entries(mood_word="不存在") == []

        # 7. Deleting mood entry atomically soft-deletes attached mood_entry media
        assert app.media_service.get_attachment(att.id) is not None
        assert app.mood_service.delete_entry(pre_id) is True
        assert app.mood_service.get_entry(pre_id) is None
        assert app.media_service.get_attachment(att.id) is None

        # 8. Validation and not-found guards
        with pytest.raises(NotFoundError):
            app.mood_service.update_entry("missing-entry", score=50)
        with pytest.raises(ValidationError):
            app.mood_service.create_entry(score=999)
