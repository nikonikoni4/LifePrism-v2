"""Stage the new destination in a verified clone. Never swap a live business database."""

from __future__ import annotations

import secrets
import sqlite3
import tempfile
import time
from contextlib import ExitStack
from dataclasses import dataclass, field, replace
from pathlib import Path
from typing import TYPE_CHECKING

from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.activity.infra.classification import is_automatic_classification_change
from lifeprism.contexts.sync.domain.s3_models import S3Config, S3Credentials
from lifeprism.contexts.sync.domain.s3_wal import S3SyncStateRecord
from lifeprism.contexts.sync.infra.s3_state_store import InMemoryS3KeyStore
from lifeprism.infra.config import AppPaths, Settings
from lifeprism.s3_cleanup import checked_inventory, remove_checked
from lifeprism.shared import InstanceId, ValidationError, sha256_text

if TYPE_CHECKING:
    from lifeprism.contexts.sync.infra.s3_recovery import VerifiedRecovery
    from lifeprism.s3_service import S3Input, S3Service

# Map verification outcomes to actionable, non-sensitive errors. Never return raw
# provider responses, object names, or the contents of the verification report.
_VERIFICATION_ERRORS = {
    "REMOTE_STATE_CHANGED_DURING_VERIFY": "S3_CHANGE_REMOTE_CHANGED",
    "UNCONSUMED_REMOTE_COMMITS": "S3_CHANGE_REMOTE_CHANGED",
    "VAULT_HEADER_MISSING": "S3_VAULT_MISSING",
    "VAULT_HEADER_MISMATCH": "S3_VAULT_MISMATCH",
    "VAULT_HEADER_CORRUPT": "S3_VAULT_MISMATCH",
    "HISTORY_CHAIN_INCOMPLETE": "S3_CHANGE_HISTORY",
    "MISSING_ROSTER_ARCHIVE": "S3_CHANGE_HISTORY",
    "MISSING_OR_CORRUPT_HISTORY_SEGMENT": "S3_CHANGE_HISTORY",
    "MISSING_OR_CORRUPT_SNAPSHOT": "S3_CHANGE_HISTORY",
    "BLOBS_INCOMPLETE_OR_CORRUPT": "S3_CHANGE_BLOBS",
    "REQUIRED_BLOBS_CHANGED_DURING_VERIFY": "S3_CHANGE_COPY_CHANGED",
    "LOCAL_WRITE_DURING_VERIFY": "S3_CHANGE_COPY_CHANGED",
    "SIDE_EFFECTS_PENDING": "S3_CHANGE_SESSIONS",
    "ACTIVE_CHAT_SESSION_RUNNING": "S3_CHANGE_SESSIONS",
    "OUTBOX_PENDING": "S3_CHANGE_UPLOAD_PENDING",
    "UNPUBLISHED_LOCAL_SEQ": "S3_CHANGE_UPLOAD_PENDING",
    "ACTIVE_WAL_PENDING": "S3_CHANGE_UPLOAD_PENDING",
}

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
    app.check_storage_sessions()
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
    token: str = field(repr=False)
    expires: float
    vault: str | None
    revision: int
    seq: int
    recovery_digest: str | None = field(repr=False)

    @classmethod
    def prepare(cls, app: AppContainer, st: S3SyncStateRecord, recovery_key: str | None) -> Change:
        app.reconcile_before_storage_change()
        _check(app, st)
        return cls(
            secrets.token_hex(24),
            time.monotonic() + 900,
            st.vault_id,
            st.config_revision,
            app.sync_store.current_sync_seq(),
            sha256_text(recovery_key) if recovery_key else None,
        )

    def apply(self, service: S3Service, b: S3Input, rebuild: bool) -> None:
        app = service.app
        if self.token != b.change_id or time.monotonic() > self.expires:
            raise ValidationError("Confirmation expired", code="S3_CHANGE_EXPIRED")
        # Bind the confirmation to exactly the operation and LP2 the user reviewed.
        # Keep only a digest of the randomly generated key for this short-lived plan.
        if rebuild != (self.recovery_digest is not None) or (
            self.recovery_digest is not None
            and not secrets.compare_digest(
                self.recovery_digest, sha256_text(b.recovery_key.get_secret_value())
            )
        ):
            raise ValidationError("Confirmation mismatch", code="S3_CHANGE_STALE")
        if b.delete_previous and (
            b.delete_confirmation != self.token or (rebuild and not b.endpoint)
        ):
            raise ValidationError(
                "Deletion requires separate confirmation", code="S3_DELETE_UNSAFE"
            )
        with app.sync_coordinator.s3_lease("storage-change"), ExitStack() as stack:
            old = app.s3_state_store.get_state()
            if not old or old.vault_id != self.vault or old.config_revision != self.revision:
                raise ValidationError("Storage binding changed", code="S3_BINDING_CHANGED")
            _check(app, old)
            access = service.hello.unlock()
            app.reconcile_before_storage_change()
            _check(app, old)
            before = service.path
            try:
                receipt = service.backup()
            except Exception:
                raise ValidationError("Safety copy failed", code="S3_BACKUP_FAILED") from None
            # The preview is informational. Freeze the actual data boundary only after
            # Hello, using the sequence taken from the verified SQLite backup itself.
            if receipt.frozen_sync_seq < self.seq:
                raise ValidationError("Local changes", code="S3_CHANGE_EDITED")
            frozen = replace(self, seq=receipt.frozen_sync_seq)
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
                        frozen._migrate(service, staged, b, access, target, creds, old)
            else:
                app.reconcile_before_storage_change()
                with app.db.transaction() as conn:
                    frozen._commit_guard(app, conn, old)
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
        self,
        app: AppContainer,
        conn: sqlite3.Connection,
        old: S3SyncStateRecord,
        new_vault: str | None = None,
    ) -> bool:
        """Validate the live tail and enqueue automatic samples in the same switch transaction."""
        app.check_storage_sessions()
        live = app.s3_state_store.get_state_in_tx(conn)
        # Committing a local sample advances updated_at and invalidates a complete
        # backup. All other fields, including role, checkpoint and halt, must match.
        if (
            not live
            or replace(live, updated_at=old.updated_at, backup_status=old.backup_status) != old
            or (
                live.backup_status != old.backup_status
                and (old.backup_status, live.backup_status)
                != ("backup_complete", "metadata_published")
            )
        ):
            raise ValidationError("Storage binding changed", code="S3_BINDING_CHANGED")
        upper = app.s3_state_store.current_sync_seq_in_tx(conn)
        if upper == self.seq:
            return False
        # The old outbox can be empty for a halted vault. Read through the normal
        # publish adapters, so repeated updates to a window use its latest version.
        found = False
        peer = InstanceId("s3#" + (new_vault or old.vault_id or "disconnect"))
        for adapter in app.sync_store.registered_adapters:
            for item in adapter.iter_changes_for_publish(
                conn,
                since_seq=self.seq,
                upper_seq=upper,
                target_peer_id=peer,
                publish_role=old.local_role,
            ):
                row = item.row
                if not (
                    (adapter.outbox_priority == "background_activity" and not row.is_deleted)
                    or is_automatic_classification_change(conn, row, self.seq)
                ):
                    raise ValidationError("Local changes", code="S3_CHANGE_EDITED")
                found = True
                if new_vault:
                    app.sync_outbox.record_pending_in_tx(
                        conn,
                        destination_key="s3:" + new_vault,
                        table_name=row.table,
                        pk=row.pk,
                        sync_seq=row.sync_seq,
                        priority=adapter.outbox_priority,
                    )
        if not found:
            raise ValidationError("Local changes", code="S3_CHANGE_EDITED")
        return True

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
        # A missing/changed mirror must never publish a deletion from a temporary copy.
        staged.reconcile_before_storage_change()
        if staged.sync_store.current_sync_seq() != self.seq:
            raise ValidationError("Staged copy changed", code="S3_CHANGE_COPY_CHANGED")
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
                raise ValidationError("Missing vault", code="S3_CHANGE_INCOMPLETE")
            remaining = candidate.pending_count(st.vault_id)
            while True:
                engine.sync_once()
                pending = candidate.pending_count(st.vault_id)
                if not pending:
                    break
                if pending >= remaining:
                    raise ValidationError("Pending uploads", code="S3_CHANGE_UPLOAD_PENDING")
                remaining = pending
            # A metadata-only publish is not evidence of a complete backup.
            # Certify a real snapshot for an empty vault, without inventing a data row.
            baseline = engine.publish_snapshot().snapshot_ref if self.seq == 0 else None
            proof = engine.verify_backup_completeness(snapshot_checkpoint=baseline)
            if staged.sync_store.current_sync_seq() != self.seq:
                raise ValidationError("Staged copy changed", code="S3_CHANGE_COPY_CHANGED")
            if proof.backup_status != "backup_complete" or not proof.verification.is_complete:
                reason = proof.verification.invalidation_reason or ""
                raise ValidationError(
                    "Incomplete backup",
                    code=_VERIFICATION_ERRORS.get(reason, "S3_CHANGE_INCOMPLETE"),
                )
        if st.key_ref == old.key_ref or st.vault_id == old.vault_id:
            raise ValidationError("Refusing to replace active keys", code="S3_VAULT_MISMATCH")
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
            raise ValidationError("Missing vault", code="S3_CHANGE_INCOMPLETE")
        material = staged.s3_key_store.load(st.key_ref)
        if not material or material.vault_id != st.vault_id:
            raise ValidationError("Missing keys", code="KEY_MATERIAL_MISSING")
        candidate.bind_recovery(access, rk, None)
        app.s3_key_store.save(st.key_ref, material)
        if app.s3_key_store.load(st.key_ref) != material:
            raise ValidationError("Missing persisted keys", code="S3_KEY_SAVE_FAILED")
        try:
            connection = candidate.path.read_bytes()
            target.write_bytes(connection)
            if target.read_bytes() != connection:
                raise ValidationError("Missing connection", code="S3_CONNECTION_SAVE_FAILED")
        except OSError:
            raise ValidationError(
                "Cannot save connection", code="S3_CONNECTION_SAVE_FAILED"
            ) from None
        # Capture edits to mirrored files on the live side before the switch
        # transaction, so aborting it cannot roll back the user's edit.
        app.reconcile_before_storage_change()
        with staged.db.read() as source, app.db.transaction() as conn:
            pending = self._commit_guard(app, conn, old, st.vault_id)
            _detach(conn, self.vault)
            _copy(source, conn, st.vault_id)
            if pending:
                app.s3_state_store.invalidate_complete_verifications_in_tx(
                    conn, st.vault_id, "ACTIVITY_AFTER_BACKUP"
                )
            conn.execute(
                "INSERT OR REPLACE INTO local_meta(key,value) VALUES ('s3_connection_id',?)",
                (name,),
            )
