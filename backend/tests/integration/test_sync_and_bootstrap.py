from __future__ import annotations

import contextlib
import os
import sqlite3
import sys
import tempfile
import threading
from collections.abc import Callable, Iterator, Mapping, Sequence
from dataclasses import replace
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import cast, override

import pytest
from hypothesis import settings as hyp_settings
from hypothesis import strategies as st
from hypothesis.stateful import RuleBasedStateMachine, invariant, rule

from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.diary.domain import MirrorInvalidTargetError, normalize_diary_content
from lifeprism.contexts.media.domain import MediaAttachment, MediaRepository
from lifeprism.contexts.media.infra import LocalBlobStore, SqliteMediaRepository
from lifeprism.contexts.sync.application import SyncEngine
from lifeprism.contexts.sync.domain import (
    DEFAULT_BLOB_CHUNK_BYTES,
    MAX_SYNC_ROUNDS,
    BlobChunk,
    PushAck,
    SyncChangesBatch,
    SyncChangesPage,
    SyncHello,
)
from lifeprism.contexts.sync.infra import SqliteSyncStore
from lifeprism.infra.config import Settings
from lifeprism.infra.db import Database
from lifeprism.shared import (
    SQLITE_INT64_MAX,
    ConflictError,
    DataIntegrityError,
    InstanceId,
    LocalDate,
    Sha256Hex,
    SyncRow,
    TableApplyOutcome,
    UtcTimestamp,
    ValidationError,
    format_utc_us,
    merge_lww_row,
    require_identifier,
    require_sqlite_non_neg_int,
    sha256_bytes,
    vv_strict_lt,
)
from tests.unit.test_media_and_sync_merge import FakeMediaRepo


class _MutableClock:
    def __init__(self, start: datetime | None = None) -> None:
        self._now = start or datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)

    def now_utc(self) -> datetime:
        return self._now

    def advance(self, seconds: int) -> None:
        self._now += timedelta(seconds=seconds)

    def shift(self, seconds: int) -> None:
        self._now += timedelta(seconds=seconds)


class _DroppedAckError(ConnectionError):
    """Simulated LAN packet drop after the host has ALREADY committed push_changes."""


class _ChunkNetworkDropError(ConnectionError):
    """Simulated Wi-Fi / iOS background suspension mid-blob transfer."""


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
        hello_seq_override: int | None = None,
        hello_time_override: UtcTimestamp | None = None,
        hello_tables_override: tuple[str, ...] | None = None,
        override_pull_from_id: InstanceId | None = None,
        override_pull_max_seq: int | None = None,
        override_push_host_id: InstanceId | None = None,
        inflate_ack_client_seq: int = 0,
        corrupt_download_for: set[Sha256Hex] | None = None,
        corrupt_upload_for: set[Sha256Hex] | None = None,
        fail_download_after_chunks: int | None = None,
        fail_upload_after_chunks: int | None = None,
        missing_blobs_override: Sequence[Sha256Hex] | None = None,
        before_hello_hook: Callable[[], None] | None = None,
        after_pull_hook: Callable[[], None] | None = None,
    ) -> None:
        self._host = host
        self.drop_next_push_ack = drop_next_push_ack
        self.protocol_version_override = protocol_version_override
        self.hello_seq_override = hello_seq_override
        self.hello_time_override = hello_time_override
        self.hello_tables_override = hello_tables_override
        self.override_pull_from_id = override_pull_from_id
        self.override_pull_max_seq = override_pull_max_seq
        self.override_push_host_id = override_push_host_id
        self.inflate_ack_client_seq = inflate_ack_client_seq
        self.corrupt_download_for = corrupt_download_for or set()
        self.corrupt_upload_for = corrupt_upload_for or set()
        self.fail_download_after_chunks = fail_download_after_chunks
        self.fail_upload_after_chunks = fail_upload_after_chunks
        self.missing_blobs_override = missing_blobs_override
        self.before_hello_hook = before_hello_hook
        self.after_pull_hook = after_pull_hook
        self.pull_calls = 0
        self.push_calls = 0
        self.downloaded_chunks: list[tuple[Sha256Hex, int]] = []
        self.uploaded_chunks: list[tuple[Sha256Hex, int]] = []
        self.finalized_uploads: list[Sha256Hex] = []

    def hello(self) -> SyncHello:
        if self.before_hello_hook is not None:
            hook = self.before_hello_hook
            self.before_hello_hook = None
            hook()
        h = self._host.hello()
        if self.protocol_version_override is not None:
            h = replace(h, protocol_version=self.protocol_version_override)
        if self.hello_seq_override is not None:
            h = replace(h, current_sync_seq=self.hello_seq_override)
        if self.hello_time_override is not None:
            h = replace(h, server_time_utc=self.hello_time_override)
        if self.hello_tables_override is not None:
            h = replace(h, registered_tables=self.hello_tables_override)
        return h

    def pull_changes(
        self,
        client_instance_id: InstanceId,
        since_seq: int,
        *,
        upper_seq: int | None = None,
        max_bytes: int | None = None,
    ) -> SyncChangesPage:
        self.pull_calls += 1
        page = self._host.handle_pull(
            client_instance_id,
            since_seq,
            upper_seq=upper_seq,
            max_bytes=max_bytes,
        )
        if self.after_pull_hook is not None:
            hook = self.after_pull_hook
            self.after_pull_hook = None
            hook()
        batch = page.batch
        if self.override_pull_from_id is not None:
            batch = replace(batch, from_instance_id=self.override_pull_from_id)
            page = SyncChangesPage(
                batch=batch,
                upper_seq=page.upper_seq,
                current_seq=page.current_seq,
                has_more=page.has_more,
            )
        if self.override_pull_max_seq is not None:
            override_seq = self.override_pull_max_seq
            page = SyncChangesPage(
                batch=SyncChangesBatch(
                    from_instance_id=batch.from_instance_id,
                    max_seq=override_seq,
                ),
                upper_seq=override_seq,
                current_seq=max(override_seq, page.current_seq),
                has_more=False,
            )
        return page

    def push_changes(self, batch: SyncChangesBatch) -> PushAck:
        self.push_calls += 1
        ack = self._host.handle_push(batch)
        if self.drop_next_push_ack:
            self.drop_next_push_ack = False
            raise _DroppedAckError("Simulated LAN drop after host committed push")
        if self.override_push_host_id is not None:
            ack = replace(ack, host_instance_id=self.override_push_host_id)
        if self.inflate_ack_client_seq:
            ack = replace(ack, acked_client_seq=ack.acked_client_seq + self.inflate_ack_client_seq)
        return ack

    def missing_blobs(self, sha256_list: Sequence[Sha256Hex]) -> list[Sha256Hex]:
        if self.missing_blobs_override is not None:
            return list(self.missing_blobs_override)
        return self._host.missing_blobs(sha256_list)

    def download_blob_chunk(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        length: int,
    ) -> BlobChunk | None:
        if (
            self.fail_download_after_chunks is not None
            and len(self.downloaded_chunks) >= self.fail_download_after_chunks
        ):
            raise _ChunkNetworkDropError(f"Simulated mid-download drop at offset={offset}")
        chunk = self._host.read_blob_chunk(sha256, offset=offset, length=length)
        if chunk is None:
            return None
        self.downloaded_chunks.append((sha256, offset))
        if sha256 in self.corrupt_download_for and chunk.data:
            corrupted = chunk.data[:-1] + bytes([chunk.data[-1] ^ 0xFF])
            return replace(chunk, data=corrupted)
        return chunk

    def blob_upload_offset(self, sha256: Sha256Hex) -> int:
        return self._host.blob_upload_offset(sha256)

    def upload_blob_chunk(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        data: bytes,
    ) -> int:
        if (
            self.fail_upload_after_chunks is not None
            and len(self.uploaded_chunks) >= self.fail_upload_after_chunks
        ):
            raise _ChunkNetworkDropError(f"Simulated mid-upload drop at offset={offset}")
        self.uploaded_chunks.append((sha256, offset))
        payload = data
        if sha256 in self.corrupt_upload_for and payload:
            payload = payload[:-1] + bytes([payload[-1] ^ 0xFF])
        return self._host.store_blob_chunk(sha256, offset=offset, data=payload)

    def finalize_blob_upload(self, sha256: Sha256Hex) -> None:
        self._host.finalize_blob_upload(sha256)
        self.finalized_uploads.append(sha256)


