"""Local composition of the S3 engine, DPAPI connection and authorized LAN delivery."""

from __future__ import annotations

import base64
import json
import secrets
import threading
import time
from collections.abc import Generator
from contextlib import contextmanager
from dataclasses import asdict
from pathlib import Path
from typing import Literal

from pydantic import BaseModel, ConfigDict, Field, SecretStr

from lifeprism.adapters.sync.s3_client import BotocoreS3Client
from lifeprism.adapters.sync.s3_crypto import CryptographySyncCryptoAdapter
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.sync.application.object_engine import ObjectSyncEngine
from lifeprism.contexts.sync.domain.s3_models import (
    MAX_S3_CONTROL_BODY_BYTES,
    VAULT_HEADER_REL_KEY,
    DeviceRetirementTicket,
    S3CapabilityReport,
    S3Config,
    S3Credentials,
    S3CryptoError,
    VaultHeader,
)
from lifeprism.contexts.sync.domain.s3_wal import (
    PreMergeSafetyBackupReceipt,
    S3SyncStateRecord,
    compute_bucket_fingerprint,
)
from lifeprism.contexts.sync.infra.s3_keystore import protect_connection, unprotect_connection
from lifeprism.contexts.sync.infra.s3_recovery import HelloRecovery, VerifiedRecovery
from lifeprism.infra.s3_transfer import S3Delivery, S3Offer, denied
from lifeprism.s3_change import Change
from lifeprism.shared import DomainError, InstanceId, ValidationError


class S3Input(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True, str_max_length=4096)
    endpoint: str = ""
    region: str = ""
    bucket: str = ""
    prefix: str = ""
    access_key: SecretStr = SecretStr("")
    secret_key: SecretStr = SecretStr("")
    recovery_key: SecretStr = SecretStr("")
    passphrase: SecretStr = SecretStr("")
    ticket: str = Field(default="", max_length=32768)
    peer_id: str = ""
    credentials: bool = False
    decryption: bool = False
    write: bool = False
    prefer_lan: bool | None = None
    delete_previous: bool = False
    delete_confirmation: str = Field(default="", pattern="^([a-f0-9]{48})?$")
    confirmed: bool = False
    change_id: str = Field(default="", pattern="^([a-f0-9]{48})?$")
    auto: bool = True
    backup_id: str = Field(default="", pattern="^([a-f0-9]{32})?$")


def _current_probe(st: S3SyncStateRecord | None) -> S3CapabilityReport | None:
    if (
        not st
        or not st.capability_report_json
        or st.probe_config_revision != st.config_revision
        or st.probe_bucket_fingerprint != st.bucket_fingerprint
    ):
        return None
    data = json.loads(st.capability_report_json)
    data["failed_checks"] = tuple(data.get("failed_checks", ()))
    return S3CapabilityReport(**data)


def _probe_issues(report: S3CapabilityReport) -> list[str]:
    # Return only stable labels and diagnostic codes, never raw service messages.
    issues: list[str] = []
    if report.writable:
        for name, supported in (
            ("create", report.put_if_none_match_supported),
            ("race", report.concurrent_create_race_safe),
            ("update", report.put_if_match_supported),
            ("range", report.range_if_match_supported),
            ("multipart", report.multipart_if_none_match_supported),
        ):
            if not supported:
                issues.append(name)
    for failure in report.failed_checks:
        stage, _, code = failure.partition(":")
        if (
            stage
            in (
                "read",
                "write",
                "multipart_upload",
                "range",
                "multipart_condition",
                "update_condition",
                "create_condition",
                "race",
            )
            and stage not in issues
        ):
            issues.append(stage)
        if (
            code
            in {
                "S3_ACCESS_DENIED",
                "S3_STORAGE_ERROR",
                "S3_NOT_FOUND",
                "S3_TLS_ERROR",
                "S3_REDIRECT_BLOCKED",
                "S3_AMBIGUOUS_WRITE",
                "S3_TRANSPORT_ERROR",
                "S3_READBACK_MISMATCH",
                "S3_ETAG_MISMATCH",
                "S3_RANGE_INVALID",
                "S3_RESPONSE_TOO_LARGE",
            }
            and code not in issues
        ):
            issues.append(code)
    return issues


class S3Location(BaseModel):
    endpoint: str
    region: str
    bucket: str
    prefix: str


class PendingS3Transfer(BaseModel):
    peer_id: str
    credentials: bool
    decryption: bool
    write: bool
    expires_at_ms: int


