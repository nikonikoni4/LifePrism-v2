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


def test_invalid_json_reports_the_failing_stage(tmp_path: Path) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path), clock=Clock()) as app,
        patch.object(app.models, "complete", return_value="private-response"),
    ):
        insert(app)
        enable(app)
        app.classification.process()
        error = app.classification.state().error or ""
        assert "单用途" in error
        assert "JSON" in error
        assert "private-response" not in error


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


def test_mapping_sync_rewrites_matching_history_within_date_range(tmp_path: Path) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path), clock=Clock()) as app,
        TestClient(
            create_http_app(app, allow_insecure_no_auth=True, allowed_hosts=("testserver",))
        ) as client,
    ):

        def save(day: int, name: str = "Code.exe", title: str = "Docs") -> str:
            key = new_uuid7()
            start = EPOCH + timedelta(days=day)
            app.activity_repository.save(
                Segment(key, Window(name, title), start, start + timedelta(seconds=30))
            )
            return key

        first = save(1)
        middle = save(2)
        last = save(3)
        other = save(2, name="chrome", title="Page")
        dest = {"category_id": "cat-work", "subcategory_id": None}
        assert client.put(
            ACTIVITY + "/labels",
            json={"ids": [first], "target": dest, "remember": True},
        ).is_success
        with app.db.read() as conn:
            before = conn.execute(
                "SELECT updated_at,sync_seq FROM activity_labels WHERE id=?", (first,)
            ).fetchone()
        target = {"category_id": "cat-study", "subcategory_id": None}
        start_ms = int((EPOCH + timedelta(days=2)).timestamp() * 1000)
        end_ms = int((EPOCH + timedelta(days=3)).timestamp() * 1000)
        assert client.put(
            ACTIVITY + "/mappings",
            json={
                "keys": [{"app": "code", "title": ""}],
                "target": target,
                "sync": {"start": start_ms, "end": end_ms},
            },
        ).is_success
        with app.db.read() as conn:
            assert (
                conn.execute(
                    "SELECT updated_at,sync_seq FROM activity_labels WHERE id=?", (first,)
                ).fetchone()
                == before
            )
            rows = {
                row[0]: (row[1], row[2])
                for row in conn.execute(
                    "SELECT id,category_id,source FROM activity_labels WHERE deleted_at IS NULL"
                ).fetchall()
            }
            mapping = conn.execute(
                "SELECT category_id FROM activity_mappings WHERE app='code' AND title=''"
            ).fetchone()
        assert rows == {
            first: ("cat-work", "manual"),
            middle: ("cat-study", "manual"),
        }
        assert last not in rows
        assert other not in rows
        assert mapping[0] == "cat-study"


def test_mapping_sync_accepts_blank_range_as_all_history(tmp_path: Path) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path), clock=Clock()) as app,
        TestClient(
            create_http_app(app, allow_insecure_no_auth=True, allowed_hosts=("testserver",))
        ) as client,
    ):

        def save(day: int) -> str:
            key = new_uuid7()
            start = EPOCH + timedelta(days=day)
            app.activity_repository.save(
                Segment(key, Window("Code.exe", "Docs"), start, start + timedelta(seconds=30))
            )
            return key

        first, second = save(1), save(5)
        dest = {"category_id": "cat-work", "subcategory_id": None}
        assert client.put(
            ACTIVITY + "/labels", json={"ids": [first], "target": dest, "remember": True}
        ).is_success
        target = {"category_id": "cat-study", "subcategory_id": None}
        assert client.put(
            ACTIVITY + "/mappings",
            json={
                "keys": [{"app": "code", "title": ""}],
                "target": target,
                "sync": {"start": None, "end": None},
            },
        ).is_success
        with app.db.read() as conn:
            labels = dict(
                conn.execute(
                    "SELECT id,category_id FROM activity_labels WHERE deleted_at IS NULL"
                ).fetchall()
            )
        assert labels == {first: "cat-study", second: "cat-study"}


