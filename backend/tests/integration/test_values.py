from __future__ import annotations

from pathlib import Path
from typing import Any, cast

from fastapi.testclient import TestClient

from lifeprism.adapters.http.app import create_http_app
from lifeprism.bootstrap import AppContainer
from lifeprism.infra.config import Settings


def _make_client(container: AppContainer) -> Any:
    app = create_http_app(container, allow_insecure_no_auth=True)
    return cast(Any, TestClient(app, base_url="http://127.0.0.1:8000"))


def test_values_universe_lazy_presets_and_crud(tmp_path: Path) -> None:
    settings = Settings.for_testing(tmp_path / "data")
    with AppContainer.build(settings, enable_diary_mirror=False) as container:
        # Fresh DB must start at sync_seq 0 before lazy preset seeding
        assert container.sync_engine.hello().current_sync_seq == 0

        client = _make_client(container)

        # 1. Lazy preset seeding returns 6 values and 8 filaments
        res = client.get("/api/v1/values/universe")
        assert res.status_code == 200
        body = cast(dict[str, Any], res.json())
        values = cast(list[dict[str, Any]], body["values"])
        filaments = cast(list[dict[str, Any]], body["filaments"])
        assert len(values) == 6
        assert len(filaments) == 8
        assert values[0]["keyword"] == "自由"
        assert len(cast(list[Any], values[0]["scenarios"])) == 4

        # 2. Create, update, and delete a core value
        r_create = client.post(
            "/api/v1/values",
            json={
                "keyword": "好奇",
                "english": "Curiosity",
                "essence": "保持对世界的发问。",
                "accent": "#2B4C6F",
            },
        )
        assert r_create.status_code == 201
        created_val = cast(dict[str, Any], r_create.json())
        val_id = str(created_val["id"])
        assert created_val["keyword"] == "好奇"

        r_upd = client.patch(f"/api/v1/values/{val_id}", json={"essence": "持续探索未知。"})
        assert r_upd.status_code == 200
        assert cast(dict[str, Any], r_upd.json())["essence"] == "持续探索未知。"

        # 3. Scenario CRUD under created value
        r_sc = client.post(
            f"/api/v1/values/{val_id}/scenarios",
            json={
                "kind": "situation",
                "context": "遇到陌生领域时",
                "commitment": "先动手做一个最小实验。",
                "practice": "记录三点观察。",
            },
        )
        assert r_sc.status_code == 201
        sc_id = str(cast(dict[str, Any], r_sc.json())["id"])

        r_sc_upd = client.patch(
            f"/api/v1/values/scenarios/{sc_id}",
            json={"commitment": "先读懂基础概念再动手。"},
        )
        assert r_sc_upd.status_code == 200
        assert cast(dict[str, Any], r_sc_upd.json())["commitment"] == "先读懂基础概念再动手。"

        # 4. Filament create & delete
        other_val_id = str(values[0]["id"])
        r_fil = client.post(
            "/api/v1/values/filaments",
            json={"from_value_id": val_id, "to_value_id": other_val_id, "tension": 0.8},
        )
        assert r_fil.status_code == 201
        fil_id = str(cast(dict[str, Any], r_fil.json())["id"])
        assert client.delete(f"/api/v1/values/filaments/{fil_id}").status_code == 204

        assert client.delete(f"/api/v1/values/scenarios/{sc_id}").status_code == 204
        assert client.delete(f"/api/v1/values/{val_id}").status_code == 204


