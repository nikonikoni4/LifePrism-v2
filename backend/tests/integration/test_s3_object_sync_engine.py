from __future__ import annotations

import hashlib
import json
import threading
from collections.abc import Callable, Sequence
from dataclasses import dataclass, field
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any

import pytest

from lifeprism.adapters.sync.s3_crypto import CryptographySyncCryptoAdapter
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.activity.application import Segment
from lifeprism.contexts.activity.domain import Window
from lifeprism.contexts.custom_records.domain.model import Entry, RecordField, RecordType
from lifeprism.contexts.custom_records.infra.sqlite import record_mobile_type_creation
from lifeprism.contexts.sync.application import ObjectSyncEngine
from lifeprism.contexts.sync.domain import SYNC_PROTOCOL_VERSION
from lifeprism.contexts.sync.domain.s3_models import (
    DEVICE_ROSTER_REL_KEY,
    LPB2_PLAIN_CHUNK_SIZE,
    LPE2_ADMIN_SLOT_BYTES,
    LPE2_SIGNER_ADMIN,
    S3_ROSTER_FORMAT_V3,
    VAULT_HEADER_REL_KEY,
    CommitCheckpoint,
    DeviceRoster,
    FrozenSlotHead,
    RosterDeviceEntry,
    S3AmbiguousWriteError,
    S3CapabilityReport,
    S3Config,
    S3GetResult,
    S3HeadResult,
    S3ListPage,
    S3NotFoundError,
    S3ObjectSummary,
    S3PreconditionFailedError,
    S3PutResult,
    S3ResponseTooLargeError,
    S3StorageError,
    S3TrustError,
    S3UploadedPart,
    VaultHeader,
    encode_strict_base64,
    roster_archive_rel_key,
)
from lifeprism.contexts.sync.domain.s3_ports import BinaryWriterPort
from lifeprism.contexts.sync.domain.s3_trust import issue_device_cert, verify_authenticated_roster
from lifeprism.contexts.sync.domain.s3_wal import (
    DeviceManifestPayload,
    PreMergeSafetyBackupReceipt,
    S3KeyMaterial,
    compute_bucket_fingerprint,
    device_manifest_rel_key,
)
from lifeprism.contexts.sync.infra import InMemoryS3KeyStore
from lifeprism.infra.config import Settings
from lifeprism.shared import (
    ExpectedVersion,
    SyncRole,
    ValidationError,
    format_utc_us,
    new_uuid7,
    sha256_bytes,
)

# Use fast production-whitelisted Argon2id params (16 MiB, t=1, p=1) in tests.
_TEST_M_KIB = 16384
_TEST_T = 1
_TEST_P = 1
_TEST_PASSPHRASE = "test-vault-phrase"  # noqa: S105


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
    """Deterministic, fault-injectable in-memory ObjectStorePort for Phase 3 testing."""

    def __init__(self, *, writable_probe: bool = True) -> None:
        self._lock = threading.Lock()
        self.objects: dict[str, _StoredObj] = {}
        self.multiparts: dict[str, _MultipartSession] = {}
        self.writable_probe = writable_probe
        self.seq = 0
        self.put_calls: list[tuple[str, str | None, str | None]] = []
        self.get_calls: list[tuple[str, str | None, str | None, tuple[int, int] | None]] = []
        self.delete_calls: list[str] = []
        self.complete_if_none_match_seen: list[str | None] = []
        self.before_put: Callable[[str, bytes, str | None, str | None], None] | None = None
        self.after_put: Callable[[str, bytes, S3PutResult], None] | None = None
        self.before_get: (
            Callable[[str, str | None, str | None, tuple[int, int] | None], None] | None
        ) = None
        self.before_upload_part: Callable[[str, str, int, bytes], None] | None = None
        self.before_complete_mp: (
            Callable[[str, str, Sequence[S3UploadedPart], str | None], None] | None
        ) = None
        self.after_complete_mp: Callable[[str, str, S3PutResult], None] | None = None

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
            return S3HeadResult(
                etag=obj.etag,
                content_length=len(obj.body),
            )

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
            if if_match is not None and not self._etag_eq(obj.etag, if_match):
                raise S3PreconditionFailedError("If-Match mismatch")
            if if_none_match is not None and self._etag_eq(obj.etag, if_none_match):
                return S3GetResult(
                    body=b"",
                    etag=obj.etag,
                    content_length=0,
                    not_modified=True,
                )
            if byte_range is not None:
                start, end = byte_range
                total = len(obj.body)
                if start < 0 or end < start or start >= total:
                    raise S3StorageError("Invalid range")
                end_clamped = min(end, total - 1)
                slice_bytes = obj.body[start : end_clamped + 1]
                return S3GetResult(
                    body=slice_bytes,
                    etag=obj.etag,
                    content_length=len(slice_bytes),
                    content_range=f"bytes {start}-{end_clamped}/{total}",
                )
            if max_bytes is not None and len(obj.body) > max_bytes:
                raise S3ResponseTooLargeError(f"Body {len(obj.body)} exceeds max_bytes={max_bytes}")
            return S3GetResult(
                body=obj.body,
                etag=obj.etag,
                content_length=len(obj.body),
            )

    def get_object_stream(
        self,
        rel_key: str,
        sink: BinaryWriterPort,
        *,
        if_match: str | None = None,
        max_bytes: int | None = None,
    ) -> S3HeadResult | None:
        got = self.get_object(rel_key, if_match=if_match, max_bytes=max_bytes)
        if got is None:
            return None
        sink.write(got.body)
        return S3HeadResult(etag=got.etag or "", content_length=len(got.body))

    def put_object(
        self,
        rel_key: str,
        body: bytes,
        *,
        if_none_match: str | None = None,
        if_match: str | None = None,
        content_type: str = "application/octet-stream",
    ) -> S3PutResult:
        self.put_calls.append((rel_key, if_none_match, if_match))
        if self.before_put is not None:
            self.before_put(rel_key, body, if_none_match, if_match)
        with self._lock:
            existing = self.objects.get(rel_key)
            if if_none_match == "*" and existing is not None:
                raise S3PreconditionFailedError(f"Object {rel_key} already exists")
            if if_match is not None and (
                existing is None or not self._etag_eq(existing.etag, if_match)
            ):
                raise S3PreconditionFailedError(f"If-Match failed for {rel_key}")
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

    def delete_object(self, rel_key: str) -> None:
        self.delete_calls.append(rel_key)
        with self._lock:
            self.objects.pop(rel_key, None)

    def create_multipart_upload(
        self,
        rel_key: str,
        *,
        content_type: str = "application/octet-stream",
    ) -> str:
        with self._lock:
            uid = f"mp-{new_uuid7()}"
            self.multiparts[uid] = _MultipartSession(rel_key=rel_key, content_type=content_type)
            return uid

    def upload_part(
        self,
        rel_key: str,
        *,
        upload_id: str,
        part_number: int,
        body: bytes,
    ) -> S3UploadedPart:
        if self.before_upload_part is not None:
            self.before_upload_part(rel_key, upload_id, part_number, body)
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
        self.complete_if_none_match_seen.append(if_none_match)
        if self.before_complete_mp is not None:
            self.before_complete_mp(rel_key, upload_id, parts, if_none_match)
        with self._lock:
            sess = self.multiparts.get(upload_id)
            if sess is None or sess.rel_key != rel_key:
                raise S3NotFoundError("NoSuchUpload")
            if if_none_match == "*" and rel_key in self.objects:
                raise S3PreconditionFailedError("Object already exists on CompleteMultipartUpload")
            assembled = bytearray()
            for p in parts:
                stored = sess.parts.get(p.part_number)
                if stored is None or not self._etag_eq(stored[1], p.etag):
                    raise S3StorageError("InvalidPart")
                assembled.extend(stored[0])
            final_bytes = bytes(assembled)
            etag = self._next_etag(final_bytes)
            self.objects[rel_key] = _StoredObj(
                body=final_bytes, etag=etag, content_type=sess.content_type
            )
            del self.multiparts[upload_id]
            res = S3PutResult(etag=etag)
        if self.after_complete_mp is not None:
            self.after_complete_mp(rel_key, upload_id, res)
        return res

    def abort_multipart_upload(self, rel_key: str, *, upload_id: str) -> None:
        with self._lock:
            sess = self.multiparts.get(upload_id)
            if sess is not None and sess.rel_key == rel_key:
                del self.multiparts[upload_id]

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
        pass


