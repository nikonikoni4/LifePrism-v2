"""Local composition of the S3 engine, DPAPI connection and authorized LAN delivery."""

from __future__ import annotations

import base64
import json
import secrets
import threading
from collections.abc import Generator
from contextlib import contextmanager
from dataclasses import asdict

from pydantic import BaseModel, ConfigDict, Field, SecretStr

from lifeprism.adapters.sync.s3_client import BotocoreS3Client
from lifeprism.adapters.sync.s3_crypto import CryptographySyncCryptoAdapter
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.sync.application.object_engine import ObjectSyncEngine
from lifeprism.contexts.sync.domain.s3_models import DeviceRetirementTicket, S3Config, S3Credentials
from lifeprism.contexts.sync.domain.s3_wal import (
    PreMergeSafetyBackupReceipt,
    compute_bucket_fingerprint,
)
from lifeprism.contexts.sync.infra.s3_keystore import protect_connection, unprotect_connection
from lifeprism.infra.s3_transfer import S3Delivery, S3Offer, denied
from lifeprism.shared import InstanceId, ValidationError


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
    auto: bool = True
    backup_id: str = Field(default="", pattern="^([a-f0-9]{32})?$")


class S3Result(BaseModel):
    state: str
    backup: str
    restore: str
    freeze: str
    paused: bool
    auto: bool
    enabled: bool
    writable: bool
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
        self.path = app.settings.paths.data_dir / ".s3-connection.dpapi"
        self.disabled = self.path.with_name(".s3-auto-disabled")
        self.lock = threading.RLock()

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
    def engine(self) -> Generator[ObjectSyncEngine]:
        cfg, creds = self.connection()
        client = BotocoreS3Client(cfg, creds)
        try:
            yield self.app.build_object_sync_engine(client, crypto=self.crypto)
        finally:
            client.close()

    def pending_count(self, vault_id: str) -> int:
        with self.app.db.read() as conn:
            return self.app.s3_state_store.count_pending_outbox_in_tx(conn, f"s3:{vault_id}")

    def status(self) -> S3Result:
        app = self.app
        st = app.s3_state_store.get_state()
        restore = app.s3_state_store.get_restore_state()
        v = (
            app.s3_state_store.get_latest_backup_verification(st.vault_id)
            if st and st.vault_id
            else None
        )
        return S3Result(
            state=st.init_state if st else "UNCONFIGURED",
            backup=st.backup_status if st else "unknown",
            restore=restore.phase if restore else "none",
            freeze=st.handover_freeze_state if st else "none",
            paused=app.auto_sync.paused,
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
        )
        recovery = (
            self.crypto.parse_recovery_key(body.recovery_key.get_secret_value())
            if body.decryption
            else None
        )
        password = body.passphrase.get_secret_value() or None if body.decryption else None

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
                if recovery is not None:
                    material = app.s3_key_store.load(state.key_ref)
                    if not material or material.vault_id != offer.vault_id:
                        raise denied()
                    with self.engine() as eng:
                        slot, _, _, _ = eng.register_device_slot(
                            new_instance_id=InstanceId(offer.mobile_id),
                            proven_public_key=public,
                            rk_16b=recovery,
                            passphrase=password,
                        )
                    result.slot_id = slot
                    result.admin_public_key = base64.b64encode(material.admin_pubkey_32b).decode()
                    result.rdk = base64.b64encode(material.rdk_32b).decode()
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
        if action == "revoke-transfer":
            a.s3_transfers.forget(b.peer_id)
        elif action == "lan-config-transfer":
            self.authorize(b)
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
            encrypted = protect_connection(
                json.dumps(dict(config=asdict(cfg), credentials=asdict(creds))).encode()
            )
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
            # Manual attempts may bypass backoff, but only success clears it.
            with self.engine() as engine:
                report = engine.sync_once()
                a.auto_sync.succeeded(pushed=report.publish is not None)
        else:
            a.auto_sync.reset()
            password = b.passphrase.get_secret_value() or None

            def rk() -> bytes:
                return self.crypto.parse_recovery_key(b.recovery_key.get_secret_value())

            with self.engine() as engine:
                if action == "probe":
                    engine.probe_and_record_capabilities(self.connection()[0])
                elif action == "init":
                    supplied = rk() if b.recovery_key.get_secret_value() else None
                    _, secret = engine.init_vault(passphrase=password, rk_16b=supplied)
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