class DeviceProgress(BaseModel):
    name: str
    checked_at: str | None = Field(json_schema_extra={"format": "date-time"})
    pending: bool


class S3Result(BaseModel):
    recovery_saved: bool = False
    change_id: str | None = None
    cutoff: int | None = None
    devices: list[DeviceProgress] = Field(default_factory=list[DeviceProgress])

    authorized_devices: list[str] = Field(default_factory=list[str])
    pending_transfers: list[PendingS3Transfer] = Field(default_factory=list[PendingS3Transfer])
    location: S3Location | None = None
    state: str
    backup: str
    restore: str
    freeze: str
    paused: bool
    prefer_lan: bool = False
    auto: bool
    enabled: bool
    writable: bool
    probe_mode: Literal["untested", "protected", "compatible", "blocked"] = "untested"
    probe_issues: list[str] = Field(default_factory=list)
    pending: int
    pushed: int
    halt: str | None = None
    recovery_key: str | None = Field(default=None, repr=False)
    ticket: str | None = None
    backup_id: str | None = None
    verified_at: str | None = Field(default=None, json_schema_extra={"format": "date-time"})
    missing: int = 0
    corrupt: int = 0


class S3Service:
    def __init__(self, app: AppContainer) -> None:
        self.app = app
        self.crypto = CryptographySyncCryptoAdapter()
        self.change: Change | None = None
        self.hello = HelloRecovery(app.settings.paths.data_dir)
        self.lan_selected = self.path.with_name(".s3-prefer-lan")
        self.disabled = self.path.with_name(".s3-auto-disabled")
        self.lock = threading.RLock()

    def connection_path(self, name: str) -> Path:
        return self.app.settings.paths.data_dir / (".s3-connection-" + name + ".dpapi")

    @property
    def path(self) -> Path:
        with self.app.db.read() as conn:
            name = self.app.s3_state_store.get_local_meta_in_tx(conn, "s3_connection_id")
        if name and len(name) == 32 and all(c in "0123456789abcdef" for c in name):
            return self.connection_path(name)
        return self.app.settings.paths.data_dir / ".s3-connection.dpapi"

    @staticmethod
    def encode(cfg: S3Config, creds: S3Credentials) -> bytes:
        return protect_connection(
            json.dumps(dict(config=asdict(cfg), credentials=asdict(creds))).encode()
        )

    def bind_recovery(
        self,
        access: VerifiedRecovery,
        supplied: bytes | None,
        password: str | None,
        *,
        rotate: bool = False,
    ) -> bytes:
        st = self.app.s3_state_store.get_state()
        if (
            not st
            or not st.vault_id
            or not st.key_ref
            or not st.local_slot_id
            or st.local_role != "windows_primary"
        ):
            raise ValidationError("Primary required", code="S3_CHANGE_PRIMARY")
        material = self.app.s3_key_store.load(st.key_ref)
        with self.client() as client:
            obj = client.get_object(VAULT_HEADER_REL_KEY, max_bytes=MAX_S3_CONTROL_BODY_BYTES)
            if not obj:
                raise ValidationError("Missing vault", code="S3_VAULT_MISSING")
            if not material:
                raise ValidationError("Missing keys", code="KEY_MATERIAL_MISSING")
            header = VaultHeader.from_bytes(obj.body)
            if (
                header.vault_id != st.vault_id
                or header.vault_admin_pubkey_bytes != material.admin_pubkey_32b
            ):
                raise ValidationError("Wrong vault", code="S3_VAULT_MISMATCH")
            rk = supplied or access.read(st.vault_id, obj.body)
            try:
                opened = self.crypto.unwrap_vault_keys(header, rk_16b=rk, passphrase=password)
            except S3CryptoError:
                raise ValidationError(
                    "Invalid key or passphrase", code="S3_UNLOCK_FAILED"
                ) from None
            if opened.rdk != material.rdk_32b:
                raise ValidationError("Wrong data key", code="S3_VAULT_MISMATCH")
            if supplied:
                access.save(st.vault_id, obj.body, rk)
            if rotate:
                if (
                    not obj.etag
                    or st.remote_halt_reason
                    or st.handover_freeze_state != "none"
                    or st.read_only_restore_only
                ):
                    raise ValidationError("Cannot rotate", code="S3_CHANGE_BUSY")
                rk, _ = self.crypto.generate_recovery_key()
                new = self.crypto.rewrap_vault(header, opened, rk, password)
                if self.crypto.unwrap_vault_keys(new, rk_16b=rk, passphrase=password) != opened:
                    raise ValidationError("New key mismatch", code="S3_NEW_KEY_MISMATCH")
                raw = new.to_canonical_bytes()
                # Both sealed copies survive uncertain PUT outcomes. The remote header selects one.
                access.save(st.vault_id, raw, rk)
                try:
                    client.put_object(VAULT_HEADER_REL_KEY, raw, if_match=obj.etag)
                    current = client.get_object(
                        VAULT_HEADER_REL_KEY, max_bytes=MAX_S3_CONTROL_BODY_BYTES
                    )
                    if not current or current.body != raw:
                        raise ValidationError("Readback mismatch")
                except Exception:
                    raise ValidationError(
                        "Check active header", code="S3_ROTATION_UNKNOWN"
                    ) from None
                access.store.forget(st.vault_id, keep=raw)
            return rk

    def connection(self) -> tuple[S3Config, S3Credentials]:
        if not self.path.is_file():
            raise ValidationError("Configure S3 first", code="S3_NOT_CONFIGURED")
        values = json.loads(unprotect_connection(self.path.read_bytes()))
        cfg = S3Config(**values["config"])
        st = self.app.s3_state_store.get_state()
        if (
            not st
            or st.bucket_fingerprint != compute_bucket_fingerprint(cfg)
            or st.config_revision != cfg.config_revision
        ):
            raise ValidationError("Connection revision changed", code="S3_CONFIG_MISMATCH")
        return cfg, S3Credentials(**values["credentials"])

    @contextmanager
    def client(self) -> Generator[BotocoreS3Client]:
        cfg, creds = self.connection()
        report = _current_probe(self.app.s3_state_store.get_state())
        client = BotocoreS3Client(
            cfg, creds, capabilities=report if report and report.writable else None
        )
        try:
            yield client
        finally:
            client.close()

    @contextmanager
    def engine(self) -> Generator[ObjectSyncEngine]:
        with self.client() as client:
            yield self.app.build_object_sync_engine(client, crypto=self.crypto)

    def pending_count(self, vault_id: str) -> int:
        with self.app.db.read() as conn:
            return self.app.s3_state_store.count_pending_outbox_in_tx(conn, f"s3:{vault_id}")

    def _saved_location(self) -> S3Location | None:
        if not self.path.is_file():
            return None
        try:
            cfg, _ = self.connection()
        except (DomainError, ValueError, KeyError, TypeError, OSError):
            # Keep the settings page available to repair a missing or invalid connection.
            return None
        return S3Location(
            endpoint=cfg.endpoint, region=cfg.region, bucket=cfg.bucket, prefix=cfg.prefix
        )

    def status(self) -> S3Result:
        app = self.app
        st = app.s3_state_store.get_state()
        restore = app.s3_state_store.get_restore_state()
        v = (
            app.s3_state_store.get_latest_backup_verification(st.vault_id)
            if st and st.vault_id
            else None
        )
        report = _current_probe(st)
        issues = _probe_issues(report) if report else []
        cp = app.s3_state_store.get_roster_checkpoint(st.vault_id) if st and st.vault_id else None
        return S3Result(
            recovery_saved=bool(st and st.vault_id and self.hello.present(st.vault_id)),
            authorized_devices=[
                str(entry.instance_id)
                for entry in cp[0].verified_roster.devices
                if entry.status == "active" and entry.instance_id != app.instance_id
            ]
            if cp
            else [],
            pending_transfers=[
                PendingS3Transfer(
                    peer_id=offer.peer_id,
                    credentials=offer.credentials,
                    decryption=offer.decryption,
                    write=offer.write,
                    expires_at_ms=int((time.time() + left) * 1000),
                )
                for offer, left in app.s3_transfers.pending_offers()
            ],
            location=self._saved_location(),
            probe_mode=(
                "untested"
                if not report
                else "blocked"
                if not report.writable
                else "compatible"
                if issues
                else "protected"
            ),
            probe_issues=issues,
            state=st.init_state if st else "UNCONFIGURED",
            backup=st.backup_status if st else "unknown",
            restore=restore.phase if restore else "none",
            freeze=st.handover_freeze_state if st else "none",
            paused=app.auto_sync.paused,
            prefer_lan=self.lan_selected.exists(),
            auto=not self.disabled.exists(),
            enabled=bool(st and st.init_state == "READY" and self.path.exists()),
            writable=bool(st and not st.read_only_restore_only),
            pending=self.pending_count(st.vault_id) if st and st.vault_id else 0,
            pushed=st.local_last_pushed_seq if st else 0,
            halt=st.remote_halt_reason if st else None,
            verified_at=v.verified_at if v else None,
            missing=v.missing_blob_count if v else 0,
            corrupt=v.corrupt_blob_count if v else 0,
        )

    def poll(self) -> None:
        a = self.app
        a.s3_transfers.expire()
        if (
            a.auto_sync.paused
            or a.auto_sync.clock() < a.auto_sync.retry_at
            or self.disabled.exists()
            or not self.path.exists()
        ):
            return
        with self.lock:
            # Recheck inside the lock so switching channels drains a running poll.
            if self.lan_selected.exists() or self.disabled.exists():
                return
            st = a.s3_state_store.get_state()
            if (
                not st
                or st.init_state != "READY"
                or st.remote_halt_reason
                or st.handover_freeze_state != "none"
                or not st.local_slot_id
                or a.s3_engine_backend.get_bootstrap_state() == "restoring"
                or st.read_only_restore_only
            ):
                return
            with a.db.read() as conn:
                rows = conn.execute(
                    "SELECT priority,MAX(sync_seq) AS seq FROM sync_publish_outbox WHERE destination_key=? GROUP BY priority",
                    (f"s3:{st.vault_id}",),
                ).fetchall()

            def run(push: bool) -> None:
                with self.engine() as engine:
                    if push:
                        engine.sync_once()
                    else:
                        engine.pull_remote_changes()

            a.auto_sync.tick(
                max(
                    (int(r["seq"]) for r in rows if r["priority"] != "background_activity"),
                    default=0,
                ),
                max(
                    (int(r["seq"]) for r in rows if r["priority"] == "background_activity"),
                    default=0,
                ),
                run,
            )

    def authorize(self, body: S3Input) -> None:
        app = self.app
        cfg, _ = self.connection()
        st = app.s3_state_store.get_state()
        peer = next(
            (p for p in app.pairing_service.list_peers() if p.peer_id == body.peer_id), None
        )
        if not peer or not st or not st.vault_id or st.init_state != "READY" or not st.key_ref:
            raise denied()
        recovery_text = body.recovery_key.get_secret_value().strip()
        write_requested = body.decryption and (body.write or bool(recovery_text))
        unlock = self.hello.unlock()
        offer = S3Offer(
            grant_id=secrets.token_hex(24),
            peer_id=peer.peer_id,
            host_id=app.instance_id,
            mobile_id=peer.peer_instance_id,
            vault_id=st.vault_id,
            config_revision=st.config_revision,
            endpoint=cfg.endpoint,
            bucket=cfg.bucket,
            prefix=cfg.prefix,
            region=cfg.region,
            credentials=body.credentials,
            decryption=body.decryption,
            write=write_requested,
        )
        password = body.passphrase.get_secret_value() or None if write_requested else None
        recovery = (
            self.bind_recovery(
                unlock,
                self.crypto.parse_recovery_key(recovery_text) if recovery_text else None,
                password,
            )
            if write_requested
            else None
        )

        def deliver(public: bytes) -> S3Delivery:
            with self.lock:
                current, keys = self.connection()
                state = app.s3_state_store.get_state()
                if (
                    current != cfg
                    or not state
                    or not state.key_ref
                    or state.vault_id != offer.vault_id
                    or not any(
                        p.peer_id == offer.peer_id and p.peer_instance_id == offer.mobile_id
                        for p in app.pairing_service.list_peers()
                    )
                ):
                    raise denied()
                result = S3Delivery(grant_id=offer.grant_id)
                if offer.credentials:
                    result.access_key_id = keys.access_key_id
                    result.secret_access_key = keys.secret_access_key
                if offer.decryption:
                    material = app.s3_key_store.load(state.key_ref)
                    if not material or material.vault_id != offer.vault_id:
                        raise denied()
                    result.admin_public_key = base64.b64encode(material.admin_pubkey_32b).decode()
                    result.rdk = base64.b64encode(material.rdk_32b).decode()
                    if offer.write:
                        if recovery is None:
                            raise denied()
                        with self.engine() as eng:
                            slot, _, _, _ = eng.register_device_slot(
                                new_instance_id=InstanceId(offer.mobile_id),
                                proven_public_key=public,
                                rk_16b=recovery,
                                passphrase=password,
                            )
                        result.slot_id = slot
                return result

        app.s3_transfers.authorize(offer, deliver)

    def backup(self) -> PreMergeSafetyBackupReceipt:
        r = self.app.safety_backup.create()
        (self.app.safety_backup.root / r.backup_id / "receipt.json").write_text(
            json.dumps(asdict(r)), encoding="utf-8"
        )
        return r

    def execute(self, action: str, body: S3Input) -> S3Result:
        with self.lock:
            return self._execute(action, body)

    def _execute(self, action: str, b: S3Input) -> S3Result:
        a = self.app
        if action == "status":
            return self.status()
        if action == "recovery-key":
            _, formatted = self.crypto.generate_recovery_key()
            return self.status().model_copy(update={"recovery_key": formatted})
        if action == "prepare-change":
            st = a.s3_state_store.get_state()
            if not st:
                raise ValidationError("Missing configuration", code="S3_NOT_CONFIGURED")
            recovery = self.crypto.generate_recovery_key()[1] if b.write else None
            self.change = Change.prepare(a, st, recovery)
            result = self.status()
            result.change_id = self.change.token
            result.cutoff = self.change.seq
            if st.vault_id:
                cursors = {
                    c.instance_id: c for c in a.s3_state_store.list_device_cursors(st.vault_id)
                }
                paired = {
                    p.peer_instance_id: p.display_name for p in a.pairing_service.list_peers()
                }
                for instance in result.authorized_devices:
                    cursor = cursors.get(InstanceId(instance))
                    result.devices.append(
                        DeviceProgress(
                            name=paired.get(InstanceId(instance))
                            or (cursor.device_name_cached if cursor else None)
                            or instance,
                            checked_at=str(cursor.updated_at) if cursor else None,
                            pending=not cursor
                            or cursor.applied_through_seq < cursor.observed_through_seq,
                        )
                    )
            result.recovery_key = recovery
            return result
        if action in ("disconnect", "rebuild"):
            if not b.confirmed or not self.change:
                raise ValidationError("Confirmation required", code="S3_CHANGE_EXPIRED")
            self.change.apply(self, b, action == "rebuild")
        elif action in ("reveal", "rotate"):
            if action == "rotate" and not b.confirmed:
                raise ValidationError("Confirmation required", code="S3_CHANGE_STALE")
            supplied = b.recovery_key.get_secret_value().strip()
            with a.sync_coordinator.s3_lease("storage-key"):
                recovery = self.bind_recovery(
                    self.hello.unlock(),
                    self.crypto.parse_recovery_key(supplied) if supplied else None,
                    b.passphrase.get_secret_value() or None,
                    rotate=action == "rotate",
                )
            return self.status().model_copy(
                update={"recovery_key": self.crypto.format_recovery_key(recovery)}
            )
        elif action == "revoke-transfer":
            a.s3_transfers.forget(b.peer_id)
        elif action == "lan-config-transfer":
            self.authorize(b)
        elif action == "channel":
            if b.prefer_lan is None or not self.status().enabled:
                raise ValidationError("Select a channel after setup", code="S3_NOT_CONFIGURED")
            if b.prefer_lan:
                self.lan_selected.touch()
            else:
                self.lan_selected.unlink(missing_ok=True)
        elif action == "auto":
            if b.auto:
                self.disabled.unlink(missing_ok=True)
                a.auto_sync.reset()
            else:
                self.disabled.touch()
        elif action == "config":
            st = a.s3_state_store.get_state()
            cfg = S3Config(
                b.endpoint,
                b.region,
                b.bucket,
                b.prefix,
                config_revision=st.config_revision + 1 if st else 1,
            )
            creds = S3Credentials(b.access_key.get_secret_value(), b.secret_key.get_secret_value())
            encrypted = self.encode(cfg, creds)
            tmp = self.path.with_suffix(".tmp")
            tmp.write_bytes(encrypted)
            a.s3_state_store.configure_bucket(cfg)
            tmp.replace(self.path)
            a.auto_sync.reset()
        elif action == "pre-merge-backup":
            receipt = self.backup()
            return self.status().model_copy(update={"backup_id": receipt.backup_id})
        elif action == "restore-backup":
            if not b.backup_id:
                raise ValidationError("Backup ID required")
            root = a.safety_backup.root
            receipt = PreMergeSafetyBackupReceipt(
                **json.loads((root / b.backup_id / "receipt.json").read_bytes())
            )
            if receipt.backup_dir_rel_path != b.backup_id:
                raise ValidationError("Invalid receipt")
            a.safety_backup.restore(receipt, root / ("restored-" + b.backup_id))
        elif action == "sync":
            if self.lan_selected.exists():
                raise ValidationError("LAN selected", code="S3_LAN_SELECTED")
            # Manual attempts may bypass backoff, but only success clears it.
            with self.engine() as engine:
                report = engine.sync_once()
                a.auto_sync.succeeded(pushed=report.publish is not None)
        else:
            a.auto_sync.reset()
            password = b.passphrase.get_secret_value() or None

            management_access: VerifiedRecovery | None = None

            def rk() -> bytes:
                supplied = b.recovery_key.get_secret_value().strip()
                if management_access is not None and action in (
                    "retire-mobile",
                    "cancel-retirement",
                ):
                    return self.bind_recovery(
                        management_access,
                        self.crypto.parse_recovery_key(supplied) if supplied else None,
                        password,
                    )
                return self.crypto.parse_recovery_key(supplied)

            if action in (
                "prepare-retirement",
                "cancel-retirement",
                "retire-mobile",
                "handover",
                "resume-handover",
                "emergency-handover",
                "complete-retirement",
            ):
                management_access = self.hello.unlock()
            with self.engine() as engine:
                if action == "probe":
                    engine.probe_and_record_capabilities(self.connection()[0])
                elif action == "init":
                    supplied = rk() if b.recovery_key.get_secret_value() else None
                    unlock = self.hello.unlock()
                    _, secret = engine.init_vault(passphrase=password, rk_16b=supplied)
                    if supplied or secret:
                        self.bind_recovery(
                            unlock,
                            supplied or self.crypto.parse_recovery_key(secret or ""),
                            password,
                        )
                    a.sync_coordinator.set_s3_enabled(True)
                    return self.status().model_copy(
                        update={"recovery_key": None if supplied else secret}
                    )
                elif action == "join":
                    empty = a.sync_store.current_sync_seq() == 0
                    engine.join_existing_vault(
                        local_role="windows_primary",
                        rk_16b=rk(),
                        passphrase=password,
                        restore_mode=empty,
                        read_only_restore_only=True,
                        pre_merge_receipt=None if empty else self.backup(),
                    )
                elif action == "backup-verify":
                    engine.verify_backup_completeness()
                elif action == "snapshot":
                    engine.publish_snapshot()
                elif action == "restore":
                    engine.restore_from_snapshot()
                elif action == "prepare-retirement":
                    ticket = engine.prepare_primary_retirement()
                    return self.status().model_copy(
                        update={"ticket": ticket.to_canonical_bytes().decode()}
                    )
                elif action == "cancel-retirement":
                    engine.cancel_retirement_freeze(rk_16b=rk(), passphrase=password)
                elif action == "retire-mobile":
                    engine.retire_mobile_slot(
                        retirement_ticket=DeviceRetirementTicket.from_bytes(b.ticket),
                        rk_16b=rk(),
                        passphrase=password,
                    )
                elif action == "handover":
                    engine.handover_primary_normal(
                        retirement_ticket=DeviceRetirementTicket.from_bytes(b.ticket),
                        rk_16b=rk(),
                        passphrase=password,
                        pre_merge_receipt=self.backup(),
                    )
                    a.sync_coordinator.set_s3_enabled(True)
                elif action == "resume-handover":
                    engine.resume_handover_intent(rk_16b=rk(), passphrase=password)
                    a.sync_coordinator.set_s3_enabled(True)
                elif action == "complete-retirement":
                    if not engine.complete_retirement_freeze_if_retired():
                        raise ValidationError("Retirement not confirmed", code="RETIREMENT_PENDING")
                elif action == "rejoin":
                    engine.rejoin_after_historical_divergence(pre_merge_receipt=self.backup())
                elif action == "emergency-handover":
                    engine.handover_primary_emergency_revoke(
                        rk_16b=rk(), passphrase=password, pre_merge_receipt=self.backup()
                    )
                    a.sync_coordinator.set_s3_enabled(True)
                else:
                    raise ValidationError("Unknown S3 operation")
        return self.status()