def test_mapping_sync_rejects_reversed_range(tmp_path: Path) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path), clock=Clock()) as app,
        TestClient(
            create_http_app(app, allow_insecure_no_auth=True, allowed_hosts=("testserver",))
        ) as client,
    ):
        key = insert(app)
        dest = {"category_id": "cat-study", "subcategory_id": None}
        assert client.put(
            ACTIVITY + "/labels", json={"ids": [key], "target": dest, "remember": True}
        ).is_success
        bad = client.put(
            ACTIVITY + "/mappings",
            json={
                "keys": [{"app": "code", "title": ""}],
                "target": {"category_id": "cat-work", "subcategory_id": None},
                "sync": {"start": 2000, "end": 1000},
            },
        )
        assert bad.is_error


def test_labels_sync_rewrites_multipurpose_history_by_app_and_title(tmp_path: Path) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path), clock=Clock()) as app,
        TestClient(
            create_http_app(app, allow_insecure_no_auth=True, allowed_hosts=("testserver",))
        ) as client,
    ):
        config = app.classification.state().config
        config.multipurpose = ["chrome"]
        app.classification.configure(config)

        def save(
            day: int, name: str = "chrome", title: str = "Docs", hour: int = 8, minute: int = 0
        ) -> str:
            key = new_uuid7()
            start = EPOCH + timedelta(days=day, hours=hour, minutes=minute)
            app.activity_repository.save(
                Segment(key, Window(name, title), start, start + timedelta(seconds=30))
            )
            return key

        edited = save(1, hour=9)
        same_key = save(2, hour=9)
        tab_suffix = save(2, title="DOCS 和另外 2 个标签页", minute=30)
        other_title = save(2, title="Mail", minute=1)
        outside = save(4)
        other_app = save(2, name="Code.exe", minute=1)
        dest = {"category_id": "cat-work", "subcategory_id": None}
        start_ms = int((EPOCH + timedelta(days=2)).timestamp() * 1000)
        end_ms = int((EPOCH + timedelta(days=3)).timestamp() * 1000)
        assert client.put(
            ACTIVITY + "/labels",
            json={
                "ids": [edited],
                "target": dest,
                "remember": True,
                "sync": {"start": start_ms, "end": end_ms},
            },
        ).is_success
        with app.db.read() as conn:
            labels = dict(
                conn.execute(
                    "SELECT id,category_id FROM activity_labels WHERE deleted_at IS NULL"
                ).fetchall()
            )
            mapped = conn.execute(
                "SELECT category_id FROM activity_mappings WHERE app='chrome' AND title='docs'"
            ).fetchone()
        assert labels == {
            edited: "cat-work",
            same_key: "cat-work",
            tab_suffix: "cat-work",
        }
        assert other_title not in labels
        assert outside not in labels
        assert other_app not in labels
        assert mapped[0] == "cat-work"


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


