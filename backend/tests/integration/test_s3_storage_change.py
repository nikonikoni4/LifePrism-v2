"""Exercise lost-key rebuild against isolated SQLite, real encryption and simulated S3."""

from __future__ import annotations

import secrets
import sys
from collections.abc import Generator
from contextlib import ExitStack, contextmanager
from dataclasses import replace
from datetime import timedelta
from pathlib import Path
from typing import override
from unittest.mock import patch

import pytest
from hypothesis import settings
from hypothesis import strategies as st
from hypothesis.stateful import (
    RuleBasedStateMachine,
    initialize,
    invariant,
    rule,
    run_state_machine_as_test,
)

from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.activity.application import Segment
from lifeprism.contexts.activity.domain import Window
from lifeprism.contexts.activity.domain.classification import Label
from lifeprism.contexts.sync.domain.s3_models import S3Config, S3GetResult, S3StorageError
from lifeprism.contexts.sync.domain.s3_wal import PreMergeSafetyBackupReceipt
from lifeprism.infra.config import Settings
from lifeprism.s3_service import S3Input, S3Service
from lifeprism.shared import ExpectedVersion, ValidationError, new_uuid7
from tests.integration.test_s3_phase4_snapshots_and_handover import (
    FakeS3ObjectStore,
    _canonical_business_dump,  # pyright: ignore[reportPrivateUsage]
)

pytestmark = pytest.mark.usefixtures("recovery_protection")


class RebuildStore(FakeS3ObjectStore):
    mode = "normal"
    read_segment = False
    checked_manifest = False

    @override
    def get_object(
        self,
        rel_key: str,
        *,
        if_none_match: str | None = None,
        if_match: str | None = None,
        byte_range: tuple[int, int] | None = None,
        max_bytes: int | None = None,
    ) -> S3GetResult | None:
        # Some compatible stores return 200 and the entire object instead of 304.
        if "/segments/" in rel_key:
            self.read_segment = True
            if self.mode == "offline":
                raise S3StorageError("offline", code="S3_TRANSPORT_ERROR")
            if self.mode == "history":
                return None
        checking = self.read_segment and rel_key.endswith("/manifest.lpe") and bool(if_none_match)
        if checking:
            self.checked_manifest = True
        if self.checked_manifest and self.mode == "header" and rel_key == "vault.json":
            return None
        full = self.mode == "full_reads" or (checking and self.mode in ("tamper", "version"))
        result = super().get_object(
            rel_key,
            if_none_match=None if full else if_none_match,
            if_match=if_match,
            byte_range=byte_range,
            max_bytes=max_bytes,
        )
        if self.read_segment and self.mode == "blob" and rel_key.startswith("blobs/"):
            return None
        if result and rel_key.endswith("/meta.lpe"):
            if self.mode == "snapshot_corrupt":
                return replace(result, body=b"invalid")
            if self.mode == "snapshot_missing":
                return None
        if result and checking and self.mode == "tamper":
            return replace(result, body=result.body[:-1] + bytes([result.body[-1] ^ 1]))
        if result and checking and self.mode == "version":
            return replace(result, etag='"different"')
        return result


@contextmanager
def lost_key(root: Path) -> Generator[tuple[S3Service, dict[str, RebuildStore]]]:
    stores: dict[str, RebuildStore] = {}

    def client(cfg: S3Config, *_: object, **__: object) -> RebuildStore:
        return stores.setdefault(cfg.prefix, RebuildStore())

    with (
        ExitStack() as stack,
        patch("lifeprism.s3_service.BotocoreS3Client", side_effect=client),
        patch("lifeprism.contexts.sync.infra.s3_recovery.verify_user"),
        AppContainer.build(Settings.for_testing(root)) as app,
    ):
        if sys.platform != "win32":
            stack.enter_context(patch("lifeprism.s3_service.protect_connection", side_effect=bytes))
            stack.enter_context(
                patch("lifeprism.s3_service.unprotect_connection", side_effect=bytes)
            )
        service = S3Service(app)
        service.execute(
            "config",
            S3Input.model_validate(
                dict(
                    endpoint="https://s3.test",
                    region="us-east-1",
                    bucket="test-bucket",
                    prefix="original",
                    access_key="fixture",
                    secret_key=secrets.token_hex(16),
                )
            ),
        )
        service.execute("probe", S3Input())
        service.execute("init", S3Input())
        old = app.s3_state_store.get_state()
        assert old
        assert old.vault_id
        service.hello.forget(old.vault_id)
        assert not service.status().recovery_saved
        yield service, stores