def _set_mtime(path: Path, dt: datetime) -> None:
    ns = int((dt - datetime(1970, 1, 1, tzinfo=UTC)) // timedelta(microseconds=1)) * 1_000
    os.utime(path, ns=(ns, ns))


def _build_node(
    root: Path,
    prefix: str,
    clock: _MutableClock,
    *,
    enable_mirror: bool,
    reconcile_before_sync: bool = True,
    max_blob_bytes: int = 512 * 1024 * 1024,
    blob_chunk_bytes: int = DEFAULT_BLOB_CHUNK_BYTES,
) -> AppContainer:
    settings = Settings.for_testing(root, device_prefix=prefix)
    return AppContainer.build(
        settings,
        clock=clock,
        enable_diary_mirror=enable_mirror,
        reconcile_before_sync=reconcile_before_sync,
        max_blob_bytes=max_blob_bytes,
        blob_chunk_bytes=blob_chunk_bytes,
        retry_sleep=lambda _: None,
    )


def _snapshot_node_logical_state(
    app: AppContainer,
) -> dict[str, dict[str, tuple[str, str]]]:
    batch = app.sync_store.get_changes_since(0, InstanceId("observer#snapshot"))
    return {
        table_name: {row.pk: (row.canonical_json(), str(row.created_at)) for row in rows}
        for table_name, rows in batch.tables.items()
    }


def test_local_blob_store_streaming_dedup_dir_symlink_tamper_bitrot_and_retry(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    with pytest.raises(ValueError, match="replace_retries"):
        LocalBlobStore(tmp_path / "bad1", replace_retries=cast(int, True))
    with pytest.raises(ValueError, match="replace_retries"):
        LocalBlobStore(tmp_path / "bad2", replace_retries=0)
    with pytest.raises(ValueError, match="retry_base_delay_s"):
        LocalBlobStore(tmp_path / "bad3", retry_base_delay_s=-0.1)

    store = LocalBlobStore(tmp_path / "media", replace_retries=3, retry_sleep=lambda _: None)
    payload = b"immutable-photo-payload-v1"
    digest = sha256_bytes(payload)

    assert not store.has(digest)
    assert store.stat_size(digest) is None
    assert store.get(digest) is None
    assert store.read_chunk(digest, offset=0, length=4) is None
    assert store.missing_from([digest, digest]) == [digest]

    for bad in ("../escape", "ABC" * 21 + "A", "short", "z" * 64):
        with pytest.raises(ValueError, match="Invalid SHA-256"):
            store.path_for(bad)

    wrong_digest = sha256_bytes(b"different")
    with pytest.raises(DataIntegrityError):
        store.put(payload, expected_sha256=wrong_digest)
    assert not store.has(digest)

    real_replace = os.replace
    attempts = {"n": 0}

    def _flaky_replace(src: str | os.PathLike[str], dst: str | os.PathLike[str]) -> None:
        attempts["n"] += 1
        if attempts["n"] <= 2:
            raise PermissionError("Simulated AV scanner lock")
        real_replace(src, dst)

    monkeypatch.setattr(os, "replace", _flaky_replace)
    assert store.put(payload, expected_sha256=digest) == digest
    assert attempts["n"] == 3
    assert store.stat_size(digest) == len(payload)
    assert store.get(digest, verify=True) == payload
    assert store.read_chunk(digest, offset=0, length=9) == b"immutable"
    assert store.read_chunk(digest, offset=9, length=100) == b"-photo-payload-v1"

    def _always_locked(_src: str | os.PathLike[str], _dst: str | os.PathLike[str]) -> None:
        raise PermissionError("Permanent lock")

    monkeypatch.setattr(os, "replace", _always_locked)
    with pytest.raises(PermissionError, match="Permanent lock"):
        store.put(b"never-replaced")
    monkeypatch.setattr(os, "replace", real_replace)

    def _forbid_get(*_args: object, **_kwargs: object) -> bytes | None:
        raise AssertionError("put() must stream via hashlib.file_digest instead of get()")

    monkeypatch.setattr(store, "get", _forbid_get)
    assert store.put(payload) == digest
    monkeypatch.undo()

    # Silent bitrot detected on get(verify=True) and healed automatically on put()
    blob_path = store.path_for(digest)
    blob_path.write_bytes(b"corrupted-disk-bytes")
    with pytest.raises(DataIntegrityError):
        store.get(digest, verify=True)
    assert store.put(payload, expected_sha256=digest) == digest
    assert store.get(digest, verify=True) == payload

    # Directory at blob path must NOT crash get()/read_chunk() with Windows PermissionError
    dir_payload = b"dir-collision"
    dir_sha = sha256_bytes(dir_payload)
    dir_path = store.path_for(dir_sha)
    dir_path.mkdir(parents=True, exist_ok=True)
    assert not store.has(dir_sha)
    assert store.get(dir_sha) is None
    assert store.read_chunk(dir_sha, offset=0, length=4) is None
    with pytest.raises(DataIntegrityError, match="directory"):
        store.put(dir_payload, expected_sha256=dir_sha)

    # Symlink rejected deterministically for both final and partial paths
    real_is_symlink = Path.is_symlink

    def _fake_symlink(self_path: Path) -> bool:
        if self_path == blob_path or self_path.suffix == ".part":
            return True
        return real_is_symlink(self_path)

    monkeypatch.setattr(Path, "is_symlink", _fake_symlink)
    with pytest.raises(DataIntegrityError, match="Symlink"):
        store.path_for(digest)
    with pytest.raises(DataIntegrityError, match="Symlink"):
        store.partial_path_for(digest)
    with pytest.raises(DataIntegrityError, match="Symlink"):
        store.put(payload, expected_sha256=digest)


def test_local_blob_store_concurrent_partial_uploads_and_media_streaming(tmp_path: Path) -> None:
    store = LocalBlobStore(tmp_path / "blobs", retry_sleep=lambda _s: None)
    chunk0 = b"chunk-zero-" * 1024  # 11 KiB
    chunk1 = b"chunk-one--" * 1024  # 11 KiB
    full_payload = chunk0 + chunk1
    sha = sha256_bytes(full_payload)

    # Empty chunk rejected without creating a stale 0-byte .part file
    with pytest.raises(ValidationError, match="non-empty") as empty_err:
        store.write_chunk(sha, offset=0, data=b"", expected_total_size=len(full_payload))
    assert empty_err.value.code == "BLOB_CHUNK_EMPTY"
    assert store.partial_size(sha) == 0
    assert not store.partial_path_for(sha).exists()

    # 8 concurrent retries at offset=0: strictly ONE succeeds, 7 fail with BLOB_OFFSET_MISMATCH
    worker_count = 8
    barrier = threading.Barrier(worker_count)
    successes: list[int] = []
    mismatches: list[str] = []
    unexpected: list[BaseException] = []
    res_lock = threading.Lock()

    def _race_chunk0() -> None:
        barrier.wait(timeout=5.0)
        try:
            new_off = store.write_chunk(
                sha,
                offset=0,
                data=chunk0,
                expected_total_size=len(full_payload),
            )
            with res_lock:
                successes.append(new_off)
        except ValidationError as exc:
            with res_lock:
                mismatches.append(exc.code)
        except BaseException as exc:  # pragma: no cover - defensive failure capture
            with res_lock:
                unexpected.append(exc)

    threads = [threading.Thread(target=_race_chunk0) for _ in range(worker_count)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=10.0)

    assert not unexpected
    assert successes == [len(chunk0)]
    assert mismatches == ["BLOB_OFFSET_MISMATCH"] * (worker_count - 1)
    assert store.partial_size(sha) == len(chunk0)

    # Complete second chunk and verify concurrent finalize + stale write never corrupt final blob
    assert store.write_chunk(
        sha,
        offset=len(chunk0),
        data=chunk1,
        expected_total_size=len(full_payload),
    ) == len(full_payload)
    fin_barrier = threading.Barrier(2)
    fin_results: list[str] = []
    fin_errors: list[BaseException] = []

    def _finalize() -> None:
        fin_barrier.wait(timeout=5.0)
        try:
            committed = store.finalize_partial(sha, expected_total_size=len(full_payload))
            with res_lock:
                fin_results.append(str(committed))
        except BaseException as exc:
            with res_lock:
                fin_errors.append(exc)

    def _stale_retry() -> None:
        fin_barrier.wait(timeout=5.0)
        try:
            store.write_chunk(
                sha,
                offset=len(chunk0),
                data=chunk1,
                expected_total_size=len(full_payload),
            )
        except (ValidationError, DataIntegrityError):
            pass
        except BaseException as exc:
            with res_lock:
                fin_errors.append(exc)

    t1 = threading.Thread(target=_finalize)
    t2 = threading.Thread(target=_stale_retry)
    t1.start()
    t2.start()
    t1.join(timeout=10.0)
    t2.join(timeout=10.0)
    assert not fin_errors
    assert fin_results == [str(sha)]
    assert store.get(sha, verify=True) == full_payload

    # LocalBlobStore.put_stream: dedup + max_bytes / hash-mismatch temp cleanup
    s_sha, s_len = store.put_stream([chunk0, b"", chunk1], max_bytes=len(full_payload))
    assert (s_sha, s_len) == (sha, len(full_payload))

    with pytest.raises(ValidationError, match="exceeds limit"):
        store.put_stream([b"123456", b"7890"], max_bytes=8)
    with pytest.raises(DataIntegrityError, match="SHA-256 mismatch"):
        store.put_stream([b"abc"], expected_sha256=sha256_bytes(b"xyz"))
    partial_dir = tmp_path / "blobs" / ".partial"
    assert list(partial_dir.glob(".ingest.*.tmp")) == []

    # End-to-end MediaService streaming ingest & HTTP-Range chunk reads via AppContainer
    clk = _MutableClock()
    with _build_node(tmp_path / "node", "win", clk, enable_mirror=False) as app:
        att = app.media_service.attach_stream(
            owner_type="diary",
            owner_id="2026-12-09",
            chunks=[b"01234567", b"89abcdef"],
            media_kind="video",
            ext="mp4",
            mime_type="video/mp4",
        )
        assert att.size_bytes == 16
        assert app.media_service.stat_blob(att.sha256) == 16
        assert app.media_service.read_blob_chunk(att.sha256, offset=4, length=6) == b"456789"
        assert app.media_service.read_blob_chunk(att.sha256, offset=12, length=10) == b"cdef"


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


def test_sqlite_media_checks_surrogate_no_orphan_and_bootstrap_close_safety(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    clk = _MutableClock()
    ts = format_utc_us(clk.now_utc())
    good_sha = str(sha256_bytes(b"ok"))

    with _build_node(tmp_path / "win", "win", clk, enable_mirror=True) as app:
        assert [m.version for m in app.db.applied_migrations()] == [
            1,
            2,
            3,
            4,
            5,
            6,
            7,
            8,
            9,
            10,
            11,
            12,
            13,
            14,
            15,
            16,
            17,
            18,
            19,
            20,
            21,
            22,
            23,
        ]

        bad_rows = [
            ("x1", "diary", "2026-12-08", good_sha, "exe", "png", "image/png", 1, "win#1", None),
            (
                "x2",
                "diary",
                "2026-12-08",
                "deadbeef",
                "image",
                "png",
                "image/png",
                1,
                "win#1",
                None,
            ),
            (
                "x3",
                "diary",
                "2026-12-08",
                good_sha.upper(),
                "image",
                "png",
                "image/png",
                1,
                "win#1",
                None,
            ),
            (
                "x4",
                "diary",
                "2026-12-08",
                "../" + "a" * 61,
                "image",
                "png",
                "image/png",
                1,
                "win#1",
                None,
            ),
            ("x5", "diary", "2026-12-08", good_sha, "image", "../x", "image/png", 1, "win#1", None),
            ("x6", "   ", "2026-12-08", good_sha, "image", "png", "image/png", 1, "win#1", None),
            (
                " x7 ",
                "diary",
                "2026-12-08",
                good_sha,
                "image",
                "png",
                "image/png",
                1,
                "win#1",
                None,
            ),
            ("x8", "diary", "2026-12-08", good_sha, "image", "png", "image/png", -1, "win#1", None),
            ("x9", "diary", "2026-12-08", good_sha, "image", "png", "image/png", 1, "win#1", ""),
        ]
        for row_vals in bad_rows:
            with pytest.raises(sqlite3.IntegrityError), app.db.transaction() as conn:
                conn.execute(
                    """
                    INSERT INTO media_attachments(
                        id, owner_type, owner_id, sha256, media_kind, ext, mime_type, size_bytes,
                        sort_order, created_at, updated_at, updated_by, received_from_peer, sync_seq
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?, ?, 1)
                    """,
                    (*row_vals[:8], ts, ts, row_vals[8], row_vals[9]),
                )

        orphan_payload = b"must-not-touch-disk"
        with pytest.raises(ValidationError, match="valid UTF-8"):
            app.media_service.attach_bytes(
                owner_type="diary",
                owner_id="2026-12-08",
                data=orphan_payload,
                media_kind="audio",
                ext="m4a",
                mime_type="audio/mp4",
                transcript_text="bad\ud800",
            )
        assert not app.blob_store.has(sha256_bytes(orphan_payload))

        assert app.diary_files is not None
        dir_md = app.diary_files.path_for_date(LocalDate("2026-11-11"))
        dir_md.mkdir(parents=True, exist_ok=True)
        with pytest.raises(MirrorInvalidTargetError):
            app.diary_files.read(LocalDate("2026-11-11"))

        with app.db.read(), pytest.raises(RuntimeError, match="Cannot close Database"):
            app.close()
        app.close()
        with pytest.raises(RuntimeError, match="closed"):
            app.db.current_sync_seq()
        app.close()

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


class _SyntheticMoodSyncAdapter:
    """Test-only 4th syncable LWW table proving OCP: zero edits to contexts/sync/."""

    @property
    def table_name(self) -> str:
        return "synthetic_ocp_entries"

    @property
    def apply_order(self) -> int:
        return 50

    @staticmethod
    def _sqlite_to_row(r: sqlite3.Row) -> SyncRow:
        return SyncRow(
            table="synthetic_ocp_entries",
            pk=str(r["id"]),
            payload={"score": int(r["score"]), "note": str(r["note"])},
            created_at=UtcTimestamp(str(r["created_at"])),
            updated_at=UtcTimestamp(str(r["updated_at"])),
            updated_by=InstanceId(str(r["updated_by"])),
            deleted_at=UtcTimestamp(str(r["deleted_at"])) if r["deleted_at"] is not None else None,
            received_from_peer=(
                InstanceId(str(r["received_from_peer"]))
                if r["received_from_peer"] is not None
                else None
            ),
            sync_seq=int(r["sync_seq"]),
        )

    def extract_changes(
        self,
        conn: sqlite3.Connection,
        since_seq: int,
        target_peer_id: InstanceId,
    ) -> tuple[SyncRow, ...]:
        checked_since = require_sqlite_non_neg_int(since_seq, "since_seq")
        peer_str = require_identifier(str(target_peer_id), "target_peer_id")
        rows = conn.execute(
            """
            SELECT * FROM synthetic_ocp_entries
            WHERE sync_seq > ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            (checked_since, peer_str),
        ).fetchall()
        return tuple(self._sqlite_to_row(r) for r in rows)

    def iter_changes(
        self,
        conn: sqlite3.Connection,
        *,
        since_seq: int,
        upper_seq: int,
        target_peer_id: InstanceId,
    ) -> Iterator[SyncRow]:
        checked_since = require_sqlite_non_neg_int(since_seq, "since_seq")
        checked_upper = require_sqlite_non_neg_int(upper_seq, "upper_seq")
        peer_str = require_identifier(str(target_peer_id), "target_peer_id")
        cur = conn.execute(
            """
            SELECT * FROM synthetic_ocp_entries
            WHERE sync_seq > ?
              AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            (checked_since, checked_upper, peer_str),
        )
        try:
            while True:
                r = cur.fetchone()
                if r is None:
                    break
                yield self._sqlite_to_row(r)
        finally:
            cur.close()

    def validate_row(self, row: SyncRow) -> None:
        if row.table != "synthetic_ocp_entries" or frozenset(row.payload.keys()) != frozenset(
            {"score", "note"}
        ):
            raise ValidationError("Invalid synthetic_ocp_entries SyncRow", code="INVALID_SYNC_ROW")
        score = row.payload["score"]
        if isinstance(score, bool) or not isinstance(score, int) or not (1 <= score <= 5):
            raise ValidationError("mood score must be 1..5", code="INVALID_SYNC_ROW")
        if not isinstance(row.payload["note"], str):
            raise ValidationError("mood note must be str", code="INVALID_SYNC_ROW")

    def apply_row(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        peer_instance_id: InstanceId,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        self.validate_row(row)
        existing = conn.execute(
            "SELECT * FROM synthetic_ocp_entries WHERE id = ?",
            (row.pk,),
        ).fetchone()
        local = self._sqlite_to_row(existing) if existing is not None else None
        merged, changed = merge_lww_row(local, row, peer_instance_id)
        if not changed:
            return TableApplyOutcome(mutated=0, generated_local_merges=0)

        seq = next_sync_seq()
        conn.execute(
            """
            INSERT INTO synthetic_ocp_entries(
                id, score, note, created_at, updated_at, updated_by,
                deleted_at, received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                score = excluded.score,
                note = excluded.note,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            (
                merged.pk,
                merged.payload["score"],
                merged.payload["note"],
                str(merged.created_at),
                str(merged.updated_at),
                str(merged.updated_by),
                str(merged.deleted_at) if merged.deleted_at is not None else None,
                str(merged.received_from_peer) if merged.received_from_peer is not None else None,
                seq,
            ),
        )
        return TableApplyOutcome(
            mutated=1,
            generated_local_merges=1 if merged.received_from_peer is None else 0,
            changed_keys_by_table={"synthetic_ocp_entries": frozenset({merged.pk})},
        )


class _RecordingMoodHook:
    def __init__(self) -> None:
        self.seen_mood_ids: list[str] = []

    def on_sync_applied(self, changed_keys_by_table: Mapping[str, frozenset[str]]) -> bool:
        self.seen_mood_ids.extend(
            sorted(changed_keys_by_table.get("synthetic_ocp_entries", frozenset()))
        )
        return False


def test_sync_ocp_plugs_in_fourth_lww_table_with_zero_sync_core_edits(tmp_path: Path) -> None:
    """Adding a brand-new syncable table requires ONLY a table adapter + wiring (zero sync edits)."""
    clk = _MutableClock()
    mood_ddl = """
    CREATE TABLE synthetic_ocp_entries (
        id TEXT PRIMARY KEY NOT NULL,
        score INTEGER NOT NULL CHECK (score BETWEEN 1 AND 5),
        note TEXT NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        updated_by TEXT NOT NULL,
        deleted_at TEXT,
        received_from_peer TEXT,
        sync_seq INTEGER NOT NULL
    )
    """
    with (
        Database(tmp_path / "a.db", device_prefix="win", clock=clk) as db_a,
        Database(tmp_path / "b.db", device_prefix="ios", clock=clk) as db_b,
    ):
        for db in (db_a, db_b):
            with db.transaction() as conn:
                conn.execute(mood_ddl)

        adapter = _SyntheticMoodSyncAdapter()
        hook_b = _RecordingMoodHook()
        store_a = SqliteSyncStore(db_a, adapters=(adapter,))
        store_b = SqliteSyncStore(db_b, adapters=(adapter,))
        eng_a = SyncEngine(store=store_a, uow=db_a, clock=clk)
        eng_b = SyncEngine(store=store_b, uow=db_b, clock=clk, post_sync_hooks=(hook_b,))

        ts1 = str(format_utc_us(clk.now_utc()))
        with db_a.transaction() as conn:
            seq = db_a.next_sync_seq()
            conn.execute(
                """
                INSERT INTO synthetic_ocp_entries(
                    id, score, note, created_at, updated_at, updated_by, sync_seq
                ) VALUES ('mood-1', 5, 'calm', ?, ?, ?, ?)
                """,
                (ts1, ts1, str(db_a.instance_id), seq),
            )
        # Same-timestamp soft-delete on B beats active on A under generic LWW!
        with db_b.transaction() as conn:
            seq = db_b.next_sync_seq()
            conn.execute(
                """
                INSERT INTO synthetic_ocp_entries(
                    id, score, note, created_at, updated_at, updated_by, deleted_at, sync_seq
                ) VALUES ('mood-1', 2, 'deleted', ?, ?, ?, ?, ?)
                """,
                (ts1, ts1, str(db_b.instance_id), ts1, seq),
            )
            seq2 = db_b.next_sync_seq()
            conn.execute(
                """
                INSERT INTO synthetic_ocp_entries(
                    id, score, note, created_at, updated_at, updated_by, sync_seq
                ) VALUES ('mood-2', 4, 'energized', ?, ?, ?, ?)
                """,
                (ts1, ts1, str(db_b.instance_id), seq2),
            )

        summary = eng_b.sync_with(InMemorySyncTransport(eng_a))
        assert summary.converged
        assert summary.changed_keys_by_table == {}  # B's delete won locally over A's active
        assert hook_b.seen_mood_ids == []

        # Both nodes converge on deleted mood-1 + active mood-2 with zero echo on next sync
        batch_a = store_a.get_changes_since(0, InstanceId("obs#1"))
        batch_b = store_b.get_changes_since(0, InstanceId("obs#1"))
        snap_a = {r.pk: r.canonical_json() for r in batch_a.rows_for("synthetic_ocp_entries")}
        snap_b = {r.pk: r.canonical_json() for r in batch_b.rows_for("synthetic_ocp_entries")}
        assert snap_a == snap_b
        assert len(snap_a) == 2

        quiet = eng_b.sync_with(InMemorySyncTransport(eng_a))
        assert quiet.pulled_rows == 0
        assert quiet.pushed_rows == 0

        # New row on A propagates to B and fires B's table-agnostic PostSyncHook
        clk.advance(5)
        ts2 = str(format_utc_us(clk.now_utc()))
        with db_a.transaction() as conn:
            seq3 = db_a.next_sync_seq()
            conn.execute(
                """
                INSERT INTO synthetic_ocp_entries(
                    id, score, note, created_at, updated_at, updated_by, sync_seq
                ) VALUES ('mood-3', 5, 'great', ?, ?, ?, ?)
                """,
                (ts2, ts2, str(db_a.instance_id), seq3),
            )
        s2 = eng_b.sync_with(InMemorySyncTransport(eng_a))
        assert s2.changed_keys_by_table == {"synthetic_ocp_entries": frozenset({"mood-3"})}
        assert hook_b.seen_mood_ids == ["mood-3"]

        # Unregistered table in incoming batch is rejected fail-closed!
        unknown_row = SyncRow(
            table="unknown_table",
            pk="u1",
            payload={"x": 1},
            created_at=UtcTimestamp(ts2),
            updated_at=UtcTimestamp(ts2),
            updated_by=db_a.instance_id,
            sync_seq=1,
        )
        with pytest.raises(ValidationError, match="Unregistered sync table"):
            store_b.apply_batch(
                SyncChangesBatch(
                    from_instance_id=db_a.instance_id,
                    max_seq=1,
                    tables={"unknown_table": (unknown_row,)},
                )
            )


def test_resumable_chunked_blob_download_upload_corruption_and_decoupled_sync(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Verify multi-chunk resumable download/upload, zero monolithic get(), corruption cleanup,
    empty 0-byte blobs, and decoupled metadata-then-blob sync."""
    clk = _MutableClock()
    with (
        _build_node(
            tmp_path / "win",
            "win",
            clk,
            enable_mirror=False,
            blob_chunk_bytes=8,
        ) as win,
        _build_node(
            tmp_path / "ios",
            "ios",
            clk,
            enable_mirror=False,
            blob_chunk_bytes=8,
        ) as ios,
    ):
        # 1. Prove chunked transfer NEVER calls monolithic LocalBlobStore.get() on either node!
        orig_win_get = win.blob_store.get
        orig_ios_get = ios.blob_store.get

        def _forbid_monolithic_get(*_args: object, **_kwargs: object) -> bytes | None:
            raise AssertionError("Chunked blob sync must NEVER call monolithic get()")

        # 2. Download resume: 35-byte video payload (5 chunks: offsets 0, 8, 16, 24, 32)
        dl_payload = b"0123456789abcdefghijklmnopqrstuvwxyz"[:35]
        dl_att = win.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-08",
            data=dl_payload,
            media_kind="video",
            ext="mp4",
            mime_type="video/mp4",
        )
        # First sync metadata ONLY (decoupled mode: sync_blobs=False)
        meta_sum = ios.sync_engine.sync_with(
            InMemorySyncTransport(win.sync_engine),
            sync_blobs=False,
        )
        assert meta_sum.pulled_rows == 1
        assert meta_sum.blobs_downloaded == 0
        assert not ios.blob_store.has(dl_att.sha256)

        monkeypatch.setattr(win.blob_store, "get", _forbid_monolithic_get)
        monkeypatch.setattr(ios.blob_store, "get", _forbid_monolithic_get)

        # Drop connection after 2 chunks (16 bytes staged in .partial)
        flaky_dl = InMemorySyncTransport(win.sync_engine, fail_download_after_chunks=2)
        with pytest.raises(_ChunkNetworkDropError):
            ios.sync_engine.sync_blobs_with(flaky_dl)
        assert flaky_dl.downloaded_chunks == [(dl_att.sha256, 0), (dl_att.sha256, 8)]
        assert not ios.blob_store.has(dl_att.sha256)
        assert ios.blob_store.partial_size(dl_att.sha256) == 16

        # Resume download: MUST only request offsets 16, 24, 32 (never re-download 0 or 8!)
        resume_dl = InMemorySyncTransport(win.sync_engine)
        dl_res = ios.sync_engine.sync_blobs_with(resume_dl)
        assert dl_res.blobs_downloaded == 1
        assert dl_res.bytes_downloaded == 19
        assert resume_dl.downloaded_chunks == [
            (dl_att.sha256, 16),
            (dl_att.sha256, 24),
            (dl_att.sha256, 32),
        ]
        assert ios.blob_store.has(dl_att.sha256)
        assert ios.blob_store.partial_size(dl_att.sha256) == 0

        # 3. Upload resume: 35-byte payload from iOS -> Windows, drop after 2 chunks
        up_payload = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ012345678"
        up_att = ios.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-08",
            data=up_payload,
            media_kind="video",
            ext="mp4",
            mime_type="video/mp4",
        )
        ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine), sync_blobs=False)

        flaky_up = InMemorySyncTransport(win.sync_engine, fail_upload_after_chunks=2)
        with pytest.raises(_ChunkNetworkDropError):
            ios.sync_engine.sync_blobs_with(flaky_up)
        assert flaky_up.uploaded_chunks == [(up_att.sha256, 0), (up_att.sha256, 8)]
        assert win.blob_store.partial_size(up_att.sha256) == 16
        assert win.sync_engine.blob_upload_offset(up_att.sha256) == 16

        # Resume upload: MUST only send offsets 16, 24, 32 (never re-upload 0 or 8!)
        resume_up = InMemorySyncTransport(win.sync_engine)
        up_res = ios.sync_engine.sync_blobs_with(resume_up)
        assert up_res.blobs_uploaded == 1
        assert up_res.bytes_uploaded == 19
        assert resume_up.uploaded_chunks == [
            (up_att.sha256, 16),
            (up_att.sha256, 24),
            (up_att.sha256, 32),
        ]
        assert resume_up.finalized_uploads == [up_att.sha256]
        assert win.blob_store.has(up_att.sha256)
        assert win.blob_store.partial_size(up_att.sha256) == 0

        # 4. Corrupted chunk during upload aborts & cleans host .part so next retry succeeds cleanly
        bad_up_payload = b"corrupt-upload-recovery-test-bytes!"
        bad_up_att = ios.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-08",
            data=bad_up_payload,
            media_kind="file",
            ext="bin",
            mime_type="application/octet-stream",
        )
        ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine), sync_blobs=False)
        with pytest.raises(DataIntegrityError, match="SHA-256"):
            ios.sync_engine.sync_blobs_with(
                InMemorySyncTransport(win.sync_engine, corrupt_upload_for={bad_up_att.sha256})
            )
        assert not win.blob_store.has(bad_up_att.sha256)
        assert win.blob_store.partial_size(bad_up_att.sha256) == 0
        assert (
            ios.sync_engine.sync_blobs_with(InMemorySyncTransport(win.sync_engine)).blobs_uploaded
            == 1
        )

        # 5. 0-byte empty blob transfers cleanly in both directions
        empty_dl = win.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-08",
            data=b"",
            media_kind="file",
            ext="txt",
            mime_type="text/plain",
        )
        empty_sum = ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine))
        assert empty_sum.blobs_downloaded == 1
        assert ios.blob_store.stat_size(empty_dl.sha256) == 0

        # Restore get() and verify exact byte fidelity on both sides
        monkeypatch.setattr(win.blob_store, "get", orig_win_get)
        monkeypatch.setattr(ios.blob_store, "get", orig_ios_get)
        assert ios.blob_store.get(dl_att.sha256, verify=True) == dl_payload
        assert win.blob_store.get(up_att.sha256, verify=True) == up_payload
        assert win.blob_store.get(bad_up_att.sha256, verify=True) == bad_up_payload
        assert ios.blob_store.get(empty_dl.sha256, verify=True) == b""

        # 6. Host chunk security: oversized chunk & non-sequential offset rejected
        tiny_eng = SyncEngine(
            store=win.sync_store,
            uow=win.db,
            clock=clk,
            blobs=win.blob_store,
            blob_chunk_bytes=4,
            max_chunk_bytes=4,
        )
        with pytest.raises(ValidationError, match="Chunk length"):
            tiny_eng.read_blob_chunk(dl_att.sha256, offset=0, length=5)
        with pytest.raises(ValidationError, match="exceeds blob size"):
            tiny_eng.read_blob_chunk(dl_att.sha256, offset=999, length=4)
        with pytest.raises(ValidationError, match="non-empty"):
            tiny_eng.store_blob_chunk(dl_att.sha256, offset=0, data=b"")
        with pytest.raises(ValidationError, match="Chunk size"):
            tiny_eng.store_blob_chunk(dl_att.sha256, offset=0, data=b"12345")
        with pytest.raises(ValidationError, match="Expected chunk offset"):
            win.sync_engine.store_blob_chunk(dl_att.sha256, offset=4, data=b"abcd")


