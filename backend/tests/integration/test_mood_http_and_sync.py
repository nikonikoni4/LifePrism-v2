from __future__ import annotations

from collections.abc import Sequence
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any, cast

import httpx
from fastapi import FastAPI
from fastapi.testclient import TestClient

from lifeprism.adapters.http import create_http_app
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.sync.domain import (
    BlobChunk,
    PushAck,
    SyncChangesBatch,
    SyncChangesPage,
    SyncHello,
)
from lifeprism.infra.config import Settings
from lifeprism.shared import InstanceId, Sha256Hex


class _SteppableClock:
    def __init__(self, start: datetime) -> None:
        self._now = start

    def now_utc(self) -> datetime:
        return self._now

    def advance(self, seconds: int = 1) -> None:
        self._now += timedelta(seconds=seconds)


def _make_test_client(app: FastAPI) -> httpx.Client:
    return cast(httpx.Client, TestClient(app, base_url="http://127.0.0.1"))


def _json_obj(resp: httpx.Response) -> dict[str, Any]:
    return cast(dict[str, Any], resp.json())


def _json_list(resp: httpx.Response) -> list[dict[str, Any]]:
    return cast(list[dict[str, Any]], resp.json())


class _InProcessPeerTransport:
    def __init__(self, remote: AppContainer) -> None:
        self._host = remote.sync_engine

    def hello(self) -> SyncHello:
        return self._host.hello()

    def pull_changes(
        self,
        client_instance_id: InstanceId,
        since_seq: int,
        *,
        upper_seq: int | None = None,
        max_bytes: int | None = None,
    ) -> SyncChangesPage:
        return self._host.handle_pull(
            client_instance_id,
            since_seq,
            upper_seq=upper_seq,
            max_bytes=max_bytes,
        )

    def push_changes(self, batch: SyncChangesBatch) -> PushAck:
        return self._host.handle_push(batch)

    def missing_blobs(self, sha256_list: Sequence[Sha256Hex]) -> list[Sha256Hex]:
        return self._host.missing_blobs(sha256_list)

    def download_blob_chunk(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        length: int,
    ) -> BlobChunk | None:
        return self._host.read_blob_chunk(sha256, offset=offset, length=length)

    def blob_upload_offset(self, sha256: Sha256Hex) -> int:
        return self._host.blob_upload_offset(sha256)

    def upload_blob_chunk(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        data: bytes,
    ) -> int:
        return self._host.store_blob_chunk(sha256, offset=offset, data=data)

    def finalize_blob_upload(self, sha256: Sha256Hex) -> None:
        self._host.finalize_blob_upload(sha256)


def test_mood_http_api_and_batch_media_query(tmp_path: Path) -> None:
    clock = _SteppableClock(datetime(2026, 12, 15, 8, 0, 0, tzinfo=UTC))
    settings = Settings.for_testing(tmp_path, device_prefix="win")
    local_header_key = "local-mood-header-xyz"
    with AppContainer.build(settings, clock=clock, enable_diary_mirror=False) as app:
        http_app = create_http_app(app, local_api_token=local_header_key)
        headers = {"X-LifePrism-Token": local_header_key}
        client = _make_test_client(http_app)

        # Words & factors seed defaults on GET
        r_words = client.get("/api/v1/mood/words", headers=headers)
        assert r_words.status_code == 200
        words = _json_list(r_words)
        assert len(words) == 7

        r_factors = client.get("/api/v1/mood/factors", headers=headers)
        assert r_factors.status_code == 200
        factors = _json_list(r_factors)
        assert len(factors) == 18

        # Create custom word & factor + edit + reorder
        r_new_word = client.post(
            "/api/v1/mood/words",
            headers=headers,
            json={"name": "松弛", "icon": "Wind", "color": "#d1fae5", "suggested_score": 80},
        )
        assert r_new_word.status_code == 201
        new_word_id = str(_json_obj(r_new_word)["id"])

        r_edit_factor = client.patch(
            f"/api/v1/mood/factors/{factors[0]['id']}",
            headers=headers,
            json={"name": "身心健康"},
        )
        assert r_edit_factor.status_code == 200
        assert _json_obj(r_edit_factor)["name"] == "身心健康"

        # Pre-upload media and create mood entry with matching preallocated ID
        entry_id = "mood-http-001"
        r_upload = client.post(
            "/api/v1/media",
            headers={**headers, "Content-Type": "application/octet-stream"},
            params={
                "owner_type": "mood_entry",
                "owner_id": entry_id,
                "media_kind": "image",
                "ext": "png",
                "mime_type": "image/png",
            },
            content=b"\x89PNG\r\n\x1a\nfake",
        )
        assert r_upload.status_code == 201

        r_create = client.post(
            "/api/v1/mood/entries",
            headers=headers,
            json={
                "id": entry_id,
                "score": 88,
                "mood_words": ["松弛", "喜悦"],
                "factors": ["身心健康"],
                "content": "午后散步很惬意",
                "occurred_at": "2026-12-15T16:00:00+08:00",
            },
        )
        assert r_create.status_code == 201
        created = _json_obj(r_create)
        assert created["score"] == 88
        assert created["occurred_at"] == "2026-12-15T08:00:00.000000Z"

        # Batch list media by owner_type without owner_id (no N+1)
        r_batch_media = client.get(
            "/api/v1/media",
            headers=headers,
            params={"owner_type": "mood_entry"},
        )
        assert r_batch_media.status_code == 200
        batch_media = _json_list(r_batch_media)
        assert len(batch_media) == 1
        assert batch_media[0]["owner_id"] == entry_id

        # Patch entry score & note
        r_patch = client.patch(
            f"/api/v1/mood/entries/{entry_id}",
            headers=headers,
            json={"score": 92, "content": "晚风更舒服"},
        )
        assert r_patch.status_code == 200
        patched = _json_obj(r_patch)
        assert patched["score"] == 92
        assert patched["content"] == "晚风更舒服"

        # Delete custom mood word (zero-blocking)
        r_del_word = client.delete(f"/api/v1/mood/words/{new_word_id}", headers=headers)
        assert r_del_word.status_code == 200
        assert _json_obj(r_del_word)["deleted"] is True

        # Entry retains snapshot "松弛"
        r_get = client.get(f"/api/v1/mood/entries/{entry_id}", headers=headers)
        assert r_get.status_code == 200
        assert "松弛" in cast(list[str], _json_obj(r_get)["mood_words"])

        # Delete entry cascades media soft-delete
        r_del = client.delete(f"/api/v1/mood/entries/{entry_id}", headers=headers)
        assert r_del.status_code == 200
        assert _json_obj(r_del)["deleted"] is True

        r_batch_after = client.get(
            "/api/v1/media",
            headers=headers,
            params={"owner_type": "mood_entry"},
        )
        assert r_batch_after.status_code == 200
        assert _json_list(r_batch_after) == []