def _default_s3_config(bucket: str = "lifeprism-test") -> S3Config:
    return S3Config(
        endpoint="https://s3.example.test",
        region="us-east-1",
        bucket=bucket,
        prefix="lp",
        addressing_style="path",
    )


def _save_diary(app: AppContainer, date: str, text: str) -> None:
    snap = app.diary_service.get_diary_snapshot(date)
    expected = (
        ExpectedVersion.absent(app.instance_id)
        if snap.resource_state == "absent"
        else ExpectedVersion.from_snapshot(snap.to_version_snapshot())
    )
    app.diary_service.save_diary(date, text, expected=expected)


def _open_node(
    tmp_path: Path,
    name: str,
    prefix: str,
    clk: _MutableClock,
    *,
    role: SyncRole = "windows_primary",
) -> AppContainer:
    settings = Settings.for_testing(tmp_path / name, device_prefix=prefix)
    return AppContainer.build(
        settings,
        clock=clk,
        enable_diary_mirror=False,
        local_sync_role=role,
    )


def _register_slot_in_roster(
    *,
    store: FakeS3ObjectStore,
    crypto: CryptographySyncCryptoAdapter,
    admin_keys: S3KeyMaterial,
    rk_16b: bytes,
    registered_tables_hash: str,
    new_slot_id: str,
    new_instance_id: Any,
    new_role: SyncRole,
    new_device_pub: bytes,
    retire_slot_id: str | None = None,
    retire_status: str = "retired",
    retire_final_cp: CommitCheckpoint | None = None,
) -> DeviceRoster:
    """Admin-signed roster update archiving generation g -> rosters/gen-<g>.lpe then CAS head -> g+1."""
    vault_obj = store.get_object(VAULT_HEADER_REL_KEY)
    assert vault_obj is not None
    unwrapped = crypto.unwrap_vault_keys(
        VaultHeader.from_bytes(vault_obj.body), rk_16b=rk_16b, passphrase=_TEST_PASSPHRASE
    )
    admin_seed_32b = unwrapped.vault_admin_seed
    cur_obj = store.get_object(DEVICE_ROSTER_REL_KEY)
    assert cur_obj is not None
    verified = verify_authenticated_roster(
        None,
        cur_obj.body,
        expected_vault_id=admin_keys.vault_id,
        expected_admin_pubkey_bytes=admin_keys.admin_pubkey_32b,
        expected_protocol_version=SYNC_PROTOCOL_VERSION,
        expected_schema_version=2,
        expected_registered_tables_hash=sha256_bytes(b"")
        if not registered_tables_hash
        else verified_hash(registered_tables_hash),
        rdk=admin_keys.rdk_32b,
        crypto=crypto,
    )
    old_roster = verified.roster
    # Archive generation g sealed under its archive rel_key before mutating head!
    archive_key = roster_archive_rel_key(old_roster.roster_generation)
    archive_env = crypto.seal_lpe2(
        old_roster.to_canonical_bytes(),
        vault_id=old_roster.vault_id,
        rel_key=archive_key,
        signer_kind=LPE2_SIGNER_ADMIN,
        signer_slot_id_hex=LPE2_ADMIN_SLOT_BYTES.hex(),
        signing_seed_32b=admin_seed_32b,
        rdk=admin_keys.rdk_32b,
    )
    store.put_object(archive_key, archive_env, if_none_match="*")

    devices: list[RosterDeviceEntry] = []
    for d in old_roster.devices:
        if retire_slot_id is not None and d.slot_id == retire_slot_id:
            fh = (
                FrozenSlotHead(
                    checkpoint=retire_final_cp,
                    last_manifest_generation=1 if retire_status == "retired" else 0,
                    last_manifest_digest=(
                        retire_final_cp.last_commit_digest if retire_status == "retired" else None
                    ),
                    device_name="Retired Device",
                    proof_kind="manifest_ticket" if retire_status == "retired" else "genesis_chain",
                )
                if retire_final_cp is not None
                else None
            )
            devices.append(
                RosterDeviceEntry(
                    slot_id=d.slot_id,
                    instance_id=d.instance_id,
                    role=d.role,
                    device_pubkey_b64=d.device_pubkey_b64,
                    status="revoked" if retire_status == "revoked" else "retired",
                    cert=d.cert,
                    final_head=fh,
                    entry_format="v3",
                )
            )
        else:
            devices.append(d)

    if new_slot_id:
        cert = issue_device_cert(
            vault_id=admin_keys.vault_id,
            slot_id=new_slot_id,
            instance_id=new_instance_id,
            device_pubkey_b64=encode_strict_base64(new_device_pub),
            role=new_role,
            issued_term=old_roster.primary_term,
            admin_seed_32b=admin_seed_32b,
            crypto=crypto,
        )
        devices.append(
            RosterDeviceEntry(
                slot_id=new_slot_id,
                instance_id=new_instance_id,
                role=new_role,
                device_pubkey_b64=cert.device_pubkey_b64,
                status="active",
                cert=cert,
                entry_format="v3",
            )
        )

    new_roster = DeviceRoster(
        format=S3_ROSTER_FORMAT_V3,
        vault_id=old_roster.vault_id,
        protocol_version=old_roster.protocol_version,
        schema_version=old_roster.schema_version,
        registered_tables_hash=old_roster.registered_tables_hash,
        roster_generation=old_roster.roster_generation + 1,
        prev_roster_digest=verified.roster_digest,
        primary_term=old_roster.primary_term,
        active_primary_slot_id=old_roster.active_primary_slot_id,
        devices=tuple(devices),
    )
    new_env = crypto.seal_lpe2(
        new_roster.to_canonical_bytes(),
        vault_id=old_roster.vault_id,
        rel_key=DEVICE_ROSTER_REL_KEY,
        signer_kind=LPE2_SIGNER_ADMIN,
        signer_slot_id_hex=LPE2_ADMIN_SLOT_BYTES.hex(),
        signing_seed_32b=admin_seed_32b,
        rdk=admin_keys.rdk_32b,
    )
    store.put_object(DEVICE_ROSTER_REL_KEY, new_env, if_match=cur_obj.etag)
    return new_roster


