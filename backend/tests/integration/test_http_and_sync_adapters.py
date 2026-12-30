from __future__ import annotations

import os
import sqlite3
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any, cast, override

import httpx
import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient
from pydantic import ValidationError as PydanticValidationError

from lifeprism.adapters.http import create_http_app
from lifeprism.adapters.http.routes_media import parse_single_byte_range
from lifeprism.adapters.sync import (
    HttpSyncTransport,
    SyncChangesBatchWire,
    claim_pairing_code,
    create_sync_app,
)
from lifeprism.adapters.sync.wire import SyncRowWire, wire_to_batch
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.sync.domain import MAX_BLOB_CHUNK_BYTES
from lifeprism.infra.config import Settings
from lifeprism.shared import (
    SQLITE_INT64_MAX,
    ConflictError,
    DataIntegrityError,
    ExpectedVersion,
    InstanceId,
    NotFoundError,
    ValidationError,
    sha256_bytes,
)


class _MutableClock:
    def __init__(self, start: datetime | None = None) -> None:
        self._now = start or datetime(2026, 12, 10, 10, 0, 0, tzinfo=UTC)

    def now_utc(self) -> datetime:
        return self._now

    def advance(self, seconds: int) -> None:
        self._now += timedelta(seconds=seconds)

    def rewind(self, seconds: int) -> None:
        self._now -= timedelta(seconds=seconds)


def _make_test_client(app: FastAPI, *, base_url: str = "http://127.0.0.1") -> httpx.Client:
    """Return a strictly typed httpx.Client backed by FastAPI TestClient on real 127.0.0.1 Host."""
    return cast(httpx.Client, TestClient(app, base_url=base_url))


def _json_obj(resp: httpx.Response) -> dict[str, Any]:
    return cast(dict[str, Any], resp.json())


def _json_list(resp: httpx.Response) -> list[dict[str, Any]]:
    return cast(list[dict[str, Any]], resp.json())


class _FlakyProxyTransport(httpx.BaseTransport):
    """Forwards httpx.Client requests to a sync FastAPI TestClient, injecting one chunk drop."""

    def __init__(
        self,
        downstream: httpx.Client,
        *,
        fail_get_chunk_at: int | None = None,
        fail_put_chunk_at: int | None = None,
    ) -> None:
        self._downstream = downstream
        self._fail_get_at = fail_get_chunk_at
        self._fail_put_at = fail_put_chunk_at
        self.chunk_gets = 0
        self.chunk_puts = 0

    @override
    def handle_request(self, request: httpx.Request) -> httpx.Response:
        path = request.url.path
        if path.endswith("/chunks") and request.method == "GET":
            self.chunk_gets += 1
            if self._fail_get_at is not None and self.chunk_gets == self._fail_get_at:
                raise httpx.ConnectError("Simulated LAN Wi-Fi drop during chunk download")
        if path.endswith("/chunks") and request.method == "PUT":
            self.chunk_puts += 1
            if self._fail_put_at is not None and self.chunk_puts == self._fail_put_at:
                raise httpx.ConnectError("Simulated LAN Wi-Fi drop during chunk upload")
        body = request.read()
        target_path = request.url.raw_path.decode("ascii")
        resp = self._downstream.request(
            method=request.method,
            url=target_path,
            headers=[(k, v) for k, v in request.headers.multi_items() if k.lower() != "host"],
            content=body,
        )
        return httpx.Response(
            status_code=resp.status_code,
            headers=resp.headers,
            content=resp.content,
            request=request,
        )


def _open_node(
    root: Path,
    prefix: str,
    clock: _MutableClock,
    *,
    enable_mirror: bool,
    blob_chunk_bytes: int = 25,
    max_blob_bytes: int = 512 * 1024 * 1024,
) -> AppContainer:
    settings = Settings.for_testing(root, device_prefix=prefix)
    return AppContainer.build(
        settings,
        clock=clock,
        enable_diary_mirror=enable_mirror,
        blob_chunk_bytes=blob_chunk_bytes,
        max_blob_bytes=max_blob_bytes,
    )


