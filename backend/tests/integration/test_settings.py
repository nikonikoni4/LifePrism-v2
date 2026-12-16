from __future__ import annotations

import json
import threading
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from unittest.mock import patch

import pytest
from fastapi.testclient import TestClient

from lifeprism.adapters.http.app import create_http_app
from lifeprism.adapters.http.schemas import SyncHostRuntimeInfo
from lifeprism.bootstrap import AppContainer
from lifeprism.infra.config import Settings
from lifeprism.runtime import RuntimeConfig, running_backend
from lifeprism.shared import ValidationError

BASE = "/api/v1/settings"


@dataclass
class MemoryVault:
    keys: dict[str, str] = field(default_factory=dict[str, str])

    def read(self, ref: str) -> str:
        return self.keys[ref]

    def write(self, ref: str, secret: str) -> None:
        self.keys[ref] = secret

    def delete(self, ref: str) -> None:
        del self.keys[ref]


def config(instance: str, url: str) -> dict[str, Any]:
    provider = dict(
        id="demo",
        name="demo",
        adapter="custom",
        base_url=url,
        models=[
            dict(name="model-one", temperature=0.3, max_tokens=256),
            dict(name="model-two", temperature=None, max_tokens=128),
        ],
        timeout=5,
        retries=1,
    )
    return dict(
        instance_id=instance,
        revision=0,
        config=dict(
            providers=[provider],
            default_model=dict(provider_id="demo", model="model-one"),
            classification_model=dict(provider_id="demo", model="model-two"),
        ),
        credential=dict(provider_id="demo", key="only-in-memory"),
    )


def test_windows_credentials_stay_on_this_machine() -> None:
    from lifeprism.infra.llm import WindowsVault

    with patch("keyring.backends.Windows.WinVaultKeyring") as backend:
        WindowsVault().write("demo", "only-in-memory")
        assert backend.return_value.persist == "local_machine"
        backend.return_value.set_password.assert_called_once_with(
            "LifePrism/demo", "api-key", "only-in-memory"
        )


def test_local_settings_secrets_and_cas(tmp_path: Path) -> None:
    settings = Settings.for_testing(tmp_path)
    vault = MemoryVault()
    with AppContainer.build(settings) as app:
        app.models.vault = vault
        with TestClient(
            create_http_app(app, allow_insecure_no_auth=True, allowed_hosts=("testserver",))
        ) as client:
            data = config(app.instance_id, "https://example.org/v1")
            route = BASE + "/models"
            invalid = client.put(route, json={**data, "other": 42})
            assert invalid.status_code == 422
            assert "only-in-memory" not in invalid.text
            result = client.put(route, json=data)
            assert result.status_code == 200
            assert result.json()["secured"] == ["demo"]
            assert "only-in-memory" not in result.text
            assert client.put(route, json=data).status_code == 409
            assert "only-in-memory" not in str(app.preferences.read("models.v1"))
            data.update(revision=1, credential=None)
            p = data["config"]["providers"][0]
            p["base_url"] = "https://new.example.org/v1"
            assert client.put(route, json=data).status_code == 400
            assert (
                client.post(
                    route + "/probe",
                    json=dict(
                        provider=p,
                        instance_id=app.instance_id,
                        revision=1,
                        model=None,
                        action="list",
                        credential=None,
                    ),
                ).status_code
                == 400
            )
            p["base_url"] = "https://example.org/v1"
            data["config"]["providers"] = []
            assert client.put(route, json=data).status_code == 422
            assert client.get(BASE + "/storage").json()["database_bytes"] > 0
            app.preferences.record("test phone", "push", 409)
            assert client.get(BASE + "/history").json()["events"][0]["status"] == 409
            assert "sync_history.v1" not in app.sync_store.registered_tables
    with AppContainer.build(settings) as app:
        app.models.vault = vault
        with TestClient(
            create_http_app(app, allow_insecure_no_auth=True, allowed_hosts=("testserver",))
        ) as client:
            assert client.get(route).json() == result.json()
            data["config"]["providers"] = [p]
            data["credential"] = dict(provider_id="demo", key="replacement")
            assert client.put(route, json=data).status_code == 200
            assert list(vault.keys.values()) == ["replacement"]
            data.update(revision=2, credential=dict(provider_id="demo", key=None))
            assert client.put(route, json=data).json()["secured"] == []
            assert not vault.keys
            data.update(revision=3, credential=dict(provider_id="demo", key="another-key"))
            assert client.put(route, json=data).status_code == 200
            data.update(revision=4, credential=None)
            data["config"]["providers"] = []
            data["config"].update(default_model=None, classification_model=None)
            assert client.put(route, json=data).status_code == 200
            assert not vault.keys