def test_sync_protocol_security_regressions_mirror_hooks_and_concurrency(
    tmp_path: Path,
) -> None:
    clk = _MutableClock()
    with (
        _build_node(
            tmp_path / "win",
            "win",
            clk,
            enable_mirror=True,
            max_blob_bytes=1024,
            blob_chunk_bytes=16,
        ) as win,
        _build_node(
            tmp_path / "ios",
            "ios",
            clk,
            enable_mirror=False,
            max_blob_bytes=1024,
            blob_chunk_bytes=16,
        ) as ios,
        _build_node(
            tmp_path / "ipad",
            "ipad",
            clk,
            enable_mirror=False,
            max_blob_bytes=1024,
            blob_chunk_bytes=16,
        ) as ipad,
    ):
        # 1. Input & protocol safety guards
        with pytest.raises(ValidationError, match="itself"):
            win.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine))
        with pytest.raises(ValidationError, match="itself"):
            win.sync_engine.handle_pull(win.instance_id, 0)
        with pytest.raises(ValidationError, match="whitespace"):
            win.sync_engine.handle_pull(InstanceId(f" {win.instance_id} "), 0)
        with pytest.raises(ValidationError, match="between 0"):
            win.sync_engine.handle_pull(ios.instance_id, SQLITE_INT64_MAX + 1)
        with pytest.raises(ValidationError, match="itself"):
            win.sync_engine.handle_push(
                SyncChangesBatch(from_instance_id=win.instance_id, max_seq=0)
            )
        for bad_rounds in (0, cast(int, True), MAX_SYNC_ROUNDS + 1):
            with pytest.raises(ValidationError, match="max_rounds"):
                ios.sync_engine.sync_with(
                    InMemorySyncTransport(win.sync_engine), max_rounds=bad_rounds
                )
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
        with pytest.raises(ValidationError, match="Invalid SHA-256"):
            win.sync_engine.missing_blobs([Sha256Hex("bad")])
        with pytest.raises(ValidationError, match="Invalid SHA-256"):
            win.sync_engine.read_blob_chunk(Sha256Hex("bad"), offset=0, length=8)
        with pytest.raises(ValidationError, match="Invalid SHA-256"):
            win.sync_engine.store_blob_chunk(Sha256Hex("bad"), offset=0, data=b"x")
        with pytest.raises(ValidationError, match="Invalid SHA-256"):
            win.sync_engine.blob_upload_offset(Sha256Hex("bad"))
        with pytest.raises(ValidationError, match="Invalid SHA-256"):
            win.sync_engine.finalize_blob_upload(Sha256Hex("bad"))

        no_blob_engine = SyncEngine(store=ios.sync_store, uow=ios.db, clock=clk, blobs=None)
        dummy_sha = sha256_bytes(b"dummy")
        assert no_blob_engine.missing_blobs([dummy_sha]) == []
        assert no_blob_engine.read_blob_chunk(dummy_sha, offset=0, length=8) is None
        with pytest.raises(ValidationError, match="not configured"):
            no_blob_engine.store_blob_chunk(dummy_sha, offset=0, data=b"dummy")

        # Single-flight concurrency lock rejects simultaneous sync_with calls
        entered_hello = threading.Event()
        release_hello = threading.Event()

        def _pause_before_hello() -> None:
            entered_hello.set()
            assert release_hello.wait(timeout=5.0)

        tx_slow = InMemorySyncTransport(win.sync_engine, before_hello_hook=_pause_before_hello)
        t_err: list[BaseException] = []

        def _slow_sync() -> None:
            try:
                ios.sync_engine.sync_with(tx_slow)
            except BaseException as exc:
                t_err.append(exc)

        th = threading.Thread(target=_slow_sync)
        th.start()
        assert entered_hello.wait(timeout=5.0)
        with pytest.raises(ConflictError, match="already in progress"):
            ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine))
        release_hello.set()
        th.join(timeout=5.0)
        assert not t_err

        # 2. Host backup rollback (seq regression with SAME instance_id) rejected + zero empty push
        win.diary_service.save_diary(
            "2026-12-07",
            "win baseline",
            expected=win.diary_service.get_diary_snapshot("2026-12-07").to_expected_version(),
        )
        pull_only_tx = InMemorySyncTransport(win.sync_engine)
        pull_sum = ios.sync_engine.sync_with(pull_only_tx)
        assert pull_sum.pulled_rows == 1
        assert pull_sum.converged
        assert pull_sum.changed_keys_by_table == {"diary": frozenset({"2026-12-07"})}
        assert pull_only_tx.push_calls == 0

        with pytest.raises(ConflictError, match="regressed"):
            ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine, hello_seq_override=0))
        with pytest.raises(ConflictError, match="regressed"):
            ios.sync_engine.sync_with(
                InMemorySyncTransport(win.sync_engine, override_pull_max_seq=0)
            )

        # 3. Push host epoch change & inflated ack seq guards
        clk.advance(5)
        ios.diary_service.save_diary(
            "2026-12-08",
            "v1 from ios",
            expected=ios.diary_service.get_diary_snapshot("2026-12-08").to_expected_version(),
        )
        with pytest.raises(ConflictError, match="during push"):
            ios.sync_engine.sync_with(
                InMemorySyncTransport(
                    win.sync_engine, override_push_host_id=InstanceId("win#other")
                )
            )
        with pytest.raises(ValidationError, match="future client seq"):
            ios.sync_engine.sync_with(
                InMemorySyncTransport(win.sync_engine, inflate_ack_client_seq=5)
            )

        # 4. Quint Catch #1: Push Ack drop + subsequent host edit -> ZERO false conflict!
        clk.advance(5)
        ios.diary_service.save_diary(
            "2026-12-08",
            "v2 from ios",
            expected=ios.diary_service.get_diary_snapshot("2026-12-08").to_expected_version(),
        )
        with pytest.raises(_DroppedAckError):
            ios.sync_engine.sync_with(
                InMemorySyncTransport(win.sync_engine, drop_next_push_ack=True)
            )
        assert win.diary_files is not None
        assert win.diary_files.read(LocalDate("2026-12-08")).content_md == "v2 from ios"

        clk.advance(10)
        win.diary_service.save_diary(
            "2026-12-08",
            "v3 edited on win",
            expected=win.diary_service.get_diary_snapshot("2026-12-08").to_expected_version(),
        )
        ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine))
        assert ios.diary_service.list_conflicts(diary_date="2026-12-08") == []
        assert win.diary_service.list_conflicts(diary_date="2026-12-08") == []
        ios_d = ios.diary_service.get_diary("2026-12-08")
        assert ios_d is not None
        assert ios_d.content_md == "v3 edited on win"

        # 5. Stale external .md edit on Windows IS visible to iOS pull-only sync
        clk.advance(10)
        p_ext = win.diary_files.path_for_date(LocalDate("2026-12-12"))
        p_ext.parent.mkdir(parents=True, exist_ok=True)
        p_ext.write_text("edited in obsidian", encoding="utf-8")
        _set_mtime(p_ext, clk.now_utc())
        pull_ext = ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine))
        assert pull_ext.pulled_rows >= 1
        ios_ext = ios.diary_service.get_diary("2026-12-12")
        assert ios_ext is not None
        assert ios_ext.content_md == "edited in obsidian"

        # 6. Host mid-push mirror conflict surfaces via hook return + repull in same session
        clk.advance(10)
        ios.diary_service.save_diary(
            "2026-12-12",
            "ios older edit",
            expected=ios.diary_service.get_diary_snapshot("2026-12-12").to_expected_version(),
        )
        p_12 = win.diary_files.path_for_date(LocalDate("2026-12-12"))

        def _drop_external_md_mid_sync() -> None:
            clk.advance(30)
            p_12.write_text("win external newer mid-sync", encoding="utf-8")
            _set_mtime(p_12, clk.now_utc())

        mid_md_sum = ios.sync_engine.sync_with(
            InMemorySyncTransport(win.sync_engine, after_pull_hook=_drop_external_md_mid_sync),
            max_rounds=3,
        )
        assert mid_md_sum.rounds >= 2
        assert mid_md_sum.converged
        assert _snapshot_node_logical_state(ios) == _snapshot_node_logical_state(win)
        assert len(ios.diary_service.list_conflicts(diary_date="2026-12-12")) == 1

        # 7. Windows as initiator: pulled edit conflicts with external .md -> pushed same session
        clk.advance(10)
        ios.diary_service.save_diary(
            "2026-12-12",
            "ios newer while win offline",
            expected=ios.diary_service.get_diary_snapshot("2026-12-12").to_expected_version(),
        )
        clk.advance(20)
        p_12.write_text("win initiator external", encoding="utf-8")
        _set_mtime(p_12, clk.now_utc())
        win_init_sum = win.sync_engine.sync_with(InMemorySyncTransport(ios.sync_engine))
        assert win_init_sum.converged
        assert _snapshot_node_logical_state(win) == _snapshot_node_logical_state(ios)

        # 8. max_rounds=1 exhaustion reports converged=False cleanly
        clk.advance(10)
        ios.diary_service.save_diary(
            "2026-12-13",
            "ios race 1",
            expected=ios.diary_service.get_diary_snapshot("2026-12-13").to_expected_version(),
        )

        def _win_race() -> None:
            clk.advance(20)
            win.diary_service.save_diary(
                "2026-12-13",
                "win race 1",
                expected=win.diary_service.get_diary_snapshot("2026-12-13").to_expected_version(),
            )

        unconv = ios.sync_engine.sync_with(
            InMemorySyncTransport(win.sync_engine, after_pull_hook=_win_race),
            max_rounds=1,
        )
        assert not unconv.converged
        conv = ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine))
        assert conv.converged
        assert _snapshot_node_logical_state(ios) == _snapshot_node_logical_state(win)

        # 9. 2-node echo suppression + 3-node relay forwarding
        quiet = ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine))
        assert quiet.pulled_rows == 0
        assert quiet.pushed_rows == 0
        assert ipad.sync_engine.sync_with(InMemorySyncTransport(ios.sync_engine)).pulled_rows >= 1
        assert _snapshot_node_logical_state(ipad) == _snapshot_node_logical_state(win)

        # 10. Blob security (soft-deleted block, unreferenced block, dedup, tamper cleanup, forged size)
        secret_att = ios.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-08",
            data=b"private-deleted-photo",
            media_kind="image",
            ext="png",
            mime_type="image/png",
        )
        clk.advance(2)
        ios.media_service.delete_attachment(secret_att.id)
        assert ios.blob_store.has(secret_att.sha256)
        assert ios.sync_engine.read_blob_chunk(secret_att.sha256, offset=0, length=16) is None

        live_bytes = b"live-client-upload-multi-chunk!"
        live_att = ios.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-08",
            data=live_bytes,
            media_kind="image",
            ext="png",
            mime_type="image/png",
        )
        with pytest.raises(ValidationError, match="unreferenced"):
            win.sync_engine.store_blob_chunk(live_att.sha256, offset=0, data=live_bytes[:8])
        with pytest.raises(ValidationError, match="unreferenced"):
            win.sync_engine.blob_upload_offset(live_att.sha256)
        with pytest.raises(ValidationError, match="unreferenced"):
            win.sync_engine.finalize_blob_upload(live_att.sha256)

        evil_tx = InMemorySyncTransport(win.sync_engine, missing_blobs_override=[secret_att.sha256])
        with pytest.raises(ValidationError, match="unoffered"):
            ios.sync_engine.sync_with(evil_tx)
        assert evil_tx.uploaded_chunks == []

        dup_tx = InMemorySyncTransport(
            win.sync_engine, missing_blobs_override=[live_att.sha256, live_att.sha256]
        )
        up_sum = ios.sync_engine.sync_with(dup_tx)
        assert up_sum.blobs_uploaded == 1
        assert dup_tx.finalized_uploads == [live_att.sha256]
        assert win.blob_store.get(live_att.sha256, verify=True) == live_bytes

        # Tampered chunked download aborts, deletes .part, and recovers on honest retry
        win_att = win.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-08",
            data=b"win-photo-bytes-long-enough-for-two-chunks",
            media_kind="image",
            ext="png",
            mime_type="image/png",
        )
        with pytest.raises(DataIntegrityError):
            ios.sync_engine.sync_with(
                InMemorySyncTransport(win.sync_engine, corrupt_download_for={win_att.sha256})
            )
        assert not ios.blob_store.has(win_att.sha256)
        assert ios.blob_store.partial_size(win_att.sha256) == 0
        assert (
            ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine)).blobs_downloaded == 1
        )

        # Forged size_bytes mismatch on finalize_blob_upload raises DataIntegrityError
        forged_data = b"size-test"
        forged_sha = sha256_bytes(forged_data)
        with win.db.transaction() as conn:
            seq = win.db.next_sync_seq()
            ts = str(format_utc_us(clk.now_utc()))
            conn.execute(
                """
                INSERT INTO media_attachments(
                    id, owner_type, owner_id, sha256, media_kind, ext, mime_type, size_bytes,
                    sort_order, created_at, updated_at, updated_by, sync_seq
                ) VALUES ('forged-sz', 'diary', '2026-12-08', ?, 'file', 'bin', 'app/bin', 999,
                          0, ?, ?, ?, ?)
                """,
                (str(forged_sha), ts, ts, str(win.instance_id), seq),
            )
        win.sync_engine.store_blob_chunk(forged_sha, offset=0, data=forged_data)
        with pytest.raises(DataIntegrityError, match="size"):
            win.sync_engine.finalize_blob_upload(forged_sha)
        assert win.blob_store.partial_size(forged_sha) == 0
        win.media_service.delete_attachment("forged-sz")

        # 11. Post-sync mirror error persists across healthy syncs until repaired
        bad_date = LocalDate("2026-12-20")
        good_date = LocalDate("2026-12-21")
        bad_path = win.diary_files.path_for_date(bad_date)
        bad_path.parent.mkdir(parents=True, exist_ok=True)
        bad_path.write_bytes(b"\xff\xfe\x80\x81")

        clk.advance(10)
        ios.diary_service.save_diary(
            str(bad_date),
            "synced to corrupt date",
            expected=ios.diary_service.get_diary_snapshot(str(bad_date)).to_expected_version(),
        )
        ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine))
        assert bad_date in win.last_mirror_hook_errors

        clk.advance(10)
        ios.diary_service.save_diary(
            str(good_date),
            "synced to healthy date",
            expected=ios.diary_service.get_diary_snapshot(str(good_date)).to_expected_version(),
        )
        ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine))
        assert bad_date in win.last_mirror_hook_errors
        assert win.diary_files.read(good_date).content_md == "synced to healthy date"

        bad_path.write_text("repaired utf8", encoding="utf-8")
        _set_mtime(bad_path, clk.now_utc())
        ios.sync_engine.sync_with(InMemorySyncTransport(win.sync_engine))
        assert bad_date not in win.last_mirror_hook_errors

        # 12. Handshake guards: clock skew (> 15m) & registered_tables mismatch reject before pull
        far_future = format_utc_us(clk.now_utc() + timedelta(minutes=16))
        far_past = format_utc_us(clk.now_utc() - timedelta(minutes=16))
        exact_edge = format_utc_us(clk.now_utc() + timedelta(minutes=15))
        with pytest.raises(ConflictError, match="Clock skew") as skew_hi:
            ios.sync_engine.sync_with(
                InMemorySyncTransport(win.sync_engine, hello_time_override=far_future)
            )
        assert skew_hi.value.code == "CLOCK_SKEW_TOO_LARGE"
        with pytest.raises(ConflictError, match="Clock skew") as skew_lo:
            ios.sync_engine.sync_with(
                InMemorySyncTransport(win.sync_engine, hello_time_override=far_past)
            )
        assert skew_lo.value.code == "CLOCK_SKEW_TOO_LARGE"
        edge_tx = InMemorySyncTransport(win.sync_engine, hello_time_override=exact_edge)
        assert ios.sync_engine.sync_with(edge_tx).converged is True

        with pytest.raises(ConflictError, match="table schema mismatch") as tbl_err:
            ios.sync_engine.sync_with(
                InMemorySyncTransport(
                    win.sync_engine,
                    hello_tables_override=("diary", "diary_conflict_copies"),
                )
            )
        assert tbl_err.value.code == "SYNC_TABLES_MISMATCH"

        old_ios_id = ios.instance_id

    # 13. Single-device reinstall (new instance_id epoch) re-syncs cleanly
    with (
        _build_node(
            tmp_path / "ios_reinstalled", "ios", clk, enable_mirror=False, blob_chunk_bytes=16
        ) as ios_new,
        _build_node(tmp_path / "win", "win", clk, enable_mirror=True, blob_chunk_bytes=16) as win2,
    ):
        assert ios_new.instance_id != old_ios_id
        resync = ios_new.sync_engine.sync_with(InMemorySyncTransport(win2.sync_engine))
        assert resync.pulled_rows >= 4
        assert resync.blobs_downloaded == 2
        assert _snapshot_node_logical_state(ios_new) == _snapshot_node_logical_state(win2)


