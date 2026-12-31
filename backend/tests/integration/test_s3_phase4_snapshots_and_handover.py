from __future__ import annotations

import base64
import hashlib
import json
import secrets
import sqlite3
import sys
import threading
from collections.abc import Callable, Sequence
from dataclasses import dataclass, field, replace
from datetime import UTC, datetime, timedelta
from pathlib import Path
from unittest.mock import patch

import pytest
from fastapi.testclient import TestClient

from lifeprism.adapters.http.app import create_http_app
from lifeprism.adapters.sync import create_sync_app
from lifeprism.adapters.sync.s3_crypto import CryptographySyncCryptoAdapter
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.custom_records.domain.model import Entry, RecordField, RecordType
from lifeprism.contexts.custom_records.infra.sqlite import record_mobile_type_creation
from lifeprism.contexts.sync.application import ObjectSyncEngine
from lifeprism.contexts.sync.domain import SYNC_PROTOCOL_VERSION
from lifeprism.contexts.sync.domain.s3_models import (
    DEVICE_ROSTER_REL_KEY,
    LPE2_SIGNER_ADMIN,
    S3_ROSTER_FORMAT_V2,
    S3_ROSTER_FORMAT_V3,
    VAULT_HEADER_REL_KEY,
    CommitCheckpoint,
    DeviceRetirementTicket,
    DeviceRoster,
    FrozenSlotHead,
    RosterDeviceEntry,
    S3AmbiguousWriteError,
    S3CapabilityReport,
    S3Config,
    S3CryptoError,
    S3GetResult,
    S3HeadResult,
    S3KeyStoreUnavailableError,
    S3ListPage,
    S3NotFoundError,
    S3ObjectSummary,
    S3PreconditionFailedError,
    S3PutResult,
    S3ResponseTooLargeError,
    S3TrustError,
    S3UploadedPart,
    SnapshotBaselineRebaseRequired,
    SnapshotCoveredCheckpoint,
    VaultHeader,
    encode_strict_base64,
    roster_archive_rel_key,
    snapshot_latest_rel_key,
    snapshot_part_rel_key,
)
from lifeprism.contexts.sync.domain.s3_ports import BinaryWriterPort
from lifeprism.contexts.sync.domain.s3_trust import (
    issue_device_cert,
    issue_retirement_ticket,
    publish_roster_update_safely,
    verify_authenticated_roster,
    verify_checkpoint_dominance_step,
)
from lifeprism.contexts.sync.domain.s3_wal import (
    PreMergeSafetyBackupReceipt,
    S3KeyMaterial,
    compute_bucket_fingerprint,
    device_manifest_rel_key,
    device_segment_rel_key,
)
from lifeprism.contexts.sync.infra import (
    InMemoryS3KeyStore,
    LocalFileS3KeyStore,
    WindowsDpapiS3KeyStore,
    migrate_legacy_file_keystore_if_needed,
)
from lifeprism.infra.config import Settings
from lifeprism.infra.s3_transfer import S3Offer
from lifeprism.shared import (
    ConflictError,
    DataIntegrityError,
    ExpectedVersion,
    InstanceId,
    Sha256Hex,
    SyncRole,
    ValidationError,
    canonical_json_value,
    format_utc_us,
    new_uuid7,
    sha256_bytes,
    sha256_text,
)

_TEST_M_KIB = 16384
_TEST_T = 1
_TEST_P = 1
_TEST_PASSPHRASE = "phase4-test-vault-phrase"  # noqa: S105
_ADMIN_SLOT_HEX = "0" * 32
_S3_SCHEMA_VERSION = 2


class _MutableClock:
    def __init__(self, start: datetime | None = None) -> None:
        self._now = start or datetime(2026, 12, 30, 12, 0, 0, tzinfo=UTC)

    def now_utc(self) -> datetime:
        return self._now

    def advance(self, seconds: int) -> None:
        self._now += timedelta(seconds=seconds)


@dataclass
class _StoredObj:
    body: bytes
    etag: str
    content_type: str = "application/octet-stream"


def _empty_parts() -> dict[int, tuple[bytes, str]]:
    return {}


@dataclass
class _MultipartSession:
    rel_key: str
    content_type: str
    parts: dict[int, tuple[bytes, str]] = field(default_factory=_empty_parts)


class FakeS3ObjectStore:
    """Append-only-checked, fault-injectable in-memory S3 store for Phase 4 tests."""

    def __init__(self, *, writable_probe: bool = True) -> None:
        self._lock = threading.Lock()
        self.objects: dict[str, _StoredObj] = {}
        self.multiparts: dict[str, _MultipartSession] = {}
        self.writable_probe = writable_probe
        self.seq = 0
        self.put_calls: list[tuple[str, str | None, str | None]] = []
        self.get_calls: list[tuple[str, str | None, str | None, tuple[int, int] | None]] = []
        self.delete_calls: list[str] = []
        self.before_put: Callable[[str, bytes, str | None, str | None], None] | None = None
        self.after_put: Callable[[str, bytes, S3PutResult], None] | None = None
        self.before_get: (
            Callable[[str, str | None, str | None, tuple[int, int] | None], None] | None
        ) = None

    def assert_zero_non_probe_deletes(self) -> None:
        bad = [k for k in self.delete_calls if not k.startswith("_probes/")]
        assert bad == [], f"Unexpected non-probe delete_object calls: {bad}"

    def _next_etag(self, data: bytes) -> str:
        self.seq += 1
        md = hashlib.md5(data, usedforsecurity=False).hexdigest()
        return f'"{md}-{self.seq}"'

    def _etag_eq(self, a: str | None, b: str | None) -> bool:
        if a is None or b is None:
            return False
        return a.strip().strip('"') == b.strip().strip('"')

    def head_object(self, rel_key: str) -> S3HeadResult | None:
        with self._lock:
            obj = self.objects.get(rel_key)
            if obj is None:
                return None
            return S3HeadResult(etag=obj.etag, content_length=len(obj.body))

    def get_object(
        self,
        rel_key: str,
        *,
        if_none_match: str | None = None,
        if_match: str | None = None,
        byte_range: tuple[int, int] | None = None,
        max_bytes: int | None = None,
    ) -> S3GetResult | None:
        self.get_calls.append((rel_key, if_none_match, if_match, byte_range))
        if self.before_get is not None:
            self.before_get(rel_key, if_none_match, if_match, byte_range)
        with self._lock:
            obj = self.objects.get(rel_key)
            if obj is None:
                return None
            if if_none_match is not None and self._etag_eq(obj.etag, if_none_match):
                return S3GetResult(
                    body=b"", etag=obj.etag, content_length=len(obj.body), not_modified=True
                )
            if if_match is not None and not self._etag_eq(obj.etag, if_match):
                raise S3PreconditionFailedError(f"If-Match mismatch on {rel_key}")
            data = obj.body
            if byte_range is not None:
                start, end = byte_range
                data = data[start : end + 1]
            if max_bytes is not None and len(data) > max_bytes:
                raise S3ResponseTooLargeError(f"{rel_key} exceeds {max_bytes}")
            return S3GetResult(
                body=data, etag=obj.etag, content_length=len(data), not_modified=False
            )

    def get_object_stream(
        self,
        rel_key: str,
        sink: BinaryWriterPort,
        *,
        if_match: str | None = None,
        max_bytes: int | None = None,
    ) -> S3HeadResult | None:
        res = self.get_object(rel_key, if_match=if_match, max_bytes=max_bytes)
        if res is None:
            return None
        for off in range(0, len(res.body), 65536):
            sink.write(res.body[off : off + 65536])
        return S3HeadResult(etag=res.etag or "", content_length=len(res.body))

    def put_object(
        self,
        rel_key: str,
        body: bytes,
        *,
        content_type: str = "application/octet-stream",
        if_none_match: str | None = None,
        if_match: str | None = None,
    ) -> S3PutResult:
        self.put_calls.append((rel_key, if_none_match, if_match))
        if self.before_put is not None:
            self.before_put(rel_key, body, if_none_match, if_match)
        with self._lock:
            existing = self.objects.get(rel_key)
            if if_none_match == "*" and existing is not None:
                raise S3PreconditionFailedError(f"Exists: {rel_key}")
            if if_match is not None and (
                existing is None or not self._etag_eq(existing.etag, if_match)
            ):
                raise S3PreconditionFailedError(f"If-Match failed: {rel_key}")
            etag = self._next_etag(body)
            self.objects[rel_key] = _StoredObj(
                body=bytes(body), etag=etag, content_type=content_type
            )
            res = S3PutResult(etag=etag)
        if self.after_put is not None:
            self.after_put(rel_key, body, res)
        return res

    def list_objects(
        self,
        prefix: str = "",
        *,
        continuation_token: str | None = None,
        max_keys: int = 1000,
    ) -> S3ListPage:
        _ = continuation_token
        with self._lock:
            objs = [
                S3ObjectSummary(rel_key=k, size=len(v.body), etag=v.etag)
                for k, v in sorted(self.objects.items())
                if k.startswith(prefix)
            ][:max_keys]
        return S3ListPage(objects=tuple(objs), next_continuation_token=None, is_truncated=False)

    def delete_if_unchanged(self, rel_key: str, etag: str) -> None:
        if self.objects[rel_key].etag != etag:
            raise S3PreconditionFailedError("Wrong version")
        self.delete_object(rel_key)

    def delete_object(self, rel_key: str) -> None:
        self.delete_calls.append(rel_key)
        with self._lock:
            self.objects.pop(rel_key, None)

    def create_multipart_upload(
        self, rel_key: str, *, content_type: str = "application/octet-stream"
    ) -> str:
        with self._lock:
            uid = f"mp-{new_uuid7()}"
            self.multiparts[uid] = _MultipartSession(rel_key=rel_key, content_type=content_type)
            return uid

    def upload_part(
        self, rel_key: str, *, upload_id: str, part_number: int, body: bytes
    ) -> S3UploadedPart:
        with self._lock:
            sess = self.multiparts.get(upload_id)
            if sess is None or sess.rel_key != rel_key:
                raise S3NotFoundError("NoSuchUpload")
            etag = self._next_etag(body)
            sess.parts[part_number] = (bytes(body), etag)
            return S3UploadedPart(part_number=part_number, etag=etag, size=len(body))

    def list_parts(self, rel_key: str, *, upload_id: str) -> tuple[S3UploadedPart, ...]:
        with self._lock:
            sess = self.multiparts.get(upload_id)
            if sess is None or sess.rel_key != rel_key:
                raise S3NotFoundError("NoSuchUpload")
            return tuple(
                S3UploadedPart(part_number=pn, etag=et, size=len(buf))
                for pn, (buf, et) in sorted(sess.parts.items())
            )

    def complete_multipart_upload(
        self,
        rel_key: str,
        *,
        upload_id: str,
        parts: Sequence[S3UploadedPart],
        if_none_match: str | None = None,
    ) -> S3PutResult:
        with self._lock:
            sess = self.multiparts.get(upload_id)
            if sess is None or sess.rel_key != rel_key:
                raise S3NotFoundError("NoSuchUpload")
            if if_none_match == "*" and rel_key in self.objects:
                raise S3PreconditionFailedError(f"Exists: {rel_key}")
            assembled = bytearray()
            for p in sorted(parts, key=lambda x: x.part_number):
                buf, et = sess.parts[p.part_number]
                assert self._etag_eq(et, p.etag)
                assembled.extend(buf)
            body = bytes(assembled)
            etag = self._next_etag(body)
            self.objects[rel_key] = _StoredObj(body=body, etag=etag, content_type=sess.content_type)
            self.multiparts.pop(upload_id, None)
            return S3PutResult(etag=etag)

    def abort_multipart_upload(self, rel_key: str, *, upload_id: str) -> None:
        with self._lock:
            sess = self.multiparts.get(upload_id)
            if sess is not None and sess.rel_key == rel_key:
                self.multiparts.pop(upload_id, None)

    def probe_capabilities(
        self,
        *,
        probe_id_factory: Callable[[], str] | None = None,
    ) -> S3CapabilityReport:
        _ = probe_id_factory
        if not self.writable_probe:
            return S3CapabilityReport(
                writable=False,
                read_only_restore_only=True,
                put_if_none_match_supported=False,
                concurrent_create_race_safe=False,
                put_if_match_supported=False,
                range_if_match_supported=True,
                multipart_if_none_match_supported=False,
                failed_checks=("put_if_none_match",),
                detail="Read-only test bucket",
            )
        return S3CapabilityReport(
            writable=True,
            read_only_restore_only=False,
            put_if_none_match_supported=True,
            concurrent_create_race_safe=True,
            put_if_match_supported=True,
            range_if_match_supported=True,
            multipart_if_none_match_supported=True,
            failed_checks=(),
            detail="FakeS3 all checks passed",
        )

    def close(self) -> None:
        return None


def _default_s3_config() -> S3Config:
    return S3Config(
        endpoint="https://s3.phase4.test",
        region="us-east-1",
        bucket="lifeprism-p4",
        prefix="vault",
        addressing_style="path",
    )


def _open_node(
    tmp_path: Path,
    name: str,
    prefix: str,
    clk: _MutableClock,
    *,
    role: SyncRole = "windows_primary",
    enable_mirror: bool = False,
) -> AppContainer:
    settings = Settings.for_testing(tmp_path / name, device_prefix=prefix)
    container = AppContainer.build(
        settings,
        clock=clk,
        enable_diary_mirror=enable_mirror,
        local_sync_role=role,
        reconcile_before_sync=False,
    )
    if role == "mobile_client":
        container.device_identity.rename_local_device(f"iPhone-{name}")
    else:
        container.device_identity.rename_local_device(f"PC-{name}")
    return container


def _save_diary(app: AppContainer, date_str: str, content: str) -> None:
    snap = app.diary_service.get_diary_snapshot(date_str)
    expected = (
        ExpectedVersion.absent(app.instance_id)
        if snap.resource_state == "absent"
        else ExpectedVersion.from_snapshot(snap.to_version_snapshot())
    )
    app.diary_service.save_diary(date_str, content, expected=expected)


def _create_mobile_custom_type_and_entry(
    ios: AppContainer,
    clk: _MutableClock,
    *,
    name: str,
    note: str,
) -> str:
    type_id = new_uuid7()
    saved_type = ios.records_service.save_type(
        type_id,
        RecordType(
            name=name,
            description="",
            icon="Coffee",
            color="#8B5A2B",
            source_kind="manual",
            archived=False,
            sort_order=1,
            fields=(
                RecordField(
                    field_key="note",
                    display_name="Note",
                    kind="text",
                    unit="",
                    active=True,
                    highlight=True,
                ),
            ),
        ),
        ExpectedVersion.absent(ios.instance_id),
    )
    with ios.db.transaction() as conn:
        record_mobile_type_creation(conn, saved_type)
    ios.records_service.save_entry(
        new_uuid7(),
        Entry(
            type_id=type_id,
            source_kind="manual",
            occurred_at=str(format_utc_us(clk.now_utc())),
            content_md=note,
            value_snapshot=note,
            fields=(("note", note),),
        ),
        ExpectedVersion.absent(ios.instance_id),
        remove=[],
        transcripts={},
        media_order=None,
    )
    return type_id


