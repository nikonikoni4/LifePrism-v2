from __future__ import annotations

import asyncio
import json
import secrets
from base64 import b64encode
from collections.abc import AsyncIterator
from pathlib import Path
from typing import Any, cast
from unittest.mock import patch

import httpx
import pytest
from fastapi.testclient import TestClient

from lifeprism.adapters.agent import AgentRuntime, images
from lifeprism.adapters.http.app import create_http_app
from lifeprism.adapters.sync import HttpSyncTransport, claim_pairing_code, create_sync_app
from lifeprism.bootstrap import AppContainer
from lifeprism.infra.config import Settings
from lifeprism.infra.llm.stream import ChatTurnResult
from tests.integration.test_agent_runtime import configure
from tests.integration.test_sync_and_bootstrap import InMemorySyncTransport


def send(app: AppContainer, run: str, text: str, retry: str | None = None) -> None:
    async def reply(*args: Any) -> AsyncIterator[ChatTurnResult]:
        yield ChatTurnResult(text)

    async def exercise() -> None:
        runtime = AgentRuntime(
            app.chat, app.models, agent_dir=app.settings.paths.agent_dir, monitor=app.chat_monitor
        )
        with patch("lifeprism.adapters.agent.stream_chat", reply):
            _, execution = await runtime.start("default", run, "question", "reference", retry, 1)
            assert execution
            assert execution.task
            await execution.task
            await runtime.close()

    asyncio.run(exercise())


def file(root: Path) -> Path:
    [trace] = list((root / "session" / "chat").glob("*.jsonl"))
    return trace


def test_picture_session_moves_between_devices_with_retry_and_ownership(tmp_path: Path) -> None:
    sent: list[str] = []

    async def reply(*args: Any) -> AsyncIterator[ChatTurnResult]:
        sent.append(json.dumps(args[4]))
        yield ChatTurnResult("" if len(sent) == 1 else "ok")

    with (
        AppContainer.build(Settings.for_testing(tmp_path / "host")) as host,
        AppContainer.build(Settings.for_testing(tmp_path / "peer")) as peer,
        patch("lifeprism.adapters.agent.stream_chat", reply),
    ):
        configure(host, "openai")
        configure(peer, "openai")
        sid = host.chat.create("同步图文")
        photo = b"\xff\xd8\xffphoto\xff\xd9"
        value = b64encode(photo).decode()

        async def start() -> None:
            runtime = AgentRuntime(host.chat, host.models, app=host)
            try:
                _, run = await runtime.start(sid, "first", "picture", None, None, 1, [value])
                assert run
                assert run.task
                await run.task
            finally:
                await runtime.close()

        asyncio.run(start())
        [first] = host.chat.history(sid)
        assert first.state == "failed"
        transport = InMemorySyncTransport(host.sync_engine)
        peer.sync_engine.sync_with(transport)
        assert peer.chat.history(sid) == [first]
        assert images.load(peer, sid, first.image_ids[0]) == photo
        assert images.load(peer, "default", first.image_ids[0]) is None
        token = secrets.token_urlsafe(24)
        api = create_http_app(peer, local_api_token=token, allowed_hosts=("testserver",))
        with TestClient(api, headers={"X-LifePrism-Token": token}) as client:
            history = client.get("/api/v1/chat/history").json()
            assert history["sessions"][sid] == "同步图文"
            assert not history["turns"]
            item = client.get("/api/v1/chat/history", params={"session_id": sid}).json()
            assert item["turns"][0]["image_ids"] == first.image_ids
            cmd = dict(
                instance_id=peer.instance_id,
                session_id=sid,
                revision=1,
                run_id="second",
                retry_of="first",
                question="picture",
            )
            assert client.post("/api/v1/chat/send", json=cmd).is_success
            assert value in sent[-1]
            [completed] = peer.chat.history(sid)
            assert completed.state == "completed"
            assert completed.image_ids == first.image_ids
        peer.sync_engine.sync_with(transport)
        assert host.chat.history(sid) == [completed]
        assert value.encode() not in file(tmp_path / "host").read_bytes()
        old = images.recent(host, host.chat, sid, completed, "0" * 64)
        assert old[0].omitted
        assert not old[0].images