def test_providers_against_local_http(tmp_path: Path) -> None:
    calls: list[tuple[str, dict[str, Any]]] = []

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            self.reply({"data": [{"id": "model-two"}, {"id": "model-one"}]})

        def do_POST(self) -> None:
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            calls.append((self.path, body))
            if self.path.endswith("/messages"):
                assert self.headers["x-api-key"] == "only-in-memory"
                self.reply({"content": [{"text": "OK"}]})
                return
            assert self.headers["Authorization"] == "Bearer only-in-memory"
            self.reply(
                {
                    "id": "chatcmpl-test",
                    "object": "chat.completion",
                    "created": 100,
                    "model": body["model"],
                    "choices": [
                        {
                            "index": 0,
                            "message": {"role": "assistant", "content": "OK"},
                            "finish_reason": "stop",
                        }
                    ],
                    "usage": {"prompt_tokens": 3, "completion_tokens": 1, "total_tokens": 4},
                }
            )

        def reply(self, data: dict[str, Any]) -> None:
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps(data).encode())

    with (
        ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server,
        AppContainer.build(Settings.for_testing(tmp_path)) as app,
    ):
        app.models.vault = MemoryVault()
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            with TestClient(
                create_http_app(app, allow_insecure_no_auth=True, allowed_hosts=("testserver",))
            ) as client:
                data = config(app.instance_id, f"http://127.0.0.1:{server.server_port}/v1")
                assert client.put(BASE + "/models", json=data).status_code == 200
                assert app.models.complete("prompt") == "OK"
                assert app.models.complete("prompt", classification=True) == "OK"
                assert [c[1]["model"] for c in calls] == ["model-one", "model-two"]
                assert calls[0][1]["temperature"] == 0.3
                assert "temperature" not in calls[1][1]
                p = data["config"]["providers"][0]
                probe = dict(
                    instance_id=app.instance_id,
                    revision=1,
                    provider=p,
                    credential=None,
                    action="list",
                    model=None,
                )
                url = BASE + "/models/probe"
                assert client.post(url, json=probe).json()["models"] == ["model-one", "model-two"]
                probe.update(credential=data["credential"], action="test", model="model-two")
                for adapter in ("openai", "anthropic"):
                    p["adapter"] = adapter
                    r = client.post(url, json=probe)
                    assert r.status_code == 200, r.text
                    assert r.json()["models"] == []
                assert calls[-2][0] == "/v1/chat/completions"
                assert calls[-1][0] == "/v1/messages"
                with patch.object(
                    app.models.gateway, "complete", side_effect=RuntimeError("only-in-memory")
                ) as fail:
                    with pytest.raises(ValidationError, match="请求超时"):
                        app.models.complete("test")
                    assert fail.call_count == 2
        finally:
            server.shutdown()
            thread.join()


def test_qr_and_isolation(tmp_path: Path) -> None:
    with AppContainer.build(Settings.for_testing(tmp_path)) as app:
        host = SyncHostRuntimeInfo(
            enabled=True, port=443, lan_addresses=("192.168.1.12",), tls_fingerprint="a" * 64
        )
        with TestClient(
            create_http_app(
                app, allow_insecure_no_auth=True, allowed_hosts=("testserver",), sync_host_info=host
            )
        ) as client:
            url = BASE + "/pair?address="
            assert client.post(url + "outside.example").status_code == 400
            r = client.post(url + "192.168.1.12")
            assert r.status_code == 200, r.text
            assert r.json()["png"].startswith("iVBOR")
            assert r.headers["cache-control"] == "no-store"
            assert r.json()["pair_code"]


def test_capture_settings_survive_restart(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    from lifeprism.contexts.activity.application import Sample
    from lifeprism.shared import ClockPort

    created: list[ClockPort] = []
    updated = threading.Event()

    class Source:
        def __init__(self, clock: ClockPort):
            self.clock = clock
            created.append(clock)

        def sample(self, *, active: bool, timeout_ms: int) -> Sample:
            if timeout_ms == 90_000:
                updated.set()
            return Sample(1000, 0, None, self.clock.now_utc())

        def close(self) -> None:
            pass

    import httpx

    monkeypatch.setattr("lifeprism.runtime.WindowsActivitySource", Source)
    cfg = RuntimeConfig(settings=Settings.for_testing(tmp_path), sync_enabled=False)
    opts = dict(enabled=True, interval=2, idle_seconds=90)
    for first in (True, False):
        with (
            running_backend(cfg) as (_, endpoints),
            httpx.Client(
                base_url=endpoints.local_url,
                headers={"X-LifePrism-Token": endpoints.local_api_token},
                trust_env=False,
            ) as client,
        ):
            url = BASE + "/capture"
            if first:
                assert client.get(url).json()["status"] == "paused"
                initial = dict(enabled=True, interval=10, idle_seconds=180)
                assert client.put(url, json=initial).status_code == 200
                assert client.put(url, json=opts).status_code == 200
                assert updated.wait(timeout=2)
                assert len(created) == 1
            assert client.get(url).json()["config"] == opts
            if not first:
                opts["enabled"] = False
                assert client.put(url, json=opts).json()["status"] == "paused"