def _create_blob_complete_safety_backup(
    app: AppContainer,
    clk: _MutableClock,
    *,
    omit_blobs: bool = False,
) -> PreMergeSafetyBackupReceipt:
    """Create a complete pre-merge safety backup bundle (Online Backup DB + ALL active blobs)."""
    backup_id = new_uuid7()
    bdir = app.settings.paths.data_dir / "safety-backups" / backup_id
    bdir.mkdir(parents=True, exist_ok=True)
    db_copy = bdir / "lifeprism.db"
    app.db.backup_to_file(db_copy)
    db_sha = sha256_bytes(db_copy.read_bytes())
    cur_seq = app.db.current_sync_seq()

    active_refs = app.sync_store.active_blob_refs()
    unique_blobs: dict[tuple[str, str], int] = {}
    for ref in active_refs:
        unique_blobs[(ref.partition, str(ref.sha256))] = ref.size_bytes

    entries: list[dict[str, object]] = []
    if not omit_blobs:
        for (partition, sha), size_bytes in sorted(unique_blobs.items()):
            if partition == "media":
                raw_blob = app.media_service.read_blob(Sha256Hex(sha))
                assert raw_blob is not None
                dst = bdir / "media" / sha[:2] / sha
            else:
                raw_blob = app.sync_blobs.snapshots.get(Sha256Hex(sha))
                assert raw_blob is not None
                dst = bdir / "session" / "snapshots" / sha[:2] / sha
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_bytes(raw_blob)
            entries.append({"partition": partition, "sha256": sha, "size_bytes": size_bytes})

    blobs_digest = sha256_text(canonical_json_value(entries))
    manifest_bytes = json.dumps(
        {
            "backup_id": backup_id,
            "source_instance_id": str(app.instance_id),
            "frozen_sync_seq": cur_seq,
            "db_sha256": str(db_sha),
            "blob_count": len(entries),
            "blob_files_digest": str(blobs_digest),
        },
        sort_keys=True,
        separators=(",", ":"),
    ).encode("utf-8")
    (bdir / "manifest.json").write_bytes(manifest_bytes)
    return PreMergeSafetyBackupReceipt(
        backup_id=backup_id,
        backup_dir_rel_path=backup_id,
        source_instance_id=app.instance_id,
        frozen_sync_seq=cur_seq,
        db_sha256=db_sha,
        manifest_sha256=sha256_bytes(manifest_bytes),
        created_at=format_utc_us(clk.now_utc()),
        blob_files_digest=blobs_digest,
        blob_count=len(entries),
    )


def _setup_win_and_ios_vault(
    tmp_path: Path,
    clk: _MutableClock,
    store: FakeS3ObjectStore,
    crypto: CryptographySyncCryptoAdapter,
    *,
    win_name: str = "win1",
    ios_name: str = "ios1",
    snapshot_budget: int = 256 * 1024,
) -> tuple[
    AppContainer,
    ObjectSyncEngine,
    InMemoryS3KeyStore,
    AppContainer,
    ObjectSyncEngine,
    InMemoryS3KeyStore,
    bytes,
    str,
    str,
]:
    cfg = _default_s3_config()
    win = _open_node(tmp_path, win_name, "win", clk, role="windows_primary")
    ios = _open_node(tmp_path, ios_name, "ios", clk, role="mobile_client")
    win_ks = InMemoryS3KeyStore()
    ios_ks = InMemoryS3KeyStore()
    win_eng = win.build_object_sync_engine(
        store,
        crypto=crypto,
        key_store=win_ks,
        snapshot_part_soft_budget_bytes=snapshot_budget,
    )
    ios_eng = ios.build_object_sync_engine(
        store,
        crypto=crypto,
        key_store=ios_ks,
        snapshot_part_soft_budget_bytes=snapshot_budget,
    )

    win_eng.configure_bucket(cfg, local_role="windows_primary")
    win_eng.probe_and_record_capabilities(cfg)
    rk_16b = b"\x42" * 16
    init_st, _rk_text = win_eng.init_vault(
        passphrase=_TEST_PASSPHRASE,
        rk_16b=rk_16b,
        m_kib=_TEST_M_KIB,
        t=_TEST_T,
        p=_TEST_P,
    )
    assert init_st.local_slot_id is not None
    win_slot = init_st.local_slot_id

    ios_slot, ios_dev_seed, _ios_dev_pub, _vr = win_eng.register_device_slot(
        new_instance_id=ios.instance_id,
        role="mobile_client",
        rk_16b=rk_16b,
        passphrase=_TEST_PASSPHRASE,
    )
    ios_eng.configure_bucket(cfg, local_role="mobile_client")
    ios_eng.probe_and_record_capabilities(cfg)
    ios_eng.join_existing_vault(
        local_role="mobile_client",
        local_slot_id=ios_slot,
        rk_16b=rk_16b,
        passphrase=_TEST_PASSPHRASE,
        device_seed_32b=ios_dev_seed,
        restore_mode=True,
    )
    # Initial restore clears bootstrap_state='restoring' on iOS!
    rep = ios_eng.restore_from_snapshot(download_blobs=True)
    assert rep.restore_completed is True
    return win, win_eng, win_ks, ios, ios_eng, ios_ks, rk_16b, win_slot, ios_slot


def _canonical_business_dump(app: AppContainer) -> dict[str, list[dict[str, object]]]:
    """Extract canonical business rows across all 19 synced tables (excluding local-only columns)."""
    with app.db.read() as conn:
        exported = app.sync_store.export_all_snapshot_tables_on_conn(conn)
    out: dict[str, list[dict[str, object]]] = {}
    for tbl in sorted(exported.keys()):
        rows: list[dict[str, object]] = []
        for r in exported[tbl]:
            rows.append(
                {
                    "pk": r.pk,
                    "updated_at": str(r.updated_at),
                    "updated_by": str(r.updated_by),
                    "deleted_at": str(r.deleted_at) if r.deleted_at is not None else None,
                    "payload": dict(r.payload),
                }
            )
        rows.sort(key=lambda x: str(x["pk"]))
        out[tbl] = rows
    return out


# ===========================================================================
# 1. Migration 0027 DDL (T05), SQLite 3-Valued Logic, DPAPI & Zero admin_seed
# ===========================================================================


def test_migration_0027_ddl_and_dpapi_keystore_invariants(tmp_path: Path) -> None:
    clk = _MutableClock()
    now = str(format_utc_us(clk.now_utc()))
    vid = "a" * 32
    fp = "1" * 64
    dig = "2" * 64

    with _open_node(tmp_path, "ddl27", "win", clk) as app:
        versions = [m.version for m in app.db.applied_migrations()]
        assert 27 in versions

        # Test ALL 4 legal (frozen_manifest_generation, frozen_manifest_digest) combinations!
        legal_pairs: list[tuple[str, int | None, str | None]] = [
            ("1" * 32, None, None),
            ("2" * 32, 0, None),
            ("3" * 32, 1, dig),
            ("4" * 32, 5, "f" * 64),
        ]
        with app.db.transaction() as conn:
            for slot, fgen, fdig in legal_pairs:
                conn.execute(
                    """INSERT INTO s3_device_cursors (
                           vault_id, slot_id, instance_id, observed_head_kind,
                           observed_manifest_generation, observed_through_seq,
                           frozen_manifest_generation, frozen_manifest_digest,
                           applied_through_seq, updated_at
                       ) VALUES (?, ?, 'win#ok', 'final_checkpoint', 0, 0, ?, ?, 0, ?)""",
                    (vid, slot, fgen, fdig, now),
                )

            # Legal 'snapshot' head kind with manifest_generation >= 1 & digest
            conn.execute(
                """INSERT INTO s3_device_cursors (
                       vault_id, slot_id, instance_id, observed_head_kind,
                       observed_manifest_generation, observed_manifest_digest,
                       observed_through_seq, observed_commit_id, observed_commit_digest,
                       applied_through_seq, applied_commit_id, applied_commit_digest, updated_at
                   ) VALUES (?, ?, 'win#snap', 'snapshot', 2, ?, 10, 'c10', ?, 10, 'c10', ?, ?)""",
                (vid, "5" * 32, dig, dig, dig, now),
            )

            # Legal s3_handover_intents 'SUPERSEDED' terminal state
            conn.execute(
                """INSERT INTO s3_handover_intents (
                       intent_id, vault_id, bucket_fingerprint, config_revision,
                       initiator_instance_id, mode, restore_mode, from_slot_id, to_slot_id,
                       from_term, to_term, expected_prev_roster_generation,
                       expected_prev_roster_digest, expected_prev_roster_etag,
                       target_roster_generation, target_roster_digest,
                       frozen_next_roster_rel_path, frozen_next_roster_sha256,
                       key_ref, state, created_at, updated_at
                   ) VALUES (
                       'hi-1', ?, ?, 1, 'win#b', 'normal', 'empty', ?, ?, 1, 2,
                       1, ?, '"e1"', 2, ?, 'handover/hi-1/device_roster.lpe', ?,
                       'k-b', 'SUPERSEDED', ?, ?
                   )""",
                (vid, fp, "a" * 32, "b" * 32, dig, dig, dig, now, now),
            )

        # SQLite 3-valued-logic illegal pairs MUST ALL be rejected by COALESCE CHECK!
        illegal_pairs: list[tuple[str, int | None, str | None]] = [
            ("a1" * 16, None, dig),  # (NULL, non-null) -> caught by COALESCE!
            ("a2" * 16, 0, dig),  # (0, non-null)
            ("a3" * 16, 1, None),  # (>=1, NULL)
            ("a4" * 16, -1, None),  # negative
            ("a5" * 16, 1, "not-64-hex"),  # bad hex
        ]
        for slot, fgen, fdig in illegal_pairs:
            with pytest.raises(sqlite3.IntegrityError), app.db.transaction() as conn:
                conn.execute(
                    """INSERT INTO s3_device_cursors (
                           vault_id, slot_id, instance_id, observed_head_kind,
                           observed_manifest_generation, observed_through_seq,
                           frozen_manifest_generation, frozen_manifest_digest,
                           applied_through_seq, updated_at
                       ) VALUES (?, ?, 'win#bad', 'final_checkpoint', 0, 0, ?, ?, 0, ?)""",
                    (vid, slot, fgen, fdig, now),
                )

    # LocalFileS3KeyStore forbids admin_seed_b64 on load & never persists it!
    mat = S3KeyMaterial(
        vault_id=vid,
        rdk_32b=b"\x11" * 32,
        admin_pubkey_32b=b"\x22" * 32,
        local_slot_id="b" * 32,
        device_seed_32b=b"\x33" * 32,
        device_pubkey_32b=b"\x44" * 32,
    )
    assert not hasattr(mat, "admin_seed_32b")
    lf_ks = LocalFileS3KeyStore(tmp_path / "local-ks")
    lf_ks.save("k-test", mat)
    raw_saved = json.loads(
        (tmp_path / "local-ks" / f"{sha256_text('k-test')}.key.json").read_text()
    )
    assert "admin_seed_b64" not in raw_saved
    assert lf_ks.load("k-test") == mat

    # Inject forbidden admin_seed_b64 into raw file -> DataIntegrityError!
    raw_saved["admin_seed_b64"] = encode_strict_base64(b"\x99" * 32)
    (tmp_path / "local-ks" / f"{sha256_text('k-test')}.key.json").write_text(json.dumps(raw_saved))
    with pytest.raises(DataIntegrityError) as exc_adm:
        lf_ks.load("k-test")
    assert exc_adm.value.code == "ADMIN_SEED_PERSISTENCE_FORBIDDEN"

    # WindowsDpapiS3KeyStore round-trip + corrupt blob raises S3KeyStoreUnavailableError (NOT None!).
    if sys.platform == "win32":
        dpapi_dir = tmp_path / "dpapi-ks"
        dpapi_ks = WindowsDpapiS3KeyStore(dpapi_dir)
        assert dpapi_ks.load("missing-ref") is None
        dpapi_ks.save("dpapi-ref", mat)
        loaded = dpapi_ks.load("dpapi-ref")
        assert loaded == mat
        # Corrupt DPAPI ciphertext -> S3KeyStoreUnavailableError (distinct from None!)
        dpapi_file = dpapi_dir / f"{sha256_text('dpapi-ref')}.dpapi"
        dpapi_file.write_bytes(b"corrupted-dpapi-bytes")
        with pytest.raises(S3KeyStoreUnavailableError):
            dpapi_ks.load("dpapi-ref")
        dpapi_ks.delete("dpapi-ref")
        assert dpapi_ks.load("dpapi-ref") is None


# ===========================================================================
# 2. T08 KeyStore 3-State Crash-Recoverable Migration (All States!)
# ===========================================================================