def verified_hash(hex_str: str) -> Any:
    from lifeprism.shared import validate_sha256

    return validate_sha256(hex_str)


def _setup_win_and_ios_vault(
    tmp_path: Path,
    clk: _MutableClock,
    store: FakeS3ObjectStore,
    crypto: CryptographySyncCryptoAdapter,
    *,
    win_name: str = "Desktop PC",
    ios_name: str = "My iPhone",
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
    win = _open_node(tmp_path, "win", "win", clk, role="windows_primary")
    ios = _open_node(tmp_path, "ios", "ios", clk, role="mobile_client")
    win.device_identity.rename_local_device(win_name)
    ios.device_identity.rename_local_device(ios_name)

    win_ks = InMemoryS3KeyStore()
    ios_ks = InMemoryS3KeyStore()
    win_eng = win.build_object_sync_engine(store, crypto=crypto, key_store=win_ks)
    ios_eng = ios.build_object_sync_engine(store, crypto=crypto, key_store=ios_ks)

    win_eng.configure_bucket(cfg, local_role="windows_primary")
    win_eng.probe_and_record_capabilities(cfg)
    rk_16b, _ = crypto.generate_recovery_key()
    st_win, _ = win_eng.init_vault(
        rk_16b=rk_16b, passphrase=_TEST_PASSPHRASE, m_kib=_TEST_M_KIB, t=_TEST_T, p=_TEST_P
    )
    assert st_win.init_state == "READY"
    assert st_win.key_ref is not None
    assert st_win.local_slot_id is not None
    admin_keys = win_ks.load(st_win.key_ref)
    assert admin_keys is not None

    ios_slot = "22" * 16
    ios_seed, ios_pub = crypto.generate_ed25519_keypair()
    _register_slot_in_roster(
        store=store,
        crypto=crypto,
        admin_keys=admin_keys,
        rk_16b=rk_16b,
        registered_tables_hash=str(win_eng.registered_tables_hash),
        new_slot_id=ios_slot,
        new_instance_id=ios.instance_id,
        new_role="mobile_client",
        new_device_pub=ios_pub,
    )

    ios_eng.configure_bucket(cfg, local_role="mobile_client")
    ios_eng.probe_and_record_capabilities(cfg)
    ios_eng.join_existing_vault(
        local_role="mobile_client",
        local_slot_id=ios_slot,
        rk_16b=rk_16b,
        passphrase=_TEST_PASSPHRASE,
        device_seed_32b=ios_seed,
    )
    return win, win_eng, win_ks, ios, ios_eng, ios_ks, rk_16b, st_win.local_slot_id, ios_slot


# ---------------------------------------------------------------------------
# 1. 6-State Atomic Init, Crash Resume, Races & Bucket Switch Probe Invalidation
# ---------------------------------------------------------------------------


def test_init_vault_6_state_crash_resume_and_competing_device_race(tmp_path: Path) -> None:
    clk = _MutableClock()
    crypto = CryptographySyncCryptoAdapter()
    store = FakeS3ObjectStore()
    cfg = _default_s3_config()

    with _open_node(tmp_path, "win1", "win", clk) as win:
        ks = InMemoryS3KeyStore()
        eng = win.build_object_sync_engine(store, crypto=crypto, key_store=ks)
        eng.configure_bucket(cfg, local_role="windows_primary")
        eng.probe_and_record_capabilities(cfg)

        # Crash right before vault.json PUT (leaves VAULT_PREPARED on disk/DB).
        def _boom_vault(key: str, _b: bytes, _inm: str | None, _im: str | None) -> None:
            if key == VAULT_HEADER_REL_KEY:
                raise S3AmbiguousWriteError("Simulated crash during vault.json PUT")

        store.before_put = _boom_vault
        rk, _ = crypto.generate_recovery_key()
        with pytest.raises(S3StorageError) as exc_init:
            eng.init_vault(rk_16b=rk, m_kib=_TEST_M_KIB, t=_TEST_T, p=_TEST_P)
        assert exc_init.value.code == "INIT_TRANSIENT_CONFLICT"
        st = win.s3_state_store.get_state()
        assert st is not None
        assert st.init_state == "VAULT_PREPARED"

        # Crash AFTER vault.json actually landed, before roster PUT -> resume from VAULT_PREPARED
        # reads back identical vault.json and advances cleanly!
        store.before_put = None
        crashed_once = {"flag": False}

        def _after_vault_ambiguous(key: str, _b: bytes, _res: S3PutResult) -> None:
            if key == VAULT_HEADER_REL_KEY and not crashed_once["flag"]:
                crashed_once["flag"] = True
                raise S3AmbiguousWriteError("Lost HTTP response after vault.json landed")

        store.after_put = _after_vault_ambiguous
        # Notice: _put_init_object_idempotent handles S3AmbiguousWriteError by reading back and
        # verifying SHA-256! So even with lost response, init_vault converges all the way to READY!
        st_ready, _ = eng.init_vault(rk_16b=rk, m_kib=_TEST_M_KIB, t=_TEST_T, p=_TEST_P)
        assert st_ready.init_state == "READY"
        assert win.sync_coordinator.s3_enabled

    # Competing device racing on the SAME bucket -> VAULT_ALREADY_EXISTS halt!
    with _open_node(tmp_path, "win2", "win", clk) as win2:
        ks2 = InMemoryS3KeyStore()
        eng2 = win2.build_object_sync_engine(store, crypto=crypto, key_store=ks2)
        eng2.configure_bucket(cfg, local_role="windows_primary")
        eng2.probe_and_record_capabilities(cfg)
        rk2, _ = crypto.generate_recovery_key()
        with pytest.raises(S3TrustError) as exc_race:
            eng2.init_vault(rk_16b=rk2, m_kib=_TEST_M_KIB, t=_TEST_T, p=_TEST_P)
        assert exc_race.value.code == "VAULT_ALREADY_EXISTS"
        st2 = win2.s3_state_store.get_state()
        assert st2 is not None
        assert st2.remote_halt_reason == "VAULT_ALREADY_EXISTS"

        # Bucket switch while active state exists requires reset; after reset, new config clears probe!
        eng2.reset_halted_state_for_rejoin()
        cfg_other = _default_s3_config(bucket="other-bucket")
        st_other = eng2.configure_bucket(cfg_other, local_role="windows_primary")
        assert st_other.read_only_restore_only is True
        assert st_other.bucket_fingerprint == compute_bucket_fingerprint(cfg_other)


# ---------------------------------------------------------------------------
# 2. Genesis 404, Empty-DB Pure Rename, Consecutive Rename & Cloned-Device HALT
# ---------------------------------------------------------------------------


def test_genesis_404_empty_db_pure_rename_consecutive_rename_and_clone_halt(
    tmp_path: Path,
) -> None:
    clk = _MutableClock()
    crypto = CryptographySyncCryptoAdapter()
    store = FakeS3ObjectStore()
    win, win_eng, _wks, ios, ios_eng, _iks, _rk, win_slot, _ios_slot = _setup_win_and_ios_vault(
        tmp_path, clk, store, crypto
    )
    try:
        # Genesis local_manifest_generation==0 with remote 404 passes first metadata_only rename!
        win.device_identity.rename_local_device("Office Workstation")
        pub1 = win_eng.publish_local_changes()
        assert pub1.published is True
        assert pub1.wal_kind == "metadata_only"
        assert pub1.manifest_generation == 1
        assert pub1.through_seq == 0

        # iOS consumes pure rename without pulling segments & records S3 known-device name.
        pull1 = ios_eng.pull_remote_changes()
        assert pull1.pure_renames_observed == 1
        assert pull1.segments_applied == 0
        st_win = win.s3_state_store.get_state()
        assert st_win is not None
        assert st_win.vault_id is not None
        known = ios.device_identity.list_known_devices(scope=f"s3:{st_win.vault_id}")
        assert any(
            d.instance_id == win.instance_id and d.display_name == "Office Workstation"
            for d in known
        )

        # Consecutive rename during WAL upload: rename #2 occurs while WAL #1 is in flight!
        win.device_identity.rename_local_device("Studio PC v1")
        renamed_midflight = {"done": False}

        def _rename_midflight(key: str, _b: bytes, _inm: str | None, _im: str | None) -> None:
            if key == device_manifest_rel_key(win_slot) and not renamed_midflight["done"]:
                renamed_midflight["done"] = True
                win.device_identity.rename_local_device("Studio PC v2")

        store.before_put = _rename_midflight
        pub2 = win_eng.publish_local_changes()
        store.before_put = None
        assert pub2.manifest_generation == 2
        st_after2 = win.s3_state_store.get_state()
        assert st_after2 is not None
        assert st_after2.local_device_name_synced == "Studio PC v1"
        # Next publish MUST NOT swallow "Studio PC v2"!
        pub3 = win_eng.publish_local_changes()
        assert pub3.published is True
        assert pub3.manifest_generation == 3
        st_after3 = win.s3_state_store.get_state()
        assert st_after3 is not None
        assert st_after3.local_device_name_synced == "Studio PC v2"

        # Cloned device writes same-generation different-name manifest -> Branch 3 HALT!
        win.device_identity.rename_local_device("Legit Rename")
        mkey = device_manifest_rel_key(win_slot)
        orig_etag = store.head_object(mkey)
        assert orig_etag is not None

        def _inject_clone_manifest(
            key: str, body: bytes, _inm: str | None, _im: str | None
        ) -> None:
            if key == mkey:
                # Overwrite remote manifest with a valid-signed but different bytes (simulated clone!).
                ks_mat = _wks.load(st_after3.key_ref or "")
                assert ks_mat is not None
                assert ks_mat.device_seed_32b is not None
                clone_payload = DeviceManifestPayload(
                    vault_id=st_win.vault_id or "",
                    slot_id=win_slot,
                    instance_id=win.instance_id,
                    primary_term=1,
                    protocol_version=SYNC_PROTOCOL_VERSION,
                    schema_version=2,
                    registered_tables_hash=win_eng.registered_tables_hash,
                    manifest_generation=4,
                    device_name="Evil Clone Device",
                    through_seq=0,
                    last_commit_id=None,
                    last_commit_digest=None,
                    recent_commits=(),
                )
                clone_env = crypto.seal_lpe2(
                    clone_payload.to_canonical_bytes(),
                    vault_id=st_win.vault_id or "",
                    rel_key=mkey,
                    signer_kind=2,
                    signer_slot_id_hex=win_slot,
                    signing_seed_32b=ks_mat.device_seed_32b,
                    rdk=ks_mat.rdk_32b,
                )
                store.objects[mkey] = _StoredObj(body=clone_env, etag='"clone-etag-99"')
                # Now the real PutObject If-Match fails with 412 -> enters Self-Reconcile Branch 3!

        store.before_put = _inject_clone_manifest
        with pytest.raises(S3TrustError) as exc_clone:
            win_eng.publish_local_changes()
        store.before_put = None
        assert exc_clone.value.code == "REMOTE_ROLLBACK_OR_CLONE_DETECTED"
        st_halted = win.s3_state_store.get_state()
        assert st_halted is not None
        assert st_halted.remote_halt_reason == "REMOTE_ROLLBACK_OR_CLONE_DETECTED"

        # Subsequent publish MUST remain hard-halted until explicit manual reset!
        with pytest.raises(S3TrustError) as exc_again:
            win_eng.publish_local_changes()
        assert exc_again.value.code == "REMOTE_ROLLBACK_OR_CLONE_DETECTED"
    finally:
        win.close()
        ios.close()


# ---------------------------------------------------------------------------
# 3. WAL Crash Recovery (Branches 1/2/3), Transient Recheck & Revocation Cutoff
# ---------------------------------------------------------------------------


def test_wal_self_reconcile_branches_and_concurrent_revocation_cutoff(tmp_path: Path) -> None:
    clk = _MutableClock()
    crypto = CryptographySyncCryptoAdapter()
    store = FakeS3ObjectStore()
    win, win_eng, wks, ios, ios_eng, _iks, rk_16b, win_slot, ios_slot = _setup_win_and_ios_vault(
        tmp_path, clk, store, crypto
    )
    try:
        # Write diary -> simulate lost HTTP response after manifest PUT (Branch 1 self-reconcile!).
        _save_diary(win, "2026-12-30", "Branch 1 entry")
        mkey = device_manifest_rel_key(win_slot)
        dropped = {"once": False}

        def _drop_after_manifest(key: str, _b: bytes, _res: S3PutResult) -> None:
            if key == mkey and not dropped["once"]:
                dropped["once"] = True
                raise S3AmbiguousWriteError("Network drop right after manifest PUT")

        store.after_put = _drop_after_manifest
        pub = win_eng.publish_local_changes()
        store.after_put = None
        # Self-reconcile Branch 1 converged identically on the spot!
        assert pub.published is True
        assert pub.through_seq >= 1
        st_after_b1 = win.s3_state_store.get_state()
        assert st_after_b1 is not None
        assert st_after_b1.vault_id is not None
        assert win.s3_state_store.get_active_wal(st_after_b1.vault_id, win_slot) is None

        # Branch 2: manifest PUT fails BEFORE mutating remote (remote stays at expected prev gen)
        # -> WAL survives unconfirmed, retry completes cleanly!
        _save_diary(win, "2026-12-29", "Branch 2 entry")
        fail_once = {"done": False}

        def _fail_before_manifest(key: str, _b: bytes, _inm: str | None, _im: str | None) -> None:
            if key == mkey and not fail_once["done"]:
                fail_once["done"] = True
                raise S3StorageError("Transient timeout before manifest PUT")

        store.before_put = _fail_before_manifest
        with pytest.raises(S3StorageError):
            win_eng.publish_local_changes()
        store.before_put = None
        st_mid = win.s3_state_store.get_state()
        assert st_mid is not None
        assert st_mid.vault_id is not None
        assert st_mid.remote_halt_reason is None
        assert win.s3_state_store.get_active_wal(st_mid.vault_id, win_slot) is not None

        pub2 = win_eng.publish_local_changes()
        assert pub2.reconciled_existing_wal is True
        assert win.s3_state_store.get_active_wal(st_mid.vault_id, win_slot) is None

        # Pull to iOS and verify both diary entries arrived!
        pull_ios = ios_eng.pull_remote_changes()
        assert pull_ios.segments_applied == 2
        d1 = ios.diary_service.get_diary("2026-12-30")
        d2 = ios.diary_service.get_diary("2026-12-29")
        assert d1 is not None
        assert d1.content_md == "Branch 1 entry"
        assert d2 is not None
        assert d2.content_md == "Branch 2 entry"

        # Concurrent revocation RIGHT AFTER iOS manifest PUT before confirm:
        # Admin retires ios_slot with final_checkpoint covering the landed segment -> iOS converges read-only & halts!
        _save_diary(ios, "2026-12-28", "iOS final entry before retire")
        ios_mkey = device_manifest_rel_key(ios_slot)
        admin_keys = wks.load(st_mid.key_ref or "")
        assert admin_keys is not None

        def _retire_ios_after_put(key: str, body: bytes, _res: S3PutResult) -> None:
            if key == ios_mkey:
                st_i = ios.s3_state_store.get_state()
                assert st_i is not None
                assert st_i.vault_id is not None
                wal_i = ios.s3_state_store.get_active_wal(st_i.vault_id, ios_slot)
                assert wal_i is not None
                assert wal_i.target_commit_id is not None
                assert wal_i.target_commit_digest is not None
                _register_slot_in_roster(
                    store=store,
                    crypto=crypto,
                    admin_keys=admin_keys,
                    rk_16b=rk_16b,
                    registered_tables_hash=str(win_eng.registered_tables_hash),
                    new_slot_id="",
                    new_instance_id=ios.instance_id,
                    new_role="mobile_client",
                    new_device_pub=b"",
                    retire_slot_id=ios_slot,
                    retire_status="retired",
                    retire_final_cp=CommitCheckpoint(
                        through_seq=wal_i.through_seq_inclusive,
                        last_commit_id=wal_i.target_commit_id,
                        last_commit_digest=wal_i.target_commit_digest,
                    ),
                )

        store.after_put = _retire_ios_after_put
        with pytest.raises(S3TrustError) as exc_ret:
            ios_eng.publish_local_changes()
        store.after_put = None
        assert exc_ret.value.code == "LOCAL_SLOT_REVOKED_OR_RETIRED"
        st_ios_final = ios.s3_state_store.get_state()
        assert st_ios_final is not None
        assert st_ios_final.remote_halt_reason == "LOCAL_SLOT_REVOKED_OR_RETIRED"
        # Covered WAL was converged read-only!
        assert ios.s3_state_store.get_active_wal(st_ios_final.vault_id or "", ios_slot) is None

        # Windows pulls the retired iOS slot via final_checkpoint (observed_head_kind='final_checkpoint')!
        pull_win = win_eng.pull_remote_changes()
        assert pull_win.segments_applied == 1
        d_ios = win.diary_service.get_diary("2026-12-28")
        assert d_ios is not None
        assert d_ios.content_md == "iOS final entry before retire"
        cur_win_ios = win.s3_state_store.get_device_cursor(st_mid.vault_id, ios_slot)
        assert cur_win_ios is not None
        assert cur_win_ios.observed_head_kind == "final_checkpoint"
    finally:
        win.close()
        ios.close()


# ---------------------------------------------------------------------------
# 4. Long Chain (>32 Segments), 304 Corrupt-Cache Fallback, 404 Disappearance & Accepted Creations
# ---------------------------------------------------------------------------


def test_long_chain_over_32_segments_304_fallback_and_accepted_mobile_type_creations(
    tmp_path: Path,
) -> None:
    clk = _MutableClock()
    crypto = CryptographySyncCryptoAdapter()
    store = FakeS3ObjectStore()
    win, win_eng, _wks, ios, ios_eng, _iks, rk_16b, win_slot, _ios_slot = _setup_win_and_ios_vault(
        tmp_path, clk, store, crypto
    )
    try:
        # 1. Publish 35 separate segments on Windows (exceeds recent_commits window of 32!).
        for i in range(1, 36):
            day = f"2026-11-{i:02d}" if i <= 30 else f"2026-12-{i - 30:02d}"
            _save_diary(win, day, f"Entry #{i}")
            clk.advance(1)
            rep = win_eng.publish_local_changes()
            assert rep.published is True

        # iOS pulls all 35 segments across the >32 window seamlessly!
        pull_res = ios_eng.pull_remote_changes()
        assert pull_res.segments_applied == 35
        d35 = ios.diary_service.get_diary("2026-12-05")
        assert d35 is not None
        assert d35.content_md == "Entry #35"

        # 2. Corrupt iOS's cached_manifest_json -> 304 Not Modified falls back to unconditional GET!
        st_ios = ios.s3_state_store.get_state()
        assert st_ios is not None
        assert st_ios.vault_id is not None
        with ios.db.transaction() as conn:
            conn.execute(
                "UPDATE s3_device_cursors SET cached_manifest_json = '{corrupt' WHERE slot_id = ?",
                (win_slot,),
            )
        pull_fallback = ios_eng.pull_remote_changes()
        assert pull_fallback.segments_applied == 0  # Cleanly recovered without error!

        # 3. Mobile creates a custom record type (UUIDv7 + creation proof) + record -> Windows pulls
        #    & accepts -> Windows publishes segment carrying accepted_mobile_type_creations -> Fresh
        #    device restores cleanly!
        type_id = new_uuid7()
        saved_type = ios.records_service.save_type(
            type_id,
            RecordType(
                name="Coffee Log",
                description="",
                icon="Coffee",
                color="#8B5A2B",
                source_kind="manual",
                archived=False,
                sort_order=1,
                fields=(
                    RecordField(
                        field_key="cups",
                        display_name="Cups",
                        kind="integer",
                        unit="cup",
                        active=True,
                        highlight=True,
                    ),
                ),
            ),
            ExpectedVersion.absent(ios.instance_id),
        )
        with ios.db.transaction() as conn:
            record_mobile_type_creation(conn, saved_type)
        rec_id = new_uuid7()
        ios.records_service.save_entry(
            rec_id,
            Entry(
                type_id=type_id,
                source_kind="manual",
                occurred_at=str(format_utc_us(clk.now_utc())),
                content_md="Morning latte",
                value_snapshot="2 cup",
                fields=(("cups", 2),),
            ),
            ExpectedVersion.absent(ios.instance_id),
            remove=[],
            transcripts={},
            media_order=None,
        )
        ios_eng.publish_local_changes()
        win_eng.pull_remote_changes()
        win_eng.publish_local_changes()

        # Verify accepted_mobile_type_creations populated on Windows!
        with win.db.read() as conn:
            acc = conn.execute(
                "SELECT type_pk, creator_instance_id, event_digest FROM accepted_mobile_type_creations WHERE type_pk = ?",
                (type_id,),
            ).fetchone()
            assert acc is not None
            assert str(acc["creator_instance_id"]) == str(ios.instance_id)

        # Fresh read-only restore client pulls from empty DB -> restores all 35 diaries + mobile custom type + record!
        with _open_node(tmp_path, "fresh", "win", clk, role="windows_primary") as fresh:
            fresh_ks = InMemoryS3KeyStore()
            fresh_eng = fresh.build_object_sync_engine(store, crypto=crypto, key_store=fresh_ks)
            cfg = _default_s3_config()
            fresh_eng.configure_bucket(cfg, local_role="windows_primary")
            fresh_eng.probe_and_record_capabilities(cfg)
            fresh_eng.join_existing_vault(
                local_role="windows_primary",
                local_slot_id=None,
                rk_16b=rk_16b,
                passphrase=_TEST_PASSPHRASE,
                read_only_restore_only=True,
                restore_mode=True,
            )
            fresh_pull = fresh_eng.pull_remote_changes(restore_mode=True)
            assert fresh_pull.segments_applied >= 36
            restored_types = fresh.records_service.types(seed_defaults=False)
            assert any(t.pk == type_id for t in restored_types)
            restored_recs = fresh.records_service.entries(limit=50, offset=0)
            assert any(r.pk == rec_id for r in restored_recs)

        # 4. Disappearing remote manifest (404) after observation -> HALT!
        store.delete_object(device_manifest_rel_key(win_slot))
        with pytest.raises(S3TrustError) as exc_gone:
            ios_eng.pull_remote_changes()
        assert exc_gone.value.code == "REMOTE_MANIFEST_DISAPPEARED"
    finally:
        win.close()
        ios.close()


# ---------------------------------------------------------------------------
# 5. Blobs: >8 MiB 2-Chunk Multipart Resume, 412 Verify, Range Download & Dual Partition
# ---------------------------------------------------------------------------


def test_multipart_blob_resume_412_verify_range_download_and_dual_partition(tmp_path: Path) -> None:
    clk = _MutableClock()
    crypto = CryptographySyncCryptoAdapter()
    store = FakeS3ObjectStore()
    win, win_eng, _wks, ios, ios_eng, _iks, _rk, _win_slot, _ios_slot = _setup_win_and_ios_vault(
        tmp_path, clk, store, crypto
    )
    try:
        # 1. Create a >8 MiB media attachment (9 MiB -> 3 LPB2 chunks -> 2 Multipart parts!).
        big_plain = b"LPB2-MP-" * (9 * 1024 * 1024 // 8)
        assert len(big_plain) == 9 * 1024 * 1024
        assert len(big_plain) > 2 * LPB2_PLAIN_CHUNK_SIZE
        _save_diary(win, "2026-12-30", "With huge attachment")
        att = win.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-30",
            media_kind="image",
            ext="png",
            mime_type="image/png",
            data=big_plain,
        )

        # Fail Part 2 upload once to test Multipart resume reusing frozen lpb2_header_b64 + Part 1!
        part2_failed = {"done": False}
        parts_uploaded: list[int] = []

        def _fail_part2(_key: str, _uid: str, pnum: int, _body: bytes) -> None:
            parts_uploaded.append(pnum)
            if pnum == 2 and not part2_failed["done"]:
                part2_failed["done"] = True
                raise S3StorageError("Simulated drop during Part 2")

        store.before_upload_part = _fail_part2
        with pytest.raises(S3StorageError):
            win_eng.publish_local_changes()
        store.before_upload_part = None
        assert parts_uploaded == [1, 2]

        # Resume publish: Part 1 ETag matches locally + remotely, so ONLY Part 2 is uploaded!
        parts_uploaded.clear()
        store.before_upload_part = lambda _k, _u, pnum, _b: parts_uploaded.append(pnum)
        pub_big = win_eng.publish_local_changes()
        store.before_upload_part = None
        assert pub_big.published is True
        assert parts_uploaded == [2]
        assert store.complete_if_none_match_seen[-1] == "*"

        # 2. Range download on iOS: inject ETag change (412) mid-download -> clean reset & verify!
        flipped_etag = {"done": False}
        range_count = {"n": 0}

        def _flip_etag_mid_range(
            key: str, _inm: str | None, _im: str | None, br: tuple[int, int] | None
        ) -> None:
            if key.startswith("blobs/") and br is not None:
                range_count["n"] += 1
                if range_count["n"] == 2 and not flipped_etag["done"]:
                    flipped_etag["done"] = True
                    store.objects[key].etag = '"etag-rotated-mid-download"'

        store.before_get = _flip_etag_mid_range
        pull_big = ios_eng.pull_remote_changes()
        store.before_get = None
        assert pull_big.blobs_downloaded == 1
        assert pull_big.blobs_installed == 1
        assert ios.blob_store.has_verified(att.sha256, expected_size=len(big_plain))

        # 3. Dual-partition test: same exact bytes/SHA referenced in BOTH media and session_snapshot!
        sid = "019a0000-0000-7000-8000-000000000010"
        tid = "019a0000-0000-7000-8000-000000000011"
        now = str(format_utc_us(clk.now_utc()))
        dual_lines = [
            {
                "type": "meta_data",
                "format_version": 1,
                "session_id": tid,
                "name": "Dual",
                "extra": {"lifeprism": {"version": 1, "session_id": sid}},
            },
            {
                "type": "turn/start",
                "seq": 1,
                "turn": 1,
                "uuid": "019a0000-0000-7000-8000-0000000000b1",
                "timestamp": now,
                "data": {
                    "extra": {
                        "lifeprism": {
                            "run_id": "run-dual-1",
                            "created_at": now,
                            "question": "q",
                            "reference": None,
                        }
                    }
                },
            },
            {
                "type": "user/message",
                "seq": 2,
                "turn": 1,
                "uuid": "019a0000-0000-7000-8000-0000000000b2",
                "timestamp": now,
                "data": {"message": {"content": "q"}},
            },
            {
                "type": "assistant/message",
                "seq": 3,
                "turn": 1,
                "uuid": "019a0000-0000-7000-8000-0000000000b3",
                "timestamp": now,
                "data": {"message": {"content": "a"}},
            },
            {
                "type": "turn/end",
                "seq": 4,
                "turn": 1,
                "uuid": "019a0000-0000-7000-8000-0000000000b4",
                "timestamp": now,
                "data": {
                    "reason_type": "success",
                    "extra": {
                        "lifeprism": {
                            "state": "completed",
                            "error": "",
                            "input_tokens": 1,
                            "output_tokens": 1,
                        }
                    },
                },
            },
        ]
        dual_jsonl = (
            "".join(json.dumps(row, separators=(",", ":")) + "\n" for row in dual_lines)
        ).encode("utf-8")
        dual_sha = sha256_bytes(dual_jsonl)
        # Put into BOTH media_attachments AND chat_session_files on Windows!
        win.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-30",
            media_kind="image",
            ext="png",
            mime_type="image/png",
            data=dual_jsonl,
        )
        win.sync_blobs.snapshots.put_stream([dual_jsonl])
        with win.db.transaction() as conn:
            seq = win.db.next_sync_seq()
            conn.execute(
                """INSERT INTO chat_session_files (
                       id, trace_id, sha256, size_bytes, format_version, created_at, updated_at,
                       updated_by, deleted_at, received_from_peer, sync_seq
                   ) VALUES (?, ?, ?, ?, 1, ?, ?, ?, NULL, NULL, ?)""",
                (sid, tid, str(dual_sha), len(dual_jsonl), now, now, str(win.instance_id), seq),
            )
        win_eng.publish_local_changes()

        # On iOS, BOTH media and session_snapshot partitions install cleanly!
        pull_dual = ios_eng.pull_remote_changes()
        assert pull_dual.blobs_installed >= 2
        assert ios.sync_blobs.has_verified_in_partition(
            "media", dual_sha, expected_size=len(dual_jsonl)
        )
        assert ios.sync_blobs.has_verified_in_partition(
            "session_snapshot", dual_sha, expected_size=len(dual_jsonl)
        )
    finally:
        win.close()
        ios.close()


