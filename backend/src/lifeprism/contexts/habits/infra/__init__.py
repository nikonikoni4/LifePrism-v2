import json
import sqlite3
from collections.abc import Generator
from contextlib import contextmanager
from dataclasses import asdict
from typing import Any

from lifeprism.contexts.habits.infra.sync_adapter import HabitSyncAdapter, fetch, upsert
from lifeprism.shared import SyncRow, hlc_next

__all__ = ["HabitRepository", "HabitSyncAdapter"]
from datetime import date

from lifeprism.contexts.habits.application import HabitChain, HabitFacts, HabitProfile, Session
from lifeprism.contexts.habits.domain import Plan
from lifeprism.infra.db.database import Database


class HabitRepository:
    def __init__(self, db: Database) -> None:
        self.db = db

    @property
    def instance_id(self) -> str:
        return self.db.instance_id

    @contextmanager
    def session(self, write: bool) -> Generator[Session]:
        with self.db.transaction() if write else self.db.read() as conn:
            yield SqlSession(conn, self.db)


class SqlSession:
    def __init__(self, conn: sqlite3.Connection, db: Database) -> None:
        self.conn = conn
        self.db = db

    def _put(self, key: str, value: dict[str, Any] | None) -> None:
        old = fetch(self.conn, key)
        if (
            old
            and value is not None
            and not old.is_deleted
            and json.loads(str(old.payload["body"])) == value
        ):
            return
        stamp = hlc_next(self.db.clock.now_utc(), old.updated_at if old else None)
        row = SyncRow(
            table="habit_facts",
            pk=key,
            payload={"body": json.dumps(value or {}, ensure_ascii=False, separators=(",", ":"))},
            created_at=old.created_at if old else stamp,
            updated_at=stamp,
            updated_by=self.db.instance_id,
            deleted_at=stamp if value is None else None,
            sync_seq=self.db.next_sync_seq(),
        )
        HabitSyncAdapter().validate_row(row)
        upsert(self.conn, row)

    def head(self) -> tuple[int, str]:
        rev = self.conn.execute("""SELECT MAX(COALESCE((SELECT MAX(revision) FROM habit_receipts),0),
            COALESCE((SELECT MAX(sync_seq) FROM habit_facts),0))""").fetchone()[0]
        zone = fetch(self.conn, "zone")
        return rev, json.loads(str(zone.payload["body"]))["zone"] if zone else ""

    def facts(self, today: date) -> list[HabitFacts]:
        profiles: dict[str, HabitProfile] = {}
        plans: dict[str, Plan] = {}
        hits: dict[str, set[date]] = {}
        revisions: dict[str, int] = {}
        for key, raw, seq in self.conn.execute(
            "SELECT id,body,sync_seq FROM habit_facts WHERE deleted_at IS NULL AND id!='zone' AND id NOT LIKE 'chain:%' ORDER BY id"
        ):
            kind, owner, *dates = key.split(":")
            revisions[owner] = max(revisions.get(owner, 0), seq)
            data = json.loads(raw)
            if kind == "profile":
                profiles[owner] = HabitProfile(**data)
                continue
            day = date.fromisoformat(dates[0])
            if day > today:
                continue
            if kind == "day" and data["done"]:
                hits.setdefault(owner, set()).add(day)
            if kind == "plan":
                plans[owner] = Plan(
                    day, data["level"], tuple(data["days"]), data["reason"], data["frequency"]
                )
        return [
            HabitFacts(k, v, revisions[k], plans[k], hits.get(k, set()))
            for k, v in profiles.items()
            if k in plans
        ]

    def chains(self) -> list[HabitChain]:
        owners = {
            key[8:]
            for (key,) in self.conn.execute(
                "SELECT id FROM habit_facts WHERE id LIKE 'profile:%' AND deleted_at IS NULL"
            )
        }
        result: list[HabitChain] = []
        for key, raw, seq in self.conn.execute(
            "SELECT id,body,sync_seq FROM habit_facts WHERE id LIKE 'chain:%' AND deleted_at IS NULL ORDER BY id"
        ):
            body = json.loads(raw)
            steps = [i for i in body["steps"] if i in owners]
            if steps:
                result.append(
                    HabitChain(key[6:], body["name"], body["anchor"], body["reminder"], steps, seq)
                )
        return result

    def receipt(self, key: str) -> str | None:
        row = self.conn.execute(
            "SELECT digest FROM habit_receipts WHERE request_id=?", (key,)
        ).fetchone()
        return row[0] if row else None

    def record(self, key: str, digest: str, zone: str, stamp: str, revision: int) -> None:
        if not fetch(self.conn, "zone"):
            self._put("zone", {"zone": zone})
        self.conn.execute(
            "INSERT INTO habit_receipts(request_id,digest,zone,committed_at,revision) VALUES(?,?,?,?,?)",
            (key, digest, zone, stamp, revision),
        )

    def save(self, id: str, profile: HabitProfile, revision: int, plan: Plan | None) -> None:
        self._put("profile:" + id, asdict(profile))
        if plan:
            self._put(
                f"plan:{id}:{plan.start}",
                {
                    "level": plan.level,
                    "days": list(plan.days),
                    "frequency": plan.frequency,
                    "reason": plan.reason,
                },
            )

    def mark(self, id: str, day: date, done: bool) -> None:
        self._put(f"day:{id}:{day}", {"done": int(done)})

    def retire(self, id: str, revision: int) -> None:
        self._put("profile:" + id, None)

    def chain(self, value: HabitChain) -> None:
        self._put(
            "chain:" + value.id,
            {
                "name": value.name,
                "anchor": value.anchor,
                "reminder": value.reminder,
                "steps": value.steps,
            }
            if value.steps
            else None,
        )
