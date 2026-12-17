from __future__ import annotations

import json
import shutil
from collections.abc import Callable
from datetime import UTC, datetime, timedelta
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import pytest
from fastapi.testclient import TestClient
from hypothesis import given, settings
from hypothesis import strategies as st

from lifeprism.adapters.http.app import create_http_app
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.activity.application import Segment
from lifeprism.contexts.activity.domain import Window
from lifeprism.contexts.activity.domain.classification import Label
from lifeprism.infra.config import Settings
from lifeprism.infra.db import Database, default_migrations_dir
from lifeprism.shared import ConflictError, InstanceId, ValidationError, new_uuid7

EPOCH = datetime(2026, 1, 1, tzinfo=UTC)
BASE = "/api/v1/settings/classification"


class Clock:
    now = EPOCH + timedelta(days=1)

    def now_utc(self) -> datetime:
        return self.now


def insert(
    app: AppContainer,
    name: str = "code",
    title: str = "title",
    seconds: int = 15,
    key: str | None = None,
) -> str:
    key = key or new_uuid7()
    app.activity_repository.save(
        Segment(key, Window(name, title), EPOCH, EPOCH + timedelta(seconds=seconds))
    )
    return key


def enable(app: AppContainer, on: bool = True) -> None:
    config = app.classification.state().config
    config.enabled = on
    app.classification.configure(config)


def reply(prompt: str, *, classification: bool, permitted: Callable[[], bool]) -> str:
    assert classification
    assert permitted()
    if prompt.startswith("描述"):
        return "说明"
    if prompt.startswith("分析"):
        return "分析结果"
    data = json.loads(prompt.split("\n", 1)[1])
    return json.dumps({str(row["id"]): ["cat-work", None] for row in data["items"]})


def test_pipeline_keys_cache_replay_and_outbound_sync(tmp_path: Path) -> None:
    opts = Settings.for_testing(tmp_path)
    with (
        AppContainer.build(opts, clock=Clock()) as app,
        patch.object(app.models, "complete", side_effect=reply) as model,
    ):
        worker = app.classification
        insert(app, "Code.exe", "Sample")
        insert(app, "code", "Different")
        insert(app, "chrome", " Page 和另外 2 个标签页 - Chrome", 599)
        insert(app, "chrome", "PAGE", 600)
        insert(app, "msedge", "page", 10)
        insert(app, "firefox", "", 35)
        insert(app, "tiny", "ignore", 9)
        with app.db.read() as conn:
            raw = conn.execute("SELECT * FROM window_activity").fetchall()
        worker.process()
        assert worker.state().pending == 5
        model.assert_not_called()
        enable(app)
        worker.process()
        prompts = [call.args[0] for call in model.call_args_list]
        assert len(prompts) == 7
        assert sum(p.startswith("描述") for p in prompts) == 3
        assert sum(p.startswith("分析") for p in prompts) == 1
        assert any(p.startswith("长时") and "分析结果" in p for p in prompts)
        assert any(p.startswith("短时") and "msedge" in p for p in prompts)
        assert any(p.startswith("单用途") and "说明" in p for p in prompts)
        with app.db.read() as conn:
            assert conn.execute("SELECT * FROM window_activity").fetchall() == raw
            assert conn.execute("SELECT count(*) FROM activity_mappings").fetchone()[0] == 3
        worker.request_run(retry=True)
        worker.process()
        assert model.call_count == 7
        batch = app.sync_store.get_changes_since(0, InstanceId("peer"))
        assert len(batch.tables["activity_categories"]) == 8
        assert len(batch.tables["activity_labels"]) == 5
        assert "activity_mappings" not in batch.tables
        with pytest.raises(ValidationError):
            app.sync_store.apply_batch(batch)
    with (
        AppContainer.build(opts, clock=Clock()) as app,
        patch.object(app.models, "complete", side_effect=reply) as model,
    ):
        assert app.classification.state().config.enabled
        insert(app, "chrome", "page")
        insert(app, "code", "new")
        app.classification.process()
        model.assert_not_called()
        assert app.classification.state().classified == 7
        insert(app, "chrome", "another")
        app.classification.process()
        assert model.call_count == 1
        assert model.call_args.args[0].startswith("短时")