# ---------------------------------------------------------------------------
# 6. Backup Completeness Verification, Bit-Flip Detection, Running Chat Deferral & Auto-Invalidation
# ---------------------------------------------------------------------------


def test_backup_completeness_verification_and_invalidation_invariants(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    clk = _MutableClock()
    crypto = CryptographySyncCryptoAdapter()
    store = FakeS3ObjectStore()
    win, win_eng, _wks, ios, _ios_eng, _iks, _rk, win_slot, _ios_slot = _setup_win_and_ios_vault(
        tmp_path, clk, store, crypto
    )
    try:
        # Ensure SessionFiles.recover() is NEVER called during online verification!
        def _forbid_recover() -> None:
            raise AssertionError("Offline SessionFiles.recover() MUST NOT be called online!")

        monkeypatch.setattr(win.sync_blobs.files, "recover", _forbid_recover)

        _save_diary(win, "2026-12-30", "Verified backup content")
        att = win.media_service.attach_bytes(
            owner_type="diary",
            owner_id="2026-12-30",
            media_kind="image",
            ext="png",
            mime_type="image/png",
            data=b"important-photo-bytes-123456",
        )
        win_eng.publish_local_changes()

        # 1. Clean state reaches backup_complete!
        rep_ok = win_eng.verify_backup_completeness(mode="certify")
        assert rep_ok.backup_status == "backup_complete"
        assert rep_ok.verification.is_complete is True
        assert rep_ok.verification.invalidation_reason is None
        assert rep_ok.verification.verified_blob_count == 1
        assert rep_ok.verification.history_chain_complete is True

        # 2. Any subsequent local write atomically invalidates backup_complete (is_complete=0)!
        _save_diary(win, "2026-12-30", "Edited locally after verify")
        st_win = win.s3_state_store.get_state()
        assert st_win is not None
        assert st_win.vault_id is not None
        assert st_win.backup_status != "backup_complete"
        latest_v = win.s3_state_store.get_latest_backup_verification(st_win.vault_id)
        assert latest_v is not None
        assert latest_v.is_complete is False
        assert latest_v.invalidation_reason == "LOCAL_WRITE_COMMITTED"

        # Republish so we are clean again.
        win_eng.publish_local_changes()

        # 3. Active running chat session (even with matching installed_sha) MUST block backup_complete!
        now = str(format_utc_us(clk.now_utc()))
        with win.db.transaction() as conn:
            conn.execute(
                "INSERT INTO chat_sessions (id, name, trace_id, installed_sha, generation) VALUES ('s1', 'Live', 't1', NULL, 1)"
            )
            conn.execute(
                "INSERT INTO chat_turns (session_id, created_at, question, reference, current_run) VALUES ('s1', ?, 'hi', NULL, 'r1')",
                (now,),
            )
            turn_seq = int(conn.execute("SELECT last_insert_rowid()").fetchone()[0])
            conn.execute(
                "INSERT INTO chat_runs (id, turn_seq, state, retry_of, answer, error, input_tokens, output_tokens, trace_turn) VALUES ('r1', ?, 'running', NULL, '', '', 0, 0, NULL)",
                (turn_seq,),
            )
        rep_running = win_eng.verify_backup_completeness(mode="certify")
        assert rep_running.backup_status != "backup_complete"
        assert rep_running.verification.is_complete is False
        assert rep_running.side_effects.status == "deferred"
        with win.db.transaction() as conn:
            conn.execute("UPDATE chat_runs SET state = 'completed' WHERE id = 'r1'")

        # 4. Same-length bit-flipped remote blob (with UNCHANGED ETag!) caught in certify mode!
        st_win2 = win.s3_state_store.get_state()
        assert st_win2 is not None
        assert st_win2.vault_id is not None
        ks_mat = _wks.load(st_win2.key_ref or "")
        assert ks_mat is not None
        blob_key = crypto.compute_blinded_blob_rel_key(
            vault_id=st_win2.vault_id, plain_sha256=att.sha256, rdk=ks_mat.rdk_32b
        )
        orig_blob = store.objects[blob_key]
        flipped = bytearray(orig_blob.body)
        flipped[-1] ^= 0xFF
        store.objects[blob_key] = _StoredObj(body=bytes(flipped), etag=orig_blob.etag)

        rep_corrupt = win_eng.verify_backup_completeness(mode="certify")
        assert rep_corrupt.backup_status == "blobs_pending"
        assert rep_corrupt.verification.is_complete is False
        assert rep_corrupt.verification.corrupt_blob_count == 1
        # Restore valid blob.
        store.objects[blob_key] = orig_blob

        # 5. Deleted historical segment caught by genesis history walk!
        first_seg_key = sorted(
            k for k in store.objects if k.startswith(f"devices/{win_slot}/segments/")
        )[0]
        saved_seg = store.objects.pop(first_seg_key)
        rep_missing_hist = win_eng.verify_backup_completeness(mode="certify")
        assert rep_missing_hist.verification.is_complete is False
        assert rep_missing_hist.verification.history_chain_complete is False
        assert (
            rep_missing_hist.verification.invalidation_reason
            == "MISSING_OR_CORRUPT_HISTORY_SEGMENT"
        )
        store.objects[first_seg_key] = saved_seg

        # 6. Concurrent local write during verify caught atomically!
        mutated_once = {"done": False}

        def _write_during_verify(
            key: str, _inm: str | None, _im: str | None, _br: tuple[int, int] | None
        ) -> None:
            if key == blob_key and not mutated_once["done"]:
                mutated_once["done"] = True
                _save_diary(win, "2026-12-27", "Sneaky write during verify")

        store.before_get = _write_during_verify
        rep_drift = win_eng.verify_backup_completeness(mode="certify")
        store.before_get = None
        assert rep_drift.verification.is_complete is False
        assert rep_drift.verification.invalidation_reason == "LOCAL_WRITE_DURING_VERIFY"
    finally:
        win.close()
        ios.close()


# ---------------------------------------------------------------------------
# 7. Pre-Merge Safety Backup Fail-Closed, Snapshot Pin Protection, MVCC Snapshot & Auto-Outbox
# ---------------------------------------------------------------------------


def test_pre_merge_receipt_fail_closed_snapshot_pin_and_auto_outbox(tmp_path: Path) -> None:
    clk = _MutableClock()
    crypto = CryptographySyncCryptoAdapter()
    store = FakeS3ObjectStore()
    win, win_eng, _wks, ios, _ios_eng, _iks, rk_16b, _win_slot, _ios_slot = (
        _setup_win_and_ios_vault(tmp_path, clk, store, crypto)
    )
    try:
        # 1. Auto-outbox: diary write -> interactive; window_activity -> background_activity;
        #    WAL confirm trims sync_publish_outbox!
        st_win = win.s3_state_store.get_state()
        assert st_win is not None
        assert st_win.vault_id is not None
        _save_diary(win, "2026-12-30", "Outbox priority test")
        win.activity_repository.save(
            Segment(
                id=new_uuid7(),
                window=Window(app="Code.exe", title="main.py"),
                start=clk.now_utc(),
                end=clk.now_utc() + timedelta(seconds=30),
            )
        )
        items = win.sync_outbox.list_pending(f"s3:{st_win.vault_id}")
        priorities = {it.table_name: it.priority for it in items}
        assert priorities.get("diary") == "interactive"
        assert priorities.get("window_activity") == "background_activity"

        win_eng.publish_local_changes()
        assert win.sync_outbox.list_pending(f"s3:{st_win.vault_id}") == []

        # 2. wal_staging pin blocks SessionFiles.discard_uninstalled_snapshot() until released!
        snap_bytes = b'{"type":"meta_data","trace_id":"t","cwd":".","name":"n","extra":{"lifeprism":{"version":1,"session_id":"s"}}}\n'
        snap_sha, _ = win.sync_blobs.snapshots.put_stream([snap_bytes])
        from lifeprism.contexts.sync.domain.s3_wal import S3RequiredBlobDecl

        win.s3_state_store.acquire_wal_staging_pins(
            vault_id=st_win.vault_id,
            wal_id="wal-pin-test",
            blobs=[
                S3RequiredBlobDecl(
                    partition="session_snapshot",
                    sha256=snap_sha,
                    size_bytes=len(snap_bytes),
                    ref_version="chat_session_files:s|1",
                )
            ],
        )
        win.sync_blobs.files.discard_uninstalled_snapshot(snap_sha)
        assert win.sync_blobs.snapshots.has_verified(snap_sha, expected_size=len(snap_bytes))
        win.s3_state_store.release_wal_staging_pins(vault_id=st_win.vault_id, wal_id="wal-pin-test")
        win.sync_blobs.files.discard_uninstalled_snapshot(snap_sha)
        assert not win.sync_blobs.snapshots.has_verified(snap_sha, expected_size=len(snap_bytes))

        # 3. Independent read-only MVCC snapshot connection does not block concurrent writers!
        with win.db.open_readonly_snapshot() as ro_conn:
            seq_ro_before = int(
                ro_conn.execute(
                    "SELECT value FROM local_meta WHERE key = 'current_sync_seq'"
                ).fetchone()["value"]
            )
            # Perform a live write on main connection while ro_conn holds MVCC read snapshot!
            _save_diary(win, "2026-12-26", "Concurrent writer during MVCC read")
            seq_ro_still = int(
                ro_conn.execute(
                    "SELECT value FROM local_meta WHERE key = 'current_sync_seq'"
                ).fetchone()["value"]
            )
            assert seq_ro_still == seq_ro_before
        assert win.db.current_sync_seq() > seq_ro_before

        # 4. Non-empty local DB joining existing vault MUST fail closed without valid PreMergeSafetyBackupReceipt!
        with _open_node(tmp_path, "nonempty", "ios", clk, role="mobile_client") as ne:
            _save_diary(ne, "2026-12-25", "Existing local note")
            ne_ks = InMemoryS3KeyStore()
            ne_eng = ne.build_object_sync_engine(store, crypto=crypto, key_store=ne_ks)
            cfg = _default_s3_config()
            ne_eng.configure_bucket(cfg, local_role="mobile_client")
            ne_eng.probe_and_record_capabilities(cfg)

            with pytest.raises(ValidationError) as exc_need:
                ne_eng.join_existing_vault(
                    local_role="mobile_client",
                    local_slot_id=None,
                    rk_16b=rk_16b,
                    passphrase=_TEST_PASSPHRASE,
                    read_only_restore_only=True,
                )
            assert exc_need.value.code == "PRE_MERGE_SAFETY_BACKUP_REQUIRED"

            # Create valid on-disk pre-merge safety backup bundle matching current_sync_seq -> succeeds!
            backup_id = new_uuid7()
            bdir = ne.settings.paths.data_dir / "safety-backups" / backup_id
            bdir.mkdir(parents=True, exist_ok=True)
            db_copy = bdir / "lifeprism.db"
            ne.db.backup_to_file(db_copy)
            db_sha = sha256_bytes(db_copy.read_bytes())
            cur_seq = ne.db.current_sync_seq()
            manifest_bytes = json.dumps(
                {
                    "backup_id": backup_id,
                    "source_instance_id": str(ne.instance_id),
                    "frozen_sync_seq": cur_seq,
                    "db_sha256": str(db_sha),
                },
                sort_keys=True,
                separators=(",", ":"),
            ).encode("utf-8")
            (bdir / "manifest.json").write_bytes(manifest_bytes)
            receipt = PreMergeSafetyBackupReceipt(
                backup_id=backup_id,
                backup_dir_rel_path=backup_id,
                source_instance_id=ne.instance_id,
                frozen_sync_seq=cur_seq,
                db_sha256=db_sha,
                manifest_sha256=sha256_bytes(manifest_bytes),
                created_at=format_utc_us(clk.now_utc()),
            )
            st_joined = ne_eng.join_existing_vault(
                local_role="mobile_client",
                local_slot_id=None,
                rk_16b=rk_16b,
                passphrase=_TEST_PASSPHRASE,
                read_only_restore_only=True,
                pre_merge_receipt=receipt,
            )
            assert st_joined.init_state == "READY"
    finally:
        win.close()
        ios.close()


def test_phase3_cross_platform_interop_fixture_valid(tmp_path: Path) -> None:
    import base64

    fixture_path = (
        Path(__file__).resolve().parents[3] / "contracts" / "fixtures" / "s3_phase3_interop_v1.json"
    )
    data = json.loads(fixture_path.read_text(encoding="utf-8"))
    store = FakeS3ObjectStore()
    for rel_key, entry in data["objects"].items():
        store.objects[rel_key] = _StoredObj(
            body=base64.b64decode(entry["body_b64"]),
            etag=entry["etag"],
        )

    clk = _MutableClock()
    crypto = CryptographySyncCryptoAdapter()
    with _open_node(tmp_path, "py_restore", "win", clk, role="mobile_client") as node:
        ks = InMemoryS3KeyStore()
        eng = node.build_object_sync_engine(store, crypto=crypto, key_store=ks)
        cfg = _default_s3_config()
        eng.configure_bucket(cfg, local_role="mobile_client")
        eng.probe_and_record_capabilities(cfg)
        eng.join_existing_vault(
            local_role="mobile_client",
            local_slot_id=None,
            pre_unwrapped_rdk_32b=base64.b64decode(data["rdk_b64"]),
            expected_admin_pubkey_32b=base64.b64decode(data["admin_pubkey_b64"]),
            read_only_restore_only=True,
        )
        rep = eng.pull_remote_changes()
        assert rep.segments_applied == 1
        assert rep.blobs_installed == 2
        diary = node.diary_service.get_diary(data["diary_date"])
        assert diary is not None
        assert diary.content_md == data["diary_content_md"]
        assert node.sync_blobs.has_verified_in_partition(
            "media", verified_hash(data["media_sha256"]), expected_size=int(data["media_size"])
        )
