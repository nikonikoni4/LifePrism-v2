from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest
from fastapi.testclient import TestClient

from lifeprism.adapters.http.app import create_http_app
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.custom_records.infra.sqlite import RecordsSyncAdapter
from lifeprism.infra.config import Settings
from lifeprism.shared import InstanceId, UtcTimestamp, ValidationError

ROOT = "/api/v1/custom-records"


def baseline(instance: str, seq: int = 0) -> dict[str, Any]:
    return dict(
        expected_instance_id=instance,
        expected_state="active" if seq else "absent",
        expected_sync_seq=seq,
    )


def entry(instance: str, seq: int = 0, **values: object) -> dict[str, Any]:
    return dict(
        **baseline(instance, seq),
        data=dict(
            type_id="quick-note",
            occurred_at="2026-12-15T01:00:00.000000Z",
            content_md="",
            value_snapshot="live",
            fields=values,
        ),
        remove=[],
        transcripts={},
    )


def test_records_schema_history_and_stale_write(tmp_path: Path) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path)) as app,
        TestClient(
            create_http_app(app, allow_insecure_no_auth=True), base_url="http://127.0.0.1"
        ) as client,
    ):
        c: Any = client
        instance = app.db.instance_id
        types = ROOT + "/types"
        url = ROOT + "/entries/first"
        starter = c.get(types).json()[0]
        assert starter["name"] == "随手记"
        assert c.put(url, json=entry(instance)).status_code == 400
        key = types + "/quick-note"
        data = {k: v for k, v in starter.items() if k not in ("id", "sync_seq", "source_kind")}
        field: dict[str, Any] = dict(
            field_key="pages",
            display_name="页数",
            kind="integer",
            active=True,
            highlight=True,
            unit="页",
        )
        data["fields"] = [field]
        body: dict[str, Any] = dict(**baseline(instance, starter["sync_seq"]), data=data)
        saved = c.put(key, json=body)
        assert saved.status_code == 200, saved.text
        assert c.put(key, json=body).status_code == 409
        for invalid in [0.5, "3"]:
            assert c.put(url, json=entry(instance, pages=invalid)).status_code == 400
        for invalid in [True, None]:
            assert c.put(url, json=entry(instance, pages=invalid)).status_code == 422
        created = c.put(url, json=entry(instance, pages=0))
        assert created.status_code == 200, created.text
        assert c.put(url, json=entry(instance, pages=1)).status_code == 409
        body.update(baseline(instance, saved.json()["sync_seq"]))
        field["kind"] = "float"
        assert c.put(key, json=body).status_code == 400
        field.update(kind="integer", active=False, highlight=False, display_name="旧页数")
        disabled = c.put(key, json=body)
        assert disabled.status_code == 200, disabled.text
        seq = created.json()["sync_seq"]
        assert c.put(url, json=entry(instance, seq, pages=4)).status_code == 400
        update = entry(instance, seq, pages=0)
        update["data"]["content_md"] = "**读完**"
        final = c.put(url, json=update)
        assert final.status_code == 200
        assert c.get(ROOT + "/entries").json()[0]["fields"] == {"pages": 0}
        params = baseline(instance, disabled.json()["sync_seq"])
        assert c.delete(key, params=params).status_code == 400
        assert c.delete(url, params=baseline(instance, final.json()["sync_seq"])).status_code == 200
        assert c.delete(key, params=params).status_code == 200
        assert c.get(types).json() == []
        assert c.get(ROOT + "/entries").json() == []


def test_audio_only_transcript_and_atomic_cleanup(tmp_path: Path) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path)) as app,
        TestClient(
            create_http_app(app, allow_insecure_no_auth=True), base_url="http://127.0.0.1"
        ) as client,
    ):
        c: Any = client
        c.get(ROOT + "/types")
        instance = app.db.instance_id
        media = app.media_service
        audio = media.attach_bytes(
            owner_type="custom_record",
            owner_id="memo",
            data=b"test",
            media_kind="audio",
            ext="m4a",
            mime_type="audio/mp4",
        )
        body = entry(instance)
        body["transcripts"] = {audio.id: "wind"}
        body["media_order"] = [audio.id]
        url = ROOT + "/entries/memo"
        res = c.put(url, json=body)
        assert res.status_code == 200, res.text
        assert media.list_for_owner("custom_record", "memo")[0].transcript_text == "wind"
        seq = res.json()["sync_seq"]
        update = entry(instance, seq)
        update["media_order"] = ["foreign"]
        assert c.put(url, json=update).status_code == 400
        update["media_order"] = []
        update["remove"] = [audio.id]
        assert c.put(url, json=update).status_code == 400
        assert len(media.list_for_owner("custom_record", "memo")) == 1
        assert c.delete(url, params=baseline(instance, seq)).status_code == 200
        assert media.list_for_owner("custom_record", "memo") == []