def test_upgrade_and_checkpoint_delay(tmp_path: Path) -> None:
    old = tmp_path / "v9"
    old.mkdir()
    for path in default_migrations_dir().glob("*.sql"):
        if int(path.name[:4]) <= 9:
            shutil.copyfile(path, old / path.name)
    opts = Settings.for_testing(tmp_path / "data")
    with Database(opts.paths.db_path, migrations_dir=old) as db, db.transaction() as conn:
        stamp = "2026-01-01T00:00:00.000000Z"
        conn.execute(
            """INSERT INTO window_activity
            (id,app,title,started_at,ended_at,created_at,updated_at,updated_by,sync_seq)
            VALUES (?,?,?,?,?,?,?,?,?)""",
            (
                new_uuid7(),
                "old.exe",
                "old",
                stamp,
                "2026-01-01T00:00:30.000000Z",
                stamp,
                stamp,
                db.instance_id,
                db.next_sync_seq(),
            ),
        )
    clock = Clock()
    with (
        AppContainer.build(opts, clock=clock) as app,
        patch.object(app.models, "complete", side_effect=reply) as model,
    ):
        enable(app)
        for _ in range(101):
            insert(app, "old")
        live = insert(app, "chrome", "new", 86400)
        app.classification.process()
        assert app.classification.state().classified == 102
        assert model.call_count == 2
        clock.now += timedelta(seconds=30)
        insert(app, "chrome", "new", 86430, live)
        app.classification.process()
        assert model.call_count == 2
        clock.now += timedelta(seconds=46)
        app.classification.process()
        assert app.classification.state().classified == 103
        assert model.call_count == 5


def test_revised_span_cannot_keep_a_stale_automatic_label(tmp_path: Path) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path), clock=Clock()) as app,
        patch.object(app.models, "complete", side_effect=reply),
    ):
        key = insert(app)
        enable(app)
        app.classification.process()
        assert app.classification.state().classified == 1
        seq = app.db.current_sync_seq()
        insert(app, "chrome", "", 60, key)
        app.classification.process()
        assert app.classification.state().classified == 0
        changes = app.sync_store.get_changes_since(seq, InstanceId("peer"))
        assert changes.tables["activity_labels"][0].is_deleted


def test_offline_provider_does_not_receive_the_entire_backlog(tmp_path: Path) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path), clock=Clock()) as app,
        patch.object(app.models, "complete", side_effect=TimeoutError) as model,
    ):
        for i in range(15):
            insert(app, f"app-{i}")
        enable(app)
        app.classification.process()
        assert 1 <= model.call_count <= 3
        assert app.classification.state().pending == 15


def test_retry_recovery_and_local_api(tmp_path: Path) -> None:
    clock = Clock()
    with (
        AppContainer.build(Settings.for_testing(tmp_path), clock=clock) as app,
        TestClient(
            create_http_app(app, allow_insecure_no_auth=True, allowed_hosts=("testserver",))
        ) as client,
    ):
        key = insert(app)
        worker = app.classification
        config = client.get(BASE).json()["config"]
        assert not config["enabled"]
        assert client.post(BASE + "/retry").status_code == 409
        assert client.put(BASE, json={**config, "long_seconds": 9}).status_code == 422
        assert client.put(BASE, json={**config, "enabled": True}).status_code == 200
        with patch.object(app.models, "complete", side_effect=TimeoutError) as model:
            worker.process()
            count = model.call_count
            worker.process()
            assert model.call_count == count
        clock.now += timedelta(minutes=5)
        with patch.object(app.models, "complete", return_value="invalid"):
            worker.process()
        clock.now += timedelta(minutes=10)
        with patch.object(
            app.models, "complete", return_value='{"0":["cat-work","subcat-study-other"]}'
        ):
            worker.process()
        assert worker.state().failed == 1
        assert worker.state().classified == 0
        assert client.post(BASE + "/retry").status_code == 200
        with patch.object(app.models, "complete", side_effect=reply):
            worker.process()
        assert worker.state().failed == 0
        assert worker.state().classified == 1
        url = BASE + "/labels/" + key
        assert (
            client.put(
                url, json={"category_id": "cat-work", "subcategory_id": "subcat-study-other"}
            ).status_code
            >= 400
        )
        assert (
            client.put(url, json={"category_id": "cat-study", "subcategory_id": None}).status_code
            == 200
        )


