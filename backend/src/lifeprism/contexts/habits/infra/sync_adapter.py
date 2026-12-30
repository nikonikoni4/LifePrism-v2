import json
import re
import sqlite3
from collections.abc import Callable, Iterator
from dataclasses import replace
from datetime import date
from typing import Any, TypeGuard, cast
from uuid import UUID
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from lifeprism.infra.db import BaseSqliteSyncTableAdapter
from lifeprism.shared import (
    InstanceId,
    SyncRow,
    TableApplyOutcome,
    UtcTimestamp,
    ValidationError,
    merge_lww_row,
)


def _items(value: object) -> TypeGuard[list[object]]:
    return isinstance(value, list)


def _id(s: object) -> bool:
    return isinstance(s, str) and str(UUID(s)) == s


def _valid(key: str, body: dict[str, Any], deleted: bool) -> bool:
    if key == "zone":
        return not deleted and set(body) == {"zone"} and bool(ZoneInfo(body["zone"]))
    kind, owner, *days = key.split(":")
    if not _id(owner):
        return False
    if deleted:
        return not body and not days and kind in ("profile", "chain")
    if kind == "profile":
        limits = {"name": 80, "icon": 32, "cue": 200, "minimum": 200, "motivation": 500}
        return (
            not days
            and body.keys() == limits.keys()
            and all(isinstance(body[k], str) and len(body[k]) <= n for k, n in limits.items())
            and bool(body["name"].strip() and body["icon"].strip())
        )
    if kind == "chain":
        return (
            not days
            and set(body) == {"name", "anchor", "reminder", "steps"}
            and all(
                isinstance(body[k], str) and body[k].strip() and len(body[k]) <= n
                for k, n in (("name", 80), ("anchor", 100))
            )
            and re.fullmatch(r"(?:[01][0-9]|2[0-3]):[0-5][0-9]|", body["reminder"]) is not None
            and _items(body["steps"])
            and 1 <= len(body["steps"]) <= 50
            and len(set(body["steps"])) == len(body["steps"])
            and all(_id(i) for i in body["steps"])
        )
    if len(days) != 1 or date.fromisoformat(days[0]).isoformat() != days[0]:
        return False
    if kind == "day":
        return set(body) == {"done"} and type(body["done"]) is int and body["done"] in (0, 1)
    if kind != "plan" or set(body) != {"level", "frequency", "days", "reason"}:
        return False
    weekdays = body["days"]
    presets = {
        "daily": list(range(1, 8)),
        "workdays": list(range(1, 6)),
        "weekend": [6, 7],
        "custom": weekdays,
    }
    return (
        type(body["level"]) is int
        and 0 <= body["level"] <= 4
        and body["reason"] in ("create", "adjust", "pause", "resume", "restart")
        and _items(weekdays)
        and 1 <= len(weekdays) <= 7
        and all(type(i) is int and 1 <= i <= 7 for i in weekdays)
        and weekdays == sorted(set(cast(list[int], weekdays)))
        and presets.get(body["frequency"]) == weekdays
    )


def read_row(r: sqlite3.Row) -> SyncRow:
    return SyncRow(
        table="habit_facts",
        pk=r["id"],
        payload={"body": r["body"]},
        created_at=UtcTimestamp(r["created_at"]),
        updated_at=UtcTimestamp(r["updated_at"]),
        updated_by=InstanceId(r["updated_by"]),
        deleted_at=r["deleted_at"],
        received_from_peer=r["received_from_peer"],
        sync_seq=r["sync_seq"],
    )


def fetch(conn: sqlite3.Connection, key: str) -> SyncRow | None:
    r = conn.execute("SELECT * FROM habit_facts WHERE id=?", (key,)).fetchone()
    return read_row(r) if r else None


def upsert(conn: sqlite3.Connection, r: SyncRow) -> None:
    conn.execute(
        """INSERT INTO habit_facts(id,body,created_at,updated_at,updated_by,deleted_at,received_from_peer,sync_seq)
    VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET body=excluded.body,
    created_at=excluded.created_at,updated_at=excluded.updated_at,updated_by=excluded.updated_by,
    deleted_at=excluded.deleted_at,received_from_peer=excluded.received_from_peer,sync_seq=excluded.sync_seq""",
        (
            r.pk,
            r.payload["body"],
            r.created_at,
            r.updated_at,
            r.updated_by,
            r.deleted_at,
            r.received_from_peer,
            r.sync_seq,
        ),
    )


class HabitSyncAdapter(BaseSqliteSyncTableAdapter):
    table_name = "habit_facts"
    apply_order = 53

    def validate_row(self, row: SyncRow) -> None:
        raw = row.payload.get("body")
        if (
            row.table == self.table_name
            and len(row.payload) == 1
            and isinstance(raw, str)
            and len(raw) <= 16384
        ):
            try:
                body = json.loads(raw)
                if isinstance(body, dict) and _valid(
                    row.pk, cast(dict[str, Any], body), row.is_deleted
                ):
                    return
            except (ValueError, TypeError, KeyError, ZoneInfoNotFoundError, RecursionError):
                pass
        raise ValidationError("Invalid habit fact", code="INVALID_SYNC_ROW")

    def iter_changes(
        self,
        conn: sqlite3.Connection,
        *,
        since_seq: int,
        upper_seq: int,
        target_peer_id: InstanceId,
    ) -> Iterator[SyncRow]:
        cur = conn.execute(
            """SELECT * FROM habit_facts WHERE sync_seq>? AND sync_seq<=?
            AND (received_from_peer IS NULL OR received_from_peer!=?) ORDER BY sync_seq""",
            (since_seq, upper_seq, target_peer_id),
        )
        try:
            for r in cur:
                yield read_row(r)
        finally:
            cur.close()

    def iter_snapshot_rows(self, conn: sqlite3.Connection) -> Iterator[SyncRow]:
        cur = conn.execute("SELECT * FROM habit_facts ORDER BY id ASC")
        try:
            for r in cur:
                yield read_row(r)
        finally:
            cur.close()

    def extract_changes(
        self, conn: sqlite3.Connection, since_seq: int, target_peer_id: InstanceId
    ) -> tuple[SyncRow, ...]:
        return tuple(
            self.iter_changes(
                conn, since_seq=since_seq, upper_seq=2**63 - 1, target_peer_id=target_peer_id
            )
        )

    def apply_row(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        peer_instance_id: InstanceId,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        self.validate_row(row)
        merged, changed = merge_lww_row(fetch(conn, row.pk), row, peer_instance_id)
        if not changed:
            return TableApplyOutcome(mutated=0, generated_local_merges=0)
        upsert(conn, replace(merged, sync_seq=next_sync_seq()))
        return TableApplyOutcome(
            mutated=1,
            generated_local_merges=int(merged.received_from_peer is None),
            changed_keys_by_table={self.table_name: frozenset({row.pk})},
        )