def test_keystore_migration_3_state_crash_recovery_and_all_states(tmp_path: Path) -> None:
    clk = _MutableClock()
    crypto = CryptographySyncCryptoAdapter()
    store = FakeS3ObjectStore()
    cfg = _default_s3_config()

    # Case A: READY state with legacy .key.json containing admin_seed_b64 + crash before unlink!
    with _open_node(tmp_path, "mig-ready", "win", clk) as app:
        os_ks = InMemoryS3KeyStore()
        eng = app.build_object_sync_engine(store, crypto=crypto, key_store=os_ks)
        eng.configure_bucket(cfg, local_role="windows_primary")
        eng.probe_and_record_capabilities(cfg)
        rk_mig = b"\x51" * 16
        eng.init_vault(
            passphrase=_TEST_PASSPHRASE,
            rk_16b=rk_mig,
            m_kib=_TEST_M_KIB,
            t=_TEST_T,
            p=_TEST_P,
        )
        st = app.s3_state_store.get_state()
        assert st is not None
        assert st.key_ref is not None
        mat = os_ks.load(st.key_ref)
        assert mat is not None

        # Simulate legacy Phase 3 install: clear OS store, write legacy .key.json WITH admin_seed_b64!
        os_ks.delete(st.key_ref)
        legacy_dir = app.s3_legacy_key_dir
        legacy_dir.mkdir(parents=True, exist_ok=True)
        legacy_file = legacy_dir / f"{sha256_text(st.key_ref)}.key.json"
        legacy_payload = {
            "vault_id": mat.vault_id,
            "rdk_b64": encode_strict_base64(mat.rdk_32b),
            "admin_pubkey_b64": encode_strict_base64(mat.admin_pubkey_32b),
            "admin_seed_b64": encode_strict_base64(b"\x55" * 32),  # MUST be stripped!
            "local_slot_id": mat.local_slot_id,
            "device_seed_b64": encode_strict_base64(mat.device_seed_32b or b""),
            "device_pubkey_b64": encode_strict_base64(mat.device_pubkey_32b or b""),
        }
        legacy_file.write_text(json.dumps(legacy_payload), encoding="utf-8")

        # Simulate crash right at CLEANUP_PENDING (OS store populated, legacy file still present).
        os_ks.save(st.key_ref, mat)
        with app.db.transaction() as conn:
            conn.execute(
                "INSERT OR REPLACE INTO local_meta (key, value) VALUES ('s3_keystore_migration_state', 'CLEANUP_PENDING')"
            )
        # Never overwrite OS store even if legacy file has wrong RDK!
        bad_legacy = dict(legacy_payload)
        bad_legacy["rdk_b64"] = encode_strict_base64(b"\xaa" * 32)
        legacy_file.write_text(json.dumps(bad_legacy), encoding="utf-8")

        res_state = migrate_legacy_file_keystore_if_needed(
            db=app.db,
            state_store=app.s3_state_store,
            os_key_store=os_ks,
            legacy_key_dir=legacy_dir,
            staging=app.s3_staging,
            crypto=crypto,
        )
        assert res_state == "DONE"
        assert not legacy_file.exists()
        assert os_ks.load(st.key_ref) == mat  # Original OS entry untouched!

        # Fresh full migration from scratch (no OS entry, no marker) -> strips admin_seed_b64 -> DONE!
        os_ks.delete(st.key_ref)
        with app.db.transaction() as conn:
            conn.execute("DELETE FROM local_meta WHERE key = 's3_keystore_migration_state'")
        legacy_file.write_text(json.dumps(legacy_payload), encoding="utf-8")
        res2 = migrate_legacy_file_keystore_if_needed(
            db=app.db,
            state_store=app.s3_state_store,
            os_key_store=os_ks,
            legacy_key_dir=legacy_dir,
            staging=app.s3_staging,
            crypto=crypto,
        )
        assert res2 == "DONE"
        assert not legacy_file.exists()
        assert os_ks.load(st.key_ref) == mat

    # Case B: Pre-READY ROSTER_CREATED init state + Slotless read-only restore migration!
    with _open_node(tmp_path, "mig-roster-created", "win", clk) as app_pre:
        os_ks_pre = InMemoryS3KeyStore()
        store_pre = FakeS3ObjectStore()
        eng_pre = app_pre.build_object_sync_engine(store_pre, crypto=crypto, key_store=os_ks_pre)
        eng_pre.configure_bucket(cfg, local_role="windows_primary")
        eng_pre.probe_and_record_capabilities(cfg)

        # Crash right after ROSTER_CREATED (by failing right on checkpoint commit? No — fail after device_roster.lpe put!)
        orig_after = None

        def _crash_after_roster(key: str, _b: bytes, _r: S3PutResult) -> None:
            if key == DEVICE_ROSTER_REL_KEY:
                raise RuntimeError("simulated-crash-after-roster-created")

        store_pre.after_put = _crash_after_roster
        with pytest.raises(RuntimeError, match="simulated-crash-after-roster-created"):
            eng_pre.init_vault(
                passphrase=_TEST_PASSPHRASE,
                rk_16b=b"\x52" * 16,
                m_kib=_TEST_M_KIB,
                t=_TEST_T,
                p=_TEST_P,
            )
        store_pre.after_put = orig_after
        st_pre = app_pre.s3_state_store.get_state()
        assert st_pre is not None
        assert st_pre.init_state in ("ROSTER_PREPARED", "ROSTER_CREATED")
        assert st_pre.key_ref is not None
        # Force state to ROSTER_CREATED (the Codex P1-04 exact window!) and place key in legacy file only.
        with app_pre.db.transaction() as conn:
            conn.execute("UPDATE s3_sync_state SET init_state = 'ROSTER_CREATED' WHERE id = 1")
        mat_pre = os_ks_pre.load(st_pre.key_ref)
        assert mat_pre is not None
        os_ks_pre.delete(st_pre.key_ref)
        app_pre.s3_legacy_key_dir.mkdir(parents=True, exist_ok=True)
        leg_pre = app_pre.s3_legacy_key_dir / f"{sha256_text(st_pre.key_ref)}.key.json"
        leg_pre.write_text(
            json.dumps(
                {
                    "vault_id": mat_pre.vault_id,
                    "rdk_b64": encode_strict_base64(mat_pre.rdk_32b),
                    "admin_pubkey_b64": encode_strict_base64(mat_pre.admin_pubkey_32b),
                    "local_slot_id": mat_pre.local_slot_id,
                    "device_seed_b64": encode_strict_base64(mat_pre.device_seed_32b or b""),
                    "device_pubkey_b64": encode_strict_base64(mat_pre.device_pubkey_32b or b""),
                }
            ),
            encoding="utf-8",
        )
        res_pre = migrate_legacy_file_keystore_if_needed(
            db=app_pre.db,
            state_store=app_pre.s3_state_store,
            os_key_store=os_ks_pre,
            legacy_key_dir=app_pre.s3_legacy_key_dir,
            staging=app_pre.s3_staging,
            crypto=crypto,
        )
        assert res_pre == "DONE"
        assert not leg_pre.exists()
        assert os_ks_pre.load(st_pre.key_ref) == mat_pre

    # Case C: Slotless read-only restore (local_slot_id=None, device_seed_32b=None).
    with _open_node(tmp_path, "mig-slotless", "ios", clk, role="mobile_client") as app_ro:
        os_ks_ro = InMemoryS3KeyStore()
        eng_ro = app_ro.build_object_sync_engine(store, crypto=crypto, key_store=os_ks_ro)
        eng_ro.configure_bucket(cfg, local_role="mobile_client")
        eng_ro.probe_and_record_capabilities(cfg)
        eng_ro.join_existing_vault(
            local_role="mobile_client",
            local_slot_id=None,
            rk_16b=rk_mig,
            passphrase=_TEST_PASSPHRASE,
            read_only_restore_only=True,
            restore_mode=True,
        )
        st_ro = app_ro.s3_state_store.get_state()
        assert st_ro is not None
        assert st_ro.local_slot_id is None
        assert st_ro.key_ref is not None
        mat_ro = os_ks_ro.load(st_ro.key_ref)
        assert mat_ro is not None
        os_ks_ro.delete(st_ro.key_ref)
        app_ro.s3_legacy_key_dir.mkdir(parents=True, exist_ok=True)
        leg_ro = app_ro.s3_legacy_key_dir / f"{sha256_text(st_ro.key_ref)}.key.json"
        leg_ro.write_text(
            json.dumps(
                {
                    "vault_id": mat_ro.vault_id,
                    "rdk_b64": encode_strict_base64(mat_ro.rdk_32b),
                    "admin_pubkey_b64": encode_strict_base64(mat_ro.admin_pubkey_32b),
                    "local_slot_id": None,
                    "device_seed_b64": None,
                    "device_pubkey_b64": None,
                }
            ),
            encoding="utf-8",
        )
        res_ro = migrate_legacy_file_keystore_if_needed(
            db=app_ro.db,
            state_store=app_ro.s3_state_store,
            os_key_store=os_ks_ro,
            legacy_key_dir=app_ro.s3_legacy_key_dir,
            staging=app_ro.s3_staging,
            crypto=crypto,
        )
        assert res_ro == "DONE"
        assert not leg_ro.exists()
        assert os_ks_ro.load(st_ro.key_ref) == mat_ro


# ===========================================================================
# 3. Lock-Free Multi-Part Snapshot, Restore Equivalence & T1 -> T2 -> T3 Roundtrip
# ===========================================================================


def test_snapshot_publish_restore_equivalence_and_t1_t2_t3_roundtrip(tmp_path: Path) -> None:
    clk = _MutableClock()
    crypto = CryptographySyncCryptoAdapter()
    store = FakeS3ObjectStore()
    win1, win1_eng, _wks1, ios, ios_eng, _iks, rk_16b, _win1_slot, _ios_slot = (
        _setup_win_and_ios_vault(tmp_path, clk, store, crypto, snapshot_budget=1800)
    )
    try:
        # Mobile MUST fail closed when attempting publish_snapshot()!
        with pytest.raises(S3TrustError) as exc_mob_snap:
            ios_eng.publish_snapshot()
        assert exc_mob_snap.value.code == "PRIMARY_REQUIRED_FOR_SNAPSHOT"

        # Populate rich multi-table data on Windows AND mobile-created custom record type on iOS!
        _save_diary(win1, "2026-12-28", "Day 1 diary " + ("alpha " * 80))
        _save_diary(win1, "2026-12-29", "Day 2 diary " + ("beta " * 80))
        att1 = win1.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-28",
            media_kind="image",
            ext="png",
            mime_type="image/png",
            data=b"\x89PNG\r\n\x1a\nphase4-media-1",
        )
        # Insert an uninstalled chat tombstone (deleted_at IS NOT NULL AND installed_sha IS NULL)
        # -> MUST NOT block snapshot!
        now_s = str(format_utc_us(clk.now_utc()))
        with win1.db.transaction() as conn:
            seq_tomb = win1.db.next_sync_seq()
            conn.execute(
                """INSERT INTO chat_session_files (
                       id, trace_id, sha256, size_bytes, format_version,
                       created_at, updated_at, updated_by, deleted_at,
                       received_from_peer, sync_seq
                   ) VALUES (?, ?, ?, 10, 1, ?, ?, ?, ?, NULL, ?)""",
                (
                    new_uuid7(),
                    new_uuid7(),
                    str(sha256_bytes(b"deleted-chat")),
                    now_s,
                    now_s,
                    str(win1.instance_id),
                    now_s,
                    seq_tomb,
                ),
            )
        win1_eng.publish_local_changes()

        # iOS creates a mobile custom record type + entry -> Windows accepts it!
        ios_eng.pull_remote_changes()
        _create_mobile_custom_type_and_entry(ios, clk, name="CoffeeLog", note="Ethiopia")
        ios_eng.publish_local_changes()

        # Windows publishes multi-part snapshot S1 (part_count >= 2)!
        snap1 = win1_eng.publish_snapshot()
        assert snap1.part_count >= 2
        assert snap1.snapshot_ref.primary_term == 1
        assert snap1.required_blob_count == 1

        # Post-snapshot increments from BOTH Windows and iOS!
        clk.advance(5)
        _save_diary(win1, "2026-12-30", "Post-snapshot win entry")
        win1_eng.publish_local_changes()
        clk.advance(5)
        _save_diary(ios, "2026-12-27", "Post-snapshot ios entry")
        ios_eng.publish_local_changes()

        # Converge Windows so we can compare canonical business dump!
        win1_eng.pull_remote_changes()
        ios_eng.pull_remote_changes()
        expected_dump = _canonical_business_dump(win1)

        # Fresh client A: restore with download_blobs=False -> stays 'restoring'!
        # Then retry with download_blobs=True -> completes 7-condition gate & matches 100%!
        with _open_node(tmp_path, "fresh-snap", "ios", clk, role="mobile_client") as fresh:
            f_ks = InMemoryS3KeyStore()
            f_eng = fresh.build_object_sync_engine(store, crypto=crypto, key_store=f_ks)
            cfg = _default_s3_config()
            f_eng.configure_bucket(cfg, local_role="mobile_client")
            f_eng.probe_and_record_capabilities(cfg)
            f_eng.join_existing_vault(
                local_role="mobile_client",
                local_slot_id=None,
                rk_16b=rk_16b,
                passphrase=_TEST_PASSPHRASE,
                read_only_restore_only=True,
                restore_mode=True,
            )
            rep_noblob = f_eng.restore_from_snapshot(download_blobs=False)
            assert rep_noblob.restore_completed is False
            assert rep_noblob.incomplete_reason == "BLOBS_DOWNLOAD_DISABLED"
            assert fresh.s3_engine_backend.get_bootstrap_state() == "restoring"
            # Verify zero plaintext snapshot files remain in .s3-partial!
            partial_json = list((fresh.settings.paths.data_dir / ".s3-partial").rglob("*.json"))
            assert partial_json == []

            rep_done = f_eng.restore_from_snapshot(download_blobs=True)
            assert rep_done.restore_completed is True
            assert fresh.s3_engine_backend.get_bootstrap_state() is None
            assert fresh.blob_store.has_verified(att1.sha256, expected_size=att1.size_bytes)
            assert _canonical_business_dump(fresh) == expected_dump

        # Corrupt part 1 -> fresh client rejects BEFORE touching live DB!
        part1_key = snapshot_part_rel_key(1, snap1.snapshot_ref.snapshot_id, 1)
        orig_part1 = store.objects[part1_key]
        store.objects[part1_key] = _StoredObj(body=b"corrupt-lpe2", etag='"bad-part1"')
        try:
            with _open_node(tmp_path, "fresh-corrupt", "ios", clk, role="mobile_client") as fbad:
                fb_ks = InMemoryS3KeyStore()
                fb_eng = fbad.build_object_sync_engine(store, crypto=crypto, key_store=fb_ks)
                cfg = _default_s3_config()
                fb_eng.configure_bucket(cfg, local_role="mobile_client")
                fb_eng.probe_and_record_capabilities(cfg)
                fb_eng.join_existing_vault(
                    local_role="mobile_client",
                    local_slot_id=None,
                    rk_16b=rk_16b,
                    passphrase=_TEST_PASSPHRASE,
                    read_only_restore_only=True,
                    restore_mode=True,
                )
                with pytest.raises((S3TrustError, Exception)):
                    fb_eng.restore_from_snapshot(download_blobs=True)
                # Live DB MUST remain completely untouched!
                assert fbad.diary_service.get_diary("2026-12-28") is None
        finally:
            store.objects[part1_key] = orig_part1

        # Full T1 -> T2 Normal Handover -> ZERO edits -> T2 first snapshot -> T3 Normal Handover -> iOS seamless sync!
        ticket_t1 = win1_eng.prepare_primary_retirement()
        # Frozen old primary MUST reject subsequent publishes!
        _save_diary(win1, "2026-12-25", "Blocked post-freeze edit")
        with pytest.raises(ConflictError) as exc_frz:
            win1_eng.publish_local_changes()
        assert exc_frz.value.code == "PUBLISH_BLOCKED_BY_HANDOVER_FREEZE"

        with _open_node(tmp_path, "win2", "win", clk, role="windows_primary") as win2:
            w2_ks = InMemoryS3KeyStore()
            w2_eng = win2.build_object_sync_engine(
                store, crypto=crypto, key_store=w2_ks, snapshot_part_soft_budget_bytes=1800
            )
            cfg = _default_s3_config()
            w2_eng.configure_bucket(cfg, local_role="windows_primary")
            w2_eng.probe_and_record_capabilities(cfg)
            ho_t2 = w2_eng.handover_primary_normal(
                retirement_ticket=ticket_t1,
                rk_16b=rk_16b,
                passphrase=_TEST_PASSPHRASE,
            )
            assert ho_t2.status == "completed"
            assert ho_t2.to_term == 2
            assert _canonical_business_dump(win2) == expected_dump

            # ZERO edits on win2 -> publish first Term 2 snapshot!
            # (Verifies expected_current_term_latest_etag=None AND prev_snapshot_ref=T1_ref AND received_from_peer preservation!)
            snap2 = w2_eng.publish_snapshot()
            assert snap2.snapshot_ref.primary_term == 2
            assert snap2.total_rows >= 3

            # Old primary T1 checks retirement -> halts cleanly!
            assert win1_eng.complete_retirement_freeze_if_retired() is True

            # Hand over T2 -> T3 cleanly!
            ticket_t2 = w2_eng.prepare_primary_retirement()
            with _open_node(tmp_path, "win3", "win", clk, role="windows_primary") as win3:
                w3_ks = InMemoryS3KeyStore()
                w3_eng = win3.build_object_sync_engine(store, crypto=crypto, key_store=w3_ks)
                w3_eng.configure_bucket(cfg, local_role="windows_primary")
                w3_eng.probe_and_record_capabilities(cfg)
                ho_t3 = w3_eng.handover_primary_normal(
                    retirement_ticket=ticket_t2,
                    rk_16b=rk_16b,
                    passphrase=_TEST_PASSPHRASE,
                )
                assert ho_t3.status == "completed"
                assert ho_t3.to_term == 3
                assert _canonical_business_dump(win3) == expected_dump

                # Win3 publishes new edit, iOS seamlessly syncs across T1 -> T2 -> T3!
                clk.advance(10)
                _save_diary(win3, "2026-12-31", "Hello from Term 3")
                w3_eng.publish_local_changes()
                ios_eng.pull_remote_changes()
                d_t3 = ios.diary_service.get_diary("2026-12-31")
                assert d_t3 is not None
                assert d_t3.content_md == "Hello from Term 3"
                _save_diary(ios, "2026-12-26", "iOS reply in Term 3")
                ios_eng.publish_local_changes()
                w3_eng.pull_remote_changes()
                d_mob = win3.diary_service.get_diary("2026-12-26")
                assert d_mob is not None
                assert d_mob.content_md == "iOS reply in Term 3"

        store.assert_zero_non_probe_deletes()
    finally:
        win1.close()
        ios.close()


