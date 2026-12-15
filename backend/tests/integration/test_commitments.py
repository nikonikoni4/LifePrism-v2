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


def test_commitments_lifecycle_crud(tmp_path: Path) -> None:
    settings = Settings.for_testing(tmp_path / "data")
    with AppContainer.build(settings, enable_diary_mirror=False) as container:
        client = _make_client(container)

        r_empty = client.get("/api/v1/commitments")
        assert r_empty.status_code == 200
        assert r_empty.json() == {"items": [], "total": 0}

        r_create = client.post(
            "/api/v1/commitments",
            json={"content": "每天晚上十一点前放下手机。", "value_label": "健康"},
        )
        assert r_create.status_code == 201
        item = cast(dict[str, Any], r_create.json())
        cid = str(item["id"])
        assert item["status"] == "active"
        assert item["value_label"] == "健康"

        # Complete -> Archive -> Filter -> Delete
        r_done = client.patch(f"/api/v1/commitments/{cid}", json={"status": "completed"})
        assert r_done.status_code == 200
        assert cast(dict[str, Any], r_done.json())["status"] == "completed"

        r_arch = client.patch(
            f"/api/v1/commitments/{cid}",
            json={"status": "archived", "status_note": "阶段调整"},
        )
        assert r_arch.status_code == 200
        arch_body = cast(dict[str, Any], r_arch.json())
        assert arch_body["status"] == "archived"
        assert arch_body["status_note"] == "阶段调整"

        r_filter = client.get("/api/v1/commitments?status=archived")
        assert r_filter.status_code == 200
        assert cast(dict[str, Any], r_filter.json())["total"] == 1

        assert client.delete(f"/api/v1/commitments/{cid}").status_code == 204
        r_after = client.get("/api/v1/commitments")
        assert r_after.status_code == 200
        assert cast(dict[str, Any], r_after.json())["total"] == 0