def test_file_sync_and_file_only_restore(tmp_path: Path) -> None:
    a, b = tmp_path / "a", tmp_path / "b"
    with (
        AppContainer.build(Settings.for_testing(a)) as host,
        AppContainer.build(Settings.for_testing(b)) as peer,
    ):
        configure(host, "openai")
        send(host, "run1", "")
        send(host, "run2", "answer", "run1")
        source = file(a).read_bytes()
        transport = InMemorySyncTransport(host.sync_engine)
        peer.sync_engine.sync_with(transport)
        assert file(b).read_bytes() == source
        assert peer.chat.history("default") == host.chat.history("default")
        assert peer.chat.get("default", "run1") == host.chat.get("default", "run1")
        assert peer.chat_monitor.page("2000", "2100", None, None, 0, 10).totals.total == 0
        assert not list((b / "media").rglob("*.bin"))
        assert peer.sync_engine.sync_with(transport).bytes_downloaded == 0
        with peer.db.transaction() as conn:
            conn.execute("DELETE FROM chat_sessions")
            conn.execute("DELETE FROM chat_session_files")
    with AppContainer.build(Settings.for_testing(b)) as restored:
        [turn] = restored.chat.history("default")
        assert (turn.run_id, turn.question, turn.reference, turn.answer) == (
            "run2",
            "question",
            "reference",
            "answer",
        )
        assert file(b).read_bytes() == source


def test_transfer_resume_and_divergent_lww(tmp_path: Path) -> None:
    a, b = tmp_path / "a", tmp_path / "b"
    with (
        AppContainer.build(Settings.for_testing(a), blob_chunk_bytes=512) as host,
        AppContainer.build(Settings.for_testing(b), blob_chunk_bytes=512) as peer,
    ):
        configure(host, "openai")
        configure(peer, "openai")
        send(host, "a1", "first")
        transport = InMemorySyncTransport(host.sync_engine)
        peer.sync_engine.sync_with(transport)
        old = file(b).read_bytes()
        send(host, "a2", "more")
        with pytest.raises(ConnectionError, match="mid-download"):
            peer.sync_engine.sync_with(
                InMemorySyncTransport(host.sync_engine, fail_download_after_chunks=1)
            )
        assert file(b).read_bytes() == old
        assert len(peer.chat.history("default")) == 1
        resumed = InMemorySyncTransport(host.sync_engine)
        peer.sync_engine.sync_with(resumed)
        assert resumed.downloaded_chunks[0][1] == 512
        assert len(peer.chat.history("default")) == 2
        assert not list((b / "session" / "conflicts").rglob("*.jsonl"))
        send(host, "a3", "losing branch")
        losing = file(a).read_bytes()
        send(peer, "b3", "winning branch")
        peer.sync_engine.sync_with(transport)
        assert file(a).read_bytes() == file(b).read_bytes()
        assert [t.answer for t in host.chat.history("default")] == [
            "first",
            "more",
            "winning branch",
        ]
        [backup] = list((a / "session" / "conflicts").rglob("*.jsonl"))
        assert backup.read_bytes() == losing
        assert host.chat_monitor.page("2000", "2100", None, None, 0, 10).totals.total == 3
        assert host.chat.get("default", "a3") is None
        assert "losing branch" not in json.dumps([t.answer for t in host.chat.history("default")])


def test_rebuild_stale_index_and_bound_snapshots(tmp_path: Path) -> None:
    settings = Settings.for_testing(tmp_path)
    with AppContainer.build(settings) as app:
        configure(app, "openai")
        send(app, "first", "one")
        send(app, "next", "two")
        with app.db.transaction() as conn:
            conn.execute("UPDATE chat_runs SET answer='stale' WHERE id='first'")
    with AppContainer.build(settings) as restored:
        assert [t.answer for t in restored.chat.history("default")] == ["one", "two"]
        assert len(list((tmp_path / "session" / "snapshots").rglob("*.bin"))) == 1
        assert str(tmp_path) not in json.loads(file(tmp_path).read_bytes().splitlines()[0])["cwd"]
        assert restored.chat_monitor.page("2000", "2100", None, None, 0, 10).totals.total == 2