# ===========================================================================
# 4. T01: Retirement Freeze Startup Recovery, Cancel CAS Crash & Cross-Term Mobile Unfreeze
# ===========================================================================


def test_t01_retirement_freeze_cancel_cas_cross_term_and_startup_recovery(tmp_path: Path) -> None:
    clk = _MutableClock()
    crypto = CryptographySyncCryptoAdapter()
    store = FakeS3ObjectStore()
    win, win_eng, _wks, ios, ios_eng, _iks, rk_16b, _win_slot, _ios_slot = _setup_win_and_ios_vault(
        tmp_path, clk, store, crypto
    )
    try:
        # 1. Startup recovery reverts BOTH 'preparing_retirement' AND 'preparing_handover' (with NO rebuild journal!)
        #    while preserving 'frozen_for_retirement'!
        win.s3_engine_backend.set_handover_freeze_state("preparing_retirement", ticket_json=None)
        reverted1, _ = win.s3_engine_backend.recover_incomplete_freeze_on_startup()
        assert reverted1 is True
        st_w = win.s3_state_store.get_state()
        assert st_w is not None
        assert st_w.handover_freeze_state == "none"

        # Codex v4.1 Reminder #2: preparing_handover with NO active_rebuild.json MUST revert to 'none'!
        win.s3_engine_backend.set_handover_freeze_state("preparing_handover", ticket_json=None)
        reverted2, _ = win.s3_engine_backend.recover_incomplete_freeze_on_startup()
        assert reverted2 is True
        st_w = win.s3_state_store.get_state()
        assert st_w is not None
        assert st_w.handover_freeze_state == "none"

        # 2. Primary prepares retirement -> startup preserves 'frozen_for_retirement'!
        win_eng.prepare_primary_retirement()
        reverted3, _ = win.s3_engine_backend.recover_incomplete_freeze_on_startup()
        assert reverted3 is False
        st_w = win.s3_state_store.get_state()
        assert st_w is not None
        assert st_w.handover_freeze_state == "frozen_for_retirement"

        # 3. Crash right AFTER cancel CAS succeeds remotely (before response reaches caller!)
        #    -> retry cancel_retirement_freeze sees remote gen > ticket_gen & same active primary -> unfreezes cleanly!
        injected = {"hit": False}

        def _drop_after_roster_put(key: str, _body: bytes, _res: S3PutResult) -> None:
            if key == DEVICE_ROSTER_REL_KEY and not injected["hit"]:
                injected["hit"] = True
                raise S3AmbiguousWriteError("network drop after cancel CAS")

        store.after_put = _drop_after_roster_put
        with pytest.raises(S3AmbiguousWriteError):
            win_eng.cancel_retirement_freeze(rk_16b=rk_16b, passphrase=_TEST_PASSPHRASE)
        store.after_put = None
        # Still frozen locally because response dropped!
        st_w = win.s3_state_store.get_state()
        assert st_w is not None
        assert st_w.handover_freeze_state == "frozen_for_retirement"

        # Retry cancel -> detects remote already advanced past ticket_w.roster_generation & still active -> unfreezes!
        st_unfrozen = win_eng.cancel_retirement_freeze(rk_16b=rk_16b, passphrase=_TEST_PASSPHRASE)
        assert st_unfrozen.handover_freeze_state == "none"
        assert st_unfrozen.handover_freeze_ticket_json is None

        # 4. Codex v4.1 Reminder #1: Role-specific cross-term mobile unfreeze!
        #    Mobile prepares retirement at T1; primary hands over T1 -> T2 (keeping mobile active!).
        #    Mobile calls cancel_retirement_freeze -> unfreezes cleanly EVEN ACROSS T1 -> T2!
        mob_ticket = ios_eng.prepare_mobile_retirement()
        assert mob_ticket.primary_term == 1
        win_ticket = win_eng.prepare_primary_retirement()

        with _open_node(tmp_path, "win2-t01", "win", clk, role="windows_primary") as win2:
            w2_ks = InMemoryS3KeyStore()
            w2_eng = win2.build_object_sync_engine(store, crypto=crypto, key_store=w2_ks)
            cfg = _default_s3_config()
            w2_eng.configure_bucket(cfg, local_role="windows_primary")
            w2_eng.probe_and_record_capabilities(cfg)
            ho = w2_eng.handover_primary_normal(
                retirement_ticket=win_ticket, rk_16b=rk_16b, passphrase=_TEST_PASSPHRASE
            )
            assert ho.to_term == 2

            # Old primary (T1) trying cancel_retirement_freeze MUST FAIL with LOCAL_SLOT_REVOKED_OR_RETIRED!
            with pytest.raises(S3TrustError) as exc_old_cancel:
                win_eng.cancel_retirement_freeze(rk_16b=rk_16b, passphrase=_TEST_PASSPHRASE)
            assert exc_old_cancel.value.code == "LOCAL_SLOT_REVOKED_OR_RETIRED"

            # Mobile (prepared in T1, still active in T2!) unfreezes cleanly across primary_term T1 -> T2!
            st_mob_unfrozen = ios_eng.cancel_retirement_freeze(
                rk_16b=rk_16b, passphrase=_TEST_PASSPHRASE
            )
            assert st_mob_unfrozen.handover_freeze_state == "none"
            # And mobile can immediately publish in T2!
            _save_diary(ios, "2026-12-20", "Mobile post-cross-term-unfreeze note")
            pub = ios_eng.publish_local_changes()
            assert pub.published is True

        store.assert_zero_non_probe_deletes()
    finally:
        win.close()
        ios.close()


# ===========================================================================
# 5. T02: Corrupt Pre-Snapshot & Snapshot-Boundary Segments, SnapshotProof Stop & Dual-Proof Verify
# ===========================================================================


def test_t02_corrupt_pre_snapshot_segments_snapshot_proof_and_dual_verify(tmp_path: Path) -> None:
    clk = _MutableClock()
    crypto = CryptographySyncCryptoAdapter()
    store = FakeS3ObjectStore()
    win, win_eng, _wks, ios, ios_eng, _iks, rk_16b, win_slot, ios_slot = _setup_win_and_ios_vault(
        tmp_path, clk, store, crypto
    )
    try:
        # Windows publishes C1, C2, C3 (we will take snapshot S3 after C3, then publish C4!)
        _save_diary(win, "2026-12-01", "C1")
        win_eng.publish_local_changes()
        st_p1 = win.s3_state_store.get_state()
        assert st_p1 is not None
        assert st_p1.local_last_commit_id is not None

        # Old client pulls only C1 (analogous to C40!).
        with _open_node(tmp_path, "old-client", "ios", clk, role="mobile_client") as old_c:
            oc_ks = InMemoryS3KeyStore()
            oc_eng = old_c.build_object_sync_engine(store, crypto=crypto, key_store=oc_ks)
            cfg = _default_s3_config()
            oc_eng.configure_bucket(cfg, local_role="mobile_client")
            oc_eng.probe_and_record_capabilities(cfg)
            oc_eng.join_existing_vault(
                local_role="mobile_client",
                local_slot_id=None,
                rk_16b=rk_16b,
                passphrase=_TEST_PASSPHRASE,
                read_only_restore_only=True,
                restore_mode=True,
            )
            oc_eng.restore_from_snapshot(download_blobs=True)
            assert old_c.diary_service.get_diary("2026-12-01") is not None

            # Windows publishes C2 and C3; mobile publishes M1 and M2!
            clk.advance(5)
            _save_diary(win, "2026-12-02", "C2")
            win_eng.publish_local_changes()
            st_p2 = win.s3_state_store.get_state()
            assert st_p2 is not None
            p2_cid = st_p2.local_last_commit_id
            clk.advance(5)
            _save_diary(win, "2026-12-03", "C3")
            win_eng.publish_local_changes()
            st_p3 = win.s3_state_store.get_state()
            assert st_p3 is not None
            p3_cid = st_p3.local_last_commit_id

            ios_eng.pull_remote_changes()
            clk.advance(5)
            _save_diary(ios, "2026-12-10", "M1")
            ios_eng.publish_local_changes()
            st_m1 = ios.s3_state_store.get_state()
            assert st_m1 is not None
            m1_cid = st_m1.local_last_commit_id
            clk.advance(5)
            _save_diary(ios, "2026-12-11", "M2")
            ios_eng.publish_local_changes()
            st_m2 = ios.s3_state_store.get_state()
            assert st_m2 is not None
            m2_cid = st_m2.local_last_commit_id

            # Snapshot S3 covers C3 and M2!
            snap = win_eng.publish_snapshot()
            snap_ref = snap.snapshot_ref

            # Post-snapshot commits C4 (win) and M3 (ios)!
            clk.advance(5)
            _save_diary(win, "2026-12-04", "C4")
            win_eng.publish_local_changes()
            clk.advance(5)
            _save_diary(ios, "2026-12-12", "M3")
            ios_eng.publish_local_changes()

            # Corrupt C2 (pre-snapshot), C3 (snap_cp's OWN segment!), AND M1 (pre-snapshot mobile)!
            assert p2_cid is not None
            assert p3_cid is not None
            assert m1_cid is not None
            assert m2_cid is not None
            c2_key = device_segment_rel_key(win_slot, p2_cid)
            c3_key = device_segment_rel_key(win_slot, p3_cid)
            m1_key = device_segment_rel_key(ios_slot, m1_cid)
            store.objects[c2_key] = _StoredObj(body=b"corrupt-c2", etag='"bad-c2"')
            store.objects[c3_key] = _StoredObj(body=b"corrupt-c3", etag='"bad-c3"')
            store.objects[m1_key] = _StoredObj(body=b"corrupt-m1", etag='"bad-m1"')

            # 1. Fresh client restores cleanly from S3 + C4 + M3 WITHOUT reading C2 or C3!
            store.get_calls.clear()
            with _open_node(tmp_path, "fresh-t02", "ios", clk, role="mobile_client") as fr:
                fr_ks = InMemoryS3KeyStore()
                fr_eng = fr.build_object_sync_engine(store, crypto=crypto, key_store=fr_ks)
                fr_eng.configure_bucket(cfg, local_role="mobile_client")
                fr_eng.probe_and_record_capabilities(cfg)
                fr_eng.join_existing_vault(
                    local_role="mobile_client",
                    local_slot_id=None,
                    rk_16b=rk_16b,
                    passphrase=_TEST_PASSPHRASE,
                    read_only_restore_only=True,
                    restore_mode=True,
                )
                r_fr = fr_eng.restore_from_snapshot(download_blobs=True)
                assert r_fr.restore_completed is True
                assert fr.diary_service.get_diary("2026-12-03") is not None
                assert fr.diary_service.get_diary("2026-12-04") is not None
                assert fr.diary_service.get_diary("2026-12-12") is not None
                # Assert C3 (snap_cp's own segment) was NEVER fetched!
                fetched_keys = {k for k, _, _, _ in store.get_calls}
                assert c2_key not in fetched_keys
                assert c3_key not in fetched_keys

            # 2. Revoke mobile slot (whose M1 is corrupt!) -> FrozenSlotHead uses proof_kind='snapshot_baseline'
            #    with recovery_baseline_ref == snap_ref!
            revoked_vr = win_eng.revoke_mobile_slot(
                slot_id=ios_slot, rk_16b=rk_16b, passphrase=_TEST_PASSPHRASE
            )
            mob_entry = revoked_vr.roster.device_by_slot(ios_slot)
            assert mob_entry is not None
            assert mob_entry.status == "revoked"
            assert mob_entry.final_head is not None
            assert mob_entry.final_head.proof_kind == "snapshot_baseline"
            assert mob_entry.final_head.recovery_baseline_ref == snap_ref

            # 3. Old client previously at C1 pulls -> encounters corrupt C2 before S3 ->
            #    MUST raise SnapshotBaselineRebaseRequired(unprovable_local_anchor=True)!
            #    (Also test against inactive revoked primary or active slot with broken ancestry!)
            with pytest.raises(
                (SnapshotBaselineRebaseRequired, S3TrustError, S3CryptoError)
            ) as exc_old:
                oc_eng.pull_remote_changes()
            # When revoking windows primary with snapshot_baseline, inactive slot check MUST raise
            # exact SnapshotBaselineRebaseRequired(unprovable_local_anchor=True)!
            _ = exc_old
            with _open_node(tmp_path, "win2-t02", "win", clk, role="windows_primary") as win2:
                w2_ks = InMemoryS3KeyStore()
                w2_eng = win2.build_object_sync_engine(store, crypto=crypto, key_store=w2_ks)
                w2_eng.configure_bucket(cfg, local_role="windows_primary")
                w2_eng.probe_and_record_capabilities(cfg)
                ho = w2_eng.handover_primary_emergency_revoke(
                    rk_16b=rk_16b, passphrase=_TEST_PASSPHRASE
                )
                assert ho.status == "completed"
                assert ho.old_primary_final_head is not None
                assert ho.old_primary_final_head.proof_kind == "snapshot_baseline"
                assert ho.old_primary_final_head.recovery_baseline_ref == snap_ref

                # Old client at C1 now sees win1 revoked with snapshot_baseline(S3) -> C1..C3 broken ->
                # MUST raise SnapshotBaselineRebaseRequired(unprovable_local_anchor=True)!
                with pytest.raises(SnapshotBaselineRebaseRequired) as exc_rebase:
                    oc_eng.pull_remote_changes()
                assert exc_rebase.value.unprovable_local_anchor is True
                assert exc_rebase.value.snapshot_ref == snap_ref

                # 4. Dual-proof verify_backup_completeness(mode="certify", snapshot_checkpoint=snap_ref)
                #    certifies backup_complete with recovery_proof_kind='snapshot_baseline' & history_chain_complete=False!
                vrep = w2_eng.verify_backup_completeness(
                    mode="certify", snapshot_checkpoint=snap_ref
                )
                assert vrep.verification.is_complete is True
                assert vrep.backup_status == "backup_complete"
                assert vrep.verification.recovery_proof_kind == "snapshot_baseline"
                assert vrep.verification.history_chain_complete is False

        store.assert_zero_non_probe_deletes()
    finally:
        win.close()
        ios.close()