class _ThreeNodeSyncStateMachine(RuleBasedStateMachine):
    """3-node real SQLite WAL + Windows .md disk + multi-chunk BlobStore stateful verification."""

    def __init__(self) -> None:
        super().__init__()
        self._tmp = tempfile.TemporaryDirectory(prefix="lifeprism_3node_")
        self._root = Path(self._tmp.name)
        t0 = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC)
        self._clocks: dict[str, _MutableClock] = {
            "win": _MutableClock(t0),
            "ios": _MutableClock(t0),
            "ipad": _MutableClock(t0),
        }
        self._epoch = {"win": 0, "ios": 0, "ipad": 0}
        self._nodes: dict[str, AppContainer] = {
            "win": self._open("win", 0, enable_mirror=True),
            "ios": self._open("ios", 0, enable_mirror=False),
            "ipad": self._open("ipad", 0, enable_mirror=False),
        }
        self._date = LocalDate("2026-12-08")
        self._counter = 0
        self._media_ids = ["med-slot-1", "med-slot-2"]
        self._did_reset = False

        self._all_written: set[str] = set()
        self._superseded: set[str] = set()
        self._wiped_unbacked: set[str] = set()
        self._wiped_blobs: set[Sha256Hex] = set()
        self._node_deleted_media_ts: dict[str, dict[str, str]] = {
            "win": {},
            "ios": {},
            "ipad": {},
        }
        self._seen_conflict_ids: set[str] = set()
        self._edit_vv: dict[str, dict[str, int]] = {}

    def _open(self, name: str, epoch: int, *, enable_mirror: bool) -> AppContainer:
        return _build_node(
            self._root / f"{name}_e{epoch}",
            name,
            self._clocks[name],
            enable_mirror=enable_mirror,
            reconcile_before_sync=False,
            blob_chunk_bytes=7,  # Force multi-chunk transfer on every media blob
        )

    def _content_present_on_node(self, name: str, text: str) -> bool:
        app = self._nodes[name]
        entry = app.diary_service.get_diary(str(self._date))
        if entry is not None and entry.content_md == text:
            return True
        if any(
            c.content_md == text
            for c in app.diary_service.list_conflicts(diary_date=str(self._date))
        ):
            return True
        if name == "win" and app.diary_files is not None:
            disk = app.diary_files.read(self._date)
            if disk.exists and disk.content_md == text:
                return True
        return False

    def _content_exists_anywhere(self, text: str) -> bool:
        return any(self._content_present_on_node(n, text) for n in self._nodes)

    def _next_text(self, tag: str, crlf: bool = False) -> tuple[str, str]:
        self._counter += 1
        norm = f"{tag}-{self._counter}\nbody"
        raw = norm.replace("\n", "\r\n") if crlf else norm
        return raw, norm

    @rule(
        node=st.sampled_from(["win", "ios", "ipad"]), delta=st.integers(min_value=-20, max_value=20)
    )
    def skew_node_clock(self, node: str, delta: int) -> None:
        self._clocks[node].shift(delta)

    @rule(node=st.sampled_from(["win", "ios", "ipad"]), crlf=st.booleans())
    def edit_diary(self, node: str, crlf: bool) -> None:
        app = self._nodes[node]
        snap = app.diary_service.get_diary_snapshot(str(self._date))
        if snap.entry is not None:
            self._superseded.add(snap.entry.content_md)
        raw, norm = self._next_text(node, crlf=crlf)
        saved = app.diary_service.save_diary(
            str(self._date), raw, expected=snap.to_expected_version()
        ).entry
        self._all_written.add(norm)
        if saved.content_md == norm:
            self._edit_vv[norm] = dict(saved.vv)

    @rule(node=st.sampled_from(["win", "ios", "ipad"]))
    def delete_diary(self, node: str) -> None:
        app = self._nodes[node]
        snap = app.diary_service.get_diary_snapshot(str(self._date))
        if snap.entry is not None:
            self._superseded.add(snap.entry.content_md)
        app.diary_service.delete_diary(str(self._date), expected=snap.to_expected_version())

    @rule(crlf=st.booleans(), skew_sec=st.integers(min_value=-15, max_value=15))
    def win_external_md_edit(self, crlf: bool, skew_sec: int) -> None:
        win = self._nodes["win"]
        assert win.diary_files is not None
        prev_disk = win.diary_files.read(self._date)
        if prev_disk.exists:
            self._superseded.add(prev_disk.content_md)
        raw, norm = self._next_text("ext", crlf=crlf)
        p = win.diary_files.path_for_date(self._date)
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(raw.encode("utf-8"))
        _set_mtime(p, self._clocks["win"].now_utc() + timedelta(seconds=skew_sec))
        self._all_written.add(norm)

    @rule()
    def win_external_md_delete(self) -> None:
        win = self._nodes["win"]
        assert win.diary_files is not None
        prev_disk = win.diary_files.read(self._date)
        if prev_disk.exists:
            self._superseded.add(prev_disk.content_md)
        win.diary_files.remove_if_exists(self._date)

    @rule()
    def win_reconcile_mirror(self) -> None:
        win = self._nodes["win"]
        assert win.diary_mirror is not None
        win.diary_mirror.reconcile_date(str(self._date))
        seq = win.db.current_sync_seq()
        assert win.diary_mirror.reconcile_date(str(self._date)) == "noop"
        assert win.db.current_sync_seq() == seq

    @rule(
        node=st.sampled_from(["win", "ios", "ipad"]),
        slot=st.sampled_from([0, 1]),
        payload_idx=st.sampled_from([1, 2, 3]),
    )
    def attach_or_transcribe_media(self, node: str, slot: int, payload_idx: int) -> None:
        mid = self._media_ids[slot]
        app = self._nodes[node]
        existing = app.media_service.get_attachment(mid)
        if existing is None:
            if SqliteMediaRepository(app.db).get(mid) is not None:
                return
            data = f"blob-payload-chunked-{payload_idx}".encode()
            app.media_service.attach_bytes(
                owner_type="diary",
                owner_id=str(self._date),
                data=data,
                media_kind="audio",
                ext="m4a",
                mime_type="audio/mp4",
                attachment_id=mid,
            )
            self._wiped_blobs.discard(sha256_bytes(data))
        else:
            self._counter += 1
            text = "" if self._counter % 3 == 0 else f"tr-{node}-{self._counter}"
            app.media_service.update_transcript(mid, text)

    @rule(node=st.sampled_from(["win", "ios", "ipad"]), slot=st.sampled_from([0, 1]))
    def delete_media(self, node: str, slot: int) -> None:
        mid = self._media_ids[slot]
        app = self._nodes[node]
        if app.media_service.delete_attachment(mid):
            row = SqliteMediaRepository(app.db).get(mid)
            assert row is not None
            prev_ts = self._node_deleted_media_ts[node].get(mid)
            if prev_ts is None or str(row.updated_at) > prev_ts:
                self._node_deleted_media_ts[node][mid] = str(row.updated_at)

    @rule(node=st.sampled_from(["win", "ios", "ipad"]))
    def resolve_first_conflict(self, node: str) -> None:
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
        mid_race=st.booleans(),
        drop_blob_chunk=st.booleans(),
    )
    def sync_pair(
        self,
        pair: tuple[str, str],
        drop_ack: bool,
        mid_race: bool,
        drop_blob_chunk: bool,
    ) -> None:
        src, dst = pair

        def _inject_host_edit() -> None:
            host = self._nodes[dst]
            snap = host.diary_service.get_diary_snapshot(str(self._date))
            if snap.entry is not None:
                self._superseded.add(snap.entry.content_md)
            raw, norm = self._next_text(f"race-{dst}")
            host.diary_service.save_diary(str(self._date), raw, expected=snap.to_expected_version())
            self._all_written.add(norm)

        tx = InMemorySyncTransport(
            self._nodes[dst].sync_engine,
            drop_next_push_ack=drop_ack,
            after_pull_hook=_inject_host_edit if mid_race else None,
            fail_download_after_chunks=1 if drop_blob_chunk else None,
        )
        with contextlib.suppress(_DroppedAckError, _ChunkNetworkDropError):
            self._nodes[src].sync_engine.sync_with(tx)

    @rule()
    def reset_ipad_once(self) -> None:
        if self._did_reset:
            return
        self._did_reset = True
        only_here = {
            t
            for t in self._all_written
            if self._content_present_on_node("ipad", t)
            and not self._content_present_on_node("win", t)
            and not self._content_present_on_node("ios", t)
        }
        self._wiped_unbacked.update(only_here)
        # Metadata can arrive before bytes. A reset can destroy the sole complete
        # copy while another device still holds the metadata and a partial file.
        ipad = self._nodes["ipad"]
        for sha in set[Sha256Hex]().union(
            *(app.sync_store.active_blob_hashes() for app in self._nodes.values())
        ):
            if ipad.blob_store.get(sha, verify=True) is not None and all(
                self._nodes[n].blob_store.get(sha, verify=True) is None for n in ("win", "ios")
            ):
                self._wiped_blobs.add(sha)
        self._nodes["ipad"].close()
        self._epoch["ipad"] += 1
        self._node_deleted_media_ts["ipad"] = {}
        self._nodes["ipad"] = self._open("ipad", self._epoch["ipad"], enable_mirror=False)

    def node(self, name: str) -> AppContainer:
        return self._nodes[name]

    def _assert_full_convergence(self) -> None:
        win = self._nodes["win"]
        assert win.diary_mirror is not None
        assert win.diary_files is not None
        win.diary_mirror.reconcile_date(str(self._date), force=True)

        for src, dst in [
            ("ios", "win"),
            ("ipad", "win"),
            ("ios", "ipad"),
            ("ios", "win"),
            ("ipad", "win"),
        ]:
            self._nodes[src].sync_engine.sync_with(
                InMemorySyncTransport(self._nodes[dst].sync_engine)
            )

        snap_win = _snapshot_node_logical_state(win)
        snap_ios = _snapshot_node_logical_state(self._nodes["ios"])
        snap_ipad = _snapshot_node_logical_state(self._nodes["ipad"])
        assert snap_win == snap_ios == snap_ipad

        for src, dst in [("ios", "win"), ("ipad", "win")]:
            q = self._nodes[src].sync_engine.sync_with(
                InMemorySyncTransport(self._nodes[dst].sync_engine)
            )
            assert q.pulled_rows == 0
            assert q.pushed_rows == 0

        active_hashes = win.sync_store.active_blob_hashes()
        for name, app in self._nodes.items():
            assert app.sync_store.active_blob_hashes() == active_hashes
            for sha in active_hashes:
                if sha in self._wiped_blobs:
                    assert app.sync_engine.missing_blobs([sha]) == [sha]
                    assert app.blob_store.get(sha, verify=True) is None
                    continue
                assert app.blob_store.get(sha, verify=True) is not None, f"{name} missing {sha}"
                assert app.blob_store.partial_size(sha) == 0

        win_entry = win.diary_service.get_diary(str(self._date))
        disk = win.diary_files.read(self._date)
        if win_entry is None:
            assert not disk.exists
        else:
            assert disk.exists
            assert disk.content_md == normalize_diary_content(win_entry.content_md)
        seq_before = win.db.current_sync_seq()
        assert win.diary_mirror.reconcile_date(str(self._date), force=False) == "noop"
        assert win.diary_mirror.reconcile_date(str(self._date), force=True) == "noop"
        assert win.db.current_sync_seq() == seq_before

        win_batch = win.sync_store.get_changes_since(0, InstanceId("observer#conv"))
        for m in win_batch.rows_for("media_attachments"):
            # Only deletions observed by a surviving replica can propagate after reset.
            for seen in self._node_deleted_media_ts.values():
                if m.pk in seen and not m.is_deleted:
                    assert str(m.updated_at) > seen[m.pk]

    @rule()
    def converge_all_and_assert_strong_eventual_consistency(self) -> None:
        self._assert_full_convergence()

    @invariant()
    def quint_safety_invariants_hold_on_every_step(self) -> None:
        for text in self._all_written - self._superseded - self._wiped_unbacked:
            assert self._content_exists_anywhere(text), f"Lost live diary edit: {text!r}"

        id_to_seq = {app.instance_id: app.db.current_sync_seq() for app in self._nodes.values()}
        for name, app in self._nodes.items():
            batch = app.sync_store.get_changes_since(0, InstanceId("observer#inv"))
            for d in batch.rows_for("diary"):
                if d.is_deleted:
                    assert d.payload["dot_actor"] == ""
                    assert d.payload["dot_seq"] == 0
                    assert d.payload["content_hash"] == ""
                else:
                    assert d.payload["dot_actor"] != ""
                    dot_seq = d.payload["dot_seq"]
                    assert isinstance(dot_seq, int)
                    assert dot_seq >= 1
                    content_md = d.payload["content_md"]
                    assert isinstance(content_md, str)
                    assert "\r" not in content_md

            cur_entry = app.diary_service.get_diary(str(self._date))
            for c in batch.rows_for("diary_conflict_copies"):
                if c.pk not in self._seen_conflict_ids:
                    self._seen_conflict_ids.add(c.pk)
                    c_text = c.payload["content_md"]
                    if (
                        cur_entry is not None
                        and isinstance(c_text, str)
                        and c_text in self._edit_vv
                        and cur_entry.content_md in self._edit_vv
                    ):
                        assert not vv_strict_lt(
                            self._edit_vv[c_text],
                            self._edit_vv[cur_entry.content_md],
                        )
                        assert not vv_strict_lt(
                            self._edit_vv[cur_entry.content_md],
                            self._edit_vv[c_text],
                        )

            seen_del = self._node_deleted_media_ts[name]
            for m in batch.rows_for("media_attachments"):
                if m.is_deleted:
                    prev_node_del = seen_del.get(m.pk)
                    if prev_node_del is None or str(m.updated_at) > prev_node_del:
                        seen_del[m.pk] = str(m.updated_at)
                else:
                    node_del_ts = seen_del.get(m.pk)
                    if node_del_ts is not None:
                        assert str(m.updated_at) > node_del_ts

            for peer_id, peer_seq in id_to_seq.items():
                if peer_id == app.instance_id:
                    continue
                cur = app.sync_store.get_cursor(peer_id)
                assert cur.last_pulled_seq <= peer_seq
                assert cur.last_pushed_seq <= app.db.current_sync_seq()

    @override
    def teardown(self) -> None:
        try:
            if sys.exc_info()[0] is None:
                self._assert_full_convergence()
        finally:
            for app in self._nodes.values():
                with contextlib.suppress(RuntimeError):
                    app.close()
            self._tmp.cleanup()