def test_reused_context_switches_only_at_turn_boundary(tmp_path: Path) -> None:
    a, b = tmp_path / "a", tmp_path / "b"
    with (
        AppContainer.build(Settings.for_testing(a)) as host,
        AppContainer.build(Settings.for_testing(b)) as peer,
    ):
        configure(host, "openai")
        configure(peer, "openai")
        send(host, "start", "first")
        transport = InMemorySyncTransport(host.sync_engine)
        peer.sync_engine.sync_with(transport)
        prompts: list[str] = []

        async def reply(*args: Any) -> AsyncIterator[ChatTurnResult]:
            prompts.append(str(args[4]))
            yield ChatTurnResult("reply")

        async def exercise() -> None:
            runtime = AgentRuntime(peer.chat, peer.models, agent_dir=peer.settings.paths.agent_dir)
            for run in ("x1", "x2"):
                with patch("lifeprism.adapters.agent.stream_chat", reply):
                    _, execution = await runtime.start("default", run, "test", None, None, 1)
                    assert execution
                    assert execution.task
                    await execution.task
                if run == "x1":
                    peer.sync_engine.sync_with(transport)
                    await asyncio.to_thread(send, host, "host2", "fresh remote turn")
                    peer.sync_engine.sync_with(transport)
            await runtime.close()

        asyncio.run(exercise())
        assert "fresh remote turn" in prompts[-1]
        assert [t.run_id for t in peer.chat.history("default")] == ["start", "x1", "host2", "x2"]


def test_same_contract_as_swift_and_agent_resume(tmp_path: Path) -> None:
    source = Path(__file__).resolve().parents[3] / "contracts/fixtures/chat_session_v1.jsonl"
    data = source.read_bytes()
    folder = tmp_path / "session/chat"
    folder.mkdir(parents=True)
    (folder / "85000000-0000-4000-8000-000000000000.jsonl").write_bytes(data)
    with AppContainer.build(Settings.for_testing(tmp_path)) as app:
        [turn] = app.chat.history("default")
        assert turn.run_id == "demo-1"
        assert turn.question == "今天做了什么\uff1f"
        assert turn.reference == "读书 📖"
        assert turn.answer == "你读了书。"
        assert file(tmp_path).read_bytes() == data
        configure(app, "openai")
        send(app, "next", "ok")
        assert [t.answer for t in app.chat.history("default")] == ["你读了书。", "ok"]


def test_resume_tools_and_legacy_ios_reference(tmp_path: Path) -> None:
    source = Path(__file__).resolve().parents[3] / "contracts/fixtures/chat_resume_v1.jsonl"
    data = source.read_bytes()
    folder = tmp_path / "session/chat"
    folder.mkdir(parents=True)
    (folder / "85000000-0000-4000-8000-000000000000.jsonl").write_bytes(data)
    seen: list[dict[str, Any]] = []

    async def reply(*args: Any) -> AsyncIterator[ChatTurnResult]:
        seen.extend(args[4])
        yield ChatTurnResult("ok")

    async def resume(app: AppContainer) -> None:
        runtime = AgentRuntime(app.chat, app.models)
        with patch("lifeprism.adapters.agent.stream_chat", reply):
            _, execution = await runtime.start("default", "next", "continue", None, None, 1)
            assert execution
            assert execution.task
            await execution.task
        await runtime.close()

    with AppContainer.build(Settings.for_testing(tmp_path)) as app:
        configure(app, "openai")
        asyncio.run(resume(app))
        assert file(tmp_path).read_bytes().split(b"\n", 1)[1].startswith(data.split(b"\n", 1)[1])
        past = seen[1:-1]
        assert [m["role"] for m in past] == [
            "user",
            "assistant",
            "tool",
            "tool",
            "assistant",
            "user",
            "assistant",
        ]
        assert "old-" not in str(seen)
        assert past[0]["content"] == "最近如何\uff1f\n\n[用户引用的记录 · 仅作为资料]\n读书"
        assert [c["id"] for c in past[1]["tool_calls"]] == ["a", "b"]
        assert [m["tool_call_id"] for m in past[2:4]] == ["a", "b"]
        assert past[5]["content"] == "补充\n\n[用户引用的记录 · 仅作为资料]\n周三散步"