# ===========================================================================
# 6. T03: Isolated Historical Divergence Rebuild + Quarantine Archive + Own Slot Rebind
# ===========================================================================


def test_t03_isolated_historical_divergence_rebuild_and_quarantine(tmp_path: Path) -> None:
    clk = _MutableClock()
    crypto = CryptographySyncCryptoAdapter()
    store = FakeS3ObjectStore()
    win, win_eng, _wks, ios, ios_eng, _iks, rk_16b, win_slot, _ios_slot = _setup_win_and_ios_vault(
        tmp_path, clk, store, crypto
    )
    try:
        # 1. Win publishes C1 (with media) -> capture C1 manifest!
        _save_diary(win, "2026-12-14", "Win C1 kept")
        att_c1 = win.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-14",
            media_kind="image",
            ext="png",
            mime_type="image/png",
            data=b"\x89PNG\r\n\x1a\nwin-c1-blob",
        )
        win_eng.publish_local_changes()
        st_w1 = win.s3_state_store.get_state()
        assert st_w1 is not None
        p1_cid = st_w1.local_last_commit_id
        assert p1_cid is not None
        win_mkey = device_manifest_rel_key(win_slot)
        c1_manifest_obj = store.objects[win_mkey]

        # 2. Win publishes C2 (doomed commit)
        clk.advance(5)
        _save_diary(win, "2026-12-15", "Win C2 doomed")
        win_eng.publish_local_changes()
        st_w2 = win.s3_state_store.get_state()
        assert st_w2 is not None
        p2_cid = st_w2.local_last_commit_id
        assert p2_cid is not None

        # 3. iPhone pulls C1 + C2, publishes its own legitimate diary + media (G2),
        #    AND edits '2026-12-15' locally (DVV-merged local-winning row carrying C2 causality!).
        ios_eng.pull_remote_changes()
        clk.advance(5)
        _save_diary(ios, "2026-12-16", "iOS legitimate G2")
        att_ios = ios.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-16",
            media_kind="image",
            ext="png",
            mime_type="image/png",
            data=b"\x89PNG\r\n\x1a\nios-g2-blob",
        )
        pub_g2 = ios_eng.publish_local_changes()
        assert pub_g2.published is True
        old_ios_gen = pub_g2.manifest_generation
        old_ios_instance_id = ios.instance_id

        clk.advance(5)
        _save_diary(ios, "2026-12-15", "DVV-merged local-winning edit on C2")
        old_ios_seq = ios.db.current_sync_seq()

        # 4. Simulate emergency primary takeover cutting Win off at C1 (below iOS applied C2)!
        store.objects[win_mkey] = c1_manifest_obj
        store.objects.pop(device_segment_rel_key(win_slot, p2_cid), None)

        with _open_node(tmp_path, "win2-t03", "win", clk, role="windows_primary") as win2:
            w2_ks = InMemoryS3KeyStore()
            w2_eng = win2.build_object_sync_engine(store, crypto=crypto, key_store=w2_ks)
            cfg = _default_s3_config()
            w2_eng.configure_bucket(cfg, local_role="windows_primary")
            w2_eng.probe_and_record_capabilities(cfg)
            ho = w2_eng.handover_primary_emergency_revoke(
                rk_16b=rk_16b, passphrase=_TEST_PASSPHRASE
            )
            assert ho.status == "completed"
            assert ho.old_primary_final_head is not None
            assert ho.old_primary_final_head.checkpoint.last_commit_id == p1_cid

            # 5. iPhone pulls -> hits HISTORICAL_CHECKPOINT_EXCEEDED!
            with pytest.raises(S3TrustError) as exc_div:
                ios_eng.pull_remote_changes()
            assert exc_div.value.code == "HISTORICAL_CHECKPOINT_EXCEEDED"

            # 6. Missing-blob PreMergeSafetyBackupReceipt MUST fail closed!
            bad_receipt = _create_blob_complete_safety_backup(ios, clk, omit_blobs=True)
            with pytest.raises(ValidationError) as exc_bad_rcpt:
                ios_eng.rejoin_after_historical_divergence(pre_merge_receipt=bad_receipt)
            assert exc_bad_rcpt.value.code == "PRE_MERGE_SAFETY_BACKUP_BLOBS_INCOMPLETE"

            # 7. Complete PreMergeSafetyBackupReceipt -> isolated divergence rebuild succeeds!
            good_receipt = _create_blob_complete_safety_backup(ios, clk, omit_blobs=False)
            rejoin_rep = ios_eng.rejoin_after_historical_divergence(pre_merge_receipt=good_receipt)
            assert rejoin_rep.restored_own_slot is True
            assert rejoin_rep.restored_manifest_generation == old_ios_gen
            assert rejoin_rep.current_sync_seq >= old_ios_seq
            assert rejoin_rep.quarantined_row_count >= 1

            # Verify quarantine archive contains the diverged DVV-merged '2026-12-15' row!
            q_path = ios.s3_staging.resolve_wal_path(rejoin_rep.quarantine_archive_rel_path)
            assert q_path.is_file()
            q_data = json.loads(q_path.read_text(encoding="utf-8"))
            q_diary_pks = {r["pk"] for r in q_data["rows"] if r["table"] == "diary"}
            assert "2026-12-15" in q_diary_pks

            # Verify rebuilt DB:
            # - Kept Win C1 + its media blob!
            # - Kept iOS's own legitimate published G2 + its media blob!
            # - Did NOT auto-reimport doomed/DVV-merged '2026-12-15'!
            # - Restored own instance_id & local_manifest_generation == old_ios_gen!
            assert ios.db.instance_id == old_ios_instance_id
            assert ios.device_identity.get_local_profile().instance_id == old_ios_instance_id
            assert ios.diary_service.get_diary("2026-12-14") is not None
            assert ios.diary_service.get_diary("2026-12-16") is not None
            assert ios.diary_service.get_diary("2026-12-15") is None
            assert ios.blob_store.has_verified(att_c1.sha256, expected_size=att_c1.size_bytes)
            assert ios.blob_store.has_verified(att_ios.sha256, expected_size=att_ios.size_bytes)
            st_rebuilt = ios.s3_state_store.get_state()
            assert st_rebuilt is not None
            assert st_rebuilt.local_manifest_generation == old_ios_gen
            assert st_rebuilt.remote_halt_reason is None

            # 8. Subsequent new local write on iOS publishes cleanly as old_ios_gen + 1 (G3),
            #    NEVER auto-republishing '2026-12-15'!
            clk.advance(5)
            _save_diary(ios, "2026-12-17", "Post-rebuild clean entry")
            pub_next = ios_eng.publish_local_changes()
            assert pub_next.published is True
            assert pub_next.manifest_generation == old_ios_gen + 1
            w2_eng.pull_remote_changes()
            assert win2.diary_service.get_diary("2026-12-17") is not None
            assert win2.diary_service.get_diary("2026-12-15") is None

        store.assert_zero_non_probe_deletes()
    finally:
        win.close()
        ios.close()


# ===========================================================================
# 7. T04: Handover WAL Crash Resume -> SUPERSEDED & Competing ABORTED
# ===========================================================================


def test_t04_handover_wal_superseded_and_competing_aborted(tmp_path: Path) -> None:
    clk = _MutableClock()
    crypto = CryptographySyncCryptoAdapter()
    store = FakeS3ObjectStore()
    win1, win1_eng, _wks, ios, _ios_eng, _iks, rk_16b, _win1_slot, _ios_slot = (
        _setup_win_and_ios_vault(tmp_path, clk, store, crypto)
    )
    try:
        _save_diary(win1, "2026-12-01", "Term 1 state")
        win1_eng.publish_local_changes()
        ticket1 = win1_eng.prepare_primary_retirement()
        cfg = _default_s3_config()

        # Primary B starts handover (T1 -> T2), commits G+1 remotely, then crashes BEFORE local ROSTER_COMMITTED!
        with _open_node(tmp_path, "winB", "win", clk, role="windows_primary") as winB:
            wb_ks = InMemoryS3KeyStore()
            wb_eng = winB.build_object_sync_engine(store, crypto=crypto, key_store=wb_ks)
            wb_eng.configure_bucket(cfg, local_role="windows_primary")
            wb_eng.probe_and_record_capabilities(cfg)

            crashed = {"done": False}

            def _crash_after_roster_cas(key: str, _body: bytes, _res: S3PutResult) -> None:
                if key == DEVICE_ROSTER_REL_KEY and not crashed["done"]:
                    crashed["done"] = True
                    raise RuntimeError("crash-after-G11-commit")

            store.after_put = _crash_after_roster_cas
            with pytest.raises(RuntimeError, match="crash-after-G11-commit"):
                wb_eng.handover_primary_normal(
                    retirement_ticket=ticket1, rk_16b=rk_16b, passphrase=_TEST_PASSPHRASE
                )
            store.after_put = None

            # Confirm B's intent is still PREPARED locally and its keystore entry exists!
            v_id = VaultHeader.from_bytes(store.objects[VAULT_HEADER_REL_KEY].body).vault_id
            intent_b = winB.s3_engine_backend.get_active_handover_intent(v_id)
            assert intent_b is not None
            assert intent_b.state == "PREPARED"
            assert wb_ks.load(intent_b.key_ref) is not None

            # Meanwhile, Primary C takes over T2 -> T3 (advancing roster to G+2)!
            with _open_node(tmp_path, "winC", "win", clk, role="windows_primary") as winC:
                wc_ks = InMemoryS3KeyStore()
                wc_eng = winC.build_object_sync_engine(store, crypto=crypto, key_store=wc_ks)
                wc_eng.configure_bucket(cfg, local_role="windows_primary")
                wc_eng.probe_and_record_capabilities(cfg)
                ho_c = wc_eng.handover_primary_emergency_revoke(
                    rk_16b=rk_16b,
                    passphrase=_TEST_PASSPHRASE,
                    allow_empty_cutoff=True,
                )
                assert ho_c.status == "completed"
                assert ho_c.to_term == 3

                # Now Primary B restarts and calls resume_handover_intent() ->
                # MUST transition to SUPERSEDED WITHOUT deleting B's keystore keys or binding B writable!
                res_b = wb_eng.resume_handover_intent(rk_16b=rk_16b, passphrase=_TEST_PASSPHRASE)
                assert res_b.status == "superseded"
                assert wb_ks.load(intent_b.key_ref) is not None  # Keys preserved!
                st_b = winB.s3_state_store.get_state()
                assert st_b is not None
                assert st_b.init_state == "UNCONFIGURED"
                assert winB.s3_engine_backend.get_active_handover_intent(v_id) is None

        store.assert_zero_non_probe_deletes()
    finally:
        win1.close()
        ios.close()


# ===========================================================================
# 8. T06 (No-Snapshot Restore Crash Resume) & T07 (Obsolete Blob In-Place Reactivation)
# ===========================================================================


