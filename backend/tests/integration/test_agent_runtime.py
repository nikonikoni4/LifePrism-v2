from __future__ import annotations

import asyncio
import json
import secrets
from collections.abc import AsyncIterator
from pathlib import Path
from typing import Any
from unittest.mock import patch

import httpx
import pytest
from fastapi.testclient import TestClient

from lifeprism.adapters.agent import AgentRuntime
from lifeprism.adapters.http.app import create_http_app
from lifeprism.bootstrap import AppContainer
from lifeprism.infra.config import Settings
from lifeprism.infra.llm import Gateway
from lifeprism.infra.llm.stream import TokenUsage, stream_text
from lifeprism.infra.preferences import ModelConfig, ModelUpdate, ProviderConfig


def test_deepseek_anthropic_uses_versioned_messages_for_both_probe_and_chat() -> None:
    model = ModelConfig(name="deepseek-flash", temperature=None, max_tokens=1024)
    provider = ProviderConfig(
        id="ds",
        name="DeepSeek",
        adapter="anthropic",
        base_url="https://api.deepseek.com/anthropic",
        models=[model],
        timeout=5,
        retries=0,
    )
    calls: list[str] = []

    def reply(request: httpx.Request) -> httpx.Response:
        calls.append(str(request.url))
        assert json.loads(request.content)["model"] == "deepseek-flash"
        assert request.headers["x-api-key"] == "test-only"
        return httpx.Response(
            200,
            json={
                "content": [
                    {"type": "thinking", "thinking": "internal"},
                    {"type": "text", "text": "完成"},
                ]
            },
        )

    async def chat() -> str:
        messages = [{"role": "user", "content": "你好"}]
        with patch.object(
            httpx.AsyncHTTPTransport,
            "handle_async_request",
            side_effect=reply,
        ):
            return "".join(
                [
                    chunk
                    async for chunk in stream_text(
                        provider, model, "test-only", TokenUsage(), messages
                    )
                ]
            )

    url = "https://api.deepseek.com/anthropic/v1/messages"
    assert asyncio.run(chat()) == "完成"
    assert calls == [url]
    with patch.object(httpx.HTTPTransport, "handle_request", side_effect=reply):
        assert Gateway().complete(provider, model, "test-only", "你好") == "完成"
    assert calls == [url, url]


def configure(app: AppContainer, adapter: str) -> None:
    app.models.save(
        ModelUpdate.model_validate(
            {
                "instance_id": app.instance_id,
                "revision": 0,
                "credential": None,
                "config": {
                    "default_model": {"provider_id": "p", "model": "chat"},
                    "classification_model": None,
                    "providers": [
                        {
                            "id": "p",
                            "name": "demo",
                            "adapter": adapter,
                            "base_url": "https://model.invalid/v1",
                            "models": [{"name": "chat", "max_tokens": 200, "temperature": None}],
                            "timeout": 5,
                            "retries": 1,
                        }
                    ],
                },
            }
        )
    )