def test_entries_can_be_loaded_by_canonical_time_window(tmp_path: Path) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path)) as app,
        TestClient(
            create_http_app(app, allow_insecure_no_auth=True), base_url="http://127.0.0.1"
        ) as client,
    ):
        c: Any = client
        c.get(ROOT + "/types")
        instance = app.db.instance_id
        first = entry(instance)
        first["data"]["occurred_at"] = "2026-12-01T01:00:00.000000Z"
        first["data"]["content_md"] = "first"
        second = entry(instance)
        second["data"]["occurred_at"] = "2026-12-10T01:00:00.000000Z"
        second["data"]["content_md"] = "second"
        first_saved = c.put(ROOT + "/entries/first-window", json=first)
        assert first_saved.status_code == 200, first_saved.text
        second_saved = c.put(ROOT + "/entries/second-window", json=second)
        assert second_saved.status_code == 200, second_saved.text

        result = c.get(
            ROOT + "/entries",
            params={
                "start_time": "2026-12-05T00:00:00.000000Z",
                "end_time": "2026-12-11T00:00:00.000000Z",
            },
        )
        assert result.status_code == 200, result.text
        assert [item["id"] for item in result.json()] == ["second-window"]
        invalid = c.get(
            ROOT + "/entries",
            params={
                "start_time": "2026-12-11T00:00:00.000000Z",
                "end_time": "2026-12-05T00:00:00.000000Z",
            },
        )
        assert invalid.status_code == 400


def test_schema_authority_and_lww_echo_suppression(tmp_path: Path) -> None:
    peer = InstanceId("ios#0123456789ab")
    with AppContainer.build(Settings.for_testing(tmp_path)) as app:
        starter = app.records_service.types()[0]
        types = RecordsSyncAdapter("custom_record_types")
        entries = RecordsSyncAdapter("custom_records")
        with app.db.transaction() as conn:
            assert list(
                types.iter_changes(
                    conn, since_seq=0, upper_seq=starter.sync_seq, target_peer_id=peer
                )
            ) == [starter]
            forged = replace(
                starter,
                updated_by=peer,
                updated_at=UtcTimestamp("2099-01-01T00:00:00.000000Z"),
                payload=dict(starter.payload, name="changed"),
            )
            with pytest.raises(ValidationError):
                types.apply_row(
                    conn, forged, peer_instance_id=peer, next_sync_seq=app.db.next_sync_seq
                )
            remote = replace(
                starter,
                table="custom_records",
                pk="synced",
                updated_by=peer,
                payload=dict(
                    type_id=starter.pk,
                    source_kind="manual",
                    occurred_at=starter.created_at,
                    content_md="hello",
                    value_snapshot="",
                    fields_json="{}",
                ),
            )
            for count in (1, 0):
                outcome = entries.apply_row(
                    conn, remote, peer_instance_id=peer, next_sync_seq=app.db.next_sync_seq
                )
                assert outcome.mutated == count
            assert not entries.extract_changes(conn, 0, peer)
            assert len(entries.extract_changes(conn, 0, InstanceId("other"))) == 1
        assert app.records_service.entries(10, 0)[0].payload["content_md"] == "hello"


def test_custom_records_normalizes_offset_and_millisecond_occurred_at(tmp_path: Path) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path)) as app,
        TestClient(
            create_http_app(app, allow_insecure_no_auth=True), base_url="http://127.0.0.1"
        ) as client,
    ):
        c: Any = client
        c.get(ROOT + "/types")
        instance = app.db.instance_id

        # 1. Local offset (+08:00) normalizes to canonical UTC microseconds
        body_offset = entry(instance)
        body_offset["data"]["content_md"] = "时区偏移测试"
        body_offset["data"]["occurred_at"] = "2026-04-01T10:00:00+08:00"
        res_offset = c.put(ROOT + "/entries/offset-entry", json=body_offset)
        assert res_offset.status_code == 200, res_offset.text
        assert res_offset.json()["occurred_at"] == "2026-04-01T02:00:00.000000Z"

        # 2. JS standard 3-digit millisecond UTC ISO normalizes to 6-digit microseconds
        body_ms = entry(instance)
        body_ms["data"]["content_md"] = "毫秒精度测试"
        body_ms["data"]["occurred_at"] = "2026-04-01T02:00:00.123Z"
        res_ms = c.put(ROOT + "/entries/ms-entry", json=body_ms)
        assert res_ms.status_code == 200, res_ms.text
        assert res_ms.json()["occurred_at"] == "2026-04-01T02:00:00.123000Z"

        # 3. Naive timestamp without timezone offset must be rejected
        body_naive = entry(instance)
        body_naive["data"]["content_md"] = "无时区测试"
        body_naive["data"]["occurred_at"] = "2026-04-01T10:00:00"
        res_naive = c.put(ROOT + "/entries/naive-entry", json=body_naive)
        assert res_naive.status_code in (400, 422)