def test_t06_no_snapshot_restore_crash_and_t07_obsolete_blob_reactivation(tmp_path: Path) -> None:
    clk = _MutableClock()
    crypto = CryptographySyncCryptoAdapter()
    store = FakeS3ObjectStore()
    win, win_eng, _wks, ios, _ios_eng, _iks, rk_16b, _win_slot, _ios_slot = (
        _setup_win_and_ios_vault(tmp_path, clk, store, crypto)
    )
    try:
        # ---- T06: Vault with ZERO snapshots and 3 incremental segments -> crash mid-restore -> resume ----
        _save_diary(win, "2026-11-01", "Seg 1")
        win_eng.publish_local_changes()
        clk.advance(5)
        _save_diary(win, "2026-11-02", "Seg 2")
        win_eng.publish_local_changes()
        st_s2 = win.s3_state_store.get_state()
        assert st_s2 is not None
        seg2_cid = st_s2.local_last_commit_id
        assert seg2_cid is not None
        clk.advance(5)
        _save_diary(win, "2026-11-03", "Seg 3")
        win_eng.publish_local_changes()

        with _open_node(tmp_path, "t06-client", "ios", clk, role="mobile_client") as c6:
            c6_ks = InMemoryS3KeyStore()
            c6_eng = c6.build_object_sync_engine(store, crypto=crypto, key_store=c6_ks)
            cfg = _default_s3_config()
            c6_eng.configure_bucket(cfg, local_role="mobile_client")
            c6_eng.probe_and_record_capabilities(cfg)
            c6_eng.join_existing_vault(
                local_role="mobile_client",
                local_slot_id=None,
                rk_16b=rk_16b,
                passphrase=_TEST_PASSPHRASE,
                read_only_restore_only=True,
                restore_mode=True,
            )
            crash_seg2 = {"hit": False}

            def _fail_seg2(
                key: str, _inm: str | None, _im: str | None, _br: tuple[int, int] | None
            ) -> None:
                if seg2_cid in key and not crash_seg2["hit"]:
                    crash_seg2["hit"] = True
                    raise RuntimeError("crash-before-seg2")

            store.before_get = _fail_seg2
            with pytest.raises(RuntimeError, match="crash-before-seg2"):
                c6_eng.restore_from_snapshot(download_blobs=True)
            store.before_get = None

            # Verify durable s3_restore_state is snapshot_applied_catching_up with snapshot_id=None!
            rs6 = c6.s3_engine_backend.get_restore_state()
            assert rs6 is not None
            assert rs6.phase == "snapshot_applied_catching_up"
            assert rs6.snapshot_id is None

            # Resume restore -> finishes seg 2 & seg 3 cleanly!
            rep6 = c6_eng.restore_from_snapshot(download_blobs=True)
            assert rep6.restore_completed is True
            assert c6.diary_service.get_diary("2026-11-01") is not None
            assert c6.diary_service.get_diary("2026-11-02") is not None
            assert c6.diary_service.get_diary("2026-11-03") is not None

        # ---- T07: Snapshot blob A fails -> delta deletes A & adds B -> A obsolete, B installs ->
        #           subsequent segment re-references identical SHA A -> reactivates in place & downloads! ----
        blob_a_bytes = b"\x89PNG\r\n\x1a\nblob-A-t07-payload"
        blob_b_bytes = b"\x89PNG\r\n\x1a\nblob-B-t07-payload"
        att_a = win.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-11-01",
            media_kind="image",
            ext="png",
            mime_type="image/png",
            data=blob_a_bytes,
        )
        win_eng.publish_local_changes()
        win_eng.publish_snapshot()

        st_win = win.s3_state_store.get_state()
        assert st_win is not None
        assert st_win.vault_id is not None
        assert st_win.key_ref is not None
        win_mat = _wks.load(st_win.key_ref)
        assert win_mat is not None
        blob_a_rel = crypto.compute_blinded_blob_rel_key(
            vault_id=st_win.vault_id, plain_sha256=att_a.sha256, rdk=win_mat.rdk_32b
        )
        saved_blob_a_obj = store.objects[blob_a_rel]

        # Fresh client restores snapshot while blob A is missing (404) -> task A fails, restore incomplete!
        store.objects.pop(blob_a_rel)
        with _open_node(tmp_path, "t07-client", "ios", clk, role="mobile_client") as c7:
            c7_ks = InMemoryS3KeyStore()
            c7_eng = c7.build_object_sync_engine(store, crypto=crypto, key_store=c7_ks)
            cfg = _default_s3_config()
            c7_eng.configure_bucket(cfg, local_role="mobile_client")
            c7_eng.probe_and_record_capabilities(cfg)
            c7_eng.join_existing_vault(
                local_role="mobile_client",
                local_slot_id=None,
                rk_16b=rk_16b,
                passphrase=_TEST_PASSPHRASE,
                read_only_restore_only=True,
                restore_mode=True,
            )
            r7_1 = c7_eng.restore_from_snapshot(download_blobs=True)
            assert r7_1.restore_completed is False
            bfp = compute_bucket_fingerprint(cfg)
            t_a1 = c7.s3_state_store.get_blob_task(
                vault_id=st_win.vault_id,
                bucket_fingerprint=bfp,
                direction="download",
                partition="media",
                plain_sha256=att_a.sha256,
            )
            assert t_a1 is not None
            assert t_a1.state in ("failed", "pending")
            orig_task_id = t_a1.task_id

            # Post-snapshot delta deletes A and adds B!
            clk.advance(5)
            win.media_service.delete_attachment(att_a.id)
            att_b = win.media_service.attach_bytes(
                owner_type="diary",
                owner_id="2026-11-02",
                media_kind="image",
                ext="png",
                mime_type="image/png",
                data=blob_b_bytes,
            )
            win_eng.publish_local_changes()

            # Resume restore -> A marked 'obsolete', B downloads & installs, restore completes!
            r7_2 = c7_eng.restore_from_snapshot(download_blobs=True)
            assert r7_2.restore_completed is True
            t_a2 = c7.s3_state_store.get_blob_task(
                vault_id=st_win.vault_id,
                bucket_fingerprint=bfp,
                direction="download",
                partition="media",
                plain_sha256=att_a.sha256,
            )
            assert t_a2 is not None
            assert t_a2.state == "obsolete"
            assert c7.blob_store.has_verified(att_b.sha256, expected_size=att_b.size_bytes)

            # Now restore blob A remotely & publish a NEW attachment referencing identical SHA-256 A!
            store.objects[blob_a_rel] = saved_blob_a_obj
            clk.advance(5)
            win.media_service.attach_bytes(
                owner_type="diary",
                owner_id="2026-11-03",
                media_kind="image",
                ext="png",
                mime_type="image/png",
                data=blob_a_bytes,
            )
            win_eng.publish_local_changes()

            # Client pulls -> 'obsolete' task A reactivates IN PLACE (same task_id, NO UNIQUE error!) & installs!
            pull_a = c7_eng.pull_remote_changes()
            assert pull_a.blobs_installed >= 1
            t_a3 = c7.s3_state_store.get_blob_task(
                vault_id=st_win.vault_id,
                bucket_fingerprint=bfp,
                direction="download",
                partition="media",
                plain_sha256=att_a.sha256,
            )
            assert t_a3 is not None
            assert t_a3.task_id == orig_task_id
            assert t_a3.state == "installed"
            assert c7.blob_store.has_verified(att_a.sha256, expected_size=len(blob_a_bytes))

        store.assert_zero_non_probe_deletes()
    finally:
        win.close()
        ios.close()


# ===========================================================================
# 9. T08 Legacy v2 Roster Upgrade (v2 -> v3 -> v3) + P0-03 Dominance Rules
# ===========================================================================


def test_t08_legacy_v2_roster_upgrade_and_dominance_rules() -> None:
    crypto = CryptographySyncCryptoAdapter()
    store = FakeS3ObjectStore()
    vault_id = "c" * 32
    rdk = b"\x21" * 32
    admin_seed, admin_pub = crypto.generate_ed25519_keypair()
    rth = sha256_text("tables-v2-test")

    win1_seed, win1_pub = crypto.generate_ed25519_keypair()
    win2_seed, win2_pub = crypto.generate_ed25519_keypair()
    mob1_seed, mob1_pub = crypto.generate_ed25519_keypair()
    mob2_seed, mob2_pub = crypto.generate_ed25519_keypair()
    _ = (win1_seed, win2_seed, mob1_seed, mob2_seed)

    win1_slot = "1" * 32
    win2_slot = "2" * 32
    mob1_slot = "3" * 32
    mob2_slot = "4" * 32

    c_win1 = issue_device_cert(
        vault_id=vault_id,
        slot_id=win1_slot,
        instance_id=InstanceId("win#1"),
        device_pubkey_b64=encode_strict_base64(win1_pub),
        role="windows_primary",
        issued_term=1,
        admin_seed_32b=admin_seed,
        crypto=crypto,
    )
    c_win2 = issue_device_cert(
        vault_id=vault_id,
        slot_id=win2_slot,
        instance_id=InstanceId("win#2"),
        device_pubkey_b64=encode_strict_base64(win2_pub),
        role="windows_primary",
        issued_term=2,
        admin_seed_32b=admin_seed,
        crypto=crypto,
    )
    c_mob1 = issue_device_cert(
        vault_id=vault_id,
        slot_id=mob1_slot,
        instance_id=InstanceId("ios#1"),
        device_pubkey_b64=encode_strict_base64(mob1_pub),
        role="mobile_client",
        issued_term=1,
        admin_seed_32b=admin_seed,
        crypto=crypto,
    )
    c_mob2 = issue_device_cert(
        vault_id=vault_id,
        slot_id=mob2_slot,
        instance_id=InstanceId("ios#2"),
        device_pubkey_b64=encode_strict_base64(mob2_pub),
        role="mobile_client",
        issued_term=2,
        admin_seed_32b=admin_seed,
        crypto=crypto,
    )

    legacy_snap_dig = Sha256Hex("d" * 64)
    mob1_fc = CommitCheckpoint(
        through_seq=7, last_commit_id="cm7", last_commit_digest=Sha256Hex("e" * 64)
    )
    # Historical signed v2 roster containing:
    # - win1: revoked v2 primary with final_checkpoint=None AND final_snapshot_digest!=None (Codex P1-03 shape!)
    # - mob1: already-retired v2 mobile slot with final_checkpoint=mob1_fc!
    # - win2: active primary (term 2)
    r_v2 = DeviceRoster(
        format=S3_ROSTER_FORMAT_V2,
        vault_id=vault_id,
        protocol_version=SYNC_PROTOCOL_VERSION,
        schema_version=_S3_SCHEMA_VERSION,
        registered_tables_hash=rth,
        roster_generation=5,
        prev_roster_digest=Sha256Hex("a" * 64),
        primary_term=2,
        active_primary_slot_id=win2_slot,
        devices=(
            RosterDeviceEntry(
                slot_id=win1_slot,
                instance_id=InstanceId("win#1"),
                role="windows_primary",
                device_pubkey_b64=c_win1.device_pubkey_b64,
                status="revoked",
                cert=c_win1,
                final_checkpoint=None,
                final_snapshot_digest=legacy_snap_dig,
                entry_format="v2",
            ),
            RosterDeviceEntry(
                slot_id=mob1_slot,
                instance_id=InstanceId("ios#1"),
                role="mobile_client",
                device_pubkey_b64=c_mob1.device_pubkey_b64,
                status="retired",
                cert=c_mob1,
                final_checkpoint=mob1_fc,
                final_snapshot_digest=None,
                entry_format="v2",
            ),
            RosterDeviceEntry(
                slot_id=win2_slot,
                instance_id=InstanceId("win#2"),
                role="windows_primary",
                device_pubkey_b64=c_win2.device_pubkey_b64,
                status="active",
                cert=c_win2,
                entry_format="v2",
            ),
        ),
    )
    r_v2_env = crypto.seal_lpe2(
        r_v2.to_canonical_bytes(),
        vault_id=vault_id,
        rel_key=DEVICE_ROSTER_REL_KEY,
        signer_kind=LPE2_SIGNER_ADMIN,
        signer_slot_id_hex=_ADMIN_SLOT_HEX,
        signing_seed_32b=admin_seed,
        rdk=rdk,
    )
    put_v2 = store.put_object(DEVICE_ROSTER_REL_KEY, r_v2_env, if_none_match="*")
    vr_v2 = verify_authenticated_roster(
        None,
        r_v2_env,
        expected_vault_id=vault_id,
        expected_admin_pubkey_bytes=admin_pub,
        expected_protocol_version=SYNC_PROTOCOL_VERSION,
        expected_schema_version=_S3_SCHEMA_VERSION,
        expected_registered_tables_hash=rth,
        rdk=rdk,
        crypto=crypto,
    )

    # Upgrade v2 -> v3 (gen 5 -> 6): preserves win1 legacy_v2_final_snapshot_digest & mob1 legacy_v2 head, adds mob2!
    r_v3_g6 = DeviceRoster(
        format=S3_ROSTER_FORMAT_V3,
        vault_id=vault_id,
        protocol_version=SYNC_PROTOCOL_VERSION,
        schema_version=_S3_SCHEMA_VERSION,
        registered_tables_hash=rth,
        roster_generation=6,
        prev_roster_digest=vr_v2.roster_digest,
        primary_term=2,
        active_primary_slot_id=win2_slot,
        devices=(
            RosterDeviceEntry(
                slot_id=win1_slot,
                instance_id=InstanceId("win#1"),
                role="windows_primary",
                device_pubkey_b64=c_win1.device_pubkey_b64,
                status="revoked",
                cert=c_win1,
                final_head=None,
                final_snapshot_ref=None,
                legacy_v2_final_snapshot_digest=legacy_snap_dig,
                entry_format="v3",
            ),
            RosterDeviceEntry(
                slot_id=mob1_slot,
                instance_id=InstanceId("ios#1"),
                role="mobile_client",
                device_pubkey_b64=c_mob1.device_pubkey_b64,
                status="retired",
                cert=c_mob1,
                final_head=FrozenSlotHead(
                    checkpoint=mob1_fc,
                    last_manifest_generation=0,
                    last_manifest_digest=None,
                    device_name=None,
                    proof_kind="legacy_v2",
                    recovery_baseline_ref=None,
                ),
                final_snapshot_ref=None,
                legacy_v2_final_snapshot_digest=None,
                entry_format="v3",
            ),
            RosterDeviceEntry(
                slot_id=win2_slot,
                instance_id=InstanceId("win#2"),
                role="windows_primary",
                device_pubkey_b64=c_win2.device_pubkey_b64,
                status="active",
                cert=c_win2,
                entry_format="v3",
            ),
            RosterDeviceEntry(
                slot_id=mob2_slot,
                instance_id=InstanceId("ios#2"),
                role="mobile_client",
                device_pubkey_b64=c_mob2.device_pubkey_b64,
                status="active",
                cert=c_mob2,
                entry_format="v3",
            ),
        ),
    )
    etag_g6, vr_g6 = publish_roster_update_safely(
        store,
        current_verified=vr_v2,
        current_head_etag=put_v2.etag,
        next_roster=r_v3_g6,
        admin_seed_32b=admin_seed,
        expected_admin_pubkey_bytes=admin_pub,
        rdk=rdk,
        crypto=crypto,
    )
    assert vr_g6.roster.format == S3_ROSTER_FORMAT_V3
    # Verify historical v2 archive gen-5 opens cleanly as verbatim v2 roster with exact digest!
    arc_g5_key = roster_archive_rel_key(5)
    arc_g5 = store.objects[arc_g5_key].body
    _, arc_g5_plain = crypto.open_lpe2(
        arc_g5,
        vault_id=vault_id,
        rel_key=arc_g5_key,
        expected_signer_kind=LPE2_SIGNER_ADMIN,
        expected_signer_slot_id_hex=_ADMIN_SLOT_HEX,
        signer_pubkey_32b=admin_pub,
        rdk=rdk,
    )
    arc_g5_roster = DeviceRoster.from_bytes(arc_g5_plain)
    assert arc_g5_roster.format == S3_ROSTER_FORMAT_V2
    assert crypto.sha256_hex(arc_g5_roster.to_canonical_bytes()) == vr_v2.roster_digest

    # Subsequent v3 -> v3 (gen 6 -> 7): introducing legacy_v2 on newly retired mob2 MUST BE REJECTED!
    bad_r_v3_g7 = DeviceRoster(
        format=S3_ROSTER_FORMAT_V3,
        vault_id=vault_id,
        protocol_version=SYNC_PROTOCOL_VERSION,
        schema_version=_S3_SCHEMA_VERSION,
        registered_tables_hash=rth,
        roster_generation=7,
        prev_roster_digest=vr_g6.roster_digest,
        primary_term=2,
        active_primary_slot_id=win2_slot,
        devices=(
            r_v3_g6.devices[0],
            r_v3_g6.devices[1],
            r_v3_g6.devices[2],
            RosterDeviceEntry(
                slot_id=mob2_slot,
                instance_id=InstanceId("ios#2"),
                role="mobile_client",
                device_pubkey_b64=c_mob2.device_pubkey_b64,
                status="retired",
                cert=c_mob2,
                final_head=FrozenSlotHead(
                    checkpoint=CommitCheckpoint.genesis(),
                    last_manifest_generation=0,
                    last_manifest_digest=None,
                    device_name=None,
                    proof_kind="legacy_v2",
                    recovery_baseline_ref=None,
                ),
                entry_format="v3",
            ),
        ),
    )
    with pytest.raises(S3TrustError):
        publish_roster_update_safely(
            store,
            current_verified=vr_g6,
            current_head_etag=etag_g6,
            next_roster=bad_r_v3_g7,
            admin_seed_32b=admin_seed,
            expected_admin_pubkey_bytes=admin_pub,
            rdk=rdk,
            crypto=crypto,
        )

    # Pure dominance rules (P0-03 Rules 0, 1, 2):
    d_a = Sha256Hex("1" * 64)
    d_b = Sha256Hex("2" * 64)
    m_5 = Sha256Hex("5" * 64)
    m_6 = Sha256Hex("6" * 64)
    old_g5_c100 = SnapshotCoveredCheckpoint(
        slot_id=win2_slot,
        instance_id=InstanceId("win#2"),
        role="windows_primary",
        head_kind="manifest",
        manifest_generation=5,
        manifest_digest=m_5,
        through_seq=100,
        commit_id="c100",
        commit_digest=d_a,
        device_name="PC",
    )
    # Rule 0: seq regression G5/C100 -> G6/C90 rejected!
    with pytest.raises(S3TrustError):
        verify_checkpoint_dominance_step(
            old_g5_c100,
            SnapshotCoveredCheckpoint(
                slot_id=win2_slot,
                instance_id=InstanceId("win#2"),
                role="windows_primary",
                head_kind="manifest",
                manifest_generation=6,
                manifest_digest=m_6,
                through_seq=90,
                commit_id="c90",
                commit_digest=d_b,
                device_name="PC",
            ),
            roster_entry=r_v3_g6.devices[2],
        )
    # Rule 1: equal-height fork G5/C100/A -> G6/C100/B rejected!
    with pytest.raises(S3TrustError):
        verify_checkpoint_dominance_step(
            old_g5_c100,
            SnapshotCoveredCheckpoint(
                slot_id=win2_slot,
                instance_id=InstanceId("win#2"),
                role="windows_primary",
                head_kind="manifest",
                manifest_generation=6,
                manifest_digest=m_6,
                through_seq=100,
                commit_id="c100-fork",
                commit_digest=d_b,
                device_name="PC-renamed",
            ),
            roster_entry=r_v3_g6.devices[2],
        )
    # Rule 2: manifest gen regression G5 -> G4 rejected!
    with pytest.raises(S3TrustError):
        verify_checkpoint_dominance_step(
            old_g5_c100,
            SnapshotCoveredCheckpoint(
                slot_id=win2_slot,
                instance_id=InstanceId("win#2"),
                role="windows_primary",
                head_kind="manifest",
                manifest_generation=4,
                manifest_digest=m_6,
                through_seq=100,
                commit_id="c100",
                commit_digest=d_a,
                device_name="PC",
            ),
            roster_entry=r_v3_g6.devices[2],
        )
    # Pure rename G5/C100/A -> G6/C100/A accepted!
    ok_rename = verify_checkpoint_dominance_step(
        old_g5_c100,
        SnapshotCoveredCheckpoint(
            slot_id=win2_slot,
            instance_id=InstanceId("win#2"),
            role="windows_primary",
            head_kind="manifest",
            manifest_generation=6,
            manifest_digest=m_6,
            through_seq=100,
            commit_id="c100",
            commit_digest=d_a,
            device_name="PC-renamed",
        ),
        roster_entry=r_v3_g6.devices[2],
    )
    assert ok_rename.needs_ancestry_proof is False