def plan_rebuild(service: S3Service) -> S3Input:
    plan = service.execute("prepare-change", S3Input(write=True))
    assert plan.change_id
    assert plan.recovery_key
    return S3Input.model_validate(
        dict(change_id=plan.change_id, confirmed=True, recovery_key=plan.recovery_key)
    )


@pytest.mark.parametrize("case", ["normal", "document", "full_reads", "empty", "activity"])
def test_rebuild_verified_copy(tmp_path: Path, case: str) -> None:
    with lost_key(tmp_path) as (service, stores):
        app = service.app
        if case == "document":
            app.chat_settings.save(bot_name="桌面", agents_md="测试说明")
        if case != "empty":
            app.diary_service.save_diary(
                "2026-12-30", "first", expected=ExpectedVersion.absent(app.instance_id)
            )
        if case == "activity":
            service.execute("sync", S3Input())
            assert service.execute("backup-verify", S3Input()).backup == "backup_complete"
            service.execute("auto", S3Input(auto=False))
        previous = stores["original"].objects.copy()
        request = plan_rebuild(service)
        frozen = app.db.current_sync_seq()
        restore = app.safety_backup.restore

        def sample(receipt: PreMergeSafetyBackupReceipt, root: Path) -> None:
            restore(receipt, root)
            start = app.db.clock.now_utc()
            app.activity_repository.save(
                Segment(
                    new_uuid7(), Window("Code.exe", "test"), start, start + timedelta(seconds=10)
                )
            )

        with ExitStack() as stack:
            stack.enter_context(patch.object(RebuildStore, "mode", case))
            if case == "activity":
                stack.enter_context(patch.object(app.safety_backup, "restore", side_effect=sample))
            fresh = service.execute("rebuild", request)
        assert fresh.enabled
        assert fresh.location
        assert fresh.location.prefix != "original"
        assert fresh.backup == ("metadata_published" if case == "activity" else "backup_complete")
        assert fresh.pushed == frozen
        assert fresh.pending == int(case == "activity")
        assert (
            service.execute("reveal", S3Input()).recovery_key
            == request.recovery_key.get_secret_value()
        )
        assert stores["original"].objects == previous
        if case == "document":
            assert app.chat_settings.read_agents_md() == "测试说明"
        if case in ("document", "empty", "activity"):
            expected = _canonical_business_dump(app)
            app.close()
            # Restart without a cached Hello session or in-memory operational keys.
            with AppContainer.build(Settings.for_testing(tmp_path)) as restarted:
                reopened = S3Service(restarted)
                assert (
                    reopened.execute("reveal", S3Input()).recovery_key
                    == request.recovery_key.get_secret_value()
                )
                if case == "activity":
                    assert not reopened.status().auto
                    with patch.object(restarted.auto_sync, "clock", return_value=1e10):
                        reopened.poll()
                    assert reopened.status().pending == 1
                assert reopened.execute("sync", S3Input()).pending == 0
                assert reopened.status().auto == fresh.auto
                config, _ = reopened.connection()
                # An empty independent client must recover the same business rows.
                with AppContainer.build(
                    Settings.for_testing(tmp_path / "reader", device_prefix="ios"),
                    local_sync_role="mobile_client",
                ) as reader:
                    remote = reader.build_object_sync_engine(
                        stores[config.prefix], crypto=reopened.crypto
                    )
                    remote.configure_bucket(config, local_role="mobile_client")
                    remote.probe_and_record_capabilities(config)
                    remote.join_existing_vault(
                        local_role="mobile_client",
                        read_only_restore_only=True,
                        restore_mode=True,
                        rk_16b=reopened.crypto.parse_recovery_key(
                            request.recovery_key.get_secret_value()
                        ),
                    )
                    assert remote.restore_from_snapshot().restore_completed
                    assert _canonical_business_dump(reader) == expected
                    if case == "document":
                        assert reader.chat_settings.read_agents_md() == "测试说明"


