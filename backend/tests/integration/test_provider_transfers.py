"""Explicit provider transfers. No system vault, real credentials, LAN or user data."""

from __future__ import annotations

import secrets
from collections.abc import Iterator
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any
from unittest.mock import patch

import pytest
from fastapi.testclient import TestClient

from lifeprism.adapters.http.app import create_http_app
from lifeprism.adapters.sync import create_sync_app
from lifeprism.bootstrap import AppContainer
from lifeprism.infra.config import Settings
from lifeprism.shared import InstanceId

ADMIN = "/api/v1/sync/provider-transfers"
LAN = "/sync/v1/provider-transfers"
MODELS = "/api/v1/settings/models"
SAMPLE = "fictional-in-memory-credential"


@dataclass
class Vault:
    items: dict[str, str] = field(default_factory=dict[str, str])
    reads: int = 0

    def read(self, ref: str) -> str:
        self.reads += 1
        return self.items[ref]

    def write(self, ref: str, secret: str) -> None:
        self.items[ref] = secret

    def delete(self, ref: str) -> None:
        del self.items[ref]


@dataclass
class Clock:
    seconds: int = 0

    def now_utc(self) -> datetime:
        return datetime(2026, 12, 21, tzinfo=UTC) + timedelta(seconds=self.seconds)


def pair(app: AppContainer, name: str) -> tuple[str, dict[str, str]]:
    service = app.pairing_service
    claimed = service.claim_challenge(
        pair_code=service.create_challenge().pair_code,
        display_name="Phone",
        peer_instance_id=InstanceId(name),
    )
    return claimed.peer.peer_id, {"Authorization": f"Bearer {claimed.bearer_token}"}


@dataclass
class Rig:
    app: AppContainer
    pc: TestClient
    phone: TestClient
    clock: Clock
    vault: Vault
    peer: str
    headers: dict[str, str]

    def offer(self, *, keys: bool = True) -> dict[str, str]:
        response = self.pc.post(
            ADMIN,
            json={
                "peer_id": self.peer,
                "instance_id": self.app.instance_id,
                "revision": 1,
                "provider_ids": ["cloud"],
                "include_keys": keys,
            },
        )
        assert response.status_code == 201, response.text
        assert SAMPLE not in response.text
        return {"grant_id": response.json()["grant_id"]}


@pytest.fixture
def rig(tmp_path: Path) -> Iterator[Rig]:
    clock, vault = Clock(), Vault()
    local_token = secrets.token_urlsafe(24)
    with AppContainer.build(Settings.for_testing(tmp_path), clock=clock) as app:
        app.models.vault = vault
        with (
            TestClient(
                create_http_app(app, local_api_token=local_token),
                base_url="http://127.0.0.1",
                headers={"X-LifePrism-Token": local_token},
            ) as pc,
            TestClient(create_sync_app(app), base_url="https://testserver") as phone,
        ):
            peer, headers = pair(app, "ios#paired")
            provider = dict(
                id="cloud",
                name="DeepSeek",
                adapter="openai",
                base_url="https://api.deepseek.com",
                models=[dict(name="model-one", temperature=None, max_tokens=512)],
                timeout=60,
                retries=1,
            )
            body = dict(
                instance_id=app.instance_id,
                revision=0,
                credential=dict(provider_id="cloud", key=SAMPLE),
                config=dict(
                    providers=[
                        provider,
                        dict(
                            provider, id="local", name="local", base_url="http://127.0.0.1:8080/v1"
                        ),
                    ],
                    default_model=None,
                    classification_model=None,
                ),
            )
            assert pc.put(MODELS, json=body).status_code == 200
            yield Rig(app, pc, phone, clock, vault, peer, headers)