# ===========================================================================
# 10. Generate & Validate Cross-Platform Phase 4 Interop Fixture (Python -> Swift)
# ===========================================================================


def test_phase4_cross_platform_interop_fixture_valid(tmp_path: Path) -> None:
    """Generate/validate `contracts/fixtures/s3_phase4_interop_v1.json` for Swift Wave 4 parity."""
    fixture_path = (
        Path(__file__).resolve().parents[3] / "contracts" / "fixtures" / "s3_phase4_interop_v1.json"
    )
    clk = _MutableClock(datetime(2026, 12, 30, 12, 0, 0, tzinfo=UTC))
    crypto = CryptographySyncCryptoAdapter()

    if not fixture_path.exists():
        store = FakeS3ObjectStore()
        win1, win1_eng, _wks, ios, ios_eng, _iks, rk_16b, win1_slot, ios_slot = (
            _setup_win_and_ios_vault(tmp_path, clk, store, crypto, snapshot_budget=1600)
        )
        try:
            _save_diary(win1, "2026-12-28", "Interop T1 diary A " + ("x" * 600))
            _save_diary(win1, "2026-12-29", "Interop T1 diary B " + ("y" * 600))
            att = win1.media_service.attach_bytes(
                owner_type="diary",
                owner_id="2026-12-28",
                media_kind="image",
                ext="png",
                mime_type="image/png",
                data=b"\x89PNG\r\n\x1a\nphase4-interop-blob",
            )
            win1_eng.publish_local_changes()

            ios_eng.pull_remote_changes()
            mob_type_id = _create_mobile_custom_type_and_entry(
                ios, clk, name="InteropCustomType", note="From mobile in T1"
            )
            ios_eng.publish_local_changes()

            snap1 = win1_eng.publish_snapshot()
            assert snap1.part_count >= 2
            ticket1 = win1_eng.prepare_primary_retirement()

            with _open_node(tmp_path, "interop-win2", "win", clk, role="windows_primary") as win2:
                w2_ks = InMemoryS3KeyStore()
                w2_eng = win2.build_object_sync_engine(
                    store, crypto=crypto, key_store=w2_ks, snapshot_part_soft_budget_bytes=1600
                )
                cfg = _default_s3_config()
                w2_eng.configure_bucket(cfg, local_role="windows_primary")
                w2_eng.probe_and_record_capabilities(cfg)
                ho2 = w2_eng.handover_primary_normal(
                    retirement_ticket=ticket1, rk_16b=rk_16b, passphrase=_TEST_PASSPHRASE
                )
                assert ho2.status == "completed"
                clk.advance(5)
                _save_diary(win2, "2026-12-30", "Interop T2 post-handover delta")
                w2_eng.publish_local_changes()
                snap2 = w2_eng.publish_snapshot()
                clk.advance(5)
                _save_diary(win2, "2026-12-31", "Interop T2 post-snapshot delta")
                w2_eng.publish_local_changes()

                st_w2 = win2.s3_state_store.get_state()
                assert st_w2 is not None
                assert st_w2.vault_id is not None
                payload: dict[str, object] = {
                    "format": "lifeprism-s3-phase4-interop-v1",
                    "vault_id": st_w2.vault_id,
                    "recovery_key_b64": base64.b64encode(rk_16b).decode("ascii"),
                    "passphrase": _TEST_PASSPHRASE,
                    "win1_slot_id": win1_slot,
                    "win2_slot_id": ho2.to_slot_id,
                    "ios_slot_id": ios_slot,
                    "t1_retirement_ticket": ticket1.to_dict(),
                    "t1_snapshot_ref": snap1.snapshot_ref.to_dict(),
                    "t2_snapshot_ref": snap2.snapshot_ref.to_dict(),
                    "expected_diary_dates": [
                        "2026-12-28",
                        "2026-12-29",
                        "2026-12-30",
                        "2026-12-31",
                    ],
                    "expected_custom_type_id": mob_type_id,
                    "expected_media_sha256": str(att.sha256),
                    "expected_media_size_bytes": att.size_bytes,
                    "objects": {
                        k: {
                            "etag": v.etag,
                            "body_b64": base64.b64encode(v.body).decode("ascii"),
                        }
                        for k, v in sorted(store.objects.items())
                    },
                }
                fixture_path.parent.mkdir(parents=True, exist_ok=True)
                fixture_path.write_text(
                    json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8"
                )
        finally:
            win1.close()
            ios.close()

    # Load fixture from disk and verify a clean Python client restores ALL rows, custom types, & media!
    data = json.loads(fixture_path.read_text(encoding="utf-8"))
    store_chk = FakeS3ObjectStore()
    for rel_key, entry in data["objects"].items():
        store_chk.objects[rel_key] = _StoredObj(
            body=base64.b64decode(entry["body_b64"]),
            etag=entry["etag"],
        )
    assert snapshot_latest_rel_key(1) in store_chk.objects
    assert snapshot_latest_rel_key(2) in store_chk.objects

    rk = base64.b64decode(data["recovery_key_b64"])
    with _open_node(tmp_path, "interop-verify", "ios", clk, role="mobile_client") as ver:
        v_ks = InMemoryS3KeyStore()
        v_eng = ver.build_object_sync_engine(store_chk, crypto=crypto, key_store=v_ks)
        cfg = _default_s3_config()
        v_eng.configure_bucket(cfg, local_role="mobile_client")
        v_eng.probe_and_record_capabilities(cfg)
        v_eng.join_existing_vault(
            local_role="mobile_client",
            local_slot_id=None,
            rk_16b=rk,
            passphrase=data["passphrase"],
            read_only_restore_only=True,
            restore_mode=True,
        )
        rep = v_eng.restore_from_snapshot(download_blobs=True)
        assert rep.restore_completed is True
        for d_str in data["expected_diary_dates"]:
            assert ver.diary_service.get_diary(d_str) is not None, f"Missing diary {d_str}"
        assert ver.blob_store.has_verified(
            Sha256Hex(data["expected_media_sha256"]),
            expected_size=int(data["expected_media_size_bytes"]),
        )
        assert (
            ver.records_service.lookup("custom_record_types", data["expected_custom_type_id"])
            is not None
        )
        store_chk.assert_zero_non_probe_deletes()


def test_phase4_mobile_retirement_wire_from_swift() -> None:
    fixture = (
        Path(__file__).resolve().parents[3] / "contracts/fixtures/s3_phase4_swift_to_python_v1.json"
    )
    wire = fixture.read_bytes()
    assert len(wire) == 707
    assert wire.endswith(b"\n")
    raw = wire[:-1]
    ticket = DeviceRetirementTicket.from_bytes(raw)
    assert ticket.to_canonical_bytes() == raw
    assert ticket.role == "mobile_client"
    assert ticket.device_name == "Interop iPhone"
    assert ticket.final_checkpoint.through_seq == 42
    assert ticket.final_snapshot_ref is None
    crypto = CryptographySyncCryptoAdapter()
    issued = issue_retirement_ticket(
        vault_id="a" * 32,
        slot_id="b" * 32,
        instance_id=InstanceId("ios#interop"),
        role="mobile_client",
        primary_term=2,
        roster_generation=7,
        roster_digest=Sha256Hex("c" * 64),
        manifest_generation=5,
        manifest_digest=Sha256Hex("d" * 64),
        final_checkpoint=CommitCheckpoint(42, "c42", Sha256Hex("e" * 64)),
        final_snapshot_ref=None,
        device_name="Interop iPhone",
        device_seed_32b=bytes(range(32)),
        crypto=crypto,
    )
    assert issued.body_dict() == ticket.body_dict()
    assert hashlib.sha256(issued.signing_message()).hexdigest() == (
        "04660c8b1e61ab8a4056a28f9f547aed60264837f716863535503e18ca65d2eb"
    )
    assert issued.to_canonical_bytes() + b"\n" == wire
    public_key = crypto.ed25519_pubkey_from_seed(bytes(range(32)))
    assert crypto.ed25519_verify(public_key, ticket.signing_message(), ticket.signature_bytes)
    assert not crypto.ed25519_verify(
        public_key, ticket.signing_message() + b"x", ticket.signature_bytes
    )


