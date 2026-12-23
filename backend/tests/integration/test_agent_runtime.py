from __future__ import annotations

import asyncio
import json
import secrets
from base64 import b64encode
from collections.abc import AsyncIterator
from datetime import UTC, datetime
from pathlib import Path
from typing import Any
from unittest.mock import patch

import httpx
import pytest
from fastapi.testclient import TestClient

from lifeprism.adapters.agent import AgentRuntime
from lifeprism.adapters.agent.sessions import open_session
from lifeprism.adapters.http.app import create_http_app
from lifeprism.bootstrap import AppContainer
from lifeprism.infra.config import Settings
from lifeprism.infra.llm import Gateway
from lifeprism.infra.llm.stream import (
    ChatTextDelta,
    ChatToolCall,
    ChatTurnResult,
    TokenUsage,
    stream_text,
)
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


def configure(app: AppContainer, adapter: str, *, retries: int = 1) -> None:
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
                            "retries": retries,
                        }
                    ],
                },
            }
        )
    )


@pytest.mark.parametrize("adapter", ["openai", "anthropic"])
def test_chat_image_history_and_model_projection(tmp_path: Path, adapter: str) -> None:
    requests: list[dict[str, Any]] = []
    urls = [b64encode(b"\xff\xd8\xff" + name + b"\xff\xd9").decode() for name in (b"one", b"two")]

    async def provider(_: object, request: httpx.Request) -> httpx.Response:
        requests.append(json.loads(request.content))
        stream = (
            'data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"ok"}}\n\n'
            'data: {"type":"message_stop"}\n\n'
            if adapter == "anthropic"
            else 'data: {"choices":[{"delta":{"content":"ok"}}]}\n\ndata: [DONE]\n\n'
        )
        return httpx.Response(200, content=stream, headers={"content-type": "text/event-stream"})

    with patch.object(httpx.AsyncHTTPTransport, "handle_async_request", provider):
        for index in range(2):
            with AppContainer.build(Settings.for_testing(tmp_path)) as app:
                if not index:
                    configure(app, adapter)
                token = secrets.token_urlsafe(24)
                api = create_http_app(app, local_api_token=token, allowed_hosts=("testserver",))
                with TestClient(api, headers={"X-LifePrism-Token": token}) as client:
                    payload: dict[str, Any] = dict(
                        instance_id=app.instance_id,
                        question="比较" if not index else "上一张呢",
                        run_id="pic" if not index else "follow",
                        revision=1,
                    )
                    if not index:
                        for invalid in [["invalid"], urls * 3]:
                            bad = client.post(
                                "/api/v1/chat/send", json=payload | {"images": invalid}
                            )
                            assert bad.status_code in (400, 422)
                            assert urls[0] not in bad.text
                        payload["images"] = urls
                    sent = client.post("/api/v1/chat/send", json=payload)
                    assert sent.is_success
                    assert urls[0] not in sent.text
                    turns = client.get("/api/v1/chat/history").json()["turns"]
                    assert len(turns) == index + 1
                    assert turns[-1]["state"] == "completed", turns
                    assert len(turns[0]["image_ids"]) == 2
                    assert urls[0] not in str(trace_rows(tmp_path))
                    content = next(m for m in requests[-1]["messages"] if m["role"] == "user")[
                        "content"
                    ]
                    assert content[-1]["text"].split("\n\n")[0] == "比较"
                    assert ("<environment>" in content[-1]["text"]) == (index == 0)
                    if adapter == "anthropic":
                        assert [b["source"]["data"] for b in content[:2]] == urls
                    else:
                        assert [b["image_url"]["url"].split(",")[1] for b in content[:2]] == urls


