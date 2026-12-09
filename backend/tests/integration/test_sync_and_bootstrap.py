from __future__ import annotations

import contextlib
import os
import sqlite3
import tempfile
from collections.abc import Callable, Sequence
from dataclasses import replace
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import override

import pytest
from hypothesis import settings as hyp_settings
from hypothesis import strategies as st
from hypothesis.stateful import RuleBasedStateMachine, invariant, rule

from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.media.domain import MediaAttachment, MediaRepository
from lifeprism.contexts.media.infra import LocalBlobStore, SqliteMediaRepository
from lifeprism.contexts.sync.application import SyncEngine
from lifeprism.contexts.sync.domain import (
    PushAck,
    SyncChangesBatch,
    SyncHello,
)
from lifeprism.infra.config import Settings
from lifeprism.infra.db import Database
from lifeprism.shared import (
    ConflictError,
    DataIntegrityError,
    InstanceId,
    LocalDate,
    Sha256Hex,
    ValidationError,
    format_utc_us,
    sha256_bytes,
)
from tests.unit.test_media_and_sync_merge import FakeMediaRepo


class _MutableClock:
    def __init__(self, start: datetime | None = None) -> None:
        self._now = start or datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)

    def now_utc(self) -> datetime:
        return self._now

    def advance(self, seconds: int) -> None:
        self._now += timedelta(seconds=seconds)


class _DroppedAckError(ConnectionError):
    """Simulated LAN packet drop after the host has ALREADY committed push_changes."""


class InMemorySyncTransport:
    """Test-only SyncTransportPort driving another node's SyncEngine directly in memory.

    Production transports (LAN HTTP/mDNS, encrypted object relay) live in top-layer adapters/sync/.
    """

    def __init__(
        self,
        host: SyncEngine,
        *,
        drop_next_push_ack: bool = False,
        protocol_version_override: int | None = None,
        override_pull_from_id: InstanceId | None = None,
        inflate_ack_client_seq: int = 0,
        corrupt_download_for: set[Sha256Hex] | None = None,
        after_pull_hook: Callable[[], None] | None = None,
    ) -> None:
        self._host = host
        self.drop_next_push_ack = drop_next_push_ack
        self.protocol_version_override = protocol_version_override
        self.override_pull_from_id = override_pull_from_id
        self.inflate_ack_client_seq = inflate_ack_client_seq
        self.corrupt_download_for = corrupt_download_for or set()
        self.after_pull_hook = after_pull_hook
        self.uploaded_blobs: list[Sha256Hex] = []
        self.downloaded_blobs: list[Sha256Hex] = []

    def hello(self) -> SyncHello:
        h = self._host.hello()
        if self.protocol_version_override is not None:
            return replace(h, protocol_version=self.protocol_version_override)
        return h

    def pull_changes(
        self,
        client_instance_id: InstanceId,
        since_seq: int,
    ) -> SyncChangesBatch:
        batch = self._host.handle_pull(client_instance_id, since_seq)
        if self.after_pull_hook is not None:
            hook = self.after_pull_hook
            self.after_pull_hook = None
            hook()
        if self.override_pull_from_id is not None:
            return replace(batch, from_instance_id=self.override_pull_from_id)
        return batch

    def push_changes(self, batch: SyncChangesBatch) -> PushAck:
        ack = self._host.handle_push(batch)
        if self.drop_next_push_ack:
            self.drop_next_push_ack = False
            raise _DroppedAckError("Simulated LAN drop after host committed push")
        if self.inflate_ack_client_seq:
            return replace(ack, acked_client_seq=ack.acked_client_seq + self.inflate_ack_client_seq)
        return ack

    def missing_blobs(self, sha256_list: Sequence[Sha256Hex]) -> list[Sha256Hex]:
        return self._host.missing_blobs(sha256_list)

    def download_blob(self, sha256: Sha256Hex) -> bytes | None:
        data = self._host.read_blob(sha256)
        if data is None:
            return None
        self.downloaded_blobs.append(sha256)
        if sha256 in self.corrupt_download_for:
            return data + b"-tampered"
        return data

    def upload_blob(self, sha256: Sha256Hex, data: bytes) -> None:
        self.uploaded_blobs.append(sha256)
        self._host.store_blob(sha256, data)


