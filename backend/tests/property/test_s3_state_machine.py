"""Two-device S3 safety and automatic scheduling under adversarial event orders."""

from __future__ import annotations

import sqlite3
from collections.abc import Callable, Iterator
from contextlib import closing, nullcontext
from datetime import timedelta
from typing import NamedTuple, override
from unittest.mock import Mock, patch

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

from lifeprism.adapters.sync.s3_crypto import CryptographySyncCryptoAdapter
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.activity.application import Segment
from lifeprism.contexts.activity.domain import Window
from lifeprism.contexts.sync.application import ObjectSyncEngine
from lifeprism.contexts.sync.application.auto_scheduler import AutoSyncScheduler
from lifeprism.contexts.sync.domain.s3_models import (
    S3AmbiguousWriteError,
    S3ConditionalConflictError,
    S3PreconditionFailedError,
    S3PutResult,
    S3StorageError,
    S3TrustError,
)
from lifeprism.contexts.sync.domain.s3_wal import (
    S3PublishReport,
    S3PullReport,
    S3SyncReport,
    S3SyncStateRecord,
    device_manifest_rel_key,
)
from lifeprism.s3_service import S3Input, S3Service
from lifeprism.shared import ConflictError, new_uuid7
from tests.integration.test_s3_object_sync_engine import (
    _TEST_PASSPHRASE,  # pyright: ignore[reportPrivateUsage]
    FakeS3ObjectStore,
    _MutableClock,  # pyright: ignore[reportPrivateUsage]
    _save_diary,  # pyright: ignore[reportPrivateUsage]
    _setup_win_and_ios_vault,  # pyright: ignore[reportPrivateUsage]
)


def _state(app: AppContainer) -> S3SyncStateRecord:
    state = app.s3_state_store.get_state()
    assert state is not None
    return state


_DEVICE = st.sampled_from([0, 1])
_FAULT = st.sampled_from(["412", "409", "ambiguous", "read", "write"])


class _Vault(NamedTuple):
    apps: tuple[AppContainer, AppContainer]
    engines: tuple[ObjectSyncEngine, ObjectSyncEngine]
    store: FakeS3ObjectStore
    rk: bytes
    slots: tuple[str, str]


@pytest.fixture(scope="module")
def fresh_vault(tmp_path_factory: pytest.TempPathFactory) -> Iterator[Callable[[], _Vault]]:
    # Migrate, derive keys and enroll once. Restore both pristine SQLite databases
    # before each use (including shrinks), with a fresh bucket and engines.
    root = tmp_path_factory.mktemp("s3").resolve()
    crypto = CryptographySyncCryptoAdapter()
    seed = FakeS3ObjectStore()
    win, _, win_keys, ios, _, ios_keys, rk, win_slot, ios_slot = _setup_win_and_ios_vault(
        root, _MutableClock(), seed, crypto
    )
    with (
        win,
        ios,
        closing(sqlite3.connect(":memory:")) as wdb,
        closing(sqlite3.connect(":memory:")) as mdb,
    ):
        devices = ((win, wdb), (ios, mdb))
        for app, snapshot in devices:
            with app.db.read() as conn:
                conn.backup(snapshot)

        def restore() -> _Vault:
            for app, snapshot in devices:
                path = app.settings.paths.db_path.resolve()
                assert path.is_relative_to(root)
                with closing(sqlite3.connect(path)) as target:
                    snapshot.backup(target)
            store = FakeS3ObjectStore()
            store.objects = seed.objects.copy()
            store.seq = seed.seq
            primary = win.build_object_sync_engine(store, crypto=crypto, key_store=win_keys)
            mobile = ios.build_object_sync_engine(store, crypto=crypto, key_store=ios_keys)
            return _Vault((win, ios), (primary, mobile), store, rk, (win_slot, ios_slot))

        yield restore


