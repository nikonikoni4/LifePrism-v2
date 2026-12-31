"""Stage the new destination in a verified clone. Never swap a live business database."""

from __future__ import annotations

import secrets
import sqlite3
import tempfile
import time
from contextlib import ExitStack
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.sync.domain.s3_models import S3Config, S3Credentials
from lifeprism.contexts.sync.domain.s3_wal import S3SyncStateRecord
from lifeprism.contexts.sync.infra.s3_state_store import InMemoryS3KeyStore
from lifeprism.infra.config import AppPaths, Settings
from lifeprism.s3_cleanup import checked_inventory, remove_checked
from lifeprism.shared import ValidationError

if TYPE_CHECKING:
    from lifeprism.contexts.sync.infra.s3_recovery import VerifiedRecovery
    from lifeprism.s3_service import S3Input, S3Service

# Only destination-scoped control rows may cross the staging boundary.
_TABLES = (
    "s3_sync_state",
    "s3_roster_checkpoints",
    "s3_device_cursors",
    "s3_outbox_commits",
    "s3_blob_tasks",
    "s3_blob_pins",
    "s3_uploaded_blobs",
    "s3_backup_verifications",
    "s3_restore_state",
    "s3_snapshot_state",
    "s3_snapshot_publish_intents",
    "s3_handover_intents",
)


def _detach(conn: sqlite3.Connection, vault: str | None) -> None:
    if vault:
        conn.execute("DELETE FROM sync_publish_outbox WHERE destination_key=?", ("s3:" + vault,))
    for table in _TABLES:
        if table in ("s3_sync_state", "s3_restore_state"):
            conn.execute(f"DELETE FROM {table}")  # noqa: S608 - fixed _TABLES only
        elif vault:
            conn.execute(f"DELETE FROM {table} WHERE vault_id=?", (vault,))  # noqa: S608 - fixed _TABLES only


def _copy(source: sqlite3.Connection, target: sqlite3.Connection, vault: str) -> None:
    for table in _TABLES:
        rows = (
            source.execute(f"SELECT * FROM {table}")  # noqa: S608 - fixed _TABLES only
            if table == "s3_sync_state"
            else source.execute(f"SELECT * FROM {table} WHERE vault_id=?", (vault,))  # noqa: S608 - fixed _TABLES only
        )
        placeholders = ",".join("?" for _ in rows.description)
        target.executemany(f"INSERT INTO {table} VALUES ({placeholders})", rows)  # noqa: S608 - fixed _TABLES only


def _check(app: AppContainer, st: S3SyncStateRecord) -> None:
    if (
        st.handover_freeze_state != "none"
        or app.s3_engine_backend.get_bootstrap_state() == "restoring"
        or app.s3_engine_backend.count_unresolved_deferred()
        or (
            st.vault_id
            and (
                app.s3_state_store.get_active_snapshot_publish_intent(st.vault_id)
                or app.s3_state_store.get_active_handover_intent(st.vault_id)
            )
        )
    ):
        raise ValidationError("Unresolved changes", code="S3_CHANGE_BUSY")
    if st.vault_id:
        with app.db.read() as conn:
            if (
                app.s3_state_store.count_active_wals_in_tx(conn, st.vault_id)
                or app.s3_state_store.count_pending_blob_tasks_in_tx(
                    conn, st.vault_id, direction="download"
                )
                or conn.execute(
                    "SELECT 1 FROM s3_device_cursors WHERE vault_id=? AND applied_through_seq<observed_through_seq",
                    (st.vault_id,),
                ).fetchone()
            ):
                raise ValidationError("Unfinished sync", code="S3_CHANGE_BUSY")