def _set_mtime(path: Path, dt: datetime) -> None:
    ns = int((dt - datetime(1970, 1, 1, tzinfo=UTC)) // timedelta(microseconds=1)) * 1_000
    os.utime(path, ns=(ns, ns))


def _build_node(
    root: Path,
    prefix: str,
    clock: _MutableClock,
    *,
    enable_mirror: bool,
) -> AppContainer:
    settings = Settings.for_testing(root, device_prefix=prefix)
    return AppContainer.build(
        settings,
        clock=clock,
        enable_diary_mirror=enable_mirror,
        retry_sleep=lambda _: None,
    )


def _snapshot_node_logical_state(
    app: AppContainer,
) -> tuple[
    dict[str, tuple[object, ...]],
    dict[str, tuple[object, ...]],
    dict[str, tuple[object, ...]],
]:
    batch = app.sync_store.get_changes_since(0, InstanceId("observer#snapshot"))
    diaries = {str(d.date): d.logical_tuple() for d in batch.diaries}
    conflicts = {c.id: c.logical_tuple() for c in batch.conflicts}
    media = {m.id: m.logical_tuple() for m in batch.media}
    return diaries, conflicts, media


def test_local_blob_store_dedup_tamper_bitrot_heal_traversal_and_retry(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    store = LocalBlobStore(tmp_path / "media", retry_sleep=lambda _: None)
    payload = b"immutable-photo-payload-v1"
    digest = sha256_bytes(payload)

    # Missing blob checks never raise FileNotFoundError
    assert not store.has(digest)
    assert store.get(digest) is None
    assert store.missing_from([digest, digest]) == [digest]

    # Invalid / path-traversal SHA-256 rejected
    for bad in ("../escape", "ABC" * 21 + "A", "short", "z" * 64):
        with pytest.raises(ValueError, match="Invalid SHA-256"):
            store.path_for(bad)

    # Tampered payload rejected before writing
    wrong_digest = sha256_bytes(b"different")
    with pytest.raises(DataIntegrityError):
        store.put(payload, expected_sha256=wrong_digest)
    assert not store.has(digest)
    assert not store.has(wrong_digest)

    # Write with transient Windows PermissionError retry on os.replace
    real_replace = os.replace
    attempts = {"n": 0}

    def _flaky_replace(src: str | os.PathLike[str], dst: str | os.PathLike[str]) -> None:
        attempts["n"] += 1
        if attempts["n"] <= 2:
            raise PermissionError("Simulated AV scanner lock")
        real_replace(src, dst)

    monkeypatch.setattr(os, "replace", _flaky_replace)
    stored = store.put(payload, expected_sha256=digest)
    assert stored == digest
    assert attempts["n"] == 3
    assert store.has(digest)
    assert store.get(digest, verify=True) == payload
    assert store.missing_from([digest]) == []

    # Deduplication skips rewrite when intact verified copy exists
    attempts["n"] = 0
    assert store.put(payload) == digest
    assert attempts["n"] == 0

    # Silent on-disk bitrot detected by get(verify=True), healed automatically on put()
    blob_path = store.path_for(digest)
    blob_path.write_bytes(b"corrupted-disk-bytes")
    with pytest.raises(DataIntegrityError):
        store.get(digest, verify=True)
    monkeypatch.setattr(os, "replace", real_replace)
    assert store.put(payload, expected_sha256=digest) == digest
    assert store.get(digest, verify=True) == payload


@pytest.mark.parametrize("backend_kind", ["fake", "sqlite"])
def test_media_repository_contract_identical_between_fake_and_sqlite(
    backend_kind: str,
    tmp_path: Path,
) -> None:
    t0 = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
    actor = InstanceId("win#contract")
    db: Database | None = None
    repo: MediaRepository
    if backend_kind == "fake":
        repo = FakeMediaRepo()
    else:
        db = Database(tmp_path / "media.db", device_prefix="win", clock=_MutableClock(t0))
        repo = SqliteMediaRepository(db)

    try:
        sha_a = sha256_bytes(b"a")
        sha_b = sha256_bytes(b"b")
        m2 = MediaAttachment.create(
            owner_type="diary",
            owner_id="2026-12-08",
            sha256=sha_b,
            media_kind="image",
            ext="jpg",
            mime_type="image/jpeg",
            size_bytes=1,
            sort_order=2,
            now_utc=t0,
            actor=actor,
            attachment_id="m-2",
        )
        m1 = MediaAttachment.create(
            owner_type="diary",
            owner_id="2026-12-08",
            sha256=sha_a,
            media_kind="audio",
            ext="m4a",
            mime_type="audio/mp4",
            size_bytes=1,
            sort_order=1,
            now_utc=t0,
            actor=actor,
            attachment_id="m-1",
        )
        m_del = MediaAttachment.create(
            owner_type="diary",
            owner_id="2026-12-08",
            sha256=sha256_bytes(b"gone"),
            media_kind="file",
            ext="pdf",
            mime_type="application/pdf",
            size_bytes=4,
            sort_order=0,
            now_utc=t0,
            actor=actor,
            attachment_id="m-0",
        ).soft_delete(now_utc=t0 + timedelta(seconds=1), actor=actor)

        repo.save(m2)
        repo.save(m1)
        repo.save(m_del)

        assert [m.id for m in repo.list_by_owner("diary", "2026-12-08")] == ["m-1", "m-2"]
        assert [m.id for m in repo.list_by_owner("diary", "2026-12-08", include_deleted=True)] == [
            "m-0",
            "m-1",
            "m-2",
        ]
        assert repo.active_blob_hashes() == sorted([sha_a, sha_b])
    finally:
        if db is not None:
            db.close()


def test_sqlite_media_check_constraints_and_bootstrap_lifecycle(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    clk = _MutableClock()
    ts = format_utc_us(clk.now_utc())
    good_sha = str(sha256_bytes(b"ok"))

    with _build_node(tmp_path / "win", "win", clk, enable_mirror=True) as app:
        assert [m.version for m in app.db.applied_migrations()] == [1, 2, 3]
        # Invalid media_kind
        with pytest.raises(sqlite3.IntegrityError), app.db.transaction() as conn:
            conn.execute(
                """
                INSERT INTO media_attachments(
                    id, owner_type, owner_id, sha256, media_kind, ext, mime_type, size_bytes,
                    sort_order, created_at, updated_at, updated_by, sync_seq
                ) VALUES ('x1', 'diary', '2026-12-08', ?, 'exe', 'bin', 'app/bin', 1, 0, ?, ?, 'win#1', 1)
                """,
                (good_sha, ts, ts),
            )
        # Short sha256
        with pytest.raises(sqlite3.IntegrityError), app.db.transaction() as conn:
            conn.execute(
                """
                INSERT INTO media_attachments(
                    id, owner_type, owner_id, sha256, media_kind, ext, mime_type, size_bytes,
                    sort_order, created_at, updated_at, updated_by, sync_seq
                ) VALUES ('x2', 'diary', '2026-12-08', 'deadbeef', 'image', 'png', 'image/png', 1, 0, ?, ?, 'win#1', 1)
                """,
                (ts, ts),
            )
        app.close()  # Idempotent close inside with-block must not fail on __exit__

    # Verify DB is closed if container assembly fails mid-way
    closed_flag = {"called": False}
    orig_close = Database.close

    def _spy_close(self: Database) -> None:
        closed_flag["called"] = True
        orig_close(self)

    def _boom(*_args: object, **_kwargs: object) -> None:
        raise RuntimeError("boom during wiring")

    monkeypatch.setattr(Database, "close", _spy_close)
    monkeypatch.setattr("lifeprism.bootstrap.LocalBlobStore", _boom)
    with pytest.raises(RuntimeError, match="boom during wiring"):
        AppContainer.build(Settings.for_testing(tmp_path / "fail", device_prefix="win"))
    assert closed_flag["called"] is True


def test_sync_protocol_guards_push_ack_drop_reinstall_concurrent_push_and_3node_relay(
    tmp_path: Path,
) -> None:
    clk = _MutableClock()
    with (
        _build_node(tmp_path / "win", "win", clk, enable_mirror=True) as win,
        _build_node(tmp_path / "ios", "ios", clk, enable_mirror=False) as ios,
        _build_node(tmp_path / "ipad", "ipad", clk, enable_mirror=False) as ipad,
    ):
        # 1. Protocol safety guards
        with pytest.raises(ValidationError, match="itself"):
            win.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine))
        with pytest.raises(ValidationError, match="protocol_version"):
            ios.sync_engine.sync_with(
                InMemorySyncTransport(win.sync_engine, protocol_version_override=99)
            )
        with pytest.raises(ConflictError, match="changed mid-sync"):
            ios.sync_engine.sync_with(
                InMemorySyncTransport(
                    win.sync_engine, override_pull_from_id=InstanceId("win#rotated")
                )
            )

        ios.diary_service.save_diary("2026-12-08", "v1 from ios")
        with pytest.raises(ValidationError, match="future client seq"):
            ios.sync_engine.sync_with(
                InMemorySyncTransport(win.sync_engine, inflate_ack_client_seq=5)
            )

        # 2. Quint Catch #1: Push Ack drop + subsequent host edit -> ZERO false conflict!
        clk.advance(5)
        ios.diary_service.save_diary("2026-12-08", "v2 from ios")
        flaky = InMemorySyncTransport(win.sync_engine, drop_next_push_ack=True)
        with pytest.raises(_DroppedAckError):
            ios.sync_engine.sync_with(flaky)

        # Host already received v2 AND immediately mirrored it to Windows .md!
        assert win.diary_files is not None
        assert win.diary_files.read(LocalDate("2026-12-08")).content_md == "v2 from ios"

        # Now host edits v2 -> v3 BEFORE iOS retries its un-acked push!
        clk.advance(10)
        win.diary_service.save_diary("2026-12-08", "v3 edited on win")
        ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine))

        assert ios.diary_service.get_diary("2026-12-08") is not None
        assert ios.diary_service.list_conflicts(diary_date="2026-12-08") == []
        assert win.diary_service.list_conflicts(diary_date="2026-12-08") == []
        ios_d = ios.diary_service.get_diary("2026-12-08")
        assert ios_d is not None
        assert ios_d.content_md == "v3 edited on win"

        # 3. 2-node echo suppression: immediate repeat sync transfers 0 rows!
        quiet = ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine))
        assert quiet.pulled_rows == 0
        assert quiet.pushed_rows == 0

        # 4. 3-node relay forwarding: iPad syncs ONLY with iOS and receives Windows's v3!
        ipad_summary = ipad.sync_engine.sync_with(InMemorySyncTransport(ios.sync_engine))
        assert ipad_summary.pulled_rows >= 1
        assert _snapshot_node_logical_state(ipad) == _snapshot_node_logical_state(win)

        # 5. Host concurrent edit between client's pull and push -> auto round 2 fetches conflict!
        clk.advance(10)
        ios.diary_service.save_diary("2026-12-09", "ios offline draft")

        def _win_sneaky_edit() -> None:
            clk.advance(20)
            win.diary_service.save_diary("2026-12-09", "win sneaky concurrent edit")

        race_transport = InMemorySyncTransport(win.sync_engine, after_pull_hook=_win_sneaky_edit)
        raced = ios.sync_engine.sync_with(race_transport, max_rounds=3)
        assert raced.rounds >= 2
        assert _snapshot_node_logical_state(ios) == _snapshot_node_logical_state(win)
        assert len(ios.diary_service.list_conflicts(diary_date="2026-12-09")) == 1

        # 6. Blob delta sync + tamper rejection + deduplicated skip
        img_bytes = b"\x89PNG-fake-image-content"
        att = win.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-09",
            data=img_bytes,
            media_kind="image",
            ext="png",
            mime_type="image/png",
        )
        # Tampered download fails with DataIntegrityError without polluting disk
        tampered_tx = InMemorySyncTransport(win.sync_engine, corrupt_download_for={att.sha256})
        with pytest.raises(DataIntegrityError):
            ios.sync_engine.sync_with(tampered_tx)
        assert not ios.blob_store.has(att.sha256)

        # Clean retry downloads verified blob; second sync transfers 0 blobs
        clean_tx = InMemorySyncTransport(win.sync_engine)
        blob_sum = ios.sync_engine.sync_with(clean_tx)
        assert blob_sum.blobs_downloaded == 1
        assert blob_sum.blobs_uploaded == 0
        assert ios.blob_store.get(att.sha256, verify=True) == img_bytes

        blob_sum2 = ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine))
        assert blob_sum2.blobs_downloaded == 0
        assert blob_sum2.blobs_uploaded == 0

        # 7. Post-sync Windows .md mirror hook isolates a corrupted GBK file on one date
        bad_date = LocalDate("2026-12-20")
        good_date = LocalDate("2026-12-21")
        bad_path = win.diary_files.path_for_date(bad_date)
        bad_path.parent.mkdir(parents=True, exist_ok=True)
        bad_path.write_bytes(b"\xff\xfe\x80\x81")

        clk.advance(10)
        ios.diary_service.save_diary(str(bad_date), "synced to corrupt date")
        ios.diary_service.save_diary(str(good_date), "synced to healthy date")
        ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine))

        assert bad_date in win.last_mirror_hook_errors
        assert win.diary_files.read(good_date).content_md == "synced to healthy date"

        # 8. Quint Catch #2: Single-device reinstall (fresh DB, new instance_id epoch)
        old_ios_id = ios.instance_id

    with _build_node(tmp_path / "ios_reinstalled", "ios", clk, enable_mirror=False) as ios_new:
        assert ios_new.instance_id != old_ios_id
        with _build_node(tmp_path / "win", "win", clk, enable_mirror=True) as win_reopened:
            resync = ios_new.sync_engine.sync_with(InMemorySyncTransport(win_reopened.sync_engine))
            assert resync.pulled_rows >= 3
            assert resync.blobs_downloaded == 1
            assert _snapshot_node_logical_state(ios_new) == _snapshot_node_logical_state(
                win_reopened
            )