def test_values_presets_use_fixed_seed_timestamp_and_updates_are_hlc_monotonic(
    tmp_path: Path,
) -> None:
    from datetime import UTC, datetime, timedelta

    import pytest

    from lifeprism.contexts.values.domain import CoreValue, ValueFilament, ValueScenario
    from lifeprism.shared import InstanceId, UtcTimestamp, ValidationError, format_utc_us

    class _MutableClock:
        def __init__(self, initial: datetime) -> None:
            self.current = initial

        def now_utc(self) -> datetime:
            return self.current

    base_time = datetime(2026, 6, 1, 10, 0, 0, tzinfo=UTC)
    clock = _MutableClock(base_time)

    # 1. Domain entities must reject non-canonical UTC timestamps
    with pytest.raises(ValidationError):
        CoreValue(
            id="v1",
            roman="I",
            keyword="自由",
            english="Freedom",
            essence="x",
            accent="#2B4C6F",
            halo_rgb="43, 76, 111",
            world_x=0.0,
            world_y=0.0,
            world_z=1.0,
            mobile_x=0.0,
            mobile_y=0.0,
            sort_order=0,
            created_at=UtcTimestamp("2026-06-01T10:00:00+00:00"),
            updated_at=UtcTimestamp("2026-06-01T10:00:00.000000Z"),
            updated_by=InstanceId("win#a"),
        )
    with pytest.raises(ValidationError):
        ValueScenario(
            id="s1",
            value_id="v1",
            kind="situation",
            context="ctx",
            commitment="cmt",
            practice="",
            quadrant=0,
            sort_order=0,
            created_at=UtcTimestamp("2026-06-01T10:00:00.000000Z"),
            updated_at=UtcTimestamp("not-a-timestamp"),
            updated_by=InstanceId("win#a"),
        )
    with pytest.raises(ValidationError):
        ValueFilament(
            id="f1",
            from_value_id="v1",
            to_value_id="v2",
            tension=0.5,
            created_at=UtcTimestamp("2026-06-01T10:00:00.000000Z"),
            updated_at=UtcTimestamp("2026-06-01T10:00:00.000000Z"),
            updated_by=InstanceId("win#a"),
            deleted_at=UtcTimestamp("2026-06-01 10:00:00.000000Z"),
        )

    # 2. Presets seeded on independent devices must use deterministic seed timestamp/actor
    settings = Settings.for_testing(tmp_path / "data")
    with AppContainer.build(settings, clock=clock, enable_diary_mirror=False) as container:
        universe = container.values_service.get_universe()
        assert universe.values[0].value.updated_at == UtcTimestamp("2000-01-01T00:00:00.000000Z")
        assert universe.values[0].value.updated_by == InstanceId("seed#000000000000")
        assert universe.values[0].scenarios[0].updated_at == UtcTimestamp(
            "2000-01-01T00:00:00.000000Z"
        )
        assert universe.filaments[0].updated_at == UtcTimestamp("2000-01-01T00:00:00.000000Z")

        # 3. Updating or deleting after clock rollback / ahead-of-wall peer must advance HLC
        created = container.values_service.create_value(keyword="专注")
        sc = container.values_service.create_scenario(
            value_id=created.id, kind="situation", context="深度工作", commitment="关闭通知"
        )
        fil = container.values_service.create_filament(
            from_value_id=created.id, to_value_id=universe.values[0].value.id
        )

        # Roll local clock backwards by 5 minutes (simulating peer ahead or NTP step back)
        clock.current = base_time - timedelta(minutes=5)
        assert format_utc_us(clock.current) < created.updated_at

        upd_val = container.values_service.update_value(created.id, essence="更新说明")
        assert upd_val.updated_at > created.updated_at

        upd_sc = container.values_service.update_scenario(sc.id, practice="手机静音")
        assert upd_sc.updated_at > sc.updated_at

        container.values_service.delete_filament(fil.id)
        with container.db.read() as conn:
            fil_row = conn.execute(
                "SELECT updated_at, deleted_at FROM value_filaments WHERE id = ?", (fil.id,)
            ).fetchone()
        assert fil_row is not None
        assert str(fil_row["updated_at"]) > fil.updated_at
        assert str(fil_row["deleted_at"]) == str(fil_row["updated_at"])

        container.values_service.delete_scenario(sc.id)
        with container.db.read() as conn:
            sc_row = conn.execute(
                "SELECT updated_at, deleted_at FROM value_scenarios WHERE id = ?", (sc.id,)
            ).fetchone()
        assert sc_row is not None
        assert str(sc_row["updated_at"]) > upd_sc.updated_at

        container.values_service.delete_value(created.id)
        with container.db.read() as conn:
            val_row = conn.execute(
                "SELECT updated_at, deleted_at FROM core_values WHERE id = ?", (created.id,)
            ).fetchone()
        assert val_row is not None
        assert str(val_row["updated_at"]) > upd_val.updated_at