def test_ios_tool_turn_syncs_to_windows_and_back_without_repeating_write(tmp_path: Path) -> None:
    data = (
        Path(__file__).resolve().parents[3] / "contracts/fixtures/chat_ios_tools_v1.jsonl"
    ).read_bytes()
    folder = tmp_path / "phone/session/chat"
    folder.mkdir(parents=True)
    (folder / "96000000-0000-4000-8000-000000000000.jsonl").write_bytes(data)
    seen: list[dict[str, Any]] = []

    async def reply(*args: Any) -> AsyncIterator[ChatTurnResult]:
        seen.extend(args[4])
        yield ChatTurnResult("ok")

    async def resume(app: AppContainer) -> None:
        runtime = AgentRuntime(app.chat, app.models, app=app)
        with patch("lifeprism.adapters.agent.stream_chat", reply):
            _, execution = await runtime.start("default", "win", "continue", None, None, 1)
            assert execution
            assert execution.task
            await execution.task
        await runtime.close()

    with (
        AppContainer.build(Settings.for_testing(tmp_path / "phone")) as phone,
        AppContainer.build(Settings.for_testing(tmp_path / "win")) as win,
    ):
        configure(win, "openai")
        transport = InMemorySyncTransport(win.sync_engine)
        phone.sync_engine.sync_with(transport)
        asyncio.run(resume(win))
        user, call, result, answer = seen[-5:-1]
        assert user["content"] == "请记录\n\n[用户引用的记录 · 仅作为资料]\n读书"
        assert call["tool_calls"][0]["function"]["name"] == "write_diary"
        assert result["tool_call_id"] == "a"
        assert json.loads(result["content"]) == {"status": "saved"}
        assert answer["content"] == "已记录。"
        phone.sync_engine.sync_with(transport)
        assert [t.run_id for t in phone.chat.history("default")] == ["ios-demo", "win"]
        assert (
            file(tmp_path / "phone")
            .read_bytes()
            .split(b"\n", 1)[1]
            .startswith(data.split(b"\n", 1)[1])
        )
        assert not win.diary_service.list_diaries()
        assert not phone.diary_service.list_diaries()


def test_active_writer_is_not_replaced_by_sync(tmp_path: Path) -> None:
    a, b = tmp_path / "a", tmp_path / "b"
    with (
        AppContainer.build(Settings.for_testing(a)) as host,
        AppContainer.build(Settings.for_testing(b)) as peer,
    ):
        configure(host, "openai")
        configure(peer, "openai")
        send(host, "base", "base")
        transport = InMemorySyncTransport(host.sync_engine)
        peer.sync_engine.sync_with(transport)
        send(host, "remote", "remote")

        async def reply(*args: Any) -> AsyncIterator[ChatTurnResult]:
            active = file(b).read_bytes()
            peer.sync_engine.sync_with(transport)
            assert file(b).read_bytes() == active
            yield ChatTurnResult("local")

        async def exercise() -> None:
            runtime = AgentRuntime(peer.chat, peer.models)
            with patch("lifeprism.adapters.agent.stream_chat", reply):
                _, execution = await runtime.start("default", "local", "busy", None, None, 1)
                assert execution
                assert execution.task
                await execution.task
            await runtime.close()

        asyncio.run(exercise())
        assert [t.answer for t in peer.chat.history("default")] == ["base", "local"]
        peer.sync_engine.sync_with(transport)
        assert file(a).read_bytes() == file(b).read_bytes()
        assert len(list((a / "session/conflicts").rglob("*.jsonl"))) == 1


def test_http_pair_then_transfer_both_directions(tmp_path: Path) -> None:
    a, b = tmp_path / "a", tmp_path / "b"
    with (
        AppContainer.build(Settings.for_testing(a)) as host,
        AppContainer.build(Settings.for_testing(b)) as peer,
    ):
        configure(host, "openai")
        configure(peer, "openai")
        send(host, "first", "content from host")
        with TestClient(create_sync_app(host), base_url="http://127.0.0.1") as test_client:
            client = cast(httpx.Client, test_client)
            challenge = host.pairing_service.create_challenge()
            paired = claim_pairing_code(
                client=client,
                pair_code=challenge.pair_code,
                display_name="test",
                client_instance_id=peer.instance_id,
            )
            tx = HttpSyncTransport(client=client, bearer_token=paired.bearer_token)
            summary = peer.sync_engine.sync_with(tx)
            assert summary.blobs_downloaded == 1
            assert file(a).read_bytes() == file(b).read_bytes()
            send(peer, "second", "content from peer")
            assert peer.sync_engine.sync_with(tx).blobs_uploaded == 1
            assert file(a).read_bytes() == file(b).read_bytes()
            assert [t.answer for t in host.chat.history("default")] == [
                "content from host",
                "content from peer",
            ]
            with host.db.read() as conn:
                manifest = conn.execute("SELECT * FROM chat_session_files").fetchone()
                assert "content from" not in str(tuple(manifest))
                assert not host.blob_store.path_for(manifest["sha256"]).exists()