@pytest.mark.parametrize("replicated", [False, True])
def test_reset_only_preserves_replicated_media_deletions(replicated: bool) -> None:
    state = _ThreeNodeSyncStateMachine()
    try:
        state.attach_or_transcribe_media("win", 0, 1)
        state.attach_or_transcribe_media("ipad", 0, 1)
        state.delete_media("ipad", 0)
        if replicated:
            state.sync_pair(("ios", "ipad"), drop_ack=False, mid_race=False, drop_blob_chunk=False)
            state.quint_safety_invariants_hold_on_every_step()
        state.reset_ipad_once()
        state.converge_all_and_assert_strong_eventual_consistency()
        assert (state.node("win").media_service.get_attachment("med-slot-1") is None) == replicated
    finally:
        state.teardown()


def test_reset_after_partial_download_requires_another_complete_source() -> None:
    state = _ThreeNodeSyncStateMachine()
    try:
        state.attach_or_transcribe_media("ipad", 0, 1)
        state.sync_pair(("ios", "ipad"), drop_ack=False, mid_race=False, drop_blob_chunk=True)
        sha = sha256_bytes(b"blob-payload-chunked-1")
        assert state.node("ios").blob_store.partial_size(sha) == 7
        state.reset_ipad_once()
        state.converge_all_and_assert_strong_eventual_consistency()
        assert state.node("win").sync_engine.missing_blobs([sha]) == [sha]
        # Reintroducing the same bytes must restore ordinary full convergence.
        state.attach_or_transcribe_media("ios", 1, 1)
    finally:
        state.teardown()


TestThreeNodeSyncStateMachine = _ThreeNodeSyncStateMachine.TestCase
TestThreeNodeSyncStateMachine.settings = hyp_settings(
    max_examples=25,
    stateful_step_count=18,
    deadline=None,
)