@pytest.mark.parametrize("event", ["manual", "disable", "update"])
def test_late_response_is_discarded(tmp_path: Path, event: str) -> None:
    with AppContainer.build(Settings.for_testing(tmp_path), clock=Clock()) as app:
        worker = app.classification
        key = insert(app)
        enable(app)

        def race(prompt: str, *, classification: bool, permitted: Callable[[], bool]) -> str:
            text = reply(prompt, classification=classification, permitted=permitted)
            if prompt.startswith("单用途"):
                with pytest.raises(ConflictError):
                    worker.request_run(retry=True)
                if event == "manual":
                    worker.repo.correct(key, Label("cat-study", None))
                elif event == "disable":
                    enable(app, False)
                    enable(app)
                    assert not permitted()
                else:
                    insert(app, seconds=80, key=key)
            return text

        with patch.object(app.models, "complete", side_effect=race):
            worker.process()
        with app.db.read() as conn:
            assert not conn.execute("SELECT * FROM activity_mappings").fetchall()
            row = conn.execute("SELECT source,category_id FROM activity_labels").fetchone()
            if event == "manual":
                assert tuple(row) == ("manual", "cat-study")
            else:
                assert row is None
                assert worker.state().pending == 1


@given(
    events=st.lists(
        st.sampled_from(["enable", "disable", "correct", "process", "retry", "fail"]),
        min_size=1,
        max_size=15,
    )
)
@settings(max_examples=25, deadline=None)
def test_task_state_machine(events: list[str]) -> None:
    with (
        TemporaryDirectory() as tmp,
        AppContainer.build(Settings.for_testing(Path(tmp)), clock=Clock()) as app,
    ):
        key = insert(app)
        worker = app.classification
        manual = False
        enabled = False
        assigned = False
        for event in events:
            if event in ("enable", "disable"):
                enabled = event == "enable"
                enable(app, enabled)
            elif event == "correct":
                manual = True
                worker.repo.correct(key, Label("cat-study", None))
            else:
                if event == "retry" and enabled:
                    worker.request_run(retry=True)
                with patch.object(
                    app.models, "complete", side_effect=TimeoutError if event == "fail" else reply
                ) as model:
                    worker.process()
                    if manual or not enabled or assigned:
                        model.assert_not_called()
                    if model.called and event != "fail":
                        assigned = True
            assert worker.state().classified == int(manual or assigned)
            if manual:
                with app.db.read() as conn:
                    assert (
                        conn.execute("SELECT source FROM activity_labels").fetchone()[0] == "manual"
                    )


ACTIVITY = "/api/v1/activity"
FILTER = {"search": "", "limit": 100, "offset": 0}
LOG_FILTER = {
    **FILTER,
    "order": "oldest",
    "category": None,
    "sub": None,
    "start": int(EPOCH.timestamp() * 1000),
    "end": int(EPOCH.timestamp() * 1000) + 86400000,
}


def test_activity_delete_keeps_mapping_and_syncs_only_selected_tombstones(tmp_path: Path) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path), clock=Clock()) as app,
        TestClient(
            create_http_app(app, allow_insecure_no_auth=True, allowed_hosts=("testserver",))
        ) as client,
    ):
        key = insert(app)
        other = insert(app)
        dest = {"category_id": "cat-work", "subcategory_id": "subcat-work-other"}
        assert client.put(
            ACTIVITY + "/labels", json={"ids": [key, other], "target": dest, "remember": True}
        ).is_success
        assert client.post(ACTIVITY + "/delete", json={"ids": [key, "invalid"]}).is_error
        assert client.post(ACTIVITY + "/logs", json=LOG_FILTER).json()["total"] == 2
        for _ in range(2):
            assert client.post(ACTIVITY + "/delete", json={"ids": [key]}).is_success
        insert(app, key=key, seconds=99)
        app.classification.process()
        page = client.post(ACTIVITY + "/logs", json=LOG_FILTER).json()
        assert page["total"] == 1
        assert page["items"][0]["id"] == other
        assert (
            client.post(ACTIVITY + "/mappings", json={**FILTER, "mode": "single"}).json()["total"]
            == 1
        )
        batch = app.sync_store.get_changes_since(0, InstanceId("peer"))
        for name in ("window_activity", "activity_labels"):
            assert {r.pk: r.is_deleted for r in batch.tables[name]} == {key: True, other: False}
        assert app.classification.state().classified == 1
        assert (
            client.post(
                ACTIVITY + "/logs",
                json={**LOG_FILTER, "start": int(EPOCH.timestamp() * 1000) + 15000},
            ).json()["total"]
            == 0
        )