def test_delete_value_cascade_advances_hlc_past_ahead_of_wall_children(tmp_path: Path) -> None:
    from datetime import UTC, datetime, timedelta

    from lifeprism.shared import InstanceId, SyncRow, UtcTimestamp, format_utc_us

    class _FixedClock:
        def __init__(self, now: datetime) -> None:
            self._now = now

        def now_utc(self) -> datetime:
            return self._now

    base = datetime(2026, 6, 1, 10, 0, 0, tzinfo=UTC)
    ahead_ts = format_utc_us(base + timedelta(minutes=5))
    peer = InstanceId("ios#ahead000001")

    with AppContainer.build(
        Settings.for_testing(tmp_path / "data"), clock=_FixedClock(base), enable_diary_mirror=False
    ) as container:
        universe = container.values_service.get_universe()
        val = container.values_service.create_value(keyword="笃行")
        sc = container.values_service.create_scenario(
            value_id=val.id, kind="situation", context="晨起", commitment="先喝水"
        )
        fil = container.values_service.create_filament(
            from_value_id=val.id, to_value_id=universe.values[0].value.id
        )
        # Simulate iOS editing scenario and filament with a clock 5 minutes ahead of Windows.
        from lifeprism.contexts.sync.domain import SyncChangesBatch

        batch = SyncChangesBatch(
            from_instance_id=peer,
            max_seq=2,
            tables={
                "value_scenarios": (
                    SyncRow(
                        table="value_scenarios",
                        pk=sc.id,
                        payload={
                            "value_id": val.id,
                            "kind": "situation",
                            "context": "晨起",
                            "commitment": "先喝温水",
                            "practice": "",
                            "quadrant": 0,
                            "sort_order": 0,
                        },
                        created_at=sc.created_at,
                        updated_at=UtcTimestamp(ahead_ts),
                        updated_by=peer,
                    ),
                ),
                "value_filaments": (
                    SyncRow(
                        table="value_filaments",
                        pk=fil.id,
                        payload={
                            "from_value_id": val.id,
                            "to_value_id": universe.values[0].value.id,
                            "tension": 0.9,
                        },
                        created_at=fil.created_at,
                        updated_at=UtcTimestamp(ahead_ts),
                        updated_by=peer,
                    ),
                ),
            },
        )
        container.sync_store.apply_batch(batch)

        # Now delete the parent value on Windows (whose wall clock is 5 min behind child updated_at).
        container.values_service.delete_value(val.id)
        with container.db.read() as conn:
            sc_row = conn.execute(
                "SELECT updated_at, deleted_at FROM value_scenarios WHERE id = ?", (sc.id,)
            ).fetchone()
            fil_row = conn.execute(
                "SELECT updated_at, deleted_at FROM value_filaments WHERE id = ?", (fil.id,)
            ).fetchone()
        assert sc_row is not None
        assert fil_row is not None
        assert str(sc_row["deleted_at"]) > str(ahead_ts)
        assert str(sc_row["updated_at"]) == str(sc_row["deleted_at"])
        assert str(fil_row["deleted_at"]) > str(ahead_ts)
        assert str(fil_row["updated_at"]) == str(fil_row["deleted_at"])


def test_values_sync_adapters_wrap_invalid_identifier_as_validation_error() -> None:
    import pytest

    from lifeprism.contexts.values.infra.sync_adapter import (
        ValueFilamentSyncAdapter,
        ValueScenarioSyncAdapter,
    )
    from lifeprism.shared import InstanceId, SyncRow, UtcTimestamp, ValidationError

    ts = UtcTimestamp("2026-06-01T10:00:00.000000Z")
    actor = InstanceId("ios#0001")
    bad_scenario = SyncRow(
        table="value_scenarios",
        pk="sc-1",
        payload={
            "value_id": "",
            "kind": "situation",
            "context": "ctx",
            "commitment": "cmt",
            "practice": "",
            "quadrant": 0,
            "sort_order": 0,
        },
        created_at=ts,
        updated_at=ts,
        updated_by=actor,
    )
    with pytest.raises(ValidationError) as sc_exc:
        ValueScenarioSyncAdapter().validate_row(bad_scenario)
    assert sc_exc.value.code == "INVALID_SYNC_ROW"

    bad_filament = SyncRow(
        table="value_filaments",
        pk="fil-1",
        payload={
            "from_value_id": "  val-1  ",
            "to_value_id": "val-2",
            "tension": 0.5,
        },
        created_at=ts,
        updated_at=ts,
        updated_by=actor,
    )
    with pytest.raises(ValidationError) as fil_exc:
        ValueFilamentSyncAdapter().validate_row(bad_filament)
    assert fil_exc.value.code == "INVALID_SYNC_ROW"
