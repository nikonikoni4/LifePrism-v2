from contextlib import AbstractContextManager
from dataclasses import dataclass
from datetime import date
from typing import Protocol
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from lifeprism.contexts.habits.domain import DAY, WEEKS, Challenge, Plan, project, scheduled, target
from lifeprism.shared import ClockPort, ConflictError, ValidationError, format_utc_us, new_uuid7


@dataclass(frozen=True)
class HabitProfile:
    name: str
    icon: str
    cue: str
    minimum: str
    motivation: str


@dataclass(frozen=True)
class HabitChain:
    id: str
    name: str
    anchor: str
    reminder: str
    steps: list[str]
    revision: int


@dataclass(frozen=True)
class HabitFacts:
    id: str
    profile: HabitProfile
    revision: int
    plan: Plan
    hits: set[date]


@dataclass(frozen=True)
class HabitCard:
    id: str
    profile: HabitProfile
    revision: int
    plan: Plan
    challenge: Challenge
    due: bool
    done: bool
    eligible: list[date]
    recent: list[date]
    lifetime: int


@dataclass(frozen=True)
class HabitSnapshot:
    instance_id: str
    revision: int
    zone: str
    today: date
    cards: list[HabitCard]
    chains: list[HabitChain]
    heat: dict[str, int]
    trend: list[int | None]
    weeks: list[int]
    thresholds: list[list[int]]


@dataclass(frozen=True)
class Command:
    request_id: str
    instance_id: str
    today: date
    action: str
    id: str
    revision: int
    profile: HabitProfile | None
    level: int
    frequency: str
    days: tuple[int, ...]
    confirmed: bool
    dates: tuple[date, ...]
    name: str
    anchor: str
    reminder: str
    steps: list[str]


class Session(Protocol):
    def head(self) -> tuple[int, str]: ...
    def facts(self, today: date) -> list[HabitFacts]: ...
    def chains(self) -> list[HabitChain]: ...
    def receipt(self, key: str) -> str | None: ...
    def record(self, key: str, digest: str, zone: str, stamp: str, revision: int) -> None: ...
    def save(self, id: str, profile: HabitProfile, revision: int, plan: Plan | None) -> None: ...
    def mark(self, id: str, day: date, done: bool) -> None: ...
    def retire(self, id: str, revision: int) -> None: ...
    def chain(self, value: HabitChain) -> None: ...


class Repository(Protocol):
    @property
    def instance_id(self) -> str: ...
    def session(self, write: bool) -> AbstractContextManager[Session]: ...


def summarize(
    facts: list[HabitFacts], today: date
) -> tuple[list[HabitCard], dict[str, int], list[int | None]]:
    cards: list[HabitCard] = []
    heat = {str(today - DAY * i): 0 for i in reversed(range(84))}
    rates: list[list[float]] = [[] for _ in range(4)]
    for h in facts:
        p = h.plan
        c = project([p], h.hits, today)
        recent = [today - DAY * i for i in range(7)]
        eligible = [
            d
            for d in recent[1:]
            if c.status != "paused" and c.start <= d <= c.end and d not in h.hits
        ]
        cards.append(
            HabitCard(
                h.id,
                h.profile,
                h.revision,
                p,
                c,
                c.status == "active" and today.isoweekday() in p.days,
                today in h.hits,
                eligible,
                [d for d in recent if d in h.hits],
                len(h.hits),
            )
        )
        for day in h.hits:
            if str(day) in heat:
                heat[str(day)] += 1
        if c.status == "active":
            for i, values in enumerate(rates):
                monday = today - DAY * (today.weekday() + 7 * (3 - i))
                start = max(monday, c.start)
                end = min(today, monday + 6 * DAY)
                expected = scheduled(start, end, p.days)
                if expected:
                    done = sum(start + DAY * j in h.hits for j in range((end - start).days + 1))
                    values.append(min(1, done / expected))
    return cards, heat, [round(sum(v) * 100 / len(v)) if v else None for v in rates]


