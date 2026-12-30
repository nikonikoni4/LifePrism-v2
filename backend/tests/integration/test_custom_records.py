from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest
from fastapi.testclient import TestClient

from lifeprism.adapters.http.app import create_http_app
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.custom_records.domain.model import Entry, RecordField, RecordType
from lifeprism.contexts.custom_records.infra.sqlite import RecordsRepository, RecordsSyncAdapter
from lifeprism.contexts.sync.domain import MAX_CHANGES_PAYLOAD_BYTES
from lifeprism.infra.config import Settings
from lifeprism.shared import (
    MAX_CUSTOM_RECORD_WIRE_BYTES,
    ExpectedVersion,
    InstanceId,
    PayloadTooLargeError,
    SyncRow,
    UtcTimestamp,
    ValidationError,
)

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


def test_deleted_types_query_never_seeds_or_returns_active_types(tmp_path: Path) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path)) as app,
        TestClient(
            create_http_app(app, allow_insecure_no_auth=True), base_url="http://127.0.0.1"
        ) as client,
    ):
        seq = app.db.current_sync_seq()
        deleted = ROOT + "/types?deleted_only=true"
        assert client.get(deleted).json() == []
        assert app.db.current_sync_seq() == seq
        assert client.get(ROOT + "/types").json()[0]["id"] == "quick-note"
        assert client.get(deleted).json() == []


def test_offline_duplicate_names_allow_metadata_changes_but_not_new_collisions(
    tmp_path: Path,
) -> None:
    from lifeprism.contexts.sync.domain import SyncChangesBatch
    from lifeprism.shared import MobileTypeCreationProof

    with (
        AppContainer.build(Settings.for_testing(tmp_path)) as app,
        TestClient(
            create_http_app(app, allow_insecure_no_auth=True), base_url="http://127.0.0.1"
        ) as client,
    ):
        peer = InstanceId("ios#0123456789ab")
        local = app.records_service.types()[0]
        remote = replace(local, pk="01950000-0000-7000-8000-000000000103", updated_by=peer)
        app.sync_store.apply_batch(
            SyncChangesBatch(
                from_instance_id=peer,
                max_seq=remote.sync_seq,
                tables={remote.table: (remote,)},
                creation_proofs=(MobileTypeCreationProof.for_row(remote),),
            )
        )
        types = ROOT + "/types"
        initial = client.get(types).json()
        assert len(initial) == 2
        data = {k: v for k, v in initial[0].items() if k not in ("id", "sync_seq", "source_kind")}
        for row in initial:
            assert row["name"] == "随手记"
            body = {
                **baseline(app.instance_id, row["sync_seq"]),
                "data": {**data, "description": row["id"]},
            }
            changed = client.put(types + "/" + row["id"], json=body)
            assert changed.status_code == 200
            assert changed.json()["description"] == row["id"]
            assert client.put(types + "/" + row["id"], json=body).status_code == 409
        body = {**baseline(app.instance_id), "data": data}
        assert client.put(types + "/new", json=body).status_code == 400
        data["name"] = "阅读"
        created = client.put(types + "/new", json=body)
        assert created.status_code == 200
        data["name"] = "随手记"
        body.update(baseline(app.instance_id, created.json()["sync_seq"]))
        assert client.put(types + "/new", json=body).status_code == 400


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
        assert c.get(types + "?deleted_only=true").json()[0]["fields"] == [field]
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
    from lifeprism.shared import NotFoundError

    peer = InstanceId("ios#0123456789ab")
    with (
        AppContainer.build(Settings.for_testing(tmp_path)) as app,
        TestClient(
            create_http_app(app, allow_insecure_no_auth=True), base_url="http://127.0.0.1"
        ) as client,
    ):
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
        detail = ROOT + "/entries/ios-offline-entry"
        assert client.get(ROOT + "/entries/missing").status_code == 404
        visible = client.get(detail).raise_for_status().json()
        assert visible == client.get(ROOT + "/entries").json()[0]
        assert client.get(ROOT + "/types").json() == []
        tombstone = client.get(ROOT + "/types?deleted_only=true").json()[0]
        assert tombstone["id"] == visible["type_id"] == starter.pk
        assert tombstone["name"] == starter.payload["name"]

        # Editing under deleted type stays blocked (read-only), while deleting succeeds.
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
        assert client.get(detail).status_code == 404


def test_custom_records_fields_json_uses_rfc8785_canonical_floats() -> None:
    item = Entry(
        "quick-note",
        "manual",
        "2026-12-16T08:00:00.000000Z",
        "text",
        "",
        (("rating", 1.0), ("neg", -0.0), ("path", "a/b"), ("tiny", 1e-7)),
    )
    assert item.payload()["fields_json"] == '{"neg":0,"path":"a/b","rating":1,"tiny":1e-7}'