class ObjectSyncEngineStateMachine(RuleBasedStateMachine):
    def __init__(self, vault: _Vault) -> None:
        super().__init__()
        self.apps, self.engines, self.store, self.rk, self.slots = vault
        self.expected: dict[str, str] = {}
        self.names = [app.device_identity.get_local_profile().device_name for app in self.apps]
        self.previous: dict[tuple[int, str], int] = {}
        self.fault: str | None = None
        self.store.before_get = self._before_get
        self.store.before_put = self._before_put
        self.store.after_put = self._after_put

    def _before_get(
        self, key: str, inm: str | None, im: str | None, span: tuple[int, int] | None
    ) -> None:
        if self.fault == "read":
            self.fault = None
            raise S3StorageError(key, code="S3_NETWORK_ERROR")

    def _before_put(self, key: str, body: bytes, inm: str | None, im: str | None) -> None:
        if self.fault == "write":
            self.fault = None
            raise S3StorageError(key, code="S3_NETWORK_ERROR")
        # Race the conditional head switch, not creation of an immutable snapshot part.
        if key.endswith(("/manifest.lpe", "/latest.lpe")):
            if self.fault == "412":
                self.fault = None
                raise S3PreconditionFailedError(key)
            if self.fault == "409":
                self.fault = None
                raise S3ConditionalConflictError(key)

    def _after_put(self, key: str, body: bytes, result: S3PutResult) -> None:
        if self.fault == "ambiguous" and key.endswith(("/manifest.lpe", "/latest.lpe")):
            self.fault = None
            raise S3AmbiguousWriteError(key)

    def _attempt(self, operation: Callable[[], object]) -> None:
        fault = self.fault
        try:
            operation()
        except S3StorageError as exc:
            assert fault in ("read", "write")
            assert self.fault is None
            if exc.code != "S3_NETWORK_ERROR":
                raise

    @initialize(device=_DEVICE, fault=_FAULT)
    def interrupted_first_publish(self, device: int, fault: str) -> None:
        self.write(device)
        self.inject(fault)
        self.publish(device)
        assert self.fault is None

    @rule(fault=_FAULT)
    def inject(self, fault: str) -> None:
        self.fault = fault

    @rule()
    def clear_fault(self) -> None:
        self.fault = None

    @rule(device=_DEVICE)
    def write(self, device: int) -> None:
        # Independent dates keep every committed value observable, even after concurrent writes.
        date = f"2026-12-{len(self.expected) + 1:02}"
        text = f"device {device}, entry {date}"
        _save_diary(self.apps[device], date, text)
        self.expected[date] = text

    @rule(device=_DEVICE)
    def rename(self, device: int) -> None:
        self.names[device] += "x"
        self.apps[device].device_identity.rename_local_device(self.names[device])

    @rule(device=_DEVICE)
    def publish(self, device: int) -> None:
        if _state(self.apps[device]).handover_freeze_state == "none":
            self._attempt(self.engines[device].publish_local_changes)

    @rule(device=_DEVICE)
    def pull(self, device: int) -> None:
        self._attempt(self.engines[device].pull_remote_changes)

    @rule()
    def snapshot(self) -> None:
        self._attempt(self.engines[0].publish_snapshot)

    def _cancel(self) -> None:
        self.engines[1].cancel_retirement_freeze(rk_16b=self.rk, passphrase=_TEST_PASSPHRASE)

    @rule()
    def toggle_retirement(self) -> None:
        if _state(self.apps[1]).handover_freeze_state == "none":
            self._attempt(self.engines[1].prepare_mobile_retirement)
        else:
            self._attempt(self._cancel)

    @invariant()
    def monotone_checkpoints(self) -> None:
        current: dict[tuple[int, str], int] = {}
        for i, app in enumerate(self.apps):
            state = _state(app)
            assert state.vault_id is not None
            roster = app.s3_state_store.get_roster_checkpoint(state.vault_id)
            assert roster is not None
            current[i, "roster"] = roster[0].roster_generation
            current[i, "manifest"] = state.local_manifest_generation
            current[i, "pushed"] = state.local_last_pushed_seq
            for cursor in app.s3_state_store.list_device_cursors(state.vault_id):
                current[i, "observed:" + cursor.slot_id] = cursor.observed_manifest_generation
                current[i, "applied:" + cursor.slot_id] = cursor.applied_through_seq
        for key, old in self.previous.items():
            assert current[key] >= old, (key, old, current[key])
        self.previous = current

    @invariant()
    def publish_gate(self) -> None:
        for i, app in enumerate(self.apps):
            state = _state(app)
            frozen = state.handover_freeze_state != "none"
            if frozen or state.remote_halt_reason is not None:
                key = device_manifest_rel_key(self.slots[i])
                before = self.store.head_object(key)
                puts = len(self.store.put_calls)
                with pytest.raises(ConflictError if frozen else S3TrustError) as exc:
                    self.engines[i].publish_local_changes()
                assert exc.value.code == (
                    "PUBLISH_BLOCKED_BY_HANDOVER_FREEZE" if frozen else state.remote_halt_reason
                )
                assert self.store.head_object(key) == before
                assert len(self.store.put_calls) == puts
        assert not self.store.delete_calls

    @override
    def teardown(self) -> None:
        self.clear_fault()
        if _state(self.apps[1]).handover_freeze_state != "none":
            self._cancel()
        primary, mobile = self.engines
        vault = _state(self.apps[0]).vault_id
        assert vault is not None
        if self.apps[0].s3_state_store.get_active_snapshot_publish_intent(vault):
            primary.publish_snapshot()
        primary.sync_once()
        mobile.sync_once()
        primary.pull_remote_changes()
        self.monotone_checkpoints()
        for i, app in enumerate(self.apps):
            assert _state(app).remote_halt_reason is None
            with app.db.read() as conn:
                rows = conn.execute("SELECT date, content_md FROM diary WHERE deleted_at IS NULL")
                assert dict(rows) == self.expected
            peer = app.s3_state_store.get_device_cursor(vault, self.slots[1 - i])
            assert peer is not None
            assert peer.device_name_cached == self.names[1 - i]
            assert peer.applied_through_seq == _state(self.apps[1 - i]).local_last_pushed_seq
        # A durable halt is terminal. Exercise it only after proving recovery.
        for app in self.apps:
            app.s3_state_store.set_remote_halt("REMOTE_ROLLBACK_OR_CLONE_DETECTED")
        self.publish_gate()


