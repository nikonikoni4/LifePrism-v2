import json
import shutil
from datetime import UTC, datetime
from pathlib import Path
from uuid import uuid4

import pytest

from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.habits.application import HabitService
from lifeprism.contexts.habits.infra import HabitRepository, HabitSyncAdapter
from lifeprism.contexts.sync.domain import SyncChangesBatch
from lifeprism.infra.config import Settings
from lifeprism.infra.db.database import Database
from lifeprism.shared import InstanceId, SyncRow, ValidationError, format_utc_us


class Clock:
    def now_utc(self) -> datetime:
        return datetime(2026, 12, 21, 4, tzinfo=UTC)


def test_old_database_migrates_once_above_cursor(tmp_path: Path) -> None:
    old = tmp_path / "old"
    old.mkdir()
    for path in (Path(__file__).parents[2] / "src/lifeprism/infra/db/migrations").glob("*.sql"):
        if int(path.name[:4]) <= 22:
            shutil.copy2(path, old / path.name)
    dbfile = tmp_path / "tmp.sqlite"
    key, chain, gone = [str(uuid4()) for _ in range(3)]
    stamp = format_utc_us(Clock().now_utc())
    with Database(dbfile, clock=Clock(), migrations_dir=old) as legacy, legacy.transaction() as c:
        original = legacy.instance_id
        seq = legacy.next_sync_seq()
        c.execute(
            "INSERT INTO habit_receipts VALUES(1,?,?,?,?)",
            (str(uuid4()), "digest", "Asia/Shanghai", stamp),
        )
        c.execute(
            "INSERT INTO habits VALUES(?,?,1)",
            (key, json.dumps(dict(name="读书", minimum="", icon="阅读", cue="", motivation=""))),
        )
        c.execute(
            "INSERT INTO habit_plans VALUES(?,'2026-12-19',0,'[1,2,3,4,5,6,7]','daily','create')",
            (key,),
        )
        c.execute("INSERT INTO habit_days VALUES(?,'2026-12-20',1),(?,'2026-12-21',0)", (key, key))
        c.execute("INSERT INTO habit_retirements VALUES(?,1)", (gone,))
        c.execute(
            "INSERT INTO habit_chains VALUES(?,'早晨','起床','',?,1)", (chain, json.dumps([key]))
        )
    for _ in range(2):
        with Database(dbfile, clock=Clock()) as db:
            snap = HabitService(HabitRepository(db), Clock()).read("UTC")
            assert db.instance_id == original
            assert snap.zone == "Asia/Shanghai"
            assert snap.cards[0].profile.name == "读书"
            assert not snap.cards[0].done
            assert snap.cards[0].challenge.count == 1
            assert snap.chains[0].steps == [key]
            with db.read() as conn:
                rows = HabitSyncAdapter().extract_changes(conn, seq, InstanceId("ios#test"))
                assert len(rows) == len({r.sync_seq for r in rows}) == 7
                assert rows[-1].sync_seq == db.current_sync_seq()
                assert any(r.pk == "profile:" + gone and r.is_deleted for r in rows)
                for r in rows:
                    HabitSyncAdapter().validate_row(r)


def test_habit_sync_order_replay_and_day_isolation(tmp_path: Path) -> None:
    key = str(uuid4())
    peer = InstanceId("ios#test")
    created = format_utc_us(Clock().now_utc())
    with AppContainer.build(
        Settings.for_testing(tmp_path / "tmp", device_prefix="win"),
        clock=Clock(),
        enable_diary_mirror=False,
    ) as app:

        def apply(pk: str, body: str, sec: int, delete: bool = False) -> int:
            updated = format_utc_us(Clock().now_utc().replace(second=sec))
            row = SyncRow(
                table="habit_facts",
                pk=pk,
                payload={"body": body},
                created_at=created,
                updated_at=updated,
                updated_by=peer,
                deleted_at=updated if delete else None,
            )
            return app.sync_engine.handle_push(
                SyncChangesBatch(from_instance_id=peer, max_seq=sec, tables={"habit_facts": (row,)})
            ).mutated

        day = f"day:{key}:2026-12-21"
        assert apply(day, '{"done":0}', 3) == 1
        assert apply(day, '{"done":1}', 2) == 0
        assert apply(day, '{"done":0}', 3) == 0
        apply(f"day:{key}:2026-12-20", '{"done":1}', 1)
        assert not app.habit_service.read("UTC").cards
        apply(
            f"plan:{key}:2026-12-19",
            '{"level":0,"days":[1,2,3,4,5,6,7],"reason":"create","frequency":"daily"}',
            1,
        )
        profile = '{"name":"手机习惯","icon":"成长","minimum":"","cue":"","motivation":""}'
        apply(f"profile:{key}", profile, 1)
        card = app.habit_service.read("UTC").cards[0]
        assert app.sync_revisions.snapshot().get("habits", 0) > 0
        assert not card.done
        assert card.lifetime == 1
        with pytest.raises(ValidationError):
            apply(day, '{"done":2}', 4)
        assert not app.sync_store.get_changes_since(0, peer).tables.get("habit_facts")
        assert apply(f"profile:{key}", "{}", 5, True) == 1
        assert apply(f"profile:{key}", profile, 5) == 0
        assert not app.habit_service.read("UTC").cards