def test_http_api_security_host_auth_cors_errors_and_diary_lifecycle(tmp_path: Path) -> None:
    clk = _MutableClock()
    local_header_key = "local-dev-header-xyz"
    with _open_node(tmp_path / "win", "win", clk, enable_mirror=True) as app_container:
        # P0-3: Fail-Closed by default unless explicit token or allow_insecure_no_auth=True
        with pytest.raises(ValueError, match="local_api_token is required"):
            create_http_app(app_container)

        http_app = create_http_app(
            app_container,
            local_api_token=local_header_key,
            allowed_origins=("http://localhost:5173",),
        )
        client = _make_test_client(http_app)

        # P0-3: DNS Rebinding protection rejects untrusted Host header with 403 INVALID_HOST
        r_evil_host = client.get(
            "/api/v1/health",
            headers={"Host": "evil.example:8000", "X-LifePrism-Token": local_header_key},
        )
        assert r_evil_host.status_code == 403
        assert _json_obj(r_evil_host)["code"] == "INVALID_HOST"

        # Missing or invalid local token rejected with 401 + WWW-Authenticate
        r_unauth = client.get("/api/v1/health")
        assert r_unauth.status_code == 401
        assert _json_obj(r_unauth)["code"] == "UNAUTHORIZED_LOCAL_API"
        assert r_unauth.headers["www-authenticate"] == "Bearer"
        assert (
            client.get("/api/v1/health", headers={"X-LifePrism-Token": "wrong"}).status_code == 401
        )

        # CORS preflight allows configured localhost origin and blocks untrusted origin
        r_opt = client.options(
            "/api/v1/health",
            headers={
                "Origin": "http://localhost:5173",
                "Access-Control-Request-Method": "GET",
            },
        )
        assert r_opt.status_code == 200
        assert r_opt.headers["access-control-allow-origin"] == "http://localhost:5173"

        r_bad_origin = client.options(
            "/api/v1/health",
            headers={
                "Origin": "https://evil.example",
                "Access-Control-Request-Method": "GET",
            },
        )
        assert "access-control-allow-origin" not in r_bad_origin.headers

        headers = {"X-LifePrism-Token": local_header_key}
        r_health = client.get("/api/v1/health", headers=headers)
        assert r_health.status_code == 200
        health_body = _json_obj(r_health)
        assert health_body["status"] == "ok"
        assert health_body["mirror_enabled"] is True
        assert set(cast(list[str], health_body["registered_tables"])) == {
            "agent_documents",
            "chat_session_files",
            "diary",
            "diary_conflict_copies",
            "media_attachments",
            "mood_entries",
            "mood_words",
            "mood_factors",
            "core_values",
            "value_scenarios",
            "value_filaments",
            "commitments",
            "custom_record_types",
            "custom_records",
            "window_activity",
            "activity_categories",
            "activity_labels",
            "time_blocks",
            "habit_facts",
        }

        # P2-7: Uniform {code, detail} error envelope across 400, 404, 405, 422
        r_404 = client.get("/api/v1/nonexistent", headers=headers)
        assert r_404.status_code == 404
        assert _json_obj(r_404)["code"] == "HTTP_404"

        r_405 = client.post("/api/v1/health", headers=headers)
        assert r_405.status_code == 405
        assert _json_obj(r_405)["code"] == "HTTP_405"

        r_422 = client.put(
            "/api/v1/diaries/2026-12-10",
            json={"content_md": "ok", "extra": 1},
            headers=headers,
        )
        assert r_422.status_code == 422
        assert _json_obj(r_422)["code"] == "REQUEST_VALIDATION_ERROR"

        # Bearer header also accepted
        assert (
            client.get(
                "/api/v1/health",
                headers={"Authorization": f"Bearer {local_header_key}"},
            ).status_code
            == 200
        )

        # Diary CRUD & mirror reconcile
        win_id = str(app_container.instance_id)
        r_missing = client.get("/api/v1/diaries/2026-12-10", headers=headers)
        assert r_missing.status_code == 404
        assert _json_obj(r_missing)["resource_state"] == "absent"
        assert _json_obj(r_missing)["sync_seq"] == 0
        assert _json_obj(r_missing)["instance_id"] == win_id
        assert client.get("/api/v1/diaries/not-a-date", headers=headers).status_code == 400

        r_put = client.put(
            "/api/v1/diaries/2026-12-10",
            json={
                "content_md": "First line\r\nSecond line",
                "expected_state": "absent",
                "expected_sync_seq": 0,
                "expected_instance_id": win_id,
            },
            headers=headers,
        )
        assert r_put.status_code == 200
        assert _json_obj(r_put)["content_md"] == "First line\nSecond line"
        assert _json_obj(r_put)["instance_id"] == win_id

        r_list = client.get("/api/v1/diaries", params={"keyword": "Second"}, headers=headers)
        assert r_list.status_code == 200
        list_rows = _json_list(r_list)
        assert [row["date"] for row in list_rows] == ["2026-12-10"]
        assert list_rows[0]["instance_id"] == win_id

        # External .md edit imported via mirror reconcile endpoint
        assert app_container.diary_files is not None
        clk.advance(5)
        saved_entry = app_container.diary_service.get_diary("2026-12-10")
        assert saved_entry is not None
        md_path = app_container.diary_files.path_for_date(saved_entry.date)
        md_path.write_text("Edited in Obsidian", encoding="utf-8")

        r_rec = client.post(
            "/api/v1/diaries/mirror/reconcile",
            json={"date": "2026-12-10", "force": True},
            headers=headers,
        )
        assert r_rec.status_code == 200
        assert _json_obj(r_rec)["actions"] == {"2026-12-10": "file_to_db"}

        # P2-4: Corrupt UTF-8 file on single-date mirror reconcile returns 200 {errors} (never 500)
        md_path.write_bytes(b"\xff\xfe\x80\x81")
        r_corrupt = client.post(
            "/api/v1/diaries/mirror/reconcile",
            json={"date": "2026-12-10", "force": True},
            headers=headers,
        )
        assert r_corrupt.status_code == 200
        assert "UnicodeDecodeError" in _json_obj(r_corrupt)["errors"]["2026-12-10"]

        # Repair and delete diary using latest observed OCC baseline
        md_path.write_text("Edited in Obsidian", encoding="utf-8")
        reconciled_entry = app_container.diary_service.get_diary("2026-12-10")
        assert reconciled_entry is not None
        r_del = client.delete(
            "/api/v1/diaries/2026-12-10",
            params={
                "expected_state": "active",
                "expected_sync_seq": reconciled_entry.sync_seq,
                "expected_instance_id": win_id,
            },
            headers=headers,
        )
        assert r_del.status_code == 200
        del_body = _json_obj(r_del)
        assert del_body["date"] == "2026-12-10"
        assert del_body["deleted"] is True
        assert del_body["resource_state"] == "deleted"
        assert del_body["instance_id"] == win_id
        assert del_body["deleted_at"] is not None
        r_after_del = client.get("/api/v1/diaries/2026-12-10", headers=headers)
        assert r_after_del.status_code == 404
        assert _json_obj(r_after_del)["resource_state"] == "deleted"
        assert _json_obj(r_after_del)["sync_seq"] == del_body["sync_seq"]