def test_object_sync_engine(fresh_vault: Callable[[], _Vault]) -> None:
    class Machine(ObjectSyncEngineStateMachine):
        def __init__(self) -> None:
            super().__init__(fresh_vault())

    # Keep the default run short with real SQLite, signatures, snapshot files and WAL fsync.
    run_state_machine_as_test(
        Machine,
        settings=settings(
            max_examples=35 if settings.get_current_profile_name() == "ci" else 8,
            stateful_step_count=16,
            deadline=None,
        ),
    )


@pytest.fixture
def service(fresh_vault: Callable[[], _Vault]) -> Iterator[S3Service]:
    vault = fresh_vault()
    s3 = S3Service(vault.apps[0])
    s3.path.touch()
    with patch.object(s3, "engine", return_value=nullcontext(vault.engines[0])):
        yield s3


def test_manual_sync_starts_fresh_activity_window(service: S3Service) -> None:
    app = service.app
    now = 0
    app.auto_sync = AutoSyncScheduler(lambda: now)

    def record_activity() -> None:
        start = app.db.clock.now_utc() + timedelta(seconds=now)
        app.activity_repository.save(
            Segment(
                id=new_uuid7(),
                window=Window(app="Code", title="test"),
                start=start,
                end=start + timedelta(seconds=1),
            )
        )

    record_activity()
    service.poll()
    now = 899
    assert service.execute("sync", S3Input()).pending == 0
    # Another event arrives before the scheduler ever samples an empty outbox.
    record_activity()
    service.poll()
    now = 900
    service.poll()
    assert service.status().pending == 1
    now = 1799
    service.poll()
    assert service.status().pending == 0


def test_failed_manual_sync_preserves_auto_backoff(service: S3Service) -> None:
    now = 0
    service.app.auto_sync = AutoSyncScheduler(lambda: now)
    engine = Mock(spec=ObjectSyncEngine)
    engine.pull_remote_changes.side_effect = TimeoutError
    engine.sync_once.side_effect = TimeoutError
    with patch.object(service, "engine", return_value=nullcontext(engine)):
        now = 3
        service.poll()
        assert service.app.auto_sync.retry_at == 33
        now = 4
        with pytest.raises(TimeoutError):
            service.execute("sync", S3Input())
        service.poll()
        engine.pull_remote_changes.assert_called_once()
        now = 33
        service.poll()
        assert service.app.auto_sync.retry_at == 153