@dataclass(frozen=True)
class Change:
    token: str
    expires: float
    vault: str | None
    revision: int
    seq: int

    @classmethod
    def prepare(cls, app: AppContainer, st: S3SyncStateRecord) -> Change:
        app.reconcile_before_storage_change()
        _check(app, st)
        return cls(
            secrets.token_hex(24),
            time.monotonic() + 900,
            st.vault_id,
            st.config_revision,
            app.sync_store.current_sync_seq(),
        )

    def apply(self, service: S3Service, b: S3Input, rebuild: bool) -> None:
        app = service.app
        old = app.s3_state_store.get_state()
        if (
            self.token != b.change_id
            or time.monotonic() > self.expires
            or not old
            or old.vault_id != self.vault
            or old.config_revision != self.revision
            or app.sync_store.current_sync_seq() != self.seq
        ):
            raise ValidationError("Stale change", code="S3_CHANGE_STALE")
        if b.delete_previous and (
            b.delete_confirmation != self.token or (rebuild and not b.endpoint)
        ):
            raise ValidationError(
                "Deletion requires separate confirmation", code="S3_DELETE_UNSAFE"
            )
        with app.sync_coordinator.s3_lease("storage-change"), ExitStack() as stack:
            _check(app, old)
            access = service.hello.unlock()
            before = service.path
            try:
                receipt = service.backup()
            except Exception:
                raise ValidationError("Safety copy failed", code="S3_BACKUP_FAILED") from None
            if receipt.frozen_sync_seq != self.seq:
                raise ValidationError("Local data changed", code="S3_CHANGE_STALE")
            old_client = stack.enter_context(service.client()) if b.delete_previous else None
            try:
                inventory = checked_inventory(service, old_client) if old_client else {}
            except Exception:
                raise ValidationError("Unsafe cleanup", code="S3_DELETE_UNSAFE") from None
            if rebuild:
                if (
                    old.init_state != "READY"
                    or not old.local_slot_id
                    or old.local_role != "windows_primary"
                ):
                    raise ValidationError("Primary required", code="S3_CHANGE_PRIMARY")
                if b.endpoint:
                    cfg = S3Config(b.endpoint, b.region, b.bucket, b.prefix)
                    creds = S3Credentials(
                        b.access_key.get_secret_value(), b.secret_key.get_secret_value()
                    )
                else:
                    cfg, creds = service.connection()
                # A random child prevents a retry from overwriting even an abandoned partial upload.
                prefix = "/".join(filter(None, (cfg.prefix, "lp-" + secrets.token_hex(12))))
                if (
                    any(part in (".", "..") for part in prefix.split("/"))
                    or len(prefix.encode()) > 768
                ):
                    raise ValidationError("Unsafe destination", code="INVALID_S3_CONFIG")
                target = S3Config(cfg.endpoint, cfg.region, cfg.bucket, prefix)
                with tempfile.TemporaryDirectory(
                    dir=app.settings.paths.data_dir, prefix=".s3-stage-", ignore_cleanup_errors=True
                ) as folder:
                    root = Path(folder) / "data"
                    try:
                        app.safety_backup.restore(receipt, root)
                    except Exception:
                        raise ValidationError("Invalid copy", code="S3_BACKUP_FAILED") from None
                    with AppContainer.build(
                        Settings(
                            paths=AppPaths(data_dir=root),
                            device_prefix=app.settings.device_prefix,
                            allow_real_user_data=app.settings.allow_real_user_data,
                        ),
                        clock=app.db.clock,
                        enable_diary_mirror=False,
                        reconcile_before_sync=False,
                    ) as staged:
                        self._migrate(service, staged, b, access, target, creds, old)
            else:
                with app.db.transaction() as conn:
                    self._commit_guard(app, conn, old)
                    _detach(conn, self.vault)
                    conn.execute("DELETE FROM local_meta WHERE key='s3_connection_id'")
            service.change = None
            app.sync_coordinator.set_s3_enabled(rebuild)
            app.auto_sync.reset()
            for offer, _ in app.s3_transfers.pending_offers():
                app.s3_transfers.forget(offer.peer_id)
            try:
                before.unlink(missing_ok=True)
                service.lan_selected.unlink(missing_ok=True)
                if old.key_ref:
                    app.s3_key_store.delete(old.key_ref)
                if self.vault:
                    service.hello.forget(self.vault)
                if old_client:
                    remove_checked(old_client, inventory)
            except Exception:
                raise ValidationError(
                    "Changed, cleanup incomplete", code="S3_CHANGE_CLEANUP"
                ) from None

    def _commit_guard(
        self, app: AppContainer, conn: sqlite3.Connection, old: S3SyncStateRecord
    ) -> None:
        if (
            app.s3_state_store.current_sync_seq_in_tx(conn) != self.seq
            or app.s3_state_store.get_state_in_tx(conn) != old
        ):
            raise ValidationError("Local changes", code="S3_CHANGE_STALE")

    def _migrate(
        self,
        service: S3Service,
        staged: AppContainer,
        b: S3Input,
        access: VerifiedRecovery,
        cfg: S3Config,
        creds: S3Credentials,
        old: S3SyncStateRecord,
    ) -> None:
        from lifeprism.s3_service import S3Service

        app = service.app
        with staged.db.transaction() as conn:
            _detach(conn, self.vault)
        staged.s3_key_store = InMemoryS3KeyStore()
        candidate = S3Service(staged)
        staged.s3_state_store.configure_bucket(cfg)
        candidate.path.write_bytes(service.encode(cfg, creds))
        with candidate.engine() as engine:
            report, _ = engine.probe_and_record_capabilities(cfg)
            if not report.writable:
                raise ValidationError("Cannot write", code="S3_READ_ONLY_BUCKET")
        rk = service.crypto.parse_recovery_key(b.recovery_key.get_secret_value())
        with candidate.engine() as engine:
            st, _ = engine.init_vault(rk_16b=rk)
            if not st.vault_id or not st.key_ref:
                raise ValidationError("Missing vault", code="S3_VERIFY_FAILED")
            remaining = candidate.pending_count(st.vault_id)
            while True:
                engine.sync_once()
                pending = candidate.pending_count(st.vault_id)
                if not pending:
                    break
                if pending >= remaining:
                    raise ValidationError("Pending uploads", code="S3_VERIFY_FAILED")
                remaining = pending
            proof = engine.verify_backup_completeness()
            if (
                proof.backup_status != "backup_complete"
                or staged.sync_store.current_sync_seq() != self.seq
            ):
                raise ValidationError("Incomplete", code="S3_VERIFY_FAILED")
        if st.key_ref == old.key_ref or st.vault_id == old.vault_id:
            raise ValidationError("Refusing to replace active keys", code="S3_VERIFY_FAILED")
        name = secrets.token_hex(16)
        target = service.connection_path(name)
        try:
            self._install(service, staged, candidate, access, rk, old, st, name, target)
        except Exception:
            current = app.s3_state_store.get_state()
            if not current or current.vault_id != st.vault_id:
                target.unlink(missing_ok=True)
                service.hello.forget(st.vault_id)
                app.s3_key_store.delete(st.key_ref)
            raise

    def _install(
        self,
        service: S3Service,
        staged: AppContainer,
        candidate: S3Service,
        access: VerifiedRecovery,
        rk: bytes,
        old: S3SyncStateRecord,
        st: S3SyncStateRecord,
        name: str,
        target: Path,
    ) -> None:
        app = service.app
        if not st.key_ref or not st.vault_id:
            raise ValidationError("Missing vault", code="S3_VERIFY_FAILED")
        material = staged.s3_key_store.load(st.key_ref)
        if not material or material.vault_id != st.vault_id:
            raise ValidationError("Missing keys", code="S3_VERIFY_FAILED")
        candidate.bind_recovery(access, rk, None)
        app.s3_key_store.save(st.key_ref, material)
        if app.s3_key_store.load(st.key_ref) != material:
            raise ValidationError("Missing persisted keys", code="S3_VERIFY_FAILED")
        target.write_bytes(candidate.path.read_bytes())
        if target.read_bytes() != candidate.path.read_bytes():
            raise ValidationError("Missing connection", code="S3_VERIFY_FAILED")
        with staged.db.read() as source, app.db.transaction() as conn:
            self._commit_guard(app, conn, old)
            _detach(conn, self.vault)
            _copy(source, conn, st.vault_id)
            conn.execute(
                "INSERT OR REPLACE INTO local_meta(key,value) VALUES ('s3_connection_id',?)",
                (name,),
            )