@pytest.mark.parametrize("adapter", ["openai", "custom", "anthropic"])
def test_http_chat(tmp_path: Path, adapter: str) -> None:
    requests: list[dict[str, Any]] = []

    async def provider(_: object, request: httpx.Request) -> httpx.Response:
        requests.append(json.loads(request.content))
        anthropic = adapter == "anthropic"
        assert request.url.path == ("/v1/messages" if anthropic else "/v1/chat/completions")
        events = [
            {"type": "content_block_delta", "delta": {"type": "text_delta", "text": s}}
            if anthropic
            else {"choices": [{"delta": {"content": s}}]}
            for s in ["你", "好"]
        ]
        stream = "".join(f"data: {json.dumps(part)}\n\n" for part in events)
        if len(requests) != 2:
            if anthropic:
                stream = (
                    'data: {"type":"message_start","message":{"usage":{"input_tokens":10}}}\n\n'
                    + stream
                )
                stream += 'data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":2}}\n\n'
            else:
                stream += 'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\n'
                stream += (
                    'data: {"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":2}}\n\n'
                )
            stream += 'data: {"type":"message_stop"}\n\n' if anthropic else "data: [DONE]\n\n"
        return httpx.Response(200, content=stream, headers={"content-type": "text/event-stream"})

    with (
        AppContainer.build(Settings.for_testing(tmp_path)) as app,
        patch.object(httpx.AsyncHTTPTransport, "handle_async_request", provider),
    ):
        configure(app, adapter)
        token = secrets.token_urlsafe(24)
        api = create_http_app(app, local_api_token=token, allowed_hosts=("testserver",))
        with TestClient(api) as client:
            path = "/api/v1/chat/"
            assert client.get(path + "history").status_code == 401
            client.headers["X-LifePrism-Token"] = token
            assert client.get(path + "history").json()["turns"] == []
            assert {route for route in api.openapi()["paths"] if route.startswith(path)} == {
                path + "history",
                path + "send",
                path + "stop",
            }
            data: dict[str, Any] = dict(
                instance_id=app.instance_id,
                run_id="m1",
                question="你好",
                revision=1,
                reference="引文",
            )
            for override, status in [
                ({"session_id": "other"}, 422),
                ({"instance_id": "wrong"}, 409),
                ({"revision": 2}, 409),
                ({"question": "文" * 17000}, 400),
            ]:
                assert client.post(path + "send", json=data | override).status_code == status
            assert not requests

            def send() -> list[dict[str, Any]]:
                response = client.post(path + "send", json=data)
                assert response.status_code == 200, response.text
                return [
                    json.loads(line[6:])
                    for line in response.iter_lines()
                    if line.startswith("data: ")
                ]

            result = send()
            assert [r["delta"] for r in result if "delta" in r] == ["你", "好"]
            assert result[-1]["result"]["answer"] == "你好"
            assert send() == [result[-1]]
            assert len(requests) == 1
            with app.db.read() as conn:
                assert tuple(
                    conn.execute("SELECT input_tokens,output_tokens FROM chat_runs").fetchone()
                ) == (10, 2)
            data.update(run_id="m2", question="继续", reference=None)
            assert send()[-1]["result"]["state"] == "failed"
            data.update(run_id="m3", retry_of="m2")
            assert send()[-1]["result"]["state"] == "completed"
            assert len(requests) == 3
            assert requests[1] == requests[2]
            messages = requests[-1]["messages"]
            if adapter == "anthropic":
                assert "小屿" in requests[-1]["system"]
            else:
                assert messages[0]["role"] == "system"
            assert "引文" in messages[-3]["content"]
            assert messages[-2] == {"role": "assistant", "content": "你好"}
            rows = client.get(path + "history").json()["turns"]
            assert len(rows) == 2
            assert "session_id" not in rows[0]
            assert (
                client.get(path + "history", params={"before": rows[-1]["seq"]}).json()["turns"]
                == rows[:1]
            )


def test_stop_cancels_inference_and_shutdown_isolated(tmp_path: Path) -> None:
    async def exercise(app: AppContainer) -> None:
        runtime = AgentRuntime(app.chat, app.models)
        a, b = app.chat.create("a"), app.chat.create("b")
        stopped: list[str] = []

        async def hang(*args: Any) -> AsyncIterator[str]:
            question: str = args[-1][-1]["content"]
            try:
                yield "partial"
                await asyncio.Event().wait()
            finally:
                stopped.append(question)

        with patch("lifeprism.adapters.agent.stream_text", hang):
            _, one = await runtime.start(a, "1", "one", None, None, 1)
            _, two = await runtime.start(b, "2", "two", None, None, 1)
            assert one is not None
            assert two is not None
            async with asyncio.timeout(3):
                assert await one.chunks.get() == "partial"
                assert await two.chunks.get() == "partial"
                assert (await runtime.stop(a, "1")).state == "cancelled"
                assert stopped == ["one"]
                assert app.chat.history(b)[0].state == "running"
                await runtime.close()
                assert stopped == ["one", "two"]
            assert app.chat.history(b)[0].state == "interrupted"
            assert not app.chat.history(a)[0].answer
            assert not runtime.active

    with AppContainer.build(Settings.for_testing(tmp_path)) as app:
        configure(app, "openai")
        asyncio.run(exercise(app))
