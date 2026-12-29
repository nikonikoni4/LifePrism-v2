from dataclasses import dataclass
from datetime import date, timedelta
from typing import Literal

WEEKS = (2, 3, 4, 8, 12)
DAY = timedelta(days=1)


@dataclass(frozen=True)
class Plan:
    start: date
    level: int
    days: tuple[int, ...]
    reason: str
    frequency: str = "daily"


@dataclass(frozen=True)
class Challenge:
    status: Literal["paused", "pending", "active"]
    level: int
    start: date
    end: date
    count: int
    total: int
    goal: int
    streak: int


def target(level: int, frequency: int) -> int:
    return (WEEKS[level] * frequency * 85 + 99) // 100


def scheduled(start: date, end: date, days: tuple[int, ...]) -> int:
    return sum((start + DAY * i).isoweekday() in days for i in range((end - start).days + 1))


def streak(start: date, days: tuple[int, ...], hits: set[date], today: date) -> int:
    if len(days) == 7:
        cursor = today if today in hits else today - DAY
        n = 0
        while cursor >= start and cursor in hits:
            n += 1
            cursor -= DAY
        return n
    monday = today - DAY * today.weekday()
    n = sum(max(start, monday) <= d <= today for d in hits)
    while monday > start:
        first = max(start, monday - 7 * DAY)
        done = sum(first + DAY * i in hits for i in range((monday - first).days))
        if done < scheduled(first, monday - DAY, days):
            break
        n += done
        monday -= 7 * DAY
    return n


def project(plans: list[Plan], hits: set[date], today: date) -> Challenge:
    # The most recent manual boundary supersedes all preceding automatic decisions.
    p = max((x for x in plans if x.start <= today), key=lambda x: x.start)
    level, start = p.level, p.start
    while True:
        length = WEEKS[level] * 7
        end = start + (length - 1) * DAY
        count = sum(start + i * DAY in hits for i in range(min(length, (today - start).days + 1)))
        goal = target(level, len(p.days))
        if p.reason == "pause":
            return Challenge("paused", level, start, end, 0, WEEKS[level] * len(p.days), goal, 0)
        if end >= today or count < goal:
            return Challenge(
                "active" if end >= today else "pending",
                level,
                start,
                end,
                count,
                WEEKS[level] * len(p.days),
                goal,
                streak(p.start, p.days, hits, today),
            )
        level = min(level + 1, 4)
        start = end + DAY