def test_claim_is_explicit_bound_to_one_peer_and_consumed_once(rig: Rig) -> None:
    grant = rig.offer()
    _, other = pair(rig.app, "ios#other")
    assert rig.phone.get(LAN + "/pending").status_code == 401
    assert rig.phone.get(LAN + "/pending", headers=other).json() is None
    assert rig.phone.post(LAN + "/claim", json=grant, headers=other).status_code == 404
    preview = rig.phone.get(LAN + "/pending", headers=rig.headers)
    assert preview.headers["cache-control"] == "no-store"
    assert SAMPLE not in preview.text
    assert "127.0.0.1" not in preview.text
    assert [p["id"] for p in preview.json()["providers"]] == ["cloud"]
    assert preview.json()["include_keys"] is True
    assert rig.vault.reads == 0
    assert (
        rig.phone.post(
            "http://testserver" + LAN + "/claim", json=grant, headers=rig.headers
        ).status_code
        == 403
    )
    assert (
        rig.phone.post(
            LAN + "/claim", json={**grant, "include_keys": True}, headers=rig.headers
        ).status_code
        == 422
    )
    assert rig.vault.reads == 0

    def once(_: int) -> tuple[int, dict[str, Any]]:
        response = rig.phone.post(LAN + "/claim", json=grant, headers=rig.headers)
        if response.status_code == 200:
            assert response.headers["cache-control"] == "no-store"
        else:
            assert SAMPLE not in response.text
        return response.status_code, response.json()

    with ThreadPoolExecutor(4) as pool:
        outputs = list(pool.map(once, range(4)))
    accepted = [v for code, v in outputs if code == 200]
    assert len(accepted) == 1
    assert accepted[0]["keys"] == {"cloud": SAMPLE}
    assert accepted[0]["offer"] == preview.json()
    assert rig.vault.reads == 1
    assert rig.phone.get(LAN + "/pending", headers=rig.headers).json() is None
    assert rig.pc.get(ADMIN + "/" + rig.peer).json()["state"] == "claimed"
    assert rig.phone.post(LAN + "/confirm", json=grant, headers=rig.headers).is_success
    assert rig.pc.get(ADMIN + "/" + rig.peer).json()["state"] == "imported"
    assert SAMPLE not in rig.pc.get(ADMIN + "/" + rig.peer).text
    assert SAMPLE not in rig.pc.get(MODELS).text
    assert SAMPLE not in str(rig.app.preferences.read("models.v1"))


@pytest.mark.parametrize(
    "action", ["expired", "declined", "revoked", "unpair", "superseded", "changed"]
)
def test_invalidation_precedes_vault_access(rig: Rig, action: str) -> None:
    grant = rig.offer()
    if action == "expired":
        rig.clock.seconds += 121
    elif action == "declined":
        assert rig.phone.post(LAN + "/decline", headers=rig.headers, json=grant).is_success
    elif action == "revoked":
        assert rig.pc.post(ADMIN + "/revoke", json={"peer_id": rig.peer, **grant}).is_success
    elif action == "unpair":
        assert rig.pc.delete("/api/v1/sync/pairing/peers/" + rig.peer).is_success
        _, headers = pair(rig.app, "ios#paired")
        assert rig.phone.get(LAN + "/pending", headers=headers).json() is None
    elif action == "superseded":
        fresh = rig.offer(keys=False)
        assert fresh != grant
        assert (
            rig.pc.post(ADMIN + "/revoke", json={"peer_id": rig.peer, **grant}).status_code == 409
        )
    elif action == "changed":
        config = rig.pc.get(MODELS).json()
        config.pop("secured")
        assert rig.pc.put(
            MODELS, json={**config, "credential": {"provider_id": "cloud", "key": "changed"}}
        ).is_success
    r = rig.phone.post(LAN + "/claim", headers=rig.headers, json=grant)
    assert r.status_code in (401, 404, 409)
    assert SAMPLE not in r.text
    assert rig.vault.reads == 0


def test_errors_do_not_echo_payloads_or_dump_secrets(rig: Rig) -> None:
    grant = rig.offer()
    bad = {"grant_id": grant["grant_id"], "keys": {"cloud": SAMPLE}}
    for result in (
        rig.pc.post(ADMIN, json=bad),
        rig.phone.post(LAN + "/claim", headers=rig.headers, json=bad),
    ):
        assert result.status_code == 422
        assert SAMPLE not in result.text
    too_large = rig.phone.post(LAN + "/claim", headers=rig.headers, json={"grant_id": "z" * 5000})
    assert too_large.status_code == 413
    assert rig.vault.reads == 0
    with patch.object(rig.vault, "read", side_effect=RuntimeError(SAMPLE)):
        error = rig.phone.post(LAN + "/claim", headers=rig.headers, json=grant)
    assert error.status_code == 409
    assert SAMPLE not in error.text
    assert rig.phone.post(LAN + "/claim", headers=rig.headers, json=grant).status_code == 409
    assert rig.vault.reads == 0