def _wire_fixture(app: AppContainer) -> tuple[SyncRow, Entry]:
    ts = UtcTimestamp("2026-12-20T08:00:00.000000Z")
    schema = RecordType(
        "历史类型",
        "",
        "NotebookPen",
        "#437765",
        "manual",
        False,
        0,
        (RecordField("blob", "内容", "text", "", True, False),),
    )
    app.records_service.save_type("text-type", schema, ExpectedVersion.absent(app.instance_id))
    item = Entry("text-type", "manual", str(ts), "中文😀", "", (("blob", ""),))
    row = SyncRow(
        table="custom_records",
        pk="wire-entry",
        payload=item.payload(),
        created_at=ts,
        updated_at=ts,
        updated_by=app.instance_id,
    )
    return row, item


def test_custom_record_wire_boundary_survives_delete_and_real_sync_page(tmp_path: Path) -> None:
    with AppContainer.build(Settings.for_testing(tmp_path), enable_diary_mirror=False) as app:
        row, item = _wire_fixture(app)
        # A backslash becomes four bytes after encoding fields_json and its outer string.
        count, remainder = divmod(MAX_CUSTOM_RECORD_WIRE_BYTES - row.estimated_wire_bytes(), 4)
        item = replace(item, fields=(("blob", "\\" * count + "x" * remainder),))
        peer = InstanceId("ios#wire")
        before = app.sync_store.current_sync_seq()
        saved = app.records_service.save_entry(
            row.pk, item, ExpectedVersion.absent(app.instance_id), [], {}, None
        )
        assert saved.estimated_wire_bytes() == MAX_CUSTOM_RECORD_WIRE_BYTES
        active = app.sync_store.get_changes_page(before, peer)
        assert active.encoded_wire_bytes
        assert len(active.encoded_wire_bytes) <= MAX_CHANGES_PAYLOAD_BYTES
        assert active.batch.rows_for("custom_records") == (saved,)

        expected = ExpectedVersion.active(app.instance_id, saved.sync_seq)
        with pytest.raises(ValidationError, match="记录内容过大"):
            app.records_service.save_entry(
                row.pk, replace(item, content_md=item.content_md + "x"), expected, [], {}, None
            )
        assert app.sync_store.current_sync_seq() == saved.sync_seq
        app.records_service.delete("custom_records", row.pk, expected)
        deleted = app.sync_store.get_changes_page(saved.sync_seq, peer, for_push=True)
        assert deleted.encoded_wire_bytes
        assert len(deleted.encoded_wire_bytes) <= MAX_CHANGES_PAYLOAD_BYTES
        (tombstone,) = deleted.batch.rows_for("custom_records")
        assert tombstone.is_deleted
        assert tombstone.pk == saved.pk
        assert tombstone.payload == saved.payload


