from collections.abc import Iterator
from pathlib import Path
from typing import Any

import pytest
from fastapi.testclient import TestClient

from lifeprism.adapters.http.app import create_http_app
from lifeprism.bootstrap import AppContainer
from lifeprism.infra.config import Settings
from lifeprism.shared import InstanceId
from tests.integration.test_custom_records import ROOT, entry

MEDIA = "/api/v1/media"
RECORD = ROOT + "/entries/memo"
PEER = InstanceId("ios#0123456789ab")


def _client(app: AppContainer) -> TestClient:
    return TestClient(
        create_http_app(app, allow_insecure_no_auth=True), base_url="http://127.0.0.1"
    )


@pytest.fixture
def workspace(tmp_path: Path) -> Iterator[tuple[AppContainer, Any]]:
    with AppContainer.build(Settings.for_testing(tmp_path)) as app, _client(app) as client:
        app.records_service.types()
        yield app, client


def _upload(client: Any, data: bytes = b"draft", **params: str) -> Any:
    return client.post(
        MEDIA,
        params={
            "owner_type": "custom_record",
            "owner_id": "memo",
            "media_kind": "audio",
            "mime_type": "audio/mp4",
            "ext": "m4a",
            "staged": "true",
            **params,
        },
        headers={"content-type": "application/octet-stream"},
        content=data,
    )


def _stage(client: Any, data: bytes = b"draft") -> str:
    result = _upload(client, data)
    assert result.status_code == 201, result.text
    return str(result.json()["id"])


def test_drafts_are_previewable_but_not_listed_or_synced_until_save(
    workspace: tuple[AppContainer, Any],
) -> None:
    app, client = workspace
    mark = app.sync_store.current_sync_seq()
    audio = _stage(client)
    other = _stage(client, b"other")
    discard = _stage(client, b"discard")
    assert app.sync_store.current_sync_seq() == mark
    assert client.get(f"{MEDIA}/{audio}").json()["sync_seq"] == 0
    assert client.get(f"{MEDIA}/{audio}/content").content == b"draft"
    assert client.get(MEDIA, params={"owner_type": "custom_record"}).json() == []
    assert not app.sync_store.get_changes_page(mark, PEER).batch.tables
    assert app.sync_store.active_blob_hashes() == []
    body = entry(app.instance_id)
    body.update(media_order=[other, audio], remove=[discard], transcripts={audio: "wind"})
    saved = client.put(RECORD, json=body)
    assert saved.status_code == 200, saved.text
    assert client.get(f"{MEDIA}/{discard}").status_code == 404
    rows = app.media_service.list_for_owner("custom_record", "memo")
    assert [(r.id, r.sort_order, r.transcript_text) for r in rows] == [
        (other, 0, None),
        (audio, 1, "wind"),
    ]
    assert sorted(r.sha256 for r in rows) == app.sync_store.active_blob_hashes()
    tables = app.sync_store.get_changes_page(mark, PEER).batch.tables
    assert {row.pk for row in tables["media_attachments"]} == {audio, other}
    assert [row.pk for row in tables["custom_records"]] == ["memo"]
    # A late cancel after the save response was lost cannot delete the published attachment.
    assert not client.delete(f"{MEDIA}/{audio}?staged_only=true").json()["deleted"]
    assert client.get(f"{MEDIA}/{audio}/content").content == b"draft"
    assert client.put(RECORD, json=body).status_code == 409


def test_edit_drafts_survive_failed_save_and_are_never_implicitly_adopted(
    workspace: tuple[AppContainer, Any],
) -> None:
    app, client = workspace
    body = entry(app.instance_id)
    body["data"]["content_md"] = "before"
    old = client.put(RECORD, json=body).json()["sync_seq"]
    draft = _stage(client)
    other = _stage(client, b"other editor")
    # Simulate a separate text-only writer without a media_order.
    update = entry(app.instance_id, old)
    update["data"]["content_md"] = "elsewhere"
    current = client.put(RECORD, json=update).json()["sync_seq"]
    assert client.put(RECORD, json=dict(update, media_order=[draft])).status_code == 409
    assert not app.media_service.list_for_owner("custom_record", "memo")
    mark = app.sync_store.current_sync_seq()
    retry = entry(app.instance_id, current)
    retry.update(media_order=[draft], remove=[other], transcripts={"missing": "failure"})
    assert client.put(RECORD, json=retry).status_code == 400
    assert app.sync_store.current_sync_seq() == mark
    assert not app.media_service.list_for_owner("custom_record", "memo")
    assert client.get(f"{MEDIA}/{other}/content").content == b"other editor"
    retry.update(transcripts={}, remove=[])
    assert client.put(RECORD, json=retry).status_code == 200
    assert [r.id for r in app.media_service.list_for_owner("custom_record", "memo")] == [draft]
    assert client.delete(f"{MEDIA}/{other}?staged_only=true").json()["deleted"]
    assert not client.delete(f"{MEDIA}/{other}?staged_only=true").json()["deleted"]
    assert client.get(f"{MEDIA}/{other}").status_code == 404


def test_stage_ids_are_server_assigned_and_bound_to_one_record(
    workspace: tuple[AppContainer, Any],
) -> None:
    app, client = workspace
    assert _upload(client, owner_type="diary").status_code == 400
    assert _upload(client, attachment_id="chosen").status_code == 400
    draft = _stage(client)
    assert _upload(client, staged="false", attachment_id=draft).status_code == 409
    body = entry(app.instance_id)
    body["data"]["content_md"] = "one"
    wrong_owner = ROOT + "/entries/wrong"
    assert client.put(wrong_owner, json=dict(body, media_order=[draft])).status_code == 400
    assert client.put(wrong_owner, json=dict(body, remove=[draft])).status_code == 400
    assert client.put(RECORD, json=dict(body, media_order=[draft, draft])).status_code == 400
    assert (
        client.put(RECORD, json=dict(body, media_order=[draft], remove=[draft])).status_code == 400
    )
    assert client.get(f"{MEDIA}/{draft}/content").content == b"draft"
    assert client.delete(f"{MEDIA}/{draft}").json()["deleted"]
    assert client.put(RECORD, json=dict(body, media_order=[draft])).status_code == 400


def test_backend_restart_forgets_orphan_drafts_but_preserves_shared_content(tmp_path: Path) -> None:
    settings = Settings.for_testing(tmp_path)
    with AppContainer.build(settings) as app, _client(app) as client:
        api: Any = client
        published = _upload(api, staged="false").json()["id"]
        abandoned = _stage(api)
        mark = app.sync_store.current_sync_seq()
    with AppContainer.build(settings) as app, _client(app) as client:
        api = client
        assert api.get(f"{MEDIA}/{abandoned}").status_code == 404
        assert api.get(f"{MEDIA}/{published}/content").content == b"draft"
        assert not app.sync_store.get_changes_page(mark, PEER).batch.tables