class _ThreeNodeSyncStateMachine(RuleBasedStateMachine):
    """3-node real SQLite WAL + Windows .md disk + SHA-256 BlobStore stateful verification.

    Mirrors sync_protocol.qnt invariants directly against production backend code.
    """

    def __init__(self) -> None:
        super().__init__()
        self._tmp = tempfile.TemporaryDirectory(prefix="lifeprism_3node_")
        self._root = Path(self._tmp.name)
        self._clk = _MutableClock(datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC))
        self._epoch = {"win": 0, "ios": 0, "ipad": 0}
        self._nodes: dict[str, AppContainer] = {
            "win": self._open("win", 0, enable_mirror=True),
            "ios": self._open("ios", 0, enable_mirror=False),
            "ipad": self._open("ipad", 0, enable_mirror=False),
        }
        self._date = LocalDate("2026-12-08")
        self._counter = 0
        self._media_ids: list[str] = ["med-slot-1", "med-slot-2"]
        self._did_reset = False

    def _open(self, name: str, epoch: int, *, enable_mirror: bool) -> AppContainer:
        return _build_node(
            self._root / f"{name}_e{epoch}",
            name,
            self._clk,
            enable_mirror=enable_mirror,
        )

    @override
    def teardown(self) -> None:
        for app in self._nodes.values():
            app.close()
        self._tmp.cleanup()

    def _next_text(self, tag: str, crlf: bool = False) -> str:
        self._counter += 1
        sep = "\r\n" if crlf else "\n"
        return f"{tag}-{self._counter}{sep}body"

    @rule(node=st.sampled_from(["win", "ios", "ipad"]), crlf=st.booleans())
    def edit_diary(self, node: str, crlf: bool) -> None:
        self._clk.advance(5)
        self._nodes[node].diary_service.save_diary(
            str(self._date),
            self._next_text(node, crlf=crlf),
        )

    @rule(node=st.sampled_from(["win", "ios", "ipad"]))
    def delete_diary(self, node: str) -> None:
        self._clk.advance(5)
        self._nodes[node].diary_service.delete_diary(str(self._date))

    @rule(crlf=st.booleans(), skew_sec=st.integers(min_value=-15, max_value=15))
    def win_external_md_edit(self, crlf: bool, skew_sec: int) -> None:
        self._clk.advance(5)
        win = self._nodes["win"]
        assert win.diary_files is not None
        p = win.diary_files.path_for_date(self._date)
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(self._next_text("ext", crlf=crlf).encode("utf-8"))
        _set_mtime(p, self._clk.now_utc() + timedelta(seconds=skew_sec))

    @rule()
    def win_reconcile_mirror(self) -> None:
        self._clk.advance(5)
        win = self._nodes["win"]
        assert win.diary_mirror is not None
        win.diary_mirror.reconcile_date(str(self._date))
        seq = win.db.current_sync_seq()
        # Immediate second scan must NEVER ping-pong
        assert win.diary_mirror.reconcile_date(str(self._date)) == "noop"
        assert win.db.current_sync_seq() == seq

    @rule(
        node=st.sampled_from(["win", "ios", "ipad"]),
        slot=st.sampled_from([0, 1]),
        payload_idx=st.sampled_from([1, 2, 3]),
    )
    def attach_or_transcribe_media(self, node: str, slot: int, payload_idx: int) -> None:
        self._clk.advance(5)
        mid = self._media_ids[slot]
        app = self._nodes[node]
        existing = app.media_service.get_attachment(mid)
        if existing is None:
            # Skip if a soft-deleted row with this slot ID already exists locally
            if SqliteMediaRepository(app.db).get(mid) is not None:
                return
            data = f"blob-payload-{payload_idx}".encode()
            app.media_service.attach_bytes(
                owner_type="diary",
                owner_id=str(self._date),
                data=data,
                media_kind="audio",
                ext="m4a",
                mime_type="audio/mp4",
                attachment_id=mid,
            )
        else:
            self._counter += 1
            app.media_service.update_transcript(mid, f"tr-{node}-{self._counter}")

    @rule(node=st.sampled_from(["win", "ios", "ipad"]), slot=st.sampled_from([0, 1]))
    def delete_media(self, node: str, slot: int) -> None:
        self._clk.advance(5)
        self._nodes[node].media_service.delete_attachment(self._media_ids[slot])

    @rule(node=st.sampled_from(["win", "ios", "ipad"]))
    def resolve_first_conflict(self, node: str) -> None:
        self._clk.advance(5)
        app = self._nodes[node]
        unresolved = app.diary_service.list_conflicts(
            diary_date=str(self._date),
            unresolved_only=True,
        )
        if unresolved:
            app.diary_service.resolve_conflict(unresolved[0].id)

    @rule(
        pair=st.sampled_from(
            [
                ("ios", "win"),
                ("win", "ios"),
                ("ipad", "win"),
                ("ipad", "ios"),
                ("ios", "ipad"),
            ]
        ),
        drop_ack=st.booleans(),
    )
    def sync_pair(self, pair: tuple[str, str], drop_ack: bool) -> None:
        src, dst = pair
        self._clk.advance(2)
        tx = InMemorySyncTransport(self._nodes[dst].sync_engine, drop_next_push_ack=drop_ack)
        with contextlib.suppress(_DroppedAckError):
            self._nodes[src].sync_engine.sync_with(tx)

    @rule()
    def reset_ipad_once(self) -> None:
        if self._did_reset:
            return
        self._did_reset = True
        self._nodes["ipad"].close()
        self._epoch["ipad"] += 1
        self._nodes["ipad"] = self._open("ipad", self._epoch["ipad"], enable_mirror=False)

    @rule()
    def converge_all_and_assert_strong_eventual_consistency(self) -> None:
        win = self._nodes["win"]
        assert win.diary_mirror is not None
        assert win.diary_files is not None
        win.diary_mirror.reconcile_date(str(self._date))

        # Full gossip across all pairs until quiescent
        pairs = [("ios", "win"), ("ipad", "win"), ("ios", "ipad"), ("ios", "win"), ("ipad", "win")]
        for src, dst in pairs:
            self._nodes[src].sync_engine.sync_with(
                InMemorySyncTransport(self._nodes[dst].sync_engine)
            )
        win.diary_mirror.reconcile_date(str(self._date))
        for src, dst in [("ios", "win"), ("ipad", "win")]:
            self._nodes[src].sync_engine.sync_with(
                InMemorySyncTransport(self._nodes[dst].sync_engine)
            )

        snap_win = _snapshot_node_logical_state(win)
        snap_ios = _snapshot_node_logical_state(self._nodes["ios"])
        snap_ipad = _snapshot_node_logical_state(self._nodes["ipad"])
        assert snap_win == snap_ios == snap_ipad

        # Verify every active blob exists & passes SHA-256 on all 3 nodes
        active_hashes = win.sync_store.active_blob_hashes()
        for name, app in self._nodes.items():
            assert app.sync_store.active_blob_hashes() == active_hashes
            for sha in active_hashes:
                assert app.blob_store.get(sha, verify=True) is not None, f"{name} missing {sha}"

        # Windows .md mirror strictly matches converged DB with zero ping-pong
        win_entry = win.diary_service.get_diary(str(self._date))
        disk = win.diary_files.read(self._date)
        if win_entry is None:
            assert not disk.exists
        else:
            assert disk.exists
            assert disk.content_md == win_entry.content_md
        seq_before = win.db.current_sync_seq()
        assert win.diary_mirror.reconcile_date(str(self._date)) == "noop"
        assert win.db.current_sync_seq() == seq_before

    @invariant()
    def canonical_invariants_hold_on_every_node(self) -> None:
        for app in self._nodes.values():
            batch = app.sync_store.get_changes_since(0, InstanceId("observer#inv"))
            for d in batch.diaries:
                if d.is_deleted:
                    assert d.dot_actor == ""
                    assert d.dot_seq == 0
                    assert d.content_hash == ""
                else:
                    assert d.dot_actor != ""
                    assert d.dot_seq >= 1
                    assert "\r" not in d.content_md


TestThreeNodeSyncStateMachine = _ThreeNodeSyncStateMachine.TestCase
TestThreeNodeSyncStateMachine.settings = hyp_settings(
    max_examples=20,
    stateful_step_count=18,
    deadline=None,
)