class AutoSyncSchedulerStateMachine(RuleBasedStateMachine):
    """Drive the real service poll and SQLite outbox. Only the transport cycle is simulated."""

    def __init__(self, service: S3Service, engine: Mock, lan: Mock) -> None:
        super().__init__()
        self.service, self.engine, self.lan = service, engine, lan
        self.now = 0
        self.enabled = self.online = True
        self.fail_next = False
        self.seq = 0
        self.edits: list[int] = []
        self.new_edit = self.activity = False
        self.activity_start: int | None = None
        self.next_pull = 3
        self.retry = self.failures = 0

        app = service.app
        app.auto_sync = AutoSyncScheduler(lambda: self.now)
        state = _state(app)
        assert state.vault_id
        self.destination = f"s3:{state.vault_id}"
        self.outbox = app.sync_outbox
        assert not self.outbox.list_pending(self.destination)
        engine.sync_once.side_effect = self._push
        engine.pull_remote_changes.side_effect = self._pull

    def _pull(self) -> S3PullReport:
        if not self.online or self.fail_next:
            self.fail_next = False
            raise TimeoutError
        return S3PullReport(roster_generation=1)

    def _push(self) -> S3SyncReport:
        pull = self._pull()
        self.outbox.confirm_through_seq(self.destination, self.seq)
        return S3SyncReport(pull, S3PublishReport(published=True), "metadata_published")

    @rule(background=st.booleans())
    def mutate(self, background: bool) -> None:
        self.seq += 1
        self.outbox.record_pending(
            destination_key=self.destination,
            table_name="window_activity" if background else "diary",
            pk=str(self.seq),
            sync_seq=self.seq,
            priority="background_activity" if background else "interactive",
        )
        if background:
            self.activity = True
        else:
            self.new_edit = True

    @rule()
    def continuous_edits(self) -> None:
        # Keep restarting the 20s debounce right through the 120s starvation limit.
        for _ in range(8):
            self.mutate(False)
            self.check_poll()
            self.now += 15
        self.mutate(False)

    @rule(
        seconds=st.one_of(st.integers(0, 1800), st.sampled_from([1, 3, 19, 20, 30, 120, 600, 900]))
    )
    def advance(self, seconds: int) -> None:
        self.now += seconds

    @rule()
    def toggle_s3(self) -> None:
        self.enabled = not self.enabled
        self.service.app.sync_coordinator.set_s3_enabled(self.enabled)
        if self.enabled:
            self.service.path.touch()
        else:
            self.service.path.unlink()

    @rule()
    def toggle_network(self) -> None:
        self.online = not self.online

    @rule(fail=st.booleans())
    def next_outcome(self, fail: bool) -> None:
        self.fail_next = fail

    def _success(self, push: bool) -> None:
        self.next_pull = self.now + 600
        self.retry = self.failures = 0
        if push:
            self.activity_start = None
            self.new_edit = self.activity = False
            self.edits.clear()

    @rule()
    def manual_sync(self) -> None:
        if self.enabled:
            self.engine.reset_mock()
            if self.online and not self.fail_next:
                self.service.execute("sync", S3Input())
                self._success(True)
            else:
                with pytest.raises(TimeoutError):
                    self.service.execute("sync", S3Input())
            self.engine.sync_once.assert_called_once()

    def _due(self) -> str | None:
        # Measure age from eligible outbox samples, including edits coalesced during backoff.
        if not self.enabled or self.now < self.retry:
            return None
        if self.new_edit:
            self.edits.append(self.now)
            self.new_edit = False
        if self.activity and self.activity_start is None:
            self.activity_start = self.now
        if self.edits and (self.now - self.edits[-1] >= 20 or self.now - self.edits[0] >= 120):
            return "sync_once"
        if self.activity_start is not None and self.now - self.activity_start >= 900:
            return "sync_once"
        return "pull_remote_changes" if self.now >= self.next_pull else None

    @invariant()
    def check_poll(self) -> None:
        due = self._due()
        failed = not self.online or self.fail_next
        self.engine.reset_mock()
        self.lan.reset_mock()
        self.service.poll()
        # Two same-time polls must produce at most one attempt, including failures.
        self.service.poll()
        assert [call[0] for call in self.engine.method_calls] == ([] if not due else [due])
        if due and failed:
            self.retry = self.now + (30, 120, 300, 900)[min(self.failures, 3)]
            self.failures += 1
        elif due:
            self._success(due == "sync_once")
        scheduler = self.service.app.auto_sync
        assert scheduler.retry_at == self.retry
        assert not scheduler.paused
        if self.enabled:
            assert not self.lan.mock_calls
            with (
                pytest.raises(ConflictError) as exc,
                self.service.app.sync_coordinator.legacy_lan_operation(),
            ):
                pytest.fail("sessionless LAN admitted while S3 enabled")
            assert exc.value.code == "LAN_SESSION_REQUIRED"

    @override
    def teardown(self) -> None:
        if not self.enabled:
            self.toggle_s3()
        self.online, self.fail_next = True, False
        try:
            if self.now < self.retry:
                self.now = self.retry - 1
                self.check_poll()
                self.now += 1
            self.check_poll()
            self.now += 900
            self.check_poll()
            assert not self.outbox.list_pending(self.destination)
        finally:
            # A failing example must not leave outbox rows behind during shrinking.
            self.outbox.confirm_through_seq(self.destination, self.seq)


def test_auto_sync_scheduler(service: S3Service) -> None:
    engine = Mock(spec=ObjectSyncEngine)
    with (
        patch.object(service, "engine", return_value=nullcontext(engine)),
        patch.object(service.app, "sync_engine") as lan,
    ):

        class Machine(AutoSyncSchedulerStateMachine):
            def __init__(self) -> None:
                super().__init__(service, engine, lan)

        run_state_machine_as_test(
            Machine, settings=settings(max_examples=35, stateful_step_count=16, deadline=None)
        )
