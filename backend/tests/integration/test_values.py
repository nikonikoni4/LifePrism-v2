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