@pytest.mark.parametrize(
    ("fault", "expected"),
    [
        ("tamper", "S3_CHANGE_REMOTE_CHANGED"),
        ("version", "S3_CHANGE_REMOTE_CHANGED"),
        ("history", "S3_CHANGE_HISTORY"),
        ("snapshot_corrupt", "S3_CHANGE_HISTORY"),
        ("snapshot_missing", "S3_CHANGE_HISTORY"),
        ("blob", "S3_CHANGE_BLOBS"),
        ("header", "S3_VAULT_MISSING"),
        ("keys", "S3_KEY_SAVE_FAILED"),
    ],
)
def test_failed_rebuild_keeps_original_and_retries(
    tmp_path: Path, fault: str, expected: str
) -> None:
    with lost_key(tmp_path) as (service, stores):
        app = service.app
        if not fault.startswith("snapshot"):
            app.diary_service.save_diary(
                "2026-12-30", "original", expected=ExpectedVersion.absent(app.instance_id)
            )
        if fault == "blob":
            app.media_service.attach_bytes(
                owner_type="diary",
                owner_id="2026-12-30",
                media_kind="image",
                ext="png",
                mime_type="image/png",
                data=b"test-media",
            )
        request = plan_rebuild(service)
        old = app.s3_state_store.get_state()
        assert old
        assert old.key_ref
        assert old.vault_id
        previous = stores["original"].objects.copy()
        binding = service.path.read_bytes()
        with ExitStack() as stack:
            stack.enter_context(patch.object(RebuildStore, "mode", fault))
            if fault == "keys":
                stack.enter_context(patch.object(app.s3_key_store, "save"))
            with pytest.raises(ValidationError) as rejected:
                service.execute("rebuild", request)
            assert rejected.value.code == expected
        assert app.s3_state_store.get_state() == old
        assert service.path.read_bytes() == binding
        assert app.s3_key_store.load(old.key_ref) is not None
        assert not list(service.hello.root.glob("*.sealed"))
        assert not list(app.settings.paths.data_dir.glob(".s3-stage-*"))
        assert stores["original"].objects == previous
        assert not stores["original"].delete_calls
        attempted = set(stores)
        result = service.execute("rebuild", request)
        assert result.location
        assert result.location.prefix not in attempted
        assert result.backup == "backup_complete"
        assert (
            service.execute("reveal", S3Input()).recovery_key
            == request.recovery_key.get_secret_value()
        )


@pytest.mark.parametrize(
    ("event", "code"),
    [
        ("running_chat", "S3_CHANGE_SESSIONS"),
        ("edit_document", "S3_CHANGE_EDITED"),
        ("delete_window", "S3_CHANGE_EDITED"),
        ("manual_label", "S3_CHANGE_EDITED"),
        ("changed_binding", "S3_BINDING_CHANGED"),
    ],
)
def test_live_conflict_aborts_before_switch(tmp_path: Path, event: str, code: str) -> None:
    with lost_key(tmp_path) as (service, stores):
        app = service.app
        now = app.db.clock.now_utc()
        key = new_uuid7()
        app.activity_repository.save(
            Segment(key, Window("Test", "sample"), now, now + timedelta(seconds=15))
        )
        original = app.s3_state_store.get_state()
        assert original
        assert original.vault_id
        request = plan_rebuild(service)
        restore = app.safety_backup.restore

        def change_live(receipt: PreMergeSafetyBackupReceipt, root: Path) -> None:
            restore(receipt, root)
            if event == "running_chat":
                app.chat.begin("default", "test", "sample", None, None)
            elif event == "edit_document":
                app.settings.paths.agents_md_path.write_text("new edit", encoding="utf-8")
            elif event == "delete_window":
                app.activity_repository.delete([key])
            elif event == "manual_label":
                app.classification.repo.correct(key, Label("cat-work", None))
            else:
                app.s3_state_store.set_remote_halt("REMOTE_ROLLBACK_OR_CLONE_DETECTED")

        with (
            patch.object(app.safety_backup, "restore", side_effect=change_live),
            pytest.raises(ValidationError) as rejected,
        ):
            service.execute("rebuild", request)
        assert rejected.value.code == code
        current = app.s3_state_store.get_state()
        assert current
        assert current.vault_id == original.vault_id
        assert not stores["original"].delete_calls
        if event == "edit_document":
            assert app.chat_settings.read_agents_md() == "new edit"
            assert any(
                row.table_name == "agent_documents"
                for row in app.sync_outbox.list_pending("s3:" + original.vault_id)
            )