class FixedClock:
    """Keep request payload comparisons stable across retries and restarts."""

    def now_utc(self) -> datetime:
        return datetime(2026, 12, 21, 12, tzinfo=UTC)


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
        AppContainer.build(Settings.for_testing(tmp_path), clock=FixedClock()) as app,
        patch.object(httpx.AsyncHTTPTransport, "handle_async_request", provider),
    ):
        configure(app, adapter)
        token = secrets.token_urlsafe(24)
        api = create_http_app(app, local_api_token=token, allowed_hosts=("testserver",))
        with TestClient(api) as client:
            path = "/api/v1/chat/"
            assert client.get(path + "history").status_code == 401
            monitor_url = "/api/v1/settings/agent-monitor"
            window = {"start": 0, "end": 4102444800000}
            assert client.post(monitor_url, json=window).status_code == 401
            client.headers["X-LifePrism-Token"] = token
            empty = client.post(monitor_url, json=window).json()
            assert empty["totals"]["total"] == 0
            assert empty["totals"]["input_tokens"] is None
            assert client.post(monitor_url, json={"start": 2, "end": 1}).status_code == 400
            assert client.get(path + "history").json()["turns"] == []
            local = app.chat.create("unpublished")
            hidden = client.get(path + "history", params={"session_id": local})
            assert hidden.status_code == 409
            assert {route for route in api.openapi()["paths"] if route.startswith(path)} == {
                path + "history",
                path + "send",
                path + "settings",
                path + "stop",
                path + "decision",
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
            metrics = client.post(monitor_url, json=window).json()
            assert metrics["totals"]["total"] == 3
            assert metrics["totals"]["failed"] == 1
            assert metrics["totals"]["completed"] == 2
            assert metrics["by_tool"] == []
            assert [r["attempt"] for r in metrics["runs"]] == [2, 1, 1]
            assert [r["number"] for r in metrics["runs"]] == [2, 2, 1]
            assert metrics["runs"][1]["failure"] == "request.disconnected"
            assert not any(t in str(metrics) for t in ("你好", "引文", "继续", "test-only"))
            assert requests[1] == requests[2]
            messages = requests[-1]["messages"]
            if adapter == "anthropic":
                assert "小屿" in requests[-1]["system"]
            else:
                assert messages[0]["role"] == "system"
            assert "引文" in messages[-3]["content"]
            system = requests[-1]["system"] if adapter == "anthropic" else messages[0]["content"]
            assert "你是一个个人助手" not in system
            assert "本机当前时间" not in system
            assert "<environment>" not in messages[-3]["content"]
            assert "当前运行平台\uff1aWindows" in messages[-1]["content"]
            assert "<environment>" not in str(trace_rows(tmp_path))
            assert messages[-2] == {"role": "assistant", "content": "你好"}
            rows = client.get(path + "history").json()["turns"]
            assert len(rows) == 2
            assert "session_id" not in rows[0]
            assert (
                client.get(path + "history", params={"before": rows[-1]["seq"]}).json()["turns"]
                == rows[:1]
            )


def run_with_tools(app: AppContainer, run_id: str = "r1") -> None:
    async def exercise() -> None:
        runtime = AgentRuntime(
            app.chat,
            app.models,
            app.chat_settings,
            app.settings.paths.agent_dir,
            app.chat_monitor,
            clock=FixedClock(),
        )
        _, execution = await runtime.start("default", run_id, "测试工具", None, None, 1)
        assert execution
        assert execution.task
        await execution.task
        await runtime.close()

    asyncio.run(exercise())


def test_empty_file_does_not_break_followup_or_later_writes(tmp_path: Path) -> None:
    requests: list[list[dict[str, Any]]] = []

    async def reply(*args: Any) -> AsyncIterator[ChatTurnResult]:
        requests.append(args[4])
        steps = [
            [
                ChatToolCall("a", "agent_list_files", "{}"),
                ChatToolCall("b", "agent_read_file", '{"path":"AGENTS.md"}'),
            ],
            [ChatToolCall("c", "agent_write_file", '{"path":"note","content":"abc"}')],
            [ChatToolCall("d", "agent_edit_file", '{"path":"note","old_text":"b","new_text":"z"}')],
        ]
        if len(requests) <= len(steps):
            yield ChatTurnResult("", steps[len(requests) - 1])
        else:
            yield ChatTurnResult("完成")

    with (
        AppContainer.build(Settings.for_testing(tmp_path)) as app,
        patch("lifeprism.adapters.agent.stream_chat", reply),
    ):
        configure(app, "openai")
        paths = app.settings.paths
        paths.agent_dir.mkdir(exist_ok=True)
        paths.agents_md_path.write_bytes(b"")
        run_with_tools(app)
        run = app.chat_monitor.page("2000", "2100", None, None, 0, 1).runs[0]
        assert run.state == "completed", run
        assert len(requests) == 4
        assert [msg["tool_call_id"] for msg in requests[1][-2:]] == ["a", "b"]
        assert "0 字节" in requests[1][-1]["content"]
        assert [call.outcome for call in run.calls] == ["success"] * 4
        assert paths.agents_md_path.read_bytes() == b""
        assert (paths.agent_dir / "note").read_bytes() == b"azc"
        assert app.chat.history("default")[0].answer == "完成"


def trace_rows(root: Path) -> list[dict[str, Any]]:
    files = list((root / "session" / "chat").glob("*.jsonl"))
    assert len(files) == 1
    return [json.loads(line) for line in files[0].read_text(encoding="utf-8").splitlines()]


def test_legacy_import_once_and_failed_turn_not_replayed(tmp_path: Path) -> None:
    requests: list[list[dict[str, Any]]] = []

    async def reply(*args: Any) -> AsyncIterator[ChatTurnResult]:
        requests.append(args[4])
        yield ChatTurnResult("" if len(requests) == 1 else "ok")

    settings = Settings.for_testing(tmp_path)
    with patch("lifeprism.adapters.agent.stream_chat", reply):
        with AppContainer.build(settings) as app:
            configure(app, "openai")
            app.chat.begin("default", "pre", "legacy-question", None, None)
            app.chat.finish("default", "pre", "completed", answer="legacy-answer")
            run_with_tools(app)
        with AppContainer.build(settings) as app:
            run_with_tools(app, "r2")
            assert requests[0] == requests[1]
            assert "legacy-answer" in str(requests[1])
            rows = trace_rows(tmp_path)
            assert rows[0]["extra"]["imported_turns"] == 1
            assert [r["data"]["reason_type"] for r in rows if r["type"] == "turn/end"] == [
                "success",
                "error",
                "success",
            ]
            assert [r["turn"] for r in rows if r["type"] == "turn/start"] == [1, 2, 3]


def test_restart_during_tool_continuation(tmp_path: Path) -> None:
    prompts: list[list[dict[str, Any]]] = []

    async def reply(*args: Any) -> AsyncIterator[ChatTurnResult]:
        prompts.append(args[4])
        if len(prompts) == 1:
            yield ChatTurnResult("", [ChatToolCall("id", "agent_list_files", "{}")])
        else:
            yield ChatTurnResult("ok")

    settings = Settings.for_testing(tmp_path)
    with patch("lifeprism.adapters.agent.stream_chat", reply):
        with AppContainer.build(settings) as app:
            configure(app, "openai")
            run_with_tools(app)
            path = next((tmp_path / "session" / "chat").glob("*.jsonl"))
            # Simulate a process exit after the model requested a tool.
            lines = path.read_bytes().splitlines(keepends=True)
            end = next(i for i, line in enumerate(lines) if json.loads(line)["type"] == "tool/call")
            path.write_bytes(b"".join(lines[:end]))
            with app.db.transaction() as conn:
                conn.execute("UPDATE chat_runs SET state='running', answer='' WHERE id='r1'")
        with AppContainer.build(settings) as app:
            run_with_tools(app, "r2")
            assert len(prompts) == 3
            assert prompts[-1] == prompts[0]
            rows = trace_rows(tmp_path)
            assert [r["data"]["reason_type"] for r in rows if r["type"] == "turn/end"] == [
                "interrupted",
                "success",
            ]
            assert [r["turn"] for r in rows if r["type"] == "turn/start"] == [1, 2]


def test_unicode_and_broken_session_files(tmp_path: Path) -> None:
    prompts: list[str] = []

    async def reply(*args: Any) -> AsyncIterator[ChatTurnResult]:
        prompts.append(str(args[4]))
        yield ChatTurnResult("first\u2028second")

    with (
        AppContainer.build(Settings.for_testing(tmp_path)) as app,
        patch("lifeprism.adapters.agent.stream_chat", reply),
    ):
        configure(app, "openai")
        run_with_tools(app)
        run_with_tools(app, "r2")
        assert len(prompts) == 2
        assert "first" in prompts[1]
        folder = tmp_path / "session" / "chat"
        path = next(folder.glob("*.jsonl"))
        assert not list(app.settings.paths.agent_dir.rglob("*.jsonl"))
        corrupted = path.read_bytes() + b'{"type":'
        path.write_bytes(corrupted)
        run_with_tools(app, "r3")
        assert path.read_bytes() == corrupted
        assert len(prompts) == 2
        assert (
            app.chat_monitor.page("2000", "2100", None, None, 0, 1).runs[0].failure
            == "agent.session"
        )
        path.unlink()
        run_with_tools(app, "r4")
        assert not list(folder.glob("*.jsonl"))
        assert len(prompts) == 2


def test_output_limit_is_visible_in_trace(tmp_path: Path) -> None:
    response = httpx.Response(
        200, json={"choices": [{"message": {"content": "incomplete"}, "finish_reason": "length"}]}
    )
    with (
        AppContainer.build(Settings.for_testing(tmp_path)) as app,
        patch.object(httpx.AsyncHTTPTransport, "handle_async_request", return_value=response),
    ):
        configure(app, "openai")
        run_with_tools(app)
        rows = trace_rows(tmp_path)
        assert any(
            row["type"] == "text-chunk" and row["data"]["finish_reason"] == ["length"]
            for row in rows
        )
        assert app.chat.history("default")[0].state == "failed"


def test_reuse_and_refresh_context(tmp_path: Path) -> None:
    prompts: list[str] = []

    async def reply(*args: Any) -> AsyncIterator[ChatTurnResult]:
        prompts.append(str(args[4]))
        yield ChatTurnResult("ok")

    async def exercise(app: AppContainer) -> None:
        runtime = AgentRuntime(
            app.chat, app.models, app.chat_settings, app.settings.paths.agent_dir, app.chat_monitor
        )
        with (
            patch("lifeprism.adapters.agent.stream_chat", reply),
            patch("lifeprism.adapters.agent.open_session", wraps=open_session) as opened,
        ):
            for run in ("r1", "r2"):
                (app.settings.paths.agent_dir / "AGENTS.md").write_text(
                    f"reminder-{run}", encoding="utf-8"
                )
                _, execution = await runtime.start("default", run, run, None, None, 1)
                assert execution
                assert execution.task
                await execution.task
            assert opened.call_count == 1
            path = next((tmp_path / "session" / "chat").glob("*.jsonl"))
            saved = path.read_bytes()
            path.unlink()
            _, missing = await runtime.start("default", "r3", "missing", None, None, 1)
            assert missing
            assert missing.task
            await missing.task
            assert not path.exists()
            assert len(prompts) == 2
            path.write_bytes(saved)
            await runtime.close()

    with AppContainer.build(Settings.for_testing(tmp_path)) as app:
        configure(app, "openai")
        asyncio.run(exercise(app))
        assert "reminder-r1" in prompts[0]
        assert "reminder-r2" in prompts[1]
        assert "reminder-r1" not in prompts[1]
        rows = trace_rows(tmp_path)
        assert sum(row["type"] == "request/header" for row in rows) == 2
        runs = app.chat_monitor.page("2000", "2100", None, None, 0, 10).runs
        assert runs[0].failure == "agent.session"
        assert [r.trace_turn for r in runs] == [None, 2, 1]
        assert {r.trace_id for r in runs[1:]} == {rows[0]["session_id"]}


def test_transient_request_retries_in_same_turn(tmp_path: Path) -> None:
    responses = [
        httpx.Response(429, text="private-body"),
        httpx.Response(
            200, json={"choices": [{"message": {"content": "done"}, "finish_reason": "stop"}]}
        ),
    ]
    with (
        AppContainer.build(Settings.for_testing(tmp_path)) as app,
        patch.object(httpx.AsyncHTTPTransport, "handle_async_request", side_effect=responses),
    ):
        configure(app, "openai")
        run_with_tools(app)
        run = app.chat_monitor.page("2000", "2100", None, None, 0, 1).runs[0]
        assert run.state == "completed"
        assert run.requests == 2
        rows = trace_rows(tmp_path)
        assert [r["type"] for r in rows].count("llm/retry") == 1
        assert [r["type"] for r in rows].count("user/message") == 1
        assert [r["step"] for r in rows if r["type"] == "step/start"] == [1, 2]
        assert "private-body" not in str(rows)


@pytest.mark.parametrize("streamed", [True, False])
def test_tool_reasoning_is_only_returned_in_the_current_turn(
    tmp_path: Path, streamed: bool
) -> None:
    requests: list[dict[str, Any]] = []

    def reply(request: httpx.Request) -> httpx.Response:
        requests.append(json.loads(request.content))
        if len(requests) == 1:
            call = {
                "id": "a",
                "index": 0,
                "function": {"name": "agent_list_files", "arguments": "{}"},
            }
            if streamed:
                chunks = [
                    {"delta": {"reasoning_content": "never-"}},
                    {"delta": {"reasoning_content": "persist"}},
                    {"delta": {"content": "intermediate"}},
                    {"delta": {"tool_calls": [call]}, "finish_reason": "tool_calls"},
                ]
                data = "".join(f"data: {json.dumps({'choices': [c]})}\n\n" for c in chunks)
                return httpx.Response(200, content=data + "data: [DONE]\n\n")
            msg = {
                "reasoning_content": "never-persist",
                "content": "intermediate",
                "tool_calls": [call],
            }
            return httpx.Response(
                200, json={"choices": [{"message": msg, "finish_reason": "tool_calls"}]}
            )
        return httpx.Response(200, json={"choices": [{"message": {"content": "完成"}}]})

    with (
        AppContainer.build(Settings.for_testing(tmp_path)) as app,
        patch.object(httpx.AsyncHTTPTransport, "handle_async_request", side_effect=reply),
    ):
        configure(app, "openai")
        run_with_tools(app)
        run_with_tools(app, "r2")
        assert len(requests) == 3
        assert requests[1]["messages"][-2].get("reasoning_content") == "never-persist"
        assert "never-persist" not in str(requests[2])
        assert "never-persist" not in str(app.chat.history("default"))
        assert "never-persist" not in str(app.chat_monitor.page("2000", "2100", None, None, 0, 5))
        assert app.chat.history("default")[0].answer == "完成"
        assert [m["role"] for m in requests[-1]["messages"]] == [
            "system",
            "user",
            "assistant",
            "tool",
            "assistant",
            "user",
        ]
        rows = trace_rows(tmp_path)
        assert [r["turn"] for r in rows if r["type"] == "turn/start"] == [1, 2]
        assert sum(r["type"] == "request/header" for r in rows) == 1
        assert (
            next(r for r in rows if r["type"] == "request/header")["data"]["params"]["max_tokens"]
            == 200
        )
        assert {"reasoning", "content", "tool-call", "finish"} <= {
            r["data"]["type"] for r in rows if r["type"] == "text-chunk"
        }


@pytest.mark.parametrize(
    ("response", "code"),
    [
        (httpx.Response(429, text="secret"), "http_429"),
        (httpx.Response(400, text="secret"), "http_400"),
        (httpx.Response(200, content="data: secret\n\n"), "invalid_response"),
        (httpx.Response(200, json={"choices": [{"message": {"content": ""}}]}), "empty_response"),
    ],
)
def test_followup_failure_is_actionable_and_redacted(
    tmp_path: Path, response: httpx.Response, code: str
) -> None:
    msg = {"tool_calls": [{"id": "a", "function": {"name": "agent_list_files", "arguments": "{}"}}]}
    first = httpx.Response(200, json={"choices": [{"message": msg, "finish_reason": "tool_calls"}]})
    with (
        AppContainer.build(Settings.for_testing(tmp_path)) as app,
        patch.object(
            httpx.AsyncHTTPTransport, "handle_async_request", side_effect=[first, response]
        ),
    ):
        configure(app, "openai", retries=0)
        run_with_tools(app)
        run = app.chat_monitor.page("2000", "2100", None, None, 0, 1).runs[0]
        assert run.calls[0].outcome == "success"
        assert run.requests == 2
        assert run.failure == f"followup.{code}"
        error = app.chat.history("default")[0].error
        assert "工具" in error
        assert "secret" not in error + str(run)


def test_refuse_unpaired_tool_call_before_writing(tmp_path: Path) -> None:
    async def reply(*args: Any) -> AsyncIterator[ChatTurnResult]:
        yield ChatTurnResult(
            "", [ChatToolCall("", "agent_write_file", '{"path":"note","content":"x"}')]
        )

    with (
        AppContainer.build(Settings.for_testing(tmp_path)) as app,
        patch("lifeprism.adapters.agent.stream_chat", reply),
    ):
        configure(app, "openai")
        run_with_tools(app)
        assert not (app.settings.paths.agent_dir / "note").exists()
        run = app.chat_monitor.page("2000", "2100", None, None, 0, 1).runs[0]
        assert run.failure == "request.invalid_tool_call"
        assert not run.calls


def test_monitor_parallel_calls_and_filters(tmp_path: Path) -> None:
    async def exercise(app: AppContainer) -> None:
        runtime = AgentRuntime(
            app.chat, app.models, agent_dir=app.settings.paths.agent_dir, monitor=app.chat_monitor
        )
        steps = 0

        async def reply(*args: Any) -> AsyncIterator[ChatTurnResult]:
            nonlocal steps
            steps += 1
            if steps == 1:
                yield ChatTurnResult(
                    "",
                    [
                        ChatToolCall("a", "agent_list_files", "{}"),
                        ChatToolCall("b", "agent_read_file", '{"path":"private.txt"}'),
                        ChatToolCall("c", "agent_list_files", "[]"),
                        ChatToolCall("d", "private_unregistered_name", "{}"),
                    ],
                )
            else:
                yield ChatTurnResult("private reply")

        with patch("lifeprism.adapters.agent.stream_chat", reply):
            for rid in ("z", "a"):
                _, execution = await runtime.start(
                    "default", rid, "private question", None, None, 1
                )
                assert execution
                assert execution.task
                await execution.task
            await runtime.close()

        # Run identifiers are random. Page ties must follow insertion order.
        with app.db.transaction() as conn:
            conn.execute("UPDATE chat_diagnostics SET started_at='2026-12-19T00:00:00.000000Z'")
        window = ("2000-01-01T00:00:00.000000Z", "2100-01-01T00:00:00.000000Z")
        page = app.chat_monitor.page(*window, None, None, 0, 1)
        assert page.totals.completed == 2
        assert len(page.runs) == 1
        assert page.runs[0].calls == []
        assert page.totals.input_tokens is None
        page = app.chat_monitor.page(*window, None, None, 1, 1)
        assert "private" not in str(page)
        assert [c.failure for c in page.runs[0].calls] == [
            None,
            "file_not_found",
            "parse_not_object",
            "tool_not_found",
        ]
        assert page.runs[0].calls[-1].name == "unknown"
        filtered = app.chat_monitor.page(*window, page.models[0], "agent_list_files", 0, 5)
        assert filtered.totals.total == 1
        assert len(filtered.by_tool) == 1
        assert filtered.by_tool[0].success == filtered.by_tool[0].failed == 1
        assert filtered.runs == page.runs
        assert app.chat_monitor.page(*window, "invalid", None, 0, 1).totals.total == 0
        with app.db.read() as conn:
            for sql in ("SELECT * FROM chat_tool_calls", "SELECT * FROM chat_diagnostics"):
                assert "private" not in str([tuple(r) for r in conn.execute(sql)])

    with AppContainer.build(Settings.for_testing(tmp_path)) as app:
        configure(app, "openai")
        asyncio.run(exercise(app))


def test_monitor_cancel_during_tool_and_recover_interrupted(tmp_path: Path) -> None:
    async def exercise(app: AppContainer) -> None:
        runtime = AgentRuntime(
            app.chat, app.models, agent_dir=app.settings.paths.agent_dir, monitor=app.chat_monitor
        )
        started = asyncio.Event()

        async def hang(*args: Any, **kwargs: Any) -> str:
            started.set()
            await asyncio.Event().wait()
            return ""

        async def reply(*args: Any) -> AsyncIterator[ChatTurnResult]:
            yield ChatTurnResult("", [ChatToolCall("id", "agent_list_files", "{}")])

        with (
            patch("lifeprism.adapters.agent.stream_chat", reply),
            patch("lifeprism.adapters.agent.tools.AgentListFilesTool.execute", hang),
        ):
            await runtime.start("default", "r1", "one", None, None, 1)
            await asyncio.wait_for(started.wait(), 3)
            assert read(app).by_tool[0].running == 1
            await runtime.stop("default", "r1")
            assert read(app).by_tool[0].cancelled == 1
            await runtime.close()
        app.chat.begin("default", "r2", "two", None, None)
        app.chat_monitor.start("r2", "demo")
        app.chat_monitor.called("r2", 1, "agent_list_files")

    def read(app: AppContainer):
        return app.chat_monitor.page("2000", "2100", None, None, 0, 10)

    settings = Settings.for_testing(tmp_path)
    with AppContainer.build(settings) as app:
        configure(app, "openai")
        asyncio.run(exercise(app))
    with AppContainer.build(settings) as recovered:
        page = read(recovered)
        assert page.totals.cancelled == page.totals.interrupted == 1
        assert page.by_tool[0].interrupted == page.by_tool[0].cancelled == 1
        assert page.by_tool[0].failed == 0


def test_stop_cancels_inference_and_shutdown_isolated(tmp_path: Path) -> None:
    async def exercise(app: AppContainer) -> None:
        runtime = AgentRuntime(app.chat, app.models)
        a, b = app.chat.create("a"), app.chat.create("b")
        stopped: list[str] = []

        async def hang(*args: Any) -> AsyncIterator[ChatTextDelta | ChatTurnResult]:
            question: str = args[4][-1]["content"]
            try:
                yield ChatTextDelta("partial")
                await asyncio.Event().wait()
            finally:
                stopped.append(question.partition("\n\n<environment>")[0])

        with patch("lifeprism.adapters.agent.stream_chat", hang):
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


@pytest.mark.parametrize("adapter", ["openai", "anthropic"])
def test_chat_settings_system_reminder_and_agent_file_tools(tmp_path: Path, adapter: str) -> None:
    requests: list[dict[str, Any]] = []

    async def provider(_: object, request: httpx.Request) -> httpx.Response:
        body: dict[str, Any] = json.loads(request.content)
        requests.append(body)
        anthropic = adapter == "anthropic"
        step = len(requests)
        if step == 1:
            # First step: LLM writes agent/AGENTS.md AND attempts a disallowed path traversal read.
            events: list[dict[str, Any]]
            if anthropic:
                events = [
                    {
                        "type": "message_start",
                        "message": {"usage": {"input_tokens": 20}},
                    },
                    {
                        "type": "content_block_start",
                        "index": 0,
                        "content_block": {
                            "type": "tool_use",
                            "id": "call_1",
                            "name": "agent_write_file",
                            "input": {},
                        },
                    },
                    {
                        "type": "content_block_delta",
                        "index": 0,
                        "delta": {
                            "type": "input_json_delta",
                            "partial_json": json.dumps(
                                {"path": "AGENTS.md", "content": "# 偏好\n先给结论"},
                                ensure_ascii=False,
                            ),
                        },
                    },
                    {
                        "type": "content_block_start",
                        "index": 1,
                        "content_block": {
                            "type": "tool_use",
                            "id": "call_2",
                            "name": "agent_read_file",
                            "input": {"path": "../lifeprism.db"},
                        },
                    },
                    {
                        "type": "message_delta",
                        "delta": {"stop_reason": "tool_use"},
                        "usage": {"output_tokens": 12},
                    },
                    {"type": "message_stop"},
                ]
            else:
                args_1 = json.dumps(
                    {"path": "AGENTS.md", "content": "# 偏好\n先给结论"},
                    ensure_ascii=False,
                )
                args_2 = json.dumps({"path": "../lifeprism.db"}, ensure_ascii=False)
                events = [
                    {
                        "choices": [
                            {
                                "delta": {
                                    "tool_calls": [
                                        {
                                            "index": 0,
                                            "id": "call_1",
                                            "function": {
                                                "name": "agent_write_file",
                                                "arguments": args_1[:10],
                                            },
                                        },
                                        {
                                            "index": 1,
                                            "id": "call_2",
                                            "function": {
                                                "name": "agent_read_file",
                                                "arguments": args_2,
                                            },
                                        },
                                    ]
                                }
                            }
                        ]
                    },
                    {
                        "choices": [
                            {
                                "delta": {
                                    "tool_calls": [
                                        {"index": 0, "function": {"arguments": args_1[10:]}}
                                    ]
                                },
                                "finish_reason": "tool_calls",
                            }
                        ]
                    },
                    {"choices": [], "usage": {"prompt_tokens": 20, "completion_tokens": 12}},
                ]
            stream = "".join(f"data: {json.dumps(part, ensure_ascii=False)}\n\n" for part in events)
            if not anthropic:
                stream += "data: [DONE]\n\n"
            return httpx.Response(
                200, content=stream, headers={"content-type": "text/event-stream"}
            )

        # Second step: LLM produces final answer after seeing tool results.
        events2: list[dict[str, Any]]
        if anthropic:
            events2 = [
                {"type": "message_start", "message": {"usage": {"input_tokens": 30}}},
                {
                    "type": "content_block_delta",
                    "index": 0,
                    "delta": {"type": "text_delta", "text": "已更新偏好。"},
                },
                {
                    "type": "message_delta",
                    "delta": {"stop_reason": "end_turn"},
                    "usage": {"output_tokens": 5},
                },
                {"type": "message_stop"},
            ]
            stream = "".join(
                f"data: {json.dumps(part, ensure_ascii=False)}\n\n" for part in events2
            )
        else:
            events2 = [
                {"choices": [{"delta": {"content": "已更新偏好。"}, "finish_reason": "stop"}]},
                {"choices": [], "usage": {"prompt_tokens": 30, "completion_tokens": 5}},
            ]
            stream = (
                "".join(f"data: {json.dumps(part, ensure_ascii=False)}\n\n" for part in events2)
                + "data: [DONE]\n\n"
            )
        return httpx.Response(200, content=stream, headers={"content-type": "text/event-stream"})

    with (
        AppContainer.build(Settings.for_testing(tmp_path)) as app,
        patch.object(httpx.AsyncHTTPTransport, "handle_async_request", provider),
    ):
        configure(app, adapter)
        token = secrets.token_urlsafe(24)
        api = create_http_app(app, local_api_token=token, allowed_hosts=("testserver",))
        with TestClient(api) as client:
            assert client.get("/api/v1/chat/settings").status_code == 401
            client.headers["X-LifePrism-Token"] = token

            initial = client.get("/api/v1/chat/settings")
            assert initial.status_code == 200
            assert initial.json()["bot_name"] == "小屿"
            assert initial.json()["agents_md"] == ""

            bad_instance = client.put(
                "/api/v1/chat/settings",
                json={"instance_id": "wrong", "bot_name": "阿默", "agents_md": "hello"},
            )
            assert bad_instance.status_code == 409

            saved = client.put(
                "/api/v1/chat/settings",
                json={
                    "instance_id": app.instance_id,
                    "bot_name": "阿默",
                    "agents_md": "# 长期规则\n请先给结论",
                },
            )
            assert saved.status_code == 200
            assert saved.json()["bot_name"] == "阿默"
            assert (
                app.settings.paths.agents_md_path.read_text(encoding="utf-8")
                == "# 长期规则\n请先给结论"
            )
            assert client.get("/api/v1/chat/history").json()["bot_name"] == "阿默"

            resp = client.post(
                "/api/v1/chat/send",
                json={
                    "instance_id": app.instance_id,
                    "run_id": "t1",
                    "revision": 1,
                    "question": "帮我把偏好更新成先给结论",
                    "reference": None,
                    "retry_of": None,
                },
            )
            assert resp.status_code == 200, resp.text
            events = [
                json.loads(line[6:]) for line in resp.iter_lines() if line.startswith("data: ")
            ]
            assert events[-1]["result"]["state"] == "completed"
            assert events[-1]["result"]["answer"] == "已更新偏好。"

            assert len(requests) == 2
            first_req = requests[0]
            second_req = requests[1]
            # Verify layered internal system prompt + AGENTS.md <system-reminder> + tools.
            if adapter == "anthropic":
                assert "阿默" in first_req["system"]
                assert "严禁侮辱" in first_req["system"]
                assert len(first_req["messages"]) == 1
                assert first_req["messages"][0]["role"] == "user"
                blocks: list[dict[str, Any]] = first_req["messages"][0]["content"]
                assert len(blocks) == 2
                assert (
                    blocks[0]["text"] == "<system-reminder># 长期规则\n请先给结论</system-reminder>"
                )
                assert blocks[1]["text"].startswith("帮我把偏好更新成先给结论\n\n<environment>")
                tool_names = {t["name"] for t in first_req["tools"]}
                # Step 2 tool results merged into one alternating user turn.
                assert second_req["messages"][-1]["role"] == "user"
                tool_results = second_req["messages"][-1]["content"]
                assert any("已写入 agent/AGENTS.md" in r["content"] for r in tool_results)
                assert any("禁止使用 .." in r["content"] for r in tool_results)
            else:
                system_msg = first_req["messages"][0]
                assert system_msg["role"] == "system"
                assert "阿默" in system_msg["content"]
                assert "严禁侮辱" in system_msg["content"]
                assert first_req["messages"][1] == {
                    "role": "user",
                    "content": "<system-reminder># 长期规则\n请先给结论</system-reminder>",
                }
                current = first_req["messages"][2]
                assert current["role"] == "user"
                assert current["content"].startswith("帮我把偏好更新成先给结论\n\n<environment>")
                tool_names = {t["function"]["name"] for t in first_req["tools"]}
                tool_msgs = [m for m in second_req["messages"] if m["role"] == "tool"]
                assert len(tool_msgs) == 2
                assert "已写入 agent/AGENTS.md" in tool_msgs[0]["content"]
                assert "禁止使用 .." in tool_msgs[1]["content"]

            assert tool_names == {
                "agent_list_files",
                "agent_read_file",
                "agent_write_file",
                "agent_edit_file",
                "search_records",
                "get_record",
                "list_options",
                "query_mood",
                "query_activity",
                "query_custom_records",
                "query_values_and_commitments",
                "write_diary",
                "write_mood",
                "write_custom_record",
            }
            # Agent tool write persisted to <data_dir>/agent/AGENTS.md and visible via settings API!
            assert (
                app.settings.paths.agents_md_path.read_text(encoding="utf-8") == "# 偏好\n先给结论"
            )
            refreshed = client.get("/api/v1/chat/settings").json()
            assert refreshed["agents_md"] == "# 偏好\n先给结论"
            report = client.post(
                "/api/v1/settings/agent-monitor", json={"start": 0, "end": 4102444800000}
            ).json()
            assert report["totals"]["total"] == 1
            assert report["totals"]["input_tokens"] == 50
            assert report["totals"]["output_tokens"] == 17
            assert report["totals"]["requests"] == 2
            rows = trace_rows(tmp_path)
            assert [
                r["data"]["usage"]["total_tokens"] for r in rows if r["type"] == "assistant/message"
            ] == [32, 35]
            assert rows[-1]["type"] == "turn/end"
            assert "tool-call" in [r["data"]["type"] for r in rows if r["type"] == "text-chunk"]
            assert any("AGENTS.md" in str(r["data"]) for r in rows if r["type"] == "tool/result")
            calls = report["runs"][0]["calls"]
            assert [c["outcome"] for c in calls] == ["success", "denied"]
            assert calls[1]["failure"] == "permission_denied"
            assert all(c["duration_ms"] >= 0 for c in calls)
            assert not any(
                s in str(report) for s in ("偏好", "阿默", "AGENTS.md", "test-only", "t1")
            )
            with app.db.read() as conn:
                assert tuple(
                    conn.execute("SELECT input_tokens,output_tokens FROM chat_runs").fetchone()
                ) == (50, 17)


def test_record_routing_and_decision_through_chat_http(tmp_path: Path) -> None:
    requests: list[dict[str, Any]] = []
    next_calls: list[tuple[str, dict[str, Any]]] = []

    def provider(request: httpx.Request) -> httpx.Response:
        body = json.loads(request.content)
        requests.append(body)
        index = len(requests)
        msg: dict[str, Any] = {"content": "完成"}
        if next_calls:
            msg = {
                "tool_calls": [
                    {
                        "id": f"call{index}_{i}",
                        "index": i,
                        "type": "function",
                        "function": {"name": tool, "arguments": json.dumps(args)},
                    }
                    for i, (tool, args) in enumerate(next_calls)
                ]
            }
            next_calls.clear()
        return httpx.Response(
            200,
            json={
                "choices": [
                    {
                        "message": msg,
                        "finish_reason": "tool_calls" if "tool_calls" in msg else "stop",
                    }
                ]
            },
        )

    with (
        AppContainer.build(Settings.for_testing(tmp_path)) as app,
        patch.object(httpx.AsyncHTTPTransport, "handle_async_request", side_effect=provider),
    ):
        configure(app, "openai")
        token = secrets.token_urlsafe(24)
        api = create_http_app(app, local_api_token=token, allowed_hosts=("testserver",))
        with TestClient(api, headers={"X-LifePrism-Token": token}) as client:
            path = "/api/v1/chat/"

            def send(run: str, *calls: tuple[str, dict[str, Any]]) -> list[dict[str, Any]]:
                next_calls.extend(calls)
                response = client.post(
                    path + "send",
                    json={
                        "instance_id": app.instance_id,
                        "run_id": run,
                        "revision": 1,
                        "question": "测试请求" + run,
                    },
                )
                assert response.status_code == 200
                return [
                    json.loads(line[6:])
                    for line in response.iter_lines()
                    if line.startswith("data: ")
                ]

            def set_access(mode: str) -> None:
                res = client.put(
                    path + "settings",
                    json={
                        "instance_id": app.instance_id,
                        "bot_name": "助手",
                        "agents_md": "",
                        "access": {"mood": mode},
                    },
                )
                assert res.status_code == 200
                assert res.json()["access"]["mood"] == mode

            first = send(
                "r1", ("write_mood", {"action": "create", "score": 82, "content": "合成心情"})
            )
            assert {"tool": "write_mood"} in first
            assert first[-1]["result"]["actions"][0]["status"] == "saved"
            assert len(requests[0]["tools"]) == 14
            system = requests[0]["messages"][0]["content"]
            for rule in (
                "写日记前",
                "普通聊天不必查记录",
                "文件操作仅限",
                "修改文件",
                "只对 saved",
            ):
                assert system.count(rule) == 1
            receipt = json.loads(requests[1]["messages"][-1]["content"])
            assert receipt["status"] == "saved"
            set_access("read")
            second = send(
                "r2",
                (
                    "query_activity",
                    {
                        "start_date": "2026-12-17",
                        "end_date": "2026-12-17",
                        "start_time": "22:00",
                        "end_time": "01:00",
                        "group_by": ["day"],
                        "metrics": ["sum_seconds"],
                    },
                ),
                ("query_mood", {"metrics": ["avg_score"]}),
            )
            assert not any(t["function"]["name"] == "write_mood" for t in requests[2]["tools"])
            assert len(requests) == 4
            assert {a["name"] for a in second[-1]["result"]["actions"]} == {
                "query_activity",
                "query_mood",
            }
            assert "无活动记录" in json.loads(requests[3]["messages"][-2]["content"])["coverage"]
            assert (
                json.loads(requests[3]["messages"][-1]["content"])["groups"][0]["avg_score"][
                    "value"
                ]
                == 82
            )
            set_access("confirm")
            third = send("r3", ("write_mood", {"action": "create", "score": 75}))
            action = third[-1]["result"]["actions"][0]
            assert action["status"] == "pending"
            assert "75" in action["preview"]
            assert len(app.mood_service.list_entries()) == 1
            data = {
                "instance_id": app.instance_id,
                "run_id": "r3",
                "action_id": action["id"],
                "approve": True,
            }
            for _ in range(2):
                confirmed = client.post(path + "decision", json=data)
                assert confirmed.status_code == 200
                assert confirmed.json()["actions"][0]["status"] == "saved"
            assert len(app.mood_service.list_entries()) == 2
            assert (
                client.get(path + "history").json()["turns"][-1]["actions"][0]["status"] == "saved"
            )
            report = app.chat_monitor.page("2000", "2100", None, "write_mood.create", 0, 10)
            assert report.by_tool[0].success == 2
            assert "合成心情" not in str(report)
            send("r4")
            assert action["id"] not in requests[-1]["messages"][0]["content"]
            assert action["id"] in requests[-1]["messages"][-1]["content"]
            assert (
                "mood:" + app.mood_service.list_entries()[0].id
                in requests[-1]["messages"][-1]["content"]
            )
            set_access("off")
            send("r5")
            assert action["id"] not in requests[-1]["messages"][-1]["content"]
            assert action["id"] not in requests[-1]["messages"][0]["content"]
            permissions = client.put(
                path + "settings",
                json={
                    "instance_id": app.instance_id,
                    "bot_name": "助手",
                    "agents_md": "",
                    "access": {"diary": "read"},
                },
            )
            assert permissions.json()["access"]["mood"] == "off"
            assert not any(
                t["function"]["name"] in ("query_mood", "write_mood") for t in requests[-1]["tools"]
            )
            assert "合成心情" in str(requests[-1]["messages"])
            assert any(r["type"] == "tool/result" for r in trace_rows(tmp_path))

            set_access("direct")
            edit = {"action": "update", "ref": receipt["ref"], "patch": {"score": 84}}
            assert send("r6", ("write_mood", edit))[-1]["result"]["actions"][0]["status"] == "saved"
            stale = send("r7", ("write_mood", edit))
            assert not stale[-1]["result"]["actions"]
            assert sorted(m.score for m in app.mood_service.list_entries()) == [75, 84]
            report = app.chat_monitor.page("2000", "2100", None, "write_mood.update", 0, 10)
            assert (report.by_tool[0].success, report.by_tool[0].failed) == (1, 1)
            assert report.runs[0].calls[0].failure == "record_conflict"
            disabled = client.put(
                path + "settings",
                json={
                    "instance_id": app.instance_id,
                    "bot_name": "助手",
                    "agents_md": "",
                    "access": dict.fromkeys(
                        ["diary", "mood", "custom", "activity", "values"], "off"
                    ),
                },
            )
            assert disabled.status_code == 200
            send("r8")
            assert len(requests[-1]["tools"]) == 4
            system = requests[-1]["messages"][0]["content"]
            assert "文件操作仅限" in system
            for rule in ("search_records", "写日记前", "普通聊天不必查记录", "只对 saved"):
                assert rule not in system