def test_migration_0018_removes_sync_fks_and_allows_out_of_order_sync_rows(
    tmp_path: Path,
) -> None:
    v17 = tmp_path / "v17"
    v17.mkdir()
    for path in default_migrations_dir().glob("*.sql"):
        if int(path.name[:4]) <= 17:
            shutil.copyfile(path, v17 / path.name)
    opts = Settings.for_testing(tmp_path / "data")
    with Database(opts.paths.db_path, migrations_dir=v17) as db, db.transaction() as conn:
        stamp = "2026-01-01T00:00:00.000000Z"
        end_stamp = "2026-01-01T00:00:30.000000Z"
        conn.execute(
            """INSERT INTO window_activity
            (id,app,title,started_at,ended_at,created_at,updated_at,updated_by,sync_seq)
            VALUES (?,?,?,?,?,?,?,?,?)""",
            ("act-1", "code.exe", "main", stamp, end_stamp, stamp, stamp, db.instance_id, 1),
        )
        conn.execute(
            """INSERT INTO activity_categories
            (id,parent_id,name,color,enabled,created_at,updated_at,updated_by,sync_seq)
            VALUES (?,?,?,?,?,?,?,?,?)""",
            ("cat-work", None, "工作", "#5B8FF9", 1, stamp, stamp, db.instance_id, 2),
        )
        conn.execute(
            """INSERT INTO activity_categories
            (id,parent_id,name,color,enabled,created_at,updated_at,updated_by,sync_seq)
            VALUES (?,?,?,?,?,?,?,?,?)""",
            ("subcat-work-1", "cat-work", "开发", "#5B8FF9", 0, stamp, stamp, db.instance_id, 3),
        )
        conn.execute(
            """INSERT INTO activity_labels
            (id,category_id,subcategory_id,source,created_at,updated_at,updated_by,sync_seq)
            VALUES (?,?,?,?,?,?,?,?)""",
            ("act-1", "cat-work", "subcat-work-1", "manual", stamp, stamp, db.instance_id, 4),
        )
        conn.execute(
            """INSERT INTO activity_mappings(app,title,category_id,subcategory_id)
            VALUES (?,?,?,?)""",
            ("code", "", "cat-work", "subcat-work-1"),
        )

    # Upgrade to latest migrations with PRAGMA foreign_keys = ON and verify data + FK removal.
    with Database(opts.paths.db_path) as db:
        with db.read() as conn:
            assert conn.execute("PRAGMA foreign_key_list('activity_categories')").fetchall() == []
            assert conn.execute("PRAGMA foreign_key_list('activity_labels')").fetchall() == []
            cats = {
                r["id"]: (r["parent_id"], r["name"], r["enabled"])
                for r in conn.execute("SELECT id,parent_id,name,enabled FROM activity_categories")
            }
            assert cats == {
                "cat-work": (None, "工作", 1),
                "subcat-work-1": ("cat-work", "开发", 0),
            }
            lbl = conn.execute(
                "SELECT id,category_id,subcategory_id,source FROM activity_labels"
            ).fetchone()
            assert tuple(lbl) == ("act-1", "cat-work", "subcat-work-1", "manual")
            mapping = conn.execute(
                "SELECT app,title,category_id,subcategory_id FROM activity_mappings"
            ).fetchone()
            assert tuple(mapping) == ("code", "", "cat-work", "subcat-work-1")

        # Out-of-order child/label inserts (simulating Sync v2 pagination) must succeed with FK ON.
        with db.transaction() as conn:
            stamp = "2026-01-02T00:00:00.000000Z"
            conn.execute(
                """INSERT INTO activity_categories
                (id,parent_id,name,color,enabled,created_at,updated_at,updated_by,sync_seq)
                VALUES (?,?,?,?,?,?,?,?,?)""",
                ("subcat-late", "cat-late", "子项", "#123456", 1, stamp, stamp, "win#1", 10),
            )
            conn.execute(
                """INSERT INTO activity_labels
                (id,category_id,subcategory_id,source,created_at,updated_at,updated_by,sync_seq)
                VALUES (?,?,?,?,?,?,?,?)""",
                ("act-late", "cat-late", "subcat-late", "model", stamp, stamp, "win#1", 11),
            )


def test_window_activity_cascade_label_tombstone_updates_actor_and_clears_peer(
    tmp_path: Path,
) -> None:
    with AppContainer.build(Settings.for_testing(tmp_path), clock=Clock()) as app:
        key = insert(app)
        app.classification.repo.correct(key, Label("cat-work", None))
        with app.db.transaction() as conn:
            conn.execute(
                "UPDATE activity_labels SET updated_by=?, received_from_peer=? WHERE id=?",
                ("other#0001", "other#0001", key),
            )
        app.activity_repository.delete([key])
        with app.db.read() as conn:
            row = conn.execute(
                "SELECT updated_by, received_from_peer, deleted_at FROM activity_labels WHERE id=?",
                (key,),
            ).fetchone()
        assert row is not None
        assert row["deleted_at"] is not None
        assert row["updated_by"] == str(app.instance_id)
        assert row["received_from_peer"] is None