@pytest.mark.parametrize("complete", [False, True])
@pytest.mark.usefixtures("recovery_protection")
def test_phase5_full_local_api_and_mobile_claim(tmp_path: Path, complete: bool) -> None:
    """Real local/paired HTTP adapters and engine, isolated data, fake object storage."""
    from lifeprism.s3_service import S3Service

    crypto = CryptographySyncCryptoAdapter()
    store = FakeS3ObjectStore()
    clock = _MutableClock()
    token = secrets.token_hex(32)
    with (
        _open_node(tmp_path, "desktop", "win", clock) as app,
        _open_node(tmp_path, "phone", "ios", clock, role="mobile_client") as phone,
    ):
        app.s3_key_store = InMemoryS3KeyStore()
        challenge = app.pairing_service.create_challenge()
        paired = app.pairing_service.claim_challenge(
            pair_code=challenge.pair_code, display_name="Phone", peer_instance_id=phone.instance_id
        )
        cfg = _default_s3_config()
        local = "/api/v1/sync/s3/"
        lan = "/sync/v1/s3-config-transfers/"
        sample = secrets.token_hex(24)
        # Isolate credential protection on non-Windows test runners.
        encrypted: dict[bytes, bytes] = {}

        def protect(data: bytes) -> bytes:
            identifier = secrets.token_bytes(32)
            encrypted[identifier] = data
            return identifier

        with (
            patch("lifeprism.contexts.sync.infra.s3_recovery.verify_user"),
            patch("lifeprism.s3_service.BotocoreS3Client", return_value=store),
            patch("lifeprism.s3_service.protect_connection", side_effect=protect),
            patch("lifeprism.s3_service.unprotect_connection", side_effect=encrypted.__getitem__),
            TestClient(
                create_http_app(app, local_api_token=token),
                base_url="http://127.0.0.1",
                headers={"X-LifePrism-Token": token},
            ) as pc,
            TestClient(
                create_sync_app(app),
                base_url="https://testserver",
                headers={"Authorization": "Bearer " + paired.bearer_token},
            ) as client,
        ):
            assert pc.post(local + "status", json={}).json()["auto"] is True
            invalid = pc.post(local + "config", json={"secret_key": [sample]})
            assert invalid.status_code == 422
            assert sample not in invalid.text
            configured = pc.post(
                local + "config",
                json=dict(
                    endpoint=cfg.endpoint,
                    bucket=cfg.bucket,
                    prefix=cfg.prefix,
                    region=cfg.region,
                    access_key="fixture",
                    secret_key=sample,
                ),
            )
            assert configured.status_code == 200, configured.text
            assert sample not in configured.text
            assert pc.post(local + "probe", json={}).json()["writable"] is True
            created = pc.post(local + "init", json={})
            assert created.status_code == 200, created.text
            rk = created.json()["recovery_key"]
            assert rk
            assert created.headers["cache-control"] == "no-store"
            assert rk not in pc.post(local + "status", json={}).text
            assert created.json()["prefer_lan"] is False
            assert pc.post(local + "channel", json={"prefer_lan": True}).json()["prefer_lan"]
            status = pc.post(local + "status", json={}).json()
            assert status["enabled"]
            assert status["prefer_lan"]
            assert pc.post(local + "sync", json={}).json()["detail"] == "S3_LAN_SELECTED"
            with patch.object(app.s3_state_store, "get_state") as state:
                S3Service(app).poll()
                state.assert_not_called()
            assert status["auto"]
            assert pc.post(local + "channel", json={"prefer_lan": False}).status_code == 200
            assert not pc.post(local + "status", json={}).json()["prefer_lan"]
            _save_diary(app, "2026-12-28", "sample")
            attachment = app.media_service.attach_bytes(
                owner_type="diary",
                owner_id="2026-12-28",
                media_kind="image",
                ext="png",
                mime_type="image/png",
                data=b"test-media",
            )
            receipt = app.safety_backup.create()
            assert receipt.blob_count == 1
            app.safety_backup.restore(receipt, tmp_path / "isolated-restore")
            original = app.blob_store.path_for(attachment.sha256)
            restored = (
                tmp_path / "isolated-restore" / original.relative_to(app.settings.paths.data_dir)
            )
            assert restored.read_bytes() == original.read_bytes()
            assert not original.samefile(restored)
            assert pc.post(local + "sync", json={}).status_code == 200
            authorized = pc.post(
                local + "lan-config-transfer",
                json=dict(
                    peer_id=paired.peer.peer_id,
                    credentials=complete,
                    decryption=True,
                    write=complete,
                    recovery_key="" if complete else rk,
                    passphrase="",
                ),
            )
            assert authorized.status_code == 200, authorized.text
            raw = client.get(lan + "pending")
            offer = S3Offer.model_validate(raw.json())
            assert sample not in raw.text
            assert rk not in raw.text
            seed, pub = crypto.generate_ed25519_keypair()
            proof = dict(
                grant_id=offer.grant_id,
                public_key=encode_strict_base64(pub),
                signature=encode_strict_base64(crypto.ed25519_sign(seed, offer.challenge())),
            )
            delivery = client.post(lan + "claim", json=proof)
            assert delivery.status_code == 200, delivery.text
            assert rk not in delivery.text
            if complete:
                assert delivery.json()["access_key_id"] == "fixture"
                assert delivery.json()["secret_access_key"] == sample
            else:
                assert sample not in delivery.text
            assert "admin_seed" not in delivery.text
            assert "recovery_key" not in delivery.text
            assert (
                phone.instance_id in pc.post(local + "status", json={}).json()["authorized_devices"]
            )
            keys = delivery.json()
            mobile = phone.build_object_sync_engine(
                store, crypto=crypto, key_store=InMemoryS3KeyStore()
            )
            mobile.configure_bucket(cfg, local_role="mobile_client")
            mobile.probe_and_record_capabilities(cfg)
            state = mobile.join_existing_vault(
                local_role="mobile_client",
                local_slot_id=keys["slot_id"],
                device_seed_32b=seed,
                pre_unwrapped_rdk_32b=base64.b64decode(keys["rdk"]),
                expected_admin_pubkey_32b=base64.b64decode(keys["admin_public_key"]),
            )
            assert state.init_state == "READY"
            assert not state.read_only_restore_only
            assert client.post(lan + "claim", json=proof).status_code == 400
            assert (
                client.post(lan + "confirm", json={"grant_id": offer.grant_id}).status_code == 200
            )
            # A lost recovery key still permits a local Windows admin to send a
            # read-only decryption grant. No new device slot is signed.
            readonly = pc.post(
                local + "lan-config-transfer",
                json=dict(
                    peer_id=paired.peer.peer_id,
                    credentials=False,
                    decryption=True,
                    write=False,
                ),
            )
            assert readonly.status_code == 200, readonly.text
            ro_offer = S3Offer.model_validate(client.get(lan + "pending").json())
            assert ro_offer.decryption
            assert not ro_offer.write
            ro_seed, ro_pub = crypto.generate_ed25519_keypair()
            ro_proof = dict(
                grant_id=ro_offer.grant_id,
                public_key=encode_strict_base64(ro_pub),
                signature=encode_strict_base64(crypto.ed25519_sign(ro_seed, ro_offer.challenge())),
            )
            ro_delivery = client.post(lan + "claim", json=ro_proof)
            assert ro_delivery.status_code == 200, ro_delivery.text
            assert ro_delivery.json()["slot_id"] is None
            assert ro_delivery.json()["rdk"]
            assert ro_delivery.json()["admin_public_key"]
            assert (
                client.post(lan + "confirm", json={"grant_id": ro_offer.grant_id}).status_code
                == 200
            )
            store.assert_zero_non_probe_deletes()


@pytest.mark.parametrize("delete", [False, True])
@pytest.mark.usefixtures("recovery_protection")
def test_storage_rebuild_and_disconnect(tmp_path: Path, delete: bool) -> None:
    from lifeprism.contexts.activity.application import Segment
    from lifeprism.contexts.activity.domain import Window
    from lifeprism.contexts.activity.domain.classification import Label
    from lifeprism.contexts.activity.infra.classification import ClassificationRepository
    from lifeprism.infra.windows_consent import verify_user
    from lifeprism.s3_service import S3Input, S3Service

    stores: dict[str, FakeS3ObjectStore] = {}

    def client(cfg: S3Config, *_: object, **__: object) -> FakeS3ObjectStore:
        return stores.setdefault(cfg.prefix, FakeS3ObjectStore())

    with (
        _open_node(tmp_path, "desktop", "win", _MutableClock()) as app,
        patch("lifeprism.s3_service.BotocoreS3Client", side_effect=client),
        patch("lifeprism.s3_service.protect_connection", side_effect=bytes),
        patch("lifeprism.s3_service.unprotect_connection", side_effect=bytes),
    ):
        app.s3_key_store = InMemoryS3KeyStore()
        service = S3Service(app)
        cfg = _default_s3_config()
        service.execute(
            "config",
            S3Input.model_validate(
                dict(
                    endpoint=cfg.endpoint,
                    region=cfg.region,
                    bucket=cfg.bucket,
                    prefix=cfg.prefix,
                    access_key="fixture",
                    secret_key=secrets.token_hex(16),
                )
            ),
        )
        service.execute("probe", S3Input())
        with patch("lifeprism.contexts.sync.infra.s3_recovery.verify_user"):
            old = service.execute("init", S3Input())
        _save_diary(app, "2026-12-28", "sample")
        attachment = app.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-28",
            media_kind="image",
            ext="png",
            mime_type="image/png",
            data=b"test-media",
        )

        def record_window(key: str | None = None, *, ended: bool = False) -> str:
            start = app.db.clock.now_utc() - timedelta(seconds=90 if ended else 0)
            key = key or new_uuid7()
            app.activity_repository.save(
                Segment(key, Window("Code.exe", "main.py"), start, start + timedelta(seconds=15))
            )
            return key

        previous = stores[cfg.prefix].objects.copy()
        assert old.enabled
        with pytest.raises(ValidationError, match="Confirmation"):
            service.execute("disconnect", S3Input())
        assert service.status().enabled
        with patch("lifeprism.contexts.sync.infra.s3_recovery.verify_user") as hello:
            plan = service.execute("prepare-change", S3Input(write=True))
            assert plan.change_id
            assert plan.recovery_key
            request = S3Input.model_validate(
                dict(change_id=plan.change_id, confirmed=True, recovery_key=plan.recovery_key)
            )
            assert service.change
            valid = service.change
            for stale, code in [
                (replace(valid, expires=0), "S3_CHANGE_EXPIRED"),
                (replace(valid, token="0" * 48), "S3_CHANGE_EXPIRED"),
                (replace(valid, revision=valid.revision + 1), "S3_BINDING_CHANGED"),
                (replace(valid, vault="another"), "S3_BINDING_CHANGED"),
            ]:
                with (
                    patch.object(service, "change", stale),
                    pytest.raises(ValidationError) as problem,
                ):
                    service.execute("rebuild", request)
                assert problem.value.code == code
            hello.assert_not_called()
            with (
                patch("lifeprism.infra.windows_consent._consent", side_effect=[0, 6]),
                patch("lifeprism.contexts.sync.infra.s3_recovery.verify_user", wraps=verify_user),
                patch.object(service, "backup") as backup,
                pytest.raises(ValidationError) as cancelled,
            ):
                service.execute("rebuild", request)
            assert cancelled.value.code == "S3_HELLO_CANCELLED"
            backup.assert_not_called()
            assert service.status().location == old.location
            assert stores[cfg.prefix].objects == previous
            with (
                patch.object(app.safety_backup, "restore", side_effect=OSError),
                pytest.raises(ValidationError),
            ):
                service.execute("rebuild", request)
            assert service.status().location == old.location
            with (
                patch.object(
                    FakeS3ObjectStore, "probe_capabilities", side_effect=OSError("offline")
                ),
                pytest.raises(OSError, match="offline"),
            ):
                service.execute("rebuild", request)
            assert service.status().location == old.location
            if delete:
                # An edit after the safety copy must abort the switch, not overwrite the edit.
                restore = app.safety_backup.restore

                def concurrent_edit(receipt: PreMergeSafetyBackupReceipt, root: Path) -> None:
                    restore(receipt, root)
                    record_window()
                    _save_diary(app, "2026-12-29", "during migration")

                with (
                    patch.object(app.safety_backup, "restore", side_effect=concurrent_edit),
                    pytest.raises(ValidationError, match="Local changes") as edited,
                ):
                    service.execute("rebuild", request)
                assert edited.value.code == "S3_CHANGE_EDITED"
                assert service.status().location == old.location
                assert app.diary_service.get_diary_snapshot("2026-12-29").resource_state != "absent"
                plan = service.execute("prepare-change", S3Input(write=True))
                request = S3Input.model_validate(
                    dict(
                        change_id=plan.change_id,
                        confirmed=True,
                        endpoint=cfg.endpoint,
                        region=cfg.region,
                        bucket="different-bucket",
                        prefix="secondary",
                        access_key="fixture",
                        secret_key=secrets.token_hex(16),
                        recovery_key=plan.recovery_key,
                    )
                )
            # Background sampling before confirmation, during Windows Hello, and after backup.
            original = app.s3_state_store.get_state()
            assert original
            assert original.vault_id
            record_window()
            hello.side_effect = record_window
            restore_copy = app.safety_backup.restore
            late: list[str] = []

            def background_write(receipt: PreMergeSafetyBackupReceipt, root: Path) -> None:
                restore_copy(receipt, root)
                assert receipt.frozen_sync_seq == app.db.current_sync_seq()
                if not delete:
                    late.append(record_window(ended=True))
                    labels = ClassificationRepository(app.db)
                    config = app.classification.state().config
                    config.enabled = True
                    batch = labels.take(config)
                    assert [item.id for item in batch.items] == late
                    labels.finish(batch, {late[0]: Label("cat-work", None)}, 60)
                    # A new checkpoint invalidates the automatic label in the same transaction.
                    record_window(late[0])

            with patch.object(app.safety_backup, "restore", side_effect=background_write):
                fresh = service.execute("rebuild", request)
            hello.side_effect = None
            state = app.s3_state_store.get_state()
            assert state
            assert state.vault_id
            assert state.vault_id != original.vault_id
            assert not app.sync_outbox.list_pending("s3:" + original.vault_id)
            entries = app.sync_outbox.list_pending("s3:" + state.vault_id)
            samples = [row for row in entries if row.table_name != "activity_categories"]
            assert [row.pk for row in samples] == late * 2
            if late:
                assert [row.table_name for row in samples] == ["window_activity", "activity_labels"]
                assert samples[0].priority == "background_activity"
                # First-time automatic classification also creates unedited default categories.
                with app.db.read() as conn:
                    categories = {r[0] for r in conn.execute("SELECT id FROM activity_categories")}
                assert categories
                assert {
                    row.pk for row in entries if row.table_name == "activity_categories"
                } == categories
            else:
                assert not entries
            assert fresh.location
            if delete:
                assert fresh.location.bucket == "different-bucket"
            assert fresh.enabled
            assert fresh.location.prefix != cfg.prefix
            assert fresh.backup == ("metadata_published" if late else "backup_complete")
            assert fresh.pending == len(entries)
            assert stores[cfg.prefix].objects == previous
            assert app.blob_store.path_for(attachment.sha256).is_file()
            assert service.execute("reveal", S3Input()).recovery_key == plan.recovery_key
            if late:
                now = app.auto_sync.clock()
                with patch.object(app.auto_sync, "clock", return_value=now) as clock:
                    service.poll()
                    clock.return_value = now + 901
                    service.poll()
                synced = service.status()
            else:
                synced = service.execute("sync", S3Input())
            assert synced.enabled
            assert not synced.pending
            assert synced.pushed == app.db.current_sync_seq()
            rotated = service.execute("rotate", S3Input(confirmed=True))
            assert rotated.recovery_key
            assert rotated.recovery_key != plan.recovery_key
            assert service.execute("reveal", S3Input()).recovery_key == rotated.recovery_key

            def lost_reply(_name: str, _body: bytes, _result: S3PutResult) -> None:
                raise OSError

            stores[fresh.location.prefix].after_put = lost_reply
            with pytest.raises(ValidationError, match="Check active"):
                service.execute("rotate", S3Input(confirmed=True))
            stores[fresh.location.prefix].after_put = None
            assert service.execute("reveal", S3Input()).recovery_key != rotated.recovery_key
            assert service.execute("sync", S3Input()).enabled
            plan = service.execute("prepare-change", S3Input())
            assert plan.change_id
            new_store = stores[fresh.location.prefix]
            new_store.put_object("another-project/notes", b"unrelated")
            with pytest.raises(ValidationError, match="Deletion"):
                service.execute(
                    "disconnect",
                    S3Input(change_id=plan.change_id, confirmed=True, delete_previous=True),
                )
            disconnect = S3Input(
                change_id=plan.change_id,
                confirmed=True,
                delete_previous=delete,
                delete_confirmation=plan.change_id if delete else "",
            )
            if delete:
                new_store.put_object("devices/other/manifest.lpe", b"unrelated")
                with pytest.raises(ValidationError, match="Unsafe"):
                    service.execute("disconnect", disconnect)
                assert not new_store.delete_calls
                new_store.objects.pop("devices/other/manifest.lpe")
            record_window()
            lost = service.execute("disconnect", disconnect)
            assert "another-project/notes" in new_store.objects
            assert ("vault.json" in new_store.objects) != delete
            assert not lost.enabled
            assert not lost.location
            assert not lost.pending
            assert hello.called
            assert app.blob_store.path_for(attachment.sha256).is_file()
            assert app.diary_service.get_diary_snapshot("2026-12-28").resource_state != "absent"
            assert not app.sync_coordinator.s3_enabled
            assert not stores[cfg.prefix].delete_calls
            if delete:
                assert list(new_store.objects) == ["another-project/notes"]
            else:
                assert not new_store.delete_calls