def test_rebuild_state_machine(tmp_path: Path) -> None:
    """A confirmation may switch only its intended operation, at most once."""

    class RebuildMachine(RuleBasedStateMachine):
        def __init__(self) -> None:
            super().__init__()
            self.stack = ExitStack()
            self.service, self.stores = self.stack.enter_context(
                lost_key(tmp_path / secrets.token_hex(4))
            )
            self.active = "original"
            self.original = self.stores[self.active].objects.copy()
            self.issued = plan_rebuild(self.service)
            self.consumed = False
            self.windows: set[str] = set()

        @initialize()
        def different_intent(self) -> None:
            # Pair a current confirmation with an earlier preview's perfectly valid key.
            earlier = self.issued
            self.prepare()
            mixed = self.issued.model_copy(update={"recovery_key": earlier.recovery_key})
            for action, cmd in (("rebuild", mixed), ("disconnect", self.issued)):
                with (
                    patch("lifeprism.contexts.sync.infra.s3_recovery.verify_user") as hello,
                    pytest.raises(ValidationError) as blocked,
                ):
                    self.service.execute(action, cmd)
                assert blocked.value.code == "S3_CHANGE_STALE"
                hello.assert_not_called()
            assert list(self.stores) == ["original"]

        @rule()
        def prepare(self) -> None:
            self.issued = plan_rebuild(self.service)
            self.consumed = False

        @rule()
        def record(self) -> None:
            app = self.service.app
            key = new_uuid7()
            now = app.db.clock.now_utc()
            app.activity_repository.save(
                Segment(key, Window("Test", "sample"), now, now + timedelta(seconds=15))
            )
            self.windows.add(key)

        @rule()
        def stale_token(self) -> None:
            stale = self.issued.model_copy(update={"change_id": "f" * 48})
            with pytest.raises(ValidationError) as problem:
                self.service.execute("rebuild", stale)
            assert problem.value.code == "S3_CHANGE_EXPIRED"

        @rule(fault=st.sampled_from(["offline", "normal", "full_reads"]))
        def apply(self, fault: str) -> None:
            if self.consumed:
                with pytest.raises(ValidationError) as problem:
                    self.service.execute("rebuild", self.issued)
                assert problem.value.code == "S3_CHANGE_EXPIRED"
                return
            self.record()
            previous = self.stores[self.active].objects.copy()
            prefixes = set(self.stores)
            with patch.object(RebuildStore, "mode", fault):
                if fault == "offline":
                    with pytest.raises(S3StorageError) as network:
                        self.service.execute("rebuild", self.issued)
                    assert network.value.code == "S3_TRANSPORT_ERROR"
                else:
                    result = self.service.execute("rebuild", self.issued)
                    assert result.location
                    assert result.location.prefix not in prefixes
                    assert result.pending == 0
                    assert result.pushed == self.service.app.db.current_sync_seq()
                    assert result.backup == "backup_complete"
                    assert (
                        self.service.execute("reveal", S3Input()).recovery_key
                        == self.issued.recovery_key.get_secret_value()
                    )
                    self.consumed = True
            assert self.stores[self.active].objects == previous
            if self.consumed:
                self.active = (set(self.stores) - prefixes).pop()

        @invariant()
        def only_verified_destination_is_active(self) -> None:
            status = self.service.status()
            assert status.enabled
            assert status.location
            assert status.location.prefix == self.active
            assert self.stores["original"].objects == self.original
            assert all(not store.delete_calls for store in self.stores.values())
            with self.service.app.db.read() as conn:
                assert {
                    row[0] for row in conn.execute("SELECT id FROM window_activity")
                } == self.windows

        @override
        def teardown(self) -> None:
            self.stack.close()

    run_state_machine_as_test(
        RebuildMachine,
        settings=settings(
            max_examples=12 if settings.get_current_profile_name() == "ci" else 6,
            stateful_step_count=6,
            deadline=None,
        ),
    )