def test_mood_two_peer_lww_sync_and_deterministic_presets(tmp_path: Path) -> None:
    clock = _SteppableClock(datetime(2026, 12, 15, 12, 0, 0, tzinfo=UTC))
    win_settings = Settings.for_testing(tmp_path / "win", device_prefix="win")
    ios_settings = Settings.for_testing(tmp_path / "ios", device_prefix="ios")

    with (
        AppContainer.build(win_settings, clock=clock, enable_diary_mirror=False) as win,
        AppContainer.build(ios_settings, clock=clock, enable_diary_mirror=False) as ios,
    ):
        # Both peers independently seed presets offline
        win_words = win.mood_service.list_words()
        ios_words = ios.mood_service.list_words()
        assert len(win_words) == 7
        assert len(ios_words) == 7

        # Windows deletes preset-word-guilt and creates an entry with media
        clock.advance(10)
        assert win.mood_service.delete_word("preset-word-guilt") is True
        win_entry = win.mood_service.create_entry(
            score=76,
            mood_words=["宁静"],
            factors=["睡眠"],
            content="桌面端记录",
        )
        win.media_service.attach_bytes(
            owner_type="mood_entry",
            owner_id=win_entry.id,
            data=b"mood-photo-payload",
            media_kind="image",
            ext="jpg",
            mime_type="image/jpeg",
        )

        # iOS creates another entry & custom factor offline
        clock.advance(5)
        ios_factor = ios.mood_service.create_factor(name="咖啡")
        ios_entry = ios.mood_service.create_entry(
            score=42,
            mood_words=["沉思"],
            factors=["咖啡"],
            content="手机端随手记",
        )

        # Run bidirectional sync (iOS -> Windows)
        ios.sync_engine.sync_with(_InProcessPeerTransport(win))

        # Both converge cleanly: preset deletion won via LWW, no duplicate presets, both entries & media present
        win_word_ids = {w.id for w in win.mood_service.list_words()}
        ios_word_ids = {w.id for w in ios.mood_service.list_words()}
        assert win_word_ids == ios_word_ids
        assert "preset-word-guilt" not in ios_word_ids
        assert len(ios_word_ids) == 6

        assert {e.id for e in win.mood_service.list_entries()} == {win_entry.id, ios_entry.id}
        assert {e.id for e in ios.mood_service.list_entries()} == {win_entry.id, ios_entry.id}
        assert any(f.id == ios_factor.id for f in win.mood_service.list_factors())

        ios_media = ios.media_service.list_for_owner("mood_entry", win_entry.id)
        assert len(ios_media) == 1
        assert ios.media_service.read_blob(ios_media[0].sha256) == b"mood-photo-payload"