def test_custom_record_wire_budget_rejects_new_oversize_and_allows_repair(tmp_path: Path) -> None:
    with AppContainer.build(Settings.for_testing(tmp_path), enable_diary_mirror=False) as app:
        row, item = _wire_fixture(app)
        oversized = replace(item, fields=(("blob", "\\" * (MAX_CHANGES_PAYLOAD_BYTES // 4)),))
        before = app.sync_store.current_sync_seq()
        with pytest.raises(ValidationError, match=r"记录内容过大.*wire-entry.*缩小字段") as error:
            app.records_service.save_entry(
                row.pk, oversized, ExpectedVersion.absent(app.instance_id), [], {}, None
            )
        assert error.value.code == "RECORD_SYNC_PAYLOAD_TOO_LARGE"
        assert app.sync_store.current_sync_seq() == before

        # Emulate a row stored by an older client, beyond even the real HTTP hard limit.
        stored = RecordsRepository(app.db).save(replace(row, payload=oversized.payload()))
        assert app.records_service.lookup("custom_records", row.pk) == stored
        peer = InstanceId("ios#wire")
        with pytest.raises(PayloadTooLargeError) as blocked:
            app.sync_store.get_changes_page(before, peer)
        assert blocked.value.pk == row.pk
        repaired = app.records_service.save_entry(
            stored.pk,
            replace(item, fields=(("blob", "已缩小"),)),
            ExpectedVersion.active(app.instance_id, stored.sync_seq),
            [],
            {},
            None,
        )
        page = app.sync_store.get_changes_page(before, peer)
        assert page.batch.rows_for("custom_records") == (repaired,)


def test_deleted_type_allows_legacy_local_delete_without_skipping_oversize(tmp_path: Path) -> None:
    with AppContainer.build(Settings.for_testing(tmp_path), enable_diary_mirror=False) as app:
        row, item = _wire_fixture(app)
        schema = app.records_service.lookup("custom_record_types", item.type_id)
        assert schema
        app.records_service.delete(
            "custom_record_types",
            item.type_id,
            ExpectedVersion.active(app.instance_id, schema.sync_seq),
        )
        oversized = replace(item, fields=(("blob", "\\" * (MAX_CHANGES_PAYLOAD_BYTES // 4)),))
        repo = RecordsRepository(app.db)
        stored = repo.save(replace(row, payload=oversized.payload()))
        app.records_service.delete(
            "custom_records",
            stored.pk,
            ExpectedVersion.active(app.instance_id, stored.sync_seq),
        )
        deleted = repo.get("custom_records", stored.pk)
        assert deleted
        assert deleted.is_deleted
        assert deleted.payload == stored.payload
        with pytest.raises(PayloadTooLargeError) as blocked:
            app.sync_store.get_changes_page(stored.sync_seq, InstanceId("ios#wire"))
        assert blocked.value.pk == stored.pk
        assert blocked.value.sync_seq == deleted.sync_seq
        assert blocked.value.limit_bytes == MAX_CHANGES_PAYLOAD_BYTES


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


def test_mobile_can_create_manual_type_with_fields_but_cannot_mutate_existing(
    tmp_path: Path,
) -> None:
    from lifeprism.contexts.sync.domain import SyncChangesBatch
    from lifeprism.shared import MobileTypeCreationProof

    peer = InstanceId("ios#0123456789ab")
    ts = UtcTimestamp("2026-12-20T08:00:00.000000Z")
    later = UtcTimestamp("2026-12-20T09:00:00.000000Z")

    with AppContainer.build(Settings.for_testing(tmp_path), enable_diary_mirror=False) as app:
        starter = app.records_service.types()[0]
        ios_type_id = "01950000-0000-7000-8000-000000000101"
        ios_type = RecordType(
            name="探店笔记",
            description="记录咖啡与甜品",
            icon="Coffee",
            color="#a16b44",
            source_kind="manual",
            archived=False,
            sort_order=2,
            fields=(
                RecordField("shop", "店名", "text", "", True, True),
                RecordField("rating", "评分", "float", "分", True, True),
            ),
        )
        type_row = SyncRow(
            table="custom_record_types",
            pk=ios_type_id,
            payload=ios_type.payload(),
            created_at=ts,
            updated_at=ts,
            updated_by=peer,
        )
        type_proof = MobileTypeCreationProof.for_row(type_row)
        entry_row = SyncRow(
            table="custom_records",
            pk="01950000-0000-7000-8000-000000000102",
            payload={
                "type_id": ios_type_id,
                "source_kind": "manual",
                "occurred_at": str(ts),
                "content_md": "安静的木桌",
                "value_snapshot": "",
                "fields_json": '{"rating":4.8,"shop":"白鸟咖啡"}',
            },
            created_at=ts,
            updated_at=ts,
            updated_by=peer,
        )
        # Same batch carries both newly created mobile type (apply_order=47) + proof and entry (48).
        batch = SyncChangesBatch(
            from_instance_id=peer,
            max_seq=2,
            tables={
                "custom_record_types": (type_row,),
                "custom_records": (entry_row,),
            },
            creation_proofs=(type_proof,),
        )
        res = app.sync_store.apply_batch(batch)
        assert res.mutated == 2
        stored_type = app.records_service.lookup("custom_record_types", ios_type_id)
        assert stored_type is not None
        assert stored_type.payload["name"] == "探店笔记"
        assert app.records_service.entries(10, 0)[0].payload["content_md"] == "安静的木桌"

        # Offline duplicate name coexistence: mobile creates another UUIDv7 type named "随手记".
        dup_name_row = SyncRow(
            table="custom_record_types",
            pk="01950000-0000-7000-8000-000000000103",
            payload=RecordType(
                "随手记", "", "NotebookPen", "#437765", "manual", False, 3, ()
            ).payload(),
            created_at=ts,
            updated_at=ts,
            updated_by=peer,
        )
        dup_res = app.sync_store.apply_batch(
            SyncChangesBatch(
                from_instance_id=peer,
                max_seq=3,
                tables={"custom_record_types": (dup_name_row,)},
                creation_proofs=(MobileTypeCreationProof.for_row(dup_name_row),),
            )
        )
        assert dup_res.mutated == 1
        assert [r.pk for r in app.records_service.types(seed_defaults=False)].count(starter.pk) == 1

        # Mobile CANNOT mutate or delete an already-existing type (even with a newly forged proof).
        for bad_existing in (
            replace(
                type_row,
                updated_at=later,
                payload=dict(type_row.payload, name="手机改名"),
            ),
            replace(
                type_row,
                updated_at=later,
                deleted_at=later,
            ),
        ):
            with pytest.raises(ValidationError) as exc_info:
                app.sync_store.apply_batch(
                    SyncChangesBatch(
                        from_instance_id=peer,
                        max_seq=4,
                        tables={"custom_record_types": (bad_existing,)},
                        creation_proofs=(MobileTypeCreationProof.for_row(bad_existing),),
                    )
                )
            assert exc_info.value.code == "WINDOWS_ONLY_TABLE"

        # Mobile CANNOT create external, archived, deleted, inactive-field, or quick-note types.
        invalid_creates = (
            SyncRow(
                table="custom_record_types",
                pk="01950000-0000-7000-8000-000000000104",
                payload=RecordType(
                    "外部源", "", "Heart", "#b34b43", "external", False, 4, ()
                ).payload(),
                created_at=ts,
                updated_at=ts,
                updated_by=peer,
            ),
            SyncRow(
                table="custom_record_types",
                pk="01950000-0000-7000-8000-000000000105",
                payload=RecordType(
                    "已归档", "", "Leaf", "#77815b", "manual", True, 4, ()
                ).payload(),
                created_at=ts,
                updated_at=ts,
                updated_by=peer,
            ),
            SyncRow(
                table="custom_record_types",
                pk="01950000-0000-7000-8000-000000000106",
                payload=RecordType("已删", "", "Leaf", "#77815b", "manual", False, 4, ()).payload(),
                created_at=ts,
                updated_at=ts,
                updated_by=peer,
                deleted_at=ts,
            ),
            SyncRow(
                table="custom_record_types",
                pk="01950000-0000-7000-8000-000000000107",
                payload=RecordType(
                    "含停用字段",
                    "",
                    "Leaf",
                    "#77815b",
                    "manual",
                    False,
                    4,
                    (RecordField("legacy", "旧字段", "text", "", False, False),),
                ).payload(),
                created_at=ts,
                updated_at=ts,
                updated_by=peer,
            ),
        )
        for bad_row in invalid_creates:
            with pytest.raises(ValidationError) as exc_info:
                app.sync_store.apply_batch(
                    SyncChangesBatch(
                        from_instance_id=peer,
                        max_seq=5,
                        tables={"custom_record_types": (bad_row,)},
                        creation_proofs=(MobileTypeCreationProof.for_row(bad_row),),
                    )
                )
            assert exc_info.value.code == "WINDOWS_ONLY_TABLE"

        # Windows can edit the mobile-created type to append new fields; exact original creation
        # replay with original proof is an idempotent no-op (mutated == 0).
        updated_win = app.records_service.save_type(
            ios_type_id,
            replace(
                ios_type,
                fields=(
                    *ios_type.fields,
                    RecordField("cost", "人均", "integer", "元", True, False),
                ),
            ),
            ExpectedVersion(
                instance_id=app.instance_id,
                state="active",
                sync_seq=stored_type.sync_seq,
            ),
        )
        assert updated_win.sync_seq > stored_type.sync_seq
        stale_res = app.sync_store.apply_batch(
            SyncChangesBatch(
                from_instance_id=peer,
                max_seq=6,
                tables={"custom_record_types": (type_row,)},
                creation_proofs=(type_proof,),
            )
        )
        assert stale_res.mutated == 0


def test_mobile_cannot_seed_quick_note_on_empty_host(tmp_path: Path) -> None:
    from lifeprism.contexts.sync.domain import SyncChangesBatch

    peer = InstanceId("ios#0123456789ab")
    ts = UtcTimestamp("2026-12-20T08:00:00.000000Z")
    with AppContainer.build(Settings.for_testing(tmp_path), enable_diary_mirror=False) as app:
        forged_starter = SyncRow(
            table="custom_record_types",
            pk="quick-note",
            payload=RecordType(
                "随手记", "", "NotebookPen", "#437765", "manual", False, 0, ()
            ).payload(),
            created_at=ts,
            updated_at=ts,
            updated_by=peer,
        )
        with pytest.raises(ValidationError) as exc_info:
            app.sync_store.apply_batch(
                SyncChangesBatch(
                    from_instance_id=peer,
                    max_seq=1,
                    tables={"custom_record_types": (forged_starter,)},
                )
            )
        assert exc_info.value.code == "WINDOWS_ONLY_TABLE"
