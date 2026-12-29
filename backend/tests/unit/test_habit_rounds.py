from datetime import date, timedelta

import pytest

from lifeprism.contexts.habits.domain import Plan, project, streak, target

MON = date(2026, 12, 7)
ALL = (1, 2, 3, 4, 5, 6, 7)


@pytest.mark.parametrize(("level", "required"), [(0, 12), (1, 18), (2, 24), (3, 48), (4, 72)])
def test_thresholds(level: int, required: int) -> None:
    assert target(level, 7) == required
    for frequency in range(1, 8):
        n = target(level, frequency)
        expected = (2, 3, 4, 8, 12)[level] * frequency * 85
        assert (n - 1) * 100 < expected <= n * 100


def test_last_day_undo_and_late_result() -> None:
    p = Plan(MON, 0, ALL, "create")
    last = MON + timedelta(days=13)
    ticks = {MON + timedelta(days=i) for i in range(11)}
    final = project([p], ticks | {last}, last)
    assert final.status == "active"
    assert final.level == 0
    assert final.end == last
    tomorrow = last + timedelta(days=1)
    assert project([p], ticks, tomorrow).status == "pending"
    new = project([p], ticks | {last}, tomorrow)
    assert (new.level, new.start, new.count) == (1, tomorrow, 0)
    late = project([p], ticks | {last}, MON + timedelta(days=40))
    assert late.status == "pending"
    assert late.start == tomorrow
    restart = Plan(tomorrow, 0, ALL, "restart")
    manual = project([p, restart], ticks | {last, tomorrow}, tomorrow)
    assert manual.level == 0
    assert manual.count == 1
    assert manual.streak == 1


def test_cap_and_weekly_fire() -> None:
    end = MON + timedelta(days=84)
    cur = project([Plan(MON, 4, ALL, "create")], {MON + timedelta(days=i) for i in range(84)}, end)
    assert cur.start == end
    assert cur.level == 4
    assert cur.streak == 84
    wed = MON + timedelta(days=2)
    days = (1, 3, 5)
    assert streak(wed, days, {wed}, wed + timedelta(days=4)) == 1
    assert streak(wed, days, {wed}, wed + timedelta(days=5)) == 0
    assert streak(wed, days, {wed, wed + timedelta(days=1)}, wed + timedelta(days=5)) == 2