def test_delete_during_model_call(tmp_path: Path) -> None:
    with AppContainer.build(Settings.for_testing(tmp_path), clock=Clock()) as app:
        key = insert(app)
        enable(app)
        repo = app.classification.repo
        batch = repo.take(app.classification.state().config)
        assert batch.items
        app.activity_repository.delete([key])
        assert repo.finish(batch, {key: Label("cat-work", None)}, 5) == 0
        assert app.classification.state().classified == 0
        assert app.classification.state().pending == 0
        assert app.classification.review.mappings("", "all", 10, 0)[1] == 0


def test_review_reassignment_and_mapping_edit(tmp_path: Path) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path), clock=Clock()) as app,
        TestClient(
            create_http_app(app, allow_insecure_no_auth=True, allowed_hosts=("testserver",))
        ) as client,
    ):
        key = insert(app, "Chrome.exe", "Example")
        assert len(client.get(ACTIVITY + "/categories").json()) == 8
        cat = {"id": None, "parent_id": None, "name": "测试", "color": "#123456", "enabled": True}
        cid = client.put(ACTIVITY + "/categories", json=cat).json()
        dest = {"category_id": cid, "subcategory_id": None}
        assert client.put(
            ACTIVITY + "/labels", json={"ids": [key], "target": dest, "remember": True}
        ).is_success
        assert client.put(
            ACTIVITY + "/categories", json={**cat, "id": cid, "enabled": False}
        ).is_success
        with app.db.read() as conn:
            assert cid not in app.classification.repo.automatic_tree(conn)
        assert client.post(
            ACTIVITY + "/categories/delete", json={"id": cid, "target": None}
        ).is_error
        target = {"category_id": "cat-study", "subcategory_id": None}
        assert client.post(
            ACTIVITY + "/categories/delete", json={"id": cid, "target": target}
        ).is_success
        assert (
            client.post(
                ACTIVITY + "/logs",
                json={**LOG_FILTER, "category": "cat-study", "search": "example"},
            ).json()["total"]
            == 1
        )
        row = client.post(ACTIVITY + "/mappings", json={**FILTER, "mode": "multi"}).json()["items"][
            0
        ]
        assert row["category_id"] == "cat-study"
        keys = [{"app": "chrome", "title": "example"}]
        assert client.put(
            ACTIVITY + "/mappings",
            json={"keys": keys, "target": {"category_id": "cat-work", "subcategory_id": None}},
        ).is_success
        assert client.post(ACTIVITY + "/mappings/delete", json={"keys": keys}).is_success
        assert app.classification.state().classified == 1


def test_mapping_corrected_while_model_in_flight_wins(tmp_path: Path) -> None:
    with AppContainer.build(Settings.for_testing(tmp_path), clock=Clock()) as app:
        first, second = insert(app), insert(app)
        enable(app)
        repo = app.classification.repo
        batch = repo.take(app.classification.state().config)
        repo.correct_many([first], Label("cat-study", None), multi=set())
        repo.finish(batch, {item.id: Label("cat-work", None) for item in batch.items}, 5)
        with app.db.read() as conn:
            assert dict(conn.execute("SELECT id,category_id FROM activity_labels")) == {
                first: "cat-study",
                second: "cat-study",
            }
        assert (
            app.classification.review.mappings("code", "single", 10, 0)[0][0].category_id
            == "cat-study"
        )