def test_http_api_media_binary_streaming_xss_range_head_and_single_fd(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    clk = _MutableClock()
    local_key = "media-test-header-key"
    with _open_node(
        tmp_path / "win",
        "win",
        clk,
        enable_mirror=False,
        max_blob_bytes=64,
    ) as app_container:
        client = _make_test_client(create_http_app(app_container, local_api_token=local_key))
        auth = {"X-LifePrism-Token": local_key}
        bin_headers = {**auth, "Content-Type": "application/octet-stream"}
        payload = b"abcdefghijklmnopqrstuvwxyz"

        # P0-3 & P1-1: Simple-request multipart/form-data is rejected (401 unauth, 415 auth)
        assert (
            client.post(
                "/api/v1/media",
                params={
                    "owner_type": "diary",
                    "owner_id": "2026-12-10",
                    "media_kind": "video",
                    "ext": "mp4",
                    "mime_type": "video/mp4",
                },
                content=payload,
                headers={"Content-Type": "multipart/form-data; boundary=abc"},
            ).status_code
            == 401
        )
        r_multipart = client.post(
            "/api/v1/media",
            params={
                "owner_type": "diary",
                "owner_id": "2026-12-10",
                "media_kind": "video",
                "ext": "mp4",
                "mime_type": "video/mp4",
            },
            content=payload,
            headers={**auth, "Content-Type": "multipart/form-data; boundary=abc"},
        )
        assert r_multipart.status_code == 415
        assert _json_obj(r_multipart)["code"] == "UNSUPPORTED_MEDIA_TYPE"

        # P1-1: max_blob_bytes enforced consistently at HTTP layer (413) with zero temp files left
        r_too_big = client.post(
            "/api/v1/media",
            params={
                "owner_type": "diary",
                "owner_id": "2026-12-10",
                "media_kind": "video",
                "ext": "mp4",
                "mime_type": "video/mp4",
            },
            content=b"X" * 80,
            headers=bin_headers,
        )
        assert r_too_big.status_code == 413
        assert _json_obj(r_too_big)["code"] == "BLOB_TOO_LARGE"
        partial_dir = tmp_path / "win" / "media" / ".partial"
        assert not partial_dir.exists() or list(partial_dir.glob(".ingest.*.tmp")) == []

        # P1-5: Non-ASCII / malformed mime_type rejected cleanly with 400 (never 500)
        r_bad_mime = client.post(
            "/api/v1/media",
            params={
                "owner_type": "diary",
                "owner_id": "2026-12-10",
                "media_kind": "image",
                "ext": "jpg",
                "mime_type": "图片/jpeg",
            },
            content=payload,
            headers=bin_headers,
        )
        assert r_bad_mime.status_code == 400
        assert not app_container.blob_store.has(sha256_bytes(payload))

        # Valid binary streaming upload
        up = client.post(
            "/api/v1/media",
            params={
                "owner_type": "diary",
                "owner_id": "2026-12-10",
                "media_kind": "video",
                "ext": "MP4",
                "mime_type": "video/mp4",
                "attachment_id": "att-video-1",
            },
            content=payload,
            headers=bin_headers,
        )
        assert up.status_code == 201
        att = _json_obj(up)
        assert att["size_bytes"] == 26
        assert att["sha256"] == str(sha256_bytes(payload))

        # Duplicate attachment_id -> 409 Conflict
        assert (
            client.post(
                "/api/v1/media",
                params={
                    "owner_type": "diary",
                    "owner_id": "2026-12-10",
                    "media_kind": "video",
                    "ext": "mp4",
                    "mime_type": "video/mp4",
                    "attachment_id": "att-video-1",
                },
                content=payload,
                headers=bin_headers,
            ).status_code
            == 409
        )

        # P2-3 & P3-3: HEAD support + distinct Cache-Control for /content vs /blobs/{sha}
        r_head_content = client.head("/api/v1/media/att-video-1/content", headers=auth)
        assert r_head_content.status_code == 200
        assert r_head_content.content == b""
        assert r_head_content.headers["content-length"] == "26"
        assert r_head_content.headers["accept-ranges"] == "bytes"
        assert r_head_content.headers["cache-control"] == "private, no-cache"
        assert r_head_content.headers["etag"] == f'"{att["sha256"]}"'
        assert r_head_content.headers["content-security-policy"] == "default-src 'none'; sandbox"

        r_head_blob = client.head(f"/api/v1/media/blobs/{att['sha256']}", headers=auth)
        assert r_head_blob.status_code == 200
        assert r_head_blob.content == b""
        assert r_head_blob.headers["cache-control"] == "private, max-age=31536000, immutable"

        # Single-fd verification: reading multiple chunks calls Path.open() strictly ONCE
        blob_path = app_container.blob_store.path_for(att["sha256"])
        open_count = 0
        real_path_open = Path.open

        def _counting_path_open(self_path: Path, *args: Any, **kwargs: Any) -> Any:
            nonlocal open_count
            if self_path == blob_path:
                open_count += 1
            return cast(Any, real_path_open)(self_path, *args, **kwargs)

        monkeypatch.setattr(Path, "open", _counting_path_open)
        stream = app_container.media_service.open_blob_stream(att["sha256"])
        assert stream is not None
        try:
            chunks = list(stream.iter_range(0, 25, chunk_size=5))
        finally:
            stream.close()
        monkeypatch.undo()
        assert len(chunks) == 6
        assert b"".join(chunks) == payload
        assert open_count == 1

        # P1-4: Unicode digits & huge 5000-digit Range headers gracefully ignored (NEVER 500)
        for weird_range in (
            "bytes=\u00b2-5",
            "bytes=0-\u00b2",
            "bytes=-\u00b2",
            "bytes=\u0660-5",
            "bytes=0-" + ("9" * 5000),
        ):
            assert parse_single_byte_range(weird_range, 26) == "ignore"

        r_latin1_range = client.get(
            "/api/v1/media/att-video-1/content",
            headers=[
                (b"x-lifeprism-token", local_key.encode("ascii")),
                (b"range", b"bytes=\xb2-5"),
            ],
        )
        assert r_latin1_range.status_code == 200
        assert r_latin1_range.content == payload

        r_huge_range = client.get(
            "/api/v1/media/att-video-1/content",
            headers={**auth, "Range": "bytes=0-" + ("9" * 5000)},
        )
        assert r_huge_range.status_code == 200
        assert r_huge_range.content == payload

        # Valid RFC 9110 Range slices + 416 unsatisfiable
        r_part = client.get(
            "/api/v1/media/att-video-1/content",
            headers={**auth, "Range": "bytes=0-9"},
        )
        assert r_part.status_code == 206
        assert r_part.headers["content-range"] == "bytes 0-9/26"
        assert r_part.content == b"abcdefghij"

        r_oob = client.get(
            "/api/v1/media/att-video-1/content",
            headers={**auth, "Range": "bytes=100-200"},
        )
        assert r_oob.status_code == 416
        assert r_oob.headers["content-range"] == "bytes */26"

        # P1-5: Active XSS-capable MIME types (image/svg+xml, text/html) sandboxed + downgraded
        for idx, dangerous_mime in enumerate(("image/svg+xml", "text/html")):
            aid = f"att-xss-{idx}"
            r_up_xss = client.post(
                "/api/v1/media",
                params={
                    "owner_type": "diary",
                    "owner_id": "2026-12-10",
                    "media_kind": "file",
                    "ext": "svg" if idx == 0 else "html",
                    "mime_type": dangerous_mime,
                    "attachment_id": aid,
                },
                content=b"<svg onload=alert(1)/>",
                headers=bin_headers,
            )
            assert r_up_xss.status_code == 201
            r_serve = client.get(f"/api/v1/media/{aid}/content", headers=auth)
            assert r_serve.status_code == 200
            assert r_serve.headers["content-type"] == "application/octet-stream"
            assert r_serve.headers["content-disposition"] == "attachment"
            assert r_serve.headers["content-security-policy"] == "default-src 'none'; sandbox"
            assert r_serve.headers["x-content-type-options"] == "nosniff"


def test_pairing_strong_binding_rate_limit_docs_disabled_and_lan_scrubbing(
    tmp_path: Path,
) -> None:
    clk = _MutableClock()
    with _open_node(tmp_path / "win", "win", clk, enable_mirror=False) as win:
        admin_client = _make_test_client(create_http_app(win, allow_insecure_no_auth=True))
        sync_client = _make_test_client(
            create_sync_app(win, max_failed_pair_attempts=3, pair_rate_window_seconds=60)
        )

        # P0-4: /docs, /redoc, /openapi.json disabled on LAN Sync Host (all 404 with {code, detail})
        for doc_path in ("/docs", "/redoc", "/openapi.json"):
            r_doc = sync_client.get(doc_path)
            assert r_doc.status_code == 404
            assert _json_obj(r_doc)["code"] == "HTTP_404"

        # P0-4: Oversized body on unauthenticated /pair/claim rejected with 413 BEFORE parsing
        r_huge = sync_client.post(
            "/sync/v1/pair/claim",
            content=b"{" + b" " * (5 * 1024) + b"}",
            headers={"Content-Type": "application/json"},
        )
        assert r_huge.status_code == 413
        assert _json_obj(r_huge)["code"] == "PAYLOAD_TOO_LARGE"

        # P3-2: Control characters in display_name rejected cleanly
        fp = "f" * 64
        ch = _json_obj(
            admin_client.post(
                "/api/v1/sync/pairing/challenge",
                json={"ttl_seconds": 60, "cert_fingerprint": fp},
            )
        )
        assert ch["cert_fingerprint"] == fp
        r_ctl = sync_client.post(
            "/sync/v1/pair/claim",
            json={
                "pair_code": ch["pair_code"],
                "display_name": "iPhone\nInjected",
                "client_instance_id": "ios#device-a",
            },
        )
        assert r_ctl.status_code == 400

        # P0-4 & P2-7: Failed claims return 401 + WWW-Authenticate and trip 429 rate limiter
        for _ in range(3):
            r_fail = sync_client.post(
                "/sync/v1/pair/claim",
                json={
                    "pair_code": "wrong-code",
                    "display_name": "iPhone",
                    "client_instance_id": "ios#device-a",
                },
            )
            assert r_fail.status_code == 401
            assert r_fail.headers["www-authenticate"] == "Bearer"
            assert _json_obj(r_fail)["code"] == "INVALID_PAIRING_CODE"

        r_429 = sync_client.post(
            "/sync/v1/pair/claim",
            json={
                "pair_code": ch["pair_code"],
                "display_name": "iPhone",
                "client_instance_id": "ios#device-a",
            },
        )
        assert r_429.status_code == 429
        assert _json_obj(r_429)["code"] == "PAIRING_RATE_LIMITED"

        # Advance past 60s window -> rate limit resets; issue fresh challenge & claim cleanly
        clk.advance(61)
        ch_ok = _json_obj(
            admin_client.post("/api/v1/sync/pairing/challenge", json={"ttl_seconds": 60})
        )
        r_claim = sync_client.post(
            "/sync/v1/pair/claim",
            json={
                "pair_code": ch_ok["pair_code"],
                "display_name": "My iPhone 16",
                "client_instance_id": "ios#device-a",
            },
        )
        assert r_claim.status_code == 201
        claimed = _json_obj(r_claim)
        bearer_a = str(claimed["bearer_token"])
        peer_id_a = str(claimed["peer_id"])
        assert claimed["peer_instance_id"] == "ios#device-a"

        # P2-1 (Option A): Device A token impersonating Device B instance_id rejected with 403!
        r_impersonate_pull = sync_client.get(
            "/sync/v1/changes",
            params={"client_instance_id": "ipad#device-b", "since_seq": 0},
            headers={
                "Authorization": f"Bearer {bearer_a}",
                "X-LifePrism-Sync-Protocol": "3",
            },
        )
        assert r_impersonate_pull.status_code == 403
        assert _json_obj(r_impersonate_pull)["code"] == "PEER_INSTANCE_MISMATCH"

        r_impersonate_push = sync_client.post(
            "/sync/v1/changes",
            json={"from_instance_id": "ipad#device-b", "max_seq": 0, "tables": {}},
            headers={
                "Authorization": f"Bearer {bearer_a}",
                "X-LifePrism-Sync-Protocol": "3",
            },
        )
        assert r_impersonate_push.status_code == 403
        assert _json_obj(r_impersonate_push)["code"] == "PEER_INSTANCE_MISMATCH"
        log = admin_client.get("/api/v1/settings/history")
        assert bearer_a not in log.text
        assert [(e["device"], e["operation"], e["status"]) for e in log.json()["events"]] == [
            ("My iPhone 16", "push", 403),
            ("My iPhone 16", "pull", 403),
        ]

        # Active duplicate pairing for same instance_id -> 409 PEER_ALREADY_PAIRED
        ch_dup = _json_obj(
            admin_client.post("/api/v1/sync/pairing/challenge", json={"ttl_seconds": 60})
        )
        r_dup = sync_client.post(
            "/sync/v1/pair/claim",
            json={
                "pair_code": ch_dup["pair_code"],
                "display_name": "Duplicate",
                "client_instance_id": "ios#device-a",
            },
        )
        assert r_dup.status_code == 409
        assert _json_obj(r_dup)["code"] == "PEER_ALREADY_PAIRED"

        # P3-2: Monotonic last_seen_at — clock rewind must NOT regress last_seen_at
        initial_seen = win.pairing_service.list_peers()[0].last_seen_at
        clk.rewind(120)
        assert (
            sync_client.get(
                "/sync/v1/hello", headers={"Authorization": f"Bearer {bearer_a}"}
            ).status_code
            == 200
        )
        assert win.pairing_service.list_peers()[0].last_seen_at == initial_seen

        # P1-6: LAN 500 DataIntegrityError scrubs host filesystem path from response detail
        att = win.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-10",
            data=b"abc",
            media_kind="file",
            ext="bin",
            mime_type="application/octet-stream",
        )
        bad_part = win.blob_store.partial_path_for(att.sha256)
        bad_part.mkdir(parents=True, exist_ok=True)
        r_500 = sync_client.put(
            f"/sync/v1/blobs/{att.sha256}/chunks",
            params={"offset": 0},
            content=b"abc",
            headers={"Authorization": f"Bearer {bearer_a}"},
        )
        assert r_500.status_code == 500
        body_500 = _json_obj(r_500)
        assert body_500["code"] == "BLOB_PARTIAL_INVALID"
        assert str(tmp_path) not in body_500["detail"]
        assert ".partial" not in body_500["detail"]

        # Revoke Device A -> token immediately invalid; re-pairing same instance_id now succeeds!
        assert admin_client.delete(f"/api/v1/sync/pairing/peers/{peer_id_a}").status_code == 200
        assert (
            sync_client.get(
                "/sync/v1/hello", headers={"Authorization": f"Bearer {bearer_a}"}
            ).status_code
            == 401
        )
        ch_repair = _json_obj(
            admin_client.post("/api/v1/sync/pairing/challenge", json={"ttl_seconds": 60})
        )
        assert (
            sync_client.post(
                "/sync/v1/pair/claim",
                json={
                    "pair_code": ch_repair["pair_code"],
                    "display_name": "Re-paired iPhone",
                    "client_instance_id": "ios#device-a",
                },
            ).status_code
            == 201
        )

        # DB CHECK constraint rejects corrupt pairing row
        with pytest.raises(sqlite3.IntegrityError), win.db.transaction() as conn:
            conn.execute(
                """
                INSERT INTO sync_paired_peers(
                    peer_id, peer_instance_id, display_name, token_hash, created_at
                ) VALUES ('p-bad', 'ios#x', 'iPhone', 'not-64-hex', '2026-12-10T10:00:00.000000Z')
                """
            )