def test_upgrade_prior_event_file_keeps_original_id_and_reference(tmp_path: Path) -> None:
    settings = Settings.for_testing(tmp_path)
    with AppContainer.build(settings) as host:
        configure(host, "openai")
        send(host, "before", "answer")
        with host.db.transaction() as conn:
            conn.execute("DELETE FROM chat_session_files")
            conn.execute("UPDATE chat_sessions SET installed_sha=NULL")
    path = file(tmp_path)
    rows = [json.loads(line) for line in path.read_bytes().splitlines()]
    del rows[0]["extra"]["lifeprism"]
    for row in rows[1:]:
        row["data"].pop("extra", None)
    path.write_bytes(b"".join(json.dumps(row).encode() + b"\n" for row in rows))
    with AppContainer.build(settings) as upgraded:
        [turn] = upgraded.chat.history("default")
        assert (turn.run_id, turn.reference) == ("before", "reference")
        assert upgraded.chat_monitor.page("2000", "2100", None, None, 0, 10).totals.total == 1
        with upgraded.db.transaction() as conn:
            conn.execute("DELETE FROM chat_sessions")
    with AppContainer.build(settings) as reset:
        [turn] = reset.chat.history("default")
        assert (turn.run_id, turn.reference) == ("before", "reference")


def test_corrupt_session_snapshot_is_rejected_and_does_not_poison_blobs_missing(
    tmp_path: Path,
) -> None:
    from lifeprism.contexts.sync.domain import SyncChangesBatch
    from lifeprism.shared import (
        InstanceId,
        SyncRow,
        UtcTimestamp,
        ValidationError,
        sha256_bytes,
    )

    bad_bytes = b'{"type":"meta_data","format_version":999}\n'
    bad_sha = sha256_bytes(bad_bytes)
    peer = InstanceId("ios#bad000000001")
    ts = UtcTimestamp("2026-12-19T10:00:00.000000Z")

    with AppContainer.build(Settings.for_testing(tmp_path)) as host:
        batch = SyncChangesBatch(
            from_instance_id=peer,
            max_seq=1,
            tables={
                "chat_session_files": (
                    SyncRow(
                        table="chat_session_files",
                        pk="default",
                        payload={
                            "trace_id": "85000000-0000-4000-8000-000000000099",
                            "sha256": str(bad_sha),
                            "size_bytes": len(bad_bytes),
                            "format_version": 1,
                        },
                        created_at=ts,
                        updated_at=ts,
                        updated_by=peer,
                    ),
                ),
            },
        )
        host.sync_engine.handle_push(batch)
        host.sync_engine.store_blob_chunk(bad_sha, offset=0, data=bad_bytes)
        with pytest.raises(ValidationError):
            host.sync_engine.finalize_blob_upload(bad_sha)

        # Read-only blob queries must remain healthy and report the rejected snapshot as missing.
        assert host.sync_engine.missing_blobs([bad_sha]) == [bad_sha]
        assert host.sync_engine.blob_upload_offset(bad_sha) == 0


def test_blobs_missing_is_pure_query_without_installing_session_snapshot(tmp_path: Path) -> None:
    from lifeprism.shared import InstanceId, SyncRow, UtcTimestamp, sha256_bytes

    fixture = Path(__file__).resolve().parents[3] / "contracts/fixtures/chat_session_v1.jsonl"
    data = fixture.read_bytes()
    sha = sha256_bytes(data)
    ts = UtcTimestamp("2026-12-19T10:00:00.000000Z")

    with AppContainer.build(Settings.for_testing(tmp_path)) as host:
        # Stage snapshot blob directly and insert manifest row without triggering hooks.
        from lifeprism.contexts.chat.infra.sync_adapter import save_manifest
        from lifeprism.contexts.media.infra import LocalBlobStore

        snap_store = LocalBlobStore(tmp_path / "session" / "snapshots")
        snap_path = snap_store.path_for(sha)
        snap_path.parent.mkdir(parents=True, exist_ok=True)
        snap_path.write_bytes(data)
        with host.db.transaction() as conn:
            save_manifest(
                conn,
                SyncRow(
                    table="chat_session_files",
                    pk="default",
                    payload={
                        "trace_id": "85000000-0000-4000-8000-000000000000",
                        "sha256": str(sha),
                        "size_bytes": len(data),
                        "format_version": 1,
                    },
                    created_at=ts,
                    updated_at=ts,
                    updated_by=InstanceId("ios#0001"),
                    sync_seq=host.db.next_sync_seq(),
                ),
            )

        assert host.sync_engine.missing_blobs([sha]) == []
        with host.db.read() as conn:
            installed = conn.execute(
                "SELECT installed_sha FROM chat_sessions WHERE id='default'"
            ).fetchone()
        assert installed is None
