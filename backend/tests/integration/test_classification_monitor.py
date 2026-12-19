from __future__ import annotations

import json
from collections.abc import Callable
from datetime import timedelta
from pathlib import Path
from unittest.mock import patch

import httpx
import pytest
from fastapi.testclient import TestClient

from lifeprism.adapters.http.app import create_http_app
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.activity.domain.classification import Label
from lifeprism.infra.config import Settings
from lifeprism.shared import InstanceId, ValidationError
from tests.integration.test_activity_classification import BASE, Clock, enable, insert, reply
from tests.integration.test_settings import MemoryVault, config


def test_monitor_tracks_atomic_results_privately_across_manual_edits(tmp_path: Path) -> None:
    clock = Clock()
    with (
        AppContainer.build(Settings.for_testing(tmp_path), clock=clock) as app,
        TestClient(
            create_http_app(app, allow_insecure_no_auth=True, allowed_hosts=("testserver",))
        ) as client,
    ):
        worker = app.classification
        enable(app)
        first = insert(app, "code", "secret-tab")
        insert(app, "code", "other")
        insert(app, "tiny", seconds=3)
        insert(app, "chrome", "secret-page")
        worker.request_run(retry=True)

        def mixed(prompt: str, *, classification: bool, permitted: Callable[[], bool]) -> str:
            if prompt.startswith("短时"):
                return "private-output"
            return reply(prompt, classification=classification, permitted=permitted)

        with patch.object(app.models, "complete", side_effect=mixed):
            worker.process()
            worker.process()
        key = worker.state().last_run
        assert key
        assert not (tmp_path / "diagnostics").exists()
        query = {
            "start": 0,
            "end": int((clock.now + timedelta(hours=1)).timestamp() * 1000),
            "status": "partial",
            "trigger": "manual",
            "limit": 10,
            "offset": 0,
        }
        page = client.post(BASE + "/monitor", json=query).json()
        assert page["count"] == 1
        assert page["runs"][0]["groups"] == 2
        assert page["classified"] == 2
        assert page["failed"] == 1
        assert page["total"] == 4
        assert (
            client.post(BASE + "/monitor", json={**query, "trigger": "auto"}).json()["count"] == 0
        )
        worker.repo.correct(first, Label("cat-study", None))
        detail = client.post(BASE + "/detail", json={"id": key}).json()
        assert next(it for it in detail["items"] if it["activity_id"] == first)["label"] == "工作"
        issue = next(it for it in detail["items"] if it["outcome"] == "failed")
        assert issue["error"] == "INVALID_JSON"
        assert issue["retry_at"]
        assert issue["attempts"] == 1
        assert worker.state().retrying == 1
        assert "private-output" not in str(detail)
        with app.db.read() as conn:
            records = [
                tuple(row)
                for sql in (
                    "SELECT * FROM classification_runs",
                    "SELECT * FROM classification_run_items",
                    "SELECT * FROM classification_model_calls",
                )
                for row in conn.execute(sql)
            ]
        assert "secret-" not in str(records)
        assert "private-output" not in str(records)
        assert not any(
            k.startswith("classification_")
            for k in app.sync_store.get_changes_since(0, InstanceId("peer")).tables
        )
        app.activity_repository.delete([first])
        assert "secret-tab" not in client.post(BASE + "/detail", json={"id": key}).text
        insert(app, "code")
        worker.process()
        cached = worker.monitor.detail(worker.state().last_run or "")
        assert cached.run.cached == 1
        assert cached.run.requests == 0
        assert not cached.calls


def test_provider_status_usage_trace_and_expiry(tmp_path: Path) -> None:
    clock = Clock()
    with (
        AppContainer.build(Settings.for_testing(tmp_path), clock=clock) as app,
        TestClient(
            create_http_app(app, allow_insecure_no_auth=True, allowed_hosts=("testserver",))
        ) as client,
    ):
        app.models.vault = MemoryVault()
        assert client.put(
            "/api/v1/settings/models", json=config(app.instance_id, "https://example.org/v1")
        ).is_success
        worker = app.classification
        enable(app)
        insert(app, "code", "trace-title")
        assert client.put(BASE + "/trace", json={"enabled": True}).is_success
        req = httpx.Request("POST", "https://example.org")

        def ok(content: str) -> httpx.Response:
            return httpx.Response(
                200,
                request=req,
                json={
                    "choices": [{"message": {"content": content}}],
                    "usage": {"prompt_tokens": 42, "completion_tokens": 8},
                },
            )

        with patch(
            "httpx.Client.post",
            side_effect=[
                httpx.Response(429, request=req),
                ok("desc"),
                ok('{"0":["cat-work",null]}'),
            ],
        ):
            worker.process()
        key = worker.state().last_run or ""
        detail = worker.monitor.detail(key)
        assert detail.run.requests == 3
        assert detail.run.trace
        assert detail.run.classified == 1
        stats = detail.calls[0].metrics
        assert stats.attempts == 2
        assert stats.errors == ["RATE_LIMIT"]
        assert stats.status == 200
        assert stats.model == "model-two"
        assert stats.input_tokens == 42
        assert stats.output_tokens == 8
        trace = next((tmp_path / "diagnostics").rglob("*.jsonl"))
        raw = trace.read_text(encoding="utf-8")
        assert "only-in-memory" not in raw
        assert "trace-title" in raw
        assert json.loads(raw.splitlines()[0])["response"] == "desc"
        worker.set_trace(False)
        insert(app, "new")
        with patch(
            "httpx.Client.post", return_value=httpx.Response(401, request=req, text="secret-body")
        ):
            worker.process()
        failed = worker.monitor.detail(worker.state().last_run or "")
        assert failed.calls[0].metrics.status == 401
        assert failed.items[0].error == "AUTH"
        assert "secret-body" not in str(failed)
        assert not failed.run.trace
        clock.now += timedelta(days=8)
        worker.monitor.cleanup()
        assert not trace.exists()
        assert not worker.monitor.detail(key).run.trace
        clock.now += timedelta(days=23)
        worker.monitor.cleanup()
        with pytest.raises(ValidationError):
            worker.monitor.detail(key)
        with app.db.read() as conn:
            assert not conn.execute("SELECT * FROM classification_run_items").fetchall()
            assert not conn.execute("SELECT * FROM classification_model_calls").fetchall()


def test_diagnostics_failure_does_not_cancel_assignment(tmp_path: Path) -> None:
    with AppContainer.build(Settings.for_testing(tmp_path), clock=Clock()) as app:
        worker = app.classification
        enable(app)
        insert(app)
        with (
            patch.object(worker.monitor, "save", side_effect=OSError("secret")),
            patch.object(app.models, "complete", side_effect=reply),
        ):
            worker.process()
        assert worker.state().classified == 1
        assert worker.state().monitor_error
        assert "secret" not in str(worker.state())


def test_skipped_transport_does_not_exhaust_unattempted_records(tmp_path: Path) -> None:
    with AppContainer.build(Settings.for_testing(tmp_path), clock=Clock()) as app:
        worker = app.classification
        enable(app)
        for i in range(20):
            insert(app, f"new-{i}")
        with patch.object(app.models, "complete", side_effect=TimeoutError):
            worker.process()
        detail = worker.monitor.detail(worker.state().last_run or "")
        assert detail.run.failed <= 3
        assert detail.run.skipped >= 17
        assert worker.state().retrying == detail.run.failed
        assert detail.run.failed + detail.run.skipped == 20