class HabitService:
    def __init__(self, repo: Repository, clock: ClockPort) -> None:
        self.repo = repo
        self.clock = clock

    def _snapshot(self, s: Session, zone: str) -> HabitSnapshot:
        rev, saved = s.head()
        zone = saved or zone
        try:
            today = self.clock.now_utc().astimezone(ZoneInfo(zone)).date()
        except (ZoneInfoNotFoundError, ValueError) as e:
            raise ValidationError("无效时区") from e
        cards, heat, trend = summarize(s.facts(today), today)
        return HabitSnapshot(
            self.repo.instance_id,
            rev,
            zone,
            today,
            cards,
            s.chains(),
            heat,
            trend,
            list(WEEKS),
            [[target(level, n) for n in range(1, 8)] for level in range(5)],
        )

    def read(self, zone: str) -> HabitSnapshot:
        with self.repo.session(False) as s:
            return self._snapshot(s, zone)

    def execute(self, zone: str, cmd: Command, digest: str) -> HabitSnapshot:
        with self.repo.session(True) as s:
            before = self._snapshot(s, zone)
            if before.instance_id != cmd.instance_id:
                raise ConflictError("数据实例已切换")
            old = s.receipt(cmd.request_id)
            if old:
                if old != digest:
                    raise ConflictError("请求编号已使用")
                return before
            if before.today != cmd.today or before.zone != zone:
                raise ConflictError("日期或时区已变化。请刷新")
            revision = before.revision + 1
            self._apply(s, before, cmd, revision)
            s.record(cmd.request_id, digest, zone, format_utc_us(self.clock.now_utc()), revision)
            return self._snapshot(s, zone)

    def _apply(self, s: Session, b: HabitSnapshot, x: Command, rev: int) -> None:
        a = x.action
        if a in ("chain", "remove_chain"):
            old = next((v for v in b.chains if v.id == x.id), None)
            if (old.revision if old else 0) != x.revision or (x.id and not old):
                raise ConflictError("链条已变化")
            if a == "remove_chain":
                if not old:
                    raise ValidationError("未选择链条")
                s.chain(HabitChain(x.id, "", "", "", [], rev))
                return
            allowed = {
                v.id
                for v in b.cards
                if v.challenge.status == "active" or (old and v.id in old.steps)
            }
            if (
                not x.name
                or not x.anchor
                or not x.steps
                or len(set(x.steps)) != len(x.steps)
                or not set(x.steps) <= allowed
            ):
                raise ValidationError("请检查锚点和步骤")
            s.chain(HabitChain(x.id or new_uuid7(), x.name, x.anchor, x.reminder, x.steps, rev))
            return

        h = next((v for v in b.cards if v.id == x.id), None)
        if (h.revision if h else 0) != x.revision or (not h and (x.id or a != "save")):
            raise ConflictError("习惯已变化。请核对最新内容")
        if a == "save":
            presets = {"daily": tuple(range(1, 8)), "workdays": (1, 2, 3, 4, 5), "weekend": (6, 7)}
            days = presets.get(x.frequency, tuple(sorted(set(x.days))))
            if not x.profile or not x.profile.name or not days:
                raise ValidationError("请填写名称和频率")
            changed = not h or (h.challenge.level, h.plan.frequency, h.plan.days) != (
                x.level,
                x.frequency,
                days,
            )
            if h and changed and not x.confirmed:
                raise ValidationError("请确认调整计划")
            reason = "create" if not h else "pause" if h.challenge.status == "paused" else "adjust"
            s.save(
                x.id or new_uuid7(),
                x.profile,
                rev,
                Plan(b.today, x.level, days, reason, x.frequency) if changed else None,
            )
            return
        if not h:
            raise ValidationError("未选择习惯")
        state = h.challenge.status
        plan = None
        if a == "delete":
            s.retire(h.id, rev)
            for chain in b.chains:
                if h.id in chain.steps:
                    s.chain(
                        HabitChain(
                            chain.id,
                            chain.name,
                            chain.anchor,
                            chain.reminder,
                            [i for i in chain.steps if i != h.id],
                            rev,
                        )
                    )
            return
        if a in ("check", "undo") and state == "active":
            s.mark(h.id, b.today, a == "check")
        elif a == "backfill":
            if (
                not x.dates
                or len(set(x.dates)) != len(x.dates)
                or not set(x.dates) <= set(h.eligible)
            ):
                raise ValidationError("补签日期不在可选范围")
            for d in x.dates:
                s.mark(h.id, d, True)
        elif (
            (a == "pause" and state != "paused")
            or (a == "resume" and state == "paused")
            or (a == "restart" and state == "pending")
        ):
            plan = Plan(b.today, h.challenge.level, h.plan.days, a, h.plan.frequency)
        else:
            raise ValidationError("当前状态不可执行")
        s.save(h.id, h.profile, rev, plan)