def test_offline_entry_for_soft_deleted_type_syncs_without_deadlock_and_stays_readonly(
    tmp_path: Path,
) -> None:
    from lifeprism.shared import ExpectedVersion, NotFoundError, SyncRow

    peer = InstanceId("ios#0123456789ab")
    with AppContainer.build(Settings.for_testing(tmp_path)) as app:
        starter = app.records_service.types()[0]
        # Windows soft-deletes the type while having 0 local entries.
        app.records_service.delete(
            "custom_record_types",
            starter.pk,
            ExpectedVersion(
                instance_id=app.instance_id,
                state="active",
                sync_seq=starter.sync_seq,
            ),
        )
        entries = RecordsSyncAdapter("custom_records")
        offline_active = SyncRow(
            table="custom_records",
            pk="ios-offline-entry",
            payload={
                "type_id": starter.pk,
                "source_kind": "manual",
                "occurred_at": "2026-12-16T08:00:00.000000Z",
                "content_md": "iOS 离线随手记",
                "value_snapshot": "",
                "fields_json": "{}",
            },
            created_at=UtcTimestamp("2026-12-16T08:00:00.000000Z"),
            updated_at=UtcTimestamp("2026-12-16T08:00:00.000000Z"),
            updated_by=peer,
        )
        offline_tombstone = SyncRow(
            table="custom_records",
            pk="ios-offline-deleted",
            payload={
                "type_id": starter.pk,
                "source_kind": "manual",
                "occurred_at": "2026-12-16T08:05:00.000000Z",
                "content_md": "",
                "value_snapshot": "",
                "fields_json": "{}",
            },
            created_at=UtcTimestamp("2026-12-16T08:05:00.000000Z"),
            updated_at=UtcTimestamp("2026-12-16T08:06:00.000000Z"),
            updated_by=peer,
            deleted_at=UtcTimestamp("2026-12-16T08:06:00.000000Z"),
        )
        with app.db.transaction() as conn:
            out_active = entries.apply_row(
                conn, offline_active, peer_instance_id=peer, next_sync_seq=app.db.next_sync_seq
            )
            out_tomb = entries.apply_row(
                conn, offline_tombstone, peer_instance_id=peer, next_sync_seq=app.db.next_sync_seq
            )
        assert out_active.mutated == 1
        assert out_tomb.mutated == 1

        # Type remains deleted; entry is visible for read-only fallback display.
        assert app.records_service.types(seed_defaults=False) == []
        listed = app.records_service.entries(10, 0)
        assert [r.pk for r in listed] == ["ios-offline-entry"]

        # Editing under deleted type stays blocked (read-only), while deleting succeeds.
        from lifeprism.contexts.custom_records.domain.model import Entry

        with pytest.raises(NotFoundError):
            app.records_service.save_entry(
                "ios-offline-entry",
                Entry(
                    starter.pk,
                    "manual",
                    "2026-12-16T08:00:00.000000Z",
                    "attempted edit",
                    "",
                    (),
                ),
                ExpectedVersion(
                    instance_id=app.instance_id,
                    state="active",
                    sync_seq=listed[0].sync_seq,
                ),
                [],
                {},
                None,
            )
        app.records_service.delete(
            "custom_records",
            "ios-offline-entry",
            ExpectedVersion(
                instance_id=app.instance_id,
                state="active",
                sync_seq=listed[0].sync_seq,
            ),
        )
        assert app.records_service.entries(10, 0) == []


def test_custom_records_fields_json_uses_rfc8785_canonical_floats() -> None:
    from lifeprism.contexts.custom_records.domain.model import Entry

    item = Entry(
        "quick-note",
        "manual",
        "2026-12-16T08:00:00.000000Z",
        "text",
        "",
        (("rating", 1.0), ("neg", -0.0), ("path", "a/b"), ("tiny", 1e-7)),
    )
    assert item.payload()["fields_json"] == '{"neg":0,"path":"a/b","rating":1,"tiny":1e-7}'


def test_custom_records_occ_conflict_returns_latest_snapshot(tmp_path: Path) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path)) as app,
        TestClient(
            create_http_app(app, allow_insecure_no_auth=True), base_url="http://127.0.0.1"
        ) as client,
    ):
        c: Any = client
        instance = app.db.instance_id
        starter = c.get(ROOT + "/types").json()[0]
        stale_body = dict(
            **baseline(instance, starter["sync_seq"] + 99),
            data={k: v for k, v in starter.items() if k not in ("id", "sync_seq", "source_kind")},
        )
        res = c.put(ROOT + "/types/quick-note", json=stale_body)
        assert res.status_code == 409
        conflict = res.json()["conflict"]
        assert conflict["latest"] is not None
        assert conflict["latest"]["id"] == "quick-note"
        assert conflict["latest"]["sync_seq"] == starter["sync_seq"]