def test_http_sync_transport_guards_proxy_streaming_404_has_more_and_nan(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # P1-2: wire_to_batch MUST fail-closed on has_more=True (never silently drop pages)
    with pytest.raises(ValidationError, match="has_more") as pg_err:
        wire_to_batch(
            SyncChangesBatchWire(
                from_instance_id="win#1",
                max_seq=10,
                tables={},
                has_more=True,
            )
        )
    assert pg_err.value.code == "UNSUPPORTED_PAGINATION"

    # P2-7: SyncRowWire rejects NaN/Infinity directly at Pydantic wire layer
    with pytest.raises(PydanticValidationError):
        SyncRowWire.model_validate(
            {
                "table": "m",
                "pk": "1",
                "payload": {"score": float("nan")},
                "created_at": "2026-12-10T10:00:00.000000Z",
                "updated_at": "2026-12-10T10:00:00.000000Z",
                "updated_by": "win#1",
            }
        )

    # P1-3: HttpSyncTransport passes trust_env=False & follow_redirects=False (ignores Windows proxy)
    monkeypatch.setenv("HTTP_PROXY", "http://127.0.0.1:1")
    monkeypatch.setenv("HTTPS_PROXY", "http://127.0.0.1:1")
    captured_kwargs: list[dict[str, Any]] = []
    real_client_init = httpx.Client.__init__
    test_auth_hdr = "unit-test-auth-value"

    def _spy_client_init(self_c: httpx.Client, *args: Any, **kwargs: Any) -> None:
        captured_kwargs.append(dict(kwargs))
        real_client_init(self_c, *args, **kwargs)

    monkeypatch.setattr(httpx.Client, "__init__", _spy_client_init)
    with HttpSyncTransport(
        base_url="https://192.168.1.10:8765",
        pinned_cert_fingerprint="a" * 64,
        bearer_token=test_auth_hdr,
    ):
        pass
    monkeypatch.undo()
    assert len(captured_kwargs) == 1
    assert captured_kwargs[0]["trust_env"] is False
    assert captured_kwargs[0]["follow_redirects"] is False

    # P1-7: download_blob_chunk distinguishes generic 404 vs BLOB_NOT_FOUND & caps stream bytes
    sha = sha256_bytes(b"hello")

    def _generic_404(_req: httpx.Request) -> httpx.Response:
        return httpx.Response(404, json={"detail": "Not Found"})

    with (
        httpx.Client(transport=httpx.MockTransport(_generic_404), base_url="http://h") as c404,
        HttpSyncTransport(client=c404, bearer_token=test_auth_hdr) as tx404,
        pytest.raises(NotFoundError),
    ):
        tx404.download_blob_chunk(sha, offset=0, length=10)

    def _blob_not_found(_req: httpx.Request) -> httpx.Response:
        return httpx.Response(404, json={"code": "BLOB_NOT_FOUND", "detail": "missing"})

    with (
        httpx.Client(transport=httpx.MockTransport(_blob_not_found), base_url="http://h") as cbnf,
        HttpSyncTransport(client=cbnf, bearer_token=test_auth_hdr) as txbnf,
    ):
        assert txbnf.download_blob_chunk(sha, offset=0, length=10) is None

    def _oversized_stream(_req: httpx.Request) -> httpx.Response:
        return httpx.Response(
            200,
            content=b"A" * 64,
            headers={
                "X-Blob-Sha256": str(sha),
                "X-Blob-Offset": "0",
                "X-Blob-Total-Size": "64",
                "X-Blob-EOF": "true",
            },
        )

    with (
        httpx.Client(transport=httpx.MockTransport(_oversized_stream), base_url="http://h") as cov,
        HttpSyncTransport(client=cov, bearer_token=test_auth_hdr) as txov,
        pytest.raises(DataIntegrityError) as ov_err,
    ):
        txov.download_blob_chunk(sha, offset=0, length=16)
    assert ov_err.value.code == "BLOB_CHUNK_INVALID"
    assert MAX_BLOB_CHUNK_BYTES >= 16


def test_two_node_lan_http_sync_e2e_diary_conflicts_resumable_blobs_and_clock_skew(
    tmp_path: Path,
) -> None:
    clk_win = _MutableClock()
    clk_ios = _MutableClock()

    with (
        _open_node(
            tmp_path / "win", "win", clk_win, enable_mirror=True, blob_chunk_bytes=25
        ) as win,
        _open_node(
            tmp_path / "ios", "ios", clk_ios, enable_mirror=False, blob_chunk_bytes=25
        ) as ios,
    ):
        sync_app = create_sync_app(win)
        challenge = win.pairing_service.create_challenge()

        with _make_test_client(sync_app) as raw_client:
            claimed = claim_pairing_code(
                client=raw_client,
                pair_code=challenge.pair_code,
                display_name="iPhone-E2E",
                client_instance_id=ios.instance_id,
            )
            token = claimed.bearer_token

            # Concurrent offline diary edits (including compound Emoji!) + multi-chunk blobs
            win.diary_service.save_diary(
                "2026-12-10",
                "Windows note\nline 2",
                expected=ExpectedVersion.absent(win.instance_id),
            )
            clk_ios.advance(5)
            ios.diary_service.save_diary(
                "2026-12-10",
                "iOS note 👨‍👩‍👧‍👦 ❤️ 🇨🇳",
                expected=ExpectedVersion.absent(ios.instance_id),
            )

            win_img = b"WIN-IMG-" * 13  # 104 bytes -> 5 chunks at 25B
            ios_vid = b"IOS-VID-" * 12  # 96 bytes -> 4 chunks at 25B
            win_att = win.media_service.attach_bytes(
                owner_type="diary",
                owner_id="2026-12-10",
                data=win_img,
                media_kind="image",
                ext="jpg",
                mime_type="image/jpeg",
            )
            ios_att = ios.media_service.attach_bytes(
                owner_type="diary",
                owner_id="2026-12-10",
                data=ios_vid,
                media_kind="video",
                ext="mp4",
                mime_type="video/mp4",
            )

            # Phase 1: Metadata-only HTTP sync converges diary + conflict + media rows
            transport = HttpSyncTransport(client=raw_client, bearer_token=token)
            meta_sum = ios.sync_engine.sync_with(transport, sync_blobs=False)
            assert meta_sum.converged is True
            assert meta_sum.blobs_downloaded == 0
            assert meta_sum.blobs_uploaded == 0

            win_diary = win.diary_service.get_diary("2026-12-10")
            ios_diary = ios.diary_service.get_diary("2026-12-10")
            assert win_diary is not None
            assert ios_diary is not None
            assert win_diary.content_md == ios_diary.content_md == "iOS note 👨‍👩‍👧‍👦 ❤️ 🇨🇳"
            assert len(win.diary_service.list_conflicts(diary_date="2026-12-10")) == 1
            assert len(ios.diary_service.list_conflicts(diary_date="2026-12-10")) == 1

            # Phase 2: Flaky Wi-Fi drops mid-download & mid-upload, then resumes cleanly
            flaky_dl = _FlakyProxyTransport(raw_client, fail_get_chunk_at=3)
            with httpx.Client(transport=flaky_dl, base_url="http://127.0.0.1") as dl_client:
                dl_tx = HttpSyncTransport(client=dl_client, bearer_token=token)
                with pytest.raises(httpx.ConnectError, match="chunk download"):
                    ios.sync_engine.sync_blobs_with(dl_tx)
            assert ios.blob_store.partial_size(win_att.sha256) == 50

            flaky_up = _FlakyProxyTransport(raw_client, fail_put_chunk_at=3)
            with httpx.Client(transport=flaky_up, base_url="http://127.0.0.1") as up_client:
                up_tx = HttpSyncTransport(client=up_client, bearer_token=token)
                with pytest.raises(httpx.ConnectError, match="chunk upload"):
                    ios.sync_engine.sync_blobs_with(up_tx)
            assert ios.blob_store.get(win_att.sha256, verify=True) == win_img
            assert win.blob_store.partial_size(ios_att.sha256) == 50

            final_blob_sum = ios.sync_engine.sync_blobs_with(transport)
            assert final_blob_sum.blobs_downloaded == 0
            assert final_blob_sum.blobs_uploaded == 1
            assert final_blob_sum.bytes_uploaded == len(ios_vid) - 50
            assert win.blob_store.get(ios_att.sha256, verify=True) == ios_vid

            # Wire strictness & pre-stream chunk guard
            r_empty_chunk = raw_client.put(
                f"/sync/v1/blobs/{win_att.sha256}/chunks",
                params={"offset": 0},
                content=b"",
                headers={"Authorization": f"Bearer {token}"},
            )
            assert r_empty_chunk.status_code == 400
            assert _json_obj(r_empty_chunk)["code"] == "BLOB_CHUNK_EMPTY"

            r_bool_int = raw_client.post(
                "/sync/v1/changes",
                json={
                    "from_instance_id": str(ios.instance_id),
                    "max_seq": True,
                    "tables": {},
                },
                headers={
                    "Authorization": f"Bearer {token}",
                    "X-LifePrism-Sync-Protocol": "3",
                },
            )
            assert r_bool_int.status_code == 422
            assert _json_obj(r_bool_int)["code"] == "REQUEST_VALIDATION_ERROR"

            # Clock skew > 15m rejected cleanly over HTTP before any pull
            clk_ios.advance(20 * 60)
            with pytest.raises(ConflictError, match="Clock skew") as skew_exc:
                ios.sync_engine.sync_with(transport)
            assert skew_exc.value.code == "CLOCK_SKEW_TOO_LARGE"

            # Revoked token rejected cleanly via HttpSyncTransport
            win.pairing_service.revoke_peer(claimed.peer_id)
            with pytest.raises(ValidationError) as auth_exc:
                transport.hello()
            assert auth_exc.value.code == "SYNC_UNAUTHORIZED"
            assert isinstance(ios.instance_id, str)
            assert InstanceId(str(ios.instance_id)) == ios.instance_id


def test_http_diary_occ_prevents_stale_draft_from_overwriting_synced_version(
    tmp_path: Path,
) -> None:
    """Reproduce Bug A: stale v1 draft & stale delete must return 409 without losing synced v2."""
    clk_win = _MutableClock()
    clk_ios = _MutableClock()
    local_key = "occ-repro-local-key"

    with (
        _open_node(tmp_path / "win", "win", clk_win, enable_mirror=False) as win,
        _open_node(tmp_path / "ios", "ios", clk_ios, enable_mirror=False) as ios,
    ):
        local_app = create_http_app(win, local_api_token=local_key)
        sync_app = create_sync_app(win)
        local_headers = {"X-LifePrism-Token": local_key}
        challenge = win.pairing_service.create_challenge(ttl_seconds=300)

        with (
            _make_test_client(local_app) as client,
            _make_test_client(sync_app) as sync_client,
        ):
            claimed = claim_pairing_code(
                client=sync_client,
                pair_code=challenge.pair_code,
                display_name="iPhone",
                client_instance_id=ios.instance_id,
            )
            transport = HttpSyncTransport(client=sync_client, bearer_token=claimed.bearer_token)
            win_id = str(win.instance_id)

            # 1. Brand-new date returns 404 with absent baseline
            r_missing = client.get("/api/v1/diaries/2026-12-14", headers=local_headers)
            assert r_missing.status_code == 404
            missing_body = _json_obj(r_missing)
            assert missing_body["resource_state"] == "absent"
            assert missing_body["sync_seq"] == 0
            assert missing_body["instance_id"] == win_id

            # 2. Desktop creates v1 with explicit absent baseline
            r_v1 = client.put(
                "/api/v1/diaries/2026-12-14",
                json={
                    "content_md": "v1 desktop",
                    "expected_state": "absent",
                    "expected_sync_seq": 0,
                    "expected_instance_id": win_id,
                },
                headers=local_headers,
            )
            assert r_v1.status_code == 200
            v1_body = _json_obj(r_v1)
            assert v1_body["instance_id"] == win_id
            v1_seq = v1_body["sync_seq"]
            assert isinstance(v1_seq, int)
            assert v1_seq >= 1

            # Sync v1 to iOS, iOS edits to v2, sync v2 back to Desktop
            ios.sync_engine.sync_with(transport)
            clk_ios.advance(10)
            ios_v1 = ios.diary_service.get_diary("2026-12-14")
            assert ios_v1 is not None
            ios.diary_service.save_diary(
                "2026-12-14",
                "v2 synced from ios",
                expected=ExpectedVersion.active(ios.instance_id, ios_v1.sync_seq),
            )
            ios.sync_engine.sync_with(transport)

            # Desktop GET & list return v2 with local win instance_id (distinct from updated_by=ios!)
            r_get_v2 = client.get("/api/v1/diaries/2026-12-14", headers=local_headers)
            assert r_get_v2.status_code == 200
            v2_body = _json_obj(r_get_v2)
            assert v2_body["content_md"] == "v2 synced from ios"
            assert v2_body["updated_by"] == str(ios.instance_id)
            assert v2_body["instance_id"] == win_id
            r_list_v2 = client.get("/api/v1/diaries", headers=local_headers)
            assert r_list_v2.status_code == 200
            assert _json_list(r_list_v2)[0]["instance_id"] == win_id
            v2_seq = v2_body["sync_seq"]
            assert isinstance(v2_seq, int)
            assert v2_seq > v1_seq
            seq_before_reject = win.db.current_sync_seq()

            # 3. Stale v1 draft PUT MUST fail with 409 + full in-tx v2 snapshot and 0 sync_seq bump
            r_stale_put = client.put(
                "/api/v1/diaries/2026-12-14",
                json={
                    "content_md": "v1 stale draft edited locally",
                    "expected_state": "active",
                    "expected_sync_seq": v1_seq,
                    "expected_instance_id": win_id,
                },
                headers=local_headers,
            )
            assert r_stale_put.status_code == 409
            conflict_body = _json_obj(r_stale_put)
            assert conflict_body["code"] == "STALE_VERSION"
            conflict_info = cast(dict[str, Any], conflict_body["conflict"])
            assert conflict_info["resource_type"] == "diary"
            assert conflict_info["resource_id"] == "2026-12-14"
            assert conflict_info["instance_id"] == win_id
            assert conflict_info["expected_state"] == "active"
            assert conflict_info["expected_sync_seq"] == v1_seq
            assert conflict_info["current_state"] == "active"
            assert conflict_info["current_sync_seq"] == v2_seq
            assert conflict_info["deleted_at"] is None
            assert conflict_info["latest"]["content_md"] == "v2 synced from ios"
            assert conflict_info["latest"]["instance_id"] == win_id
            assert win.db.current_sync_seq() == seq_before_reject

            # 4. Stale delete MUST also fail with 409 and consume 0 sync_seq
            r_stale_del = client.delete(
                "/api/v1/diaries/2026-12-14",
                params={
                    "expected_state": "active",
                    "expected_sync_seq": v1_seq,
                    "expected_instance_id": win_id,
                },
                headers=local_headers,
            )
            assert r_stale_del.status_code == 409
            assert _json_obj(r_stale_del)["code"] == "STALE_VERSION"
            assert win.db.current_sync_seq() == seq_before_reject

            # 5. Re-syncing keeps v2 intact on both nodes (zero lost text)
            ios.sync_engine.sync_with(transport)
            win_after = win.diary_service.get_diary("2026-12-14")
            ios_after = ios.diary_service.get_diary("2026-12-14")
            assert win_after is not None
            assert win_after.content_md == "v2 synced from ios"
            assert ios_after is not None
            assert ios_after.content_md == "v2 synced from ios"

            # 6. Third write arrives during confirmation window -> confirmed overwrite bound to v2
            #    MUST fail again with 409 carrying v3 (never silently clobbering v3!)
            clk_ios.advance(10)
            ios_v2 = ios.diary_service.get_diary("2026-12-14")
            assert ios_v2 is not None
            ios.diary_service.save_diary(
                "2026-12-14",
                "v3 third write during confirm dialog",
                expected=ExpectedVersion.active(ios.instance_id, ios_v2.sync_seq),
            )
            ios.sync_engine.sync_with(transport)
            seq_after_v3 = win.db.current_sync_seq()

            r_confirm_stale = client.put(
                "/api/v1/diaries/2026-12-14",
                json={
                    "content_md": "v1 stale draft edited locally",
                    "expected_state": "active",
                    "expected_sync_seq": v2_seq,
                    "expected_instance_id": win_id,
                },
                headers=local_headers,
            )
            assert r_confirm_stale.status_code == 409
            confirm_v3 = cast(dict[str, Any], _json_obj(r_confirm_stale)["conflict"])
            assert confirm_v3["latest"]["content_md"] == "v3 third write during confirm dialog"
            v3_seq = int(confirm_v3["current_sync_seq"])
            assert win.db.current_sync_seq() == seq_after_v3

            # Confirmed overwrite bound to v3 succeeds cleanly
            clk_win.advance(10)
            r_confirm_ok = client.put(
                "/api/v1/diaries/2026-12-14",
                json={
                    "content_md": "v1 stale draft merged with v3",
                    "expected_state": "active",
                    "expected_sync_seq": v3_seq,
                    "expected_instance_id": win_id,
                },
                headers=local_headers,
            )
            assert r_confirm_ok.status_code == 200
            v4_seq = int(_json_obj(r_confirm_ok)["sync_seq"])
            assert v4_seq > v3_seq


def test_http_diary_occ_validation_recreate_idempotency_instance_mismatch_and_resurrection(
    tmp_path: Path,
) -> None:
    clk = _MutableClock()
    local_key = "occ-matrix-local-key"

    with _open_node(tmp_path / "win", "win", clk, enable_mirror=True) as win:
        app = create_http_app(win, local_api_token=local_key)
        headers = {"X-LifePrism-Token": local_key}
        win_id = str(win.instance_id)
        other_id = "win#otherinstance"

        with _make_test_client(app) as client:
            # 1. Strict 422 validation on missing fields, bad combinations, bools, overflow, extra params
            for bad_put in [
                {"content_md": "missing occ"},
                {
                    "content_md": "absent non-zero",
                    "expected_state": "absent",
                    "expected_sync_seq": 1,
                    "expected_instance_id": win_id,
                },
                {
                    "content_md": "active zero",
                    "expected_state": "active",
                    "expected_sync_seq": 0,
                    "expected_instance_id": win_id,
                },
                {
                    "content_md": "deleted zero",
                    "expected_state": "deleted",
                    "expected_sync_seq": 0,
                    "expected_instance_id": win_id,
                },
                {
                    "content_md": "bool seq",
                    "expected_state": "active",
                    "expected_sync_seq": True,
                    "expected_instance_id": win_id,
                },
                {
                    "content_md": "overflow seq",
                    "expected_state": "active",
                    "expected_sync_seq": SQLITE_INT64_MAX + 1,
                    "expected_instance_id": win_id,
                },
                {
                    "content_md": "blank inst",
                    "expected_state": "absent",
                    "expected_sync_seq": 0,
                    "expected_instance_id": "   ",
                },
            ]:
                r_bad = client.put("/api/v1/diaries/2026-12-14", json=bad_put, headers=headers)
                assert r_bad.status_code == 422
                assert _json_obj(r_bad)["code"] == "REQUEST_VALIDATION_ERROR"

            for bad_del_params in [
                {},
                {
                    "expected_state": "absent",
                    "expected_sync_seq": 2,
                    "expected_instance_id": win_id,
                },
                {
                    "expected_state": "active",
                    "expected_sync_seq": 0,
                    "expected_instance_id": win_id,
                },
                {
                    "expected_state": "active",
                    "expected_sync_seq": "true",
                    "expected_instance_id": win_id,
                },
                {
                    "expected_state": "active",
                    "expected_sync_seq": 1,
                    "expected_instance_id": win_id,
                    "extra_q": "1",
                },
            ]:
                r_bad_del = client.delete(
                    "/api/v1/diaries/2026-12-14", params=bad_del_params, headers=headers
                )
                assert r_bad_del.status_code == 422
                assert _json_obj(r_bad_del)["code"] == "REQUEST_VALIDATION_ERROR"

            # 2. Instance mismatch rejected even on absent(0)
            r_inst_abs = client.put(
                "/api/v1/diaries/2026-12-14",
                json={
                    "content_md": "hello",
                    "expected_state": "absent",
                    "expected_sync_seq": 0,
                    "expected_instance_id": other_id,
                },
                headers=headers,
            )
            assert r_inst_abs.status_code == 409
            assert _json_obj(r_inst_abs)["code"] == "INSTANCE_MISMATCH"
            assert win.db.current_sync_seq() == 0

            # 3. Matched delete on absent(0) -> 200 no-op, 0 seq consumed
            r_del_abs = client.delete(
                "/api/v1/diaries/2026-12-14",
                params={
                    "expected_state": "absent",
                    "expected_sync_seq": 0,
                    "expected_instance_id": win_id,
                },
                headers=headers,
            )
            assert r_del_abs.status_code == 200
            assert _json_obj(r_del_abs) == {
                "date": "2026-12-14",
                "deleted": False,
                "resource_state": "absent",
                "sync_seq": 0,
                "instance_id": win_id,
                "deleted_at": None,
                "mirror_status": "synced",
                "mirror_error_code": None,
                "mirror_error": None,
            }
            assert win.db.current_sync_seq() == 0

            # 4. Create -> matched same-content retry (200, 0 seq) -> update -> stale same-content retry (409)
            r_c = client.put(
                "/api/v1/diaries/2026-12-14",
                json={
                    "content_md": "line1\nline2",
                    "expected_state": "absent",
                    "expected_sync_seq": 0,
                    "expected_instance_id": win_id,
                },
                headers=headers,
            )
            assert r_c.status_code == 200
            seq1 = int(_json_obj(r_c)["sync_seq"])

            r_same = client.put(
                "/api/v1/diaries/2026-12-14",
                json={
                    "content_md": "line1\r\nline2",
                    "expected_state": "active",
                    "expected_sync_seq": seq1,
                    "expected_instance_id": win_id,
                },
                headers=headers,
            )
            assert r_same.status_code == 200
            assert _json_obj(r_same)["sync_seq"] == seq1
            assert win.db.current_sync_seq() == seq1

            clk.advance(10)
            r_u = client.put(
                "/api/v1/diaries/2026-12-14",
                json={
                    "content_md": "updated text",
                    "expected_state": "active",
                    "expected_sync_seq": seq1,
                    "expected_instance_id": win_id,
                },
                headers=headers,
            )
            assert r_u.status_code == 200
            seq2 = int(_json_obj(r_u)["sync_seq"])
            assert seq2 > seq1

            # Lost-response retry with stale seq1 & identical "updated text" -> 409, 0 seq bump
            r_stale_same = client.put(
                "/api/v1/diaries/2026-12-14",
                json={
                    "content_md": "updated text",
                    "expected_state": "active",
                    "expected_sync_seq": seq1,
                    "expected_instance_id": win_id,
                },
                headers=headers,
            )
            assert r_stale_same.status_code == 409
            assert _json_obj(r_stale_same)["code"] == "STALE_VERSION"
            assert win.db.current_sync_seq() == seq2

            # Wrong instance with matching seq2 & identical text -> 409 INSTANCE_MISMATCH
            r_inst_same = client.put(
                "/api/v1/diaries/2026-12-14",
                json={
                    "content_md": "updated text",
                    "expected_state": "active",
                    "expected_sync_seq": seq2,
                    "expected_instance_id": other_id,
                },
                headers=headers,
            )
            assert r_inst_same.status_code == 409
            assert _json_obj(r_inst_same)["code"] == "INSTANCE_MISMATCH"
            assert win.db.current_sync_seq() == seq2

            # 5. Soft-delete -> 404 exposes deleted tombstone -> absent(0) rejected -> deleted(seq3) recreates
            clk.advance(10)
            r_del = client.delete(
                "/api/v1/diaries/2026-12-14",
                params={
                    "expected_state": "active",
                    "expected_sync_seq": seq2,
                    "expected_instance_id": win_id,
                },
                headers=headers,
            )
            assert r_del.status_code == 200
            del_obj = _json_obj(r_del)
            assert del_obj["deleted"] is True
            assert del_obj["resource_state"] == "deleted"
            seq3 = int(del_obj["sync_seq"])

            # Delete with stale active(seq2) when already deleted -> 409
            r_del_stale = client.delete(
                "/api/v1/diaries/2026-12-14",
                params={
                    "expected_state": "active",
                    "expected_sync_seq": seq2,
                    "expected_instance_id": win_id,
                },
                headers=headers,
            )
            assert r_del_stale.status_code == 409
            assert cast(dict[str, Any], _json_obj(r_del_stale)["conflict"])["current_state"] == (
                "deleted"
            )

            # Matched delete on deleted(seq3) -> 200 no-op, 0 seq bump
            r_del_idemp = client.delete(
                "/api/v1/diaries/2026-12-14",
                params={
                    "expected_state": "deleted",
                    "expected_sync_seq": seq3,
                    "expected_instance_id": win_id,
                },
                headers=headers,
            )
            assert r_del_idemp.status_code == 200
            assert _json_obj(r_del_idemp)["deleted"] is False
            assert _json_obj(r_del_idemp)["resource_state"] == "deleted"
            assert win.db.current_sync_seq() == seq3

            # GET 404 distinguishes tombstone from absent
            r_404_tomb = client.get("/api/v1/diaries/2026-12-14", headers=headers)
            assert r_404_tomb.status_code == 404
            tomb_404 = _json_obj(r_404_tomb)
            assert tomb_404["resource_state"] == "deleted"
            assert tomb_404["sync_seq"] == seq3
            assert tomb_404["deleted_at"] == del_obj["deleted_at"]

            # PUT with absent(0) on tombstone -> 409; PUT with deleted(seq3) -> 200 recreate
            r_recreate_bad = client.put(
                "/api/v1/diaries/2026-12-14",
                json={
                    "content_md": "recreated",
                    "expected_state": "absent",
                    "expected_sync_seq": 0,
                    "expected_instance_id": win_id,
                },
                headers=headers,
            )
            assert r_recreate_bad.status_code == 409
            assert win.db.current_sync_seq() == seq3

            clk.advance(10)
            r_recreate_ok = client.put(
                "/api/v1/diaries/2026-12-14",
                json={
                    "content_md": "recreated",
                    "expected_state": "deleted",
                    "expected_sync_seq": seq3,
                    "expected_instance_id": win_id,
                },
                headers=headers,
            )
            assert r_recreate_ok.status_code == 200
            seq4 = int(_json_obj(r_recreate_ok)["sync_seq"])
            assert seq4 > seq3

            # 6. External .md edit beats delete -> HTTP DELETE returns deleted=False & active state
            assert win.diary_files is not None
            recreated_entry = win.diary_service.get_diary("2026-12-14")
            assert recreated_entry is not None
            clk.advance(10)
            md_path = win.diary_files.path_for_date(recreated_entry.date)
            md_path.write_text("external survives delete", encoding="utf-8")
            ts = clk.now_utc().timestamp()
            os.utime(md_path, (ts, ts))
            r_resurrect = client.delete(
                "/api/v1/diaries/2026-12-14",
                params={
                    "expected_state": "active",
                    "expected_sync_seq": seq4,
                    "expected_instance_id": win_id,
                },
                headers=headers,
            )
            assert r_resurrect.status_code == 200
            res_body = _json_obj(r_resurrect)
            assert res_body["deleted"] is False
            assert res_body["resource_state"] == "active"
            assert int(res_body["sync_seq"]) > seq4
            assert res_body["deleted_at"] is None