@pytest.mark.parametrize(
    "urls",
    [
        ["https://localhost/v1", "https://[::1]", "https://192.168.10.2/v1", "https://nas.local"],
        ["https://my-asr.example.org/v1"],
    ],
)
def test_local_addresses_are_not_exported(rig: Rig, urls: list[str]) -> None:
    with patch(
        "lifeprism.infra.provider_transfer.socket.getaddrinfo",
        return_value=[
            (2, 1, 6, "", ("10.10.0.5", 443)),
            (2, 1, 6, "", ("8.8.8.8", 443)),
        ],
    ):
        for url in urls:
            current = rig.pc.get(MODELS).json()
            current.pop("secured")
            current["config"]["providers"][1]["base_url"] = url
            response = rig.pc.put(MODELS, json={**current, "credential": None})
            assert response.is_success, response.text
            result = rig.pc.post(
                ADMIN,
                json=dict(
                    peer_id=rig.peer,
                    instance_id=rig.app.instance_id,
                    revision=response.json()["revision"],
                    provider_ids=["local"],
                    include_keys=True,
                ),
            )
            assert result.status_code == 400
    assert rig.phone.get(LAN + "/pending", headers=rig.headers).json() is None
    assert rig.vault.reads == 0


def test_no_implicit_secrets_or_local_providers(rig: Rig) -> None:
    body = dict(
        peer_id=rig.peer, instance_id=rig.app.instance_id, revision=1, provider_ids=["cloud"]
    )
    for ids in (["local"], ["cloud", "local"], ["unknown"], ["cloud", "cloud"], []):
        assert rig.pc.post(
            ADMIN, json={**body, "provider_ids": ids, "include_keys": False}
        ).status_code in (400, 422)
    assert rig.pc.post(ADMIN, json={**body, "revision": 0, "include_keys": True}).status_code == 409
    assert (
        rig.pc.post(ADMIN, json={**body, "peer_id": "unpaired", "include_keys": True}).status_code
        == 404
    )
    assert rig.pc.post(ADMIN, json=body).status_code == 422
    grant = rig.offer(keys=False)
    r = rig.phone.post(LAN + "/claim", headers=rig.headers, json=grant)
    assert r.status_code == 200
    assert r.json()["keys"] == {}
    assert SAMPLE not in r.text
    assert rig.vault.reads == 0


@pytest.mark.parametrize("keys", [False, True])
def test_multiple_services_only_export_selected_credentials_and_no_defaults(
    rig: Rig, keys: bool
) -> None:
    current = rig.pc.get(MODELS).json()
    current.pop("secured")
    config = current["config"]
    template = config["providers"][0]
    config["providers"].extend(
        [
            dict(template, id="empty", name="OpenAI", base_url="https://api.openai.com/v1"),
            dict(
                template,
                id="private",
                name="Private",
                adapter="anthropic",
                base_url="https://api.anthropic.com",
            ),
        ]
    )
    config["default_model"] = {"provider_id": "cloud", "model": "model-one"}
    config["classification_model"] = {"provider_id": "private", "model": "model-one"}
    excluded = "fictional-unselected-credential"
    saved = rig.pc.put(
        MODELS, json={**current, "credential": {"provider_id": "private", "key": excluded}}
    )
    assert saved.is_success
    assert set(saved.json()["secured"]) == {"cloud", "private"}
    grant = rig.pc.post(
        ADMIN,
        json={
            "peer_id": rig.peer,
            "instance_id": rig.app.instance_id,
            "revision": saved.json()["revision"],
            "provider_ids": ["empty", "cloud"],
            "include_keys": keys,
        },
    )
    assert grant.status_code == 201
    preview = rig.phone.get(LAN + "/pending", headers=rig.headers)
    assert preview.status_code == 200
    assert rig.vault.reads == 0
    assert SAMPLE not in preview.text
    assert preview.json()["include_keys"] is keys
    providers = preview.json()["providers"]
    assert [(p["id"], p["includes_key"]) for p in providers] == [("empty", False), ("cloud", keys)]
    response = rig.phone.post(
        LAN + "/claim", json={"grant_id": grant.json()["grant_id"]}, headers=rig.headers
    )
    assert response.status_code == 200
    assert response.json() == {"offer": preview.json(), "keys": {"cloud": SAMPLE} if keys else {}}
    for omitted in (excluded, "api.anthropic.com", "default_model", "classification_model"):
        assert omitted not in response.text
    assert rig.vault.reads == int(keys)
