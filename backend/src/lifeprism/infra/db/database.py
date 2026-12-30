from __future__ import annotations

import secrets
import sqlite3
import threading
import time
import uuid
from collections.abc import Callable, Generator, Iterable
from contextlib import AbstractContextManager, contextmanager, nullcontext, suppress
from pathlib import Path
from types import TracebackType
from typing import Any, Self, TypeVar, overload, override
from urllib.parse import quote as url_quote

from lifeprism.infra.config.settings import guard_not_real_user_data
from lifeprism.infra.db.migrator import AppliedMigration, apply_migrations, list_applied_migrations
from lifeprism.shared.ids import InstanceId
from lifeprism.shared.time import ClockPort, SystemClock
from lifeprism.shared.validation import require_ascii_device_prefix

_CursorT = TypeVar("_CursorT", bound=sqlite3.Cursor)


class TransactionAbortedError(RuntimeError):
    """Raised when an active SQLite transaction was aborted/rolled back mid-flight."""


class DatabaseConnectionInvalidatedError(RuntimeError):
    """Raised when a Database connection is invalidated and closed after cleanup failure."""


def _deny_all_authorizer(
    _action_code: int,
    _arg1: str | None,
    _arg2: str | None,
    _db_name: str | None,
    _trigger_name: str | None,
) -> int:
    return sqlite3.SQLITE_DENY


class _TransactionGuard:
    """Internal coordination state shared between Database and its _ManagedConnection."""

    def __init__(self, conn: _ManagedConnection) -> None:
        self.conn = conn
        self.tx_depth = 0
        self.read_depth = 0
        self.tx_aborted = False
        self.abort_set_query_only = False
        self.abort_guard_failed: BaseException | None = None
        self.closed = False
        self.invalidated = False
        self.invalidated_reason: str | None = None

    def require_open_conn(self) -> _ManagedConnection:
        if self.invalidated:
            reason = self.invalidated_reason or "connection invalidated"
            raise DatabaseConnectionInvalidatedError(
                f"Database connection is invalidated and closed: {reason}"
            )
        if self.closed:
            raise RuntimeError("Database connection is closed")
        return self.conn

    def invalidate_connection(self, reason: str) -> None:
        self.invalidated = True
        self.invalidated_reason = reason
        if not self.closed:
            with suppress(BaseException):
                self.conn.clear_abort_authorizer()
            with suppress(BaseException):
                self.conn.close()
            self.closed = True
        self.abort_set_query_only = False

    def abort_active_tx(self) -> None:
        if self.tx_aborted:
            return
        self.tx_aborted = True
        if self.closed:
            return
        try:
            if not self.abort_set_query_only:
                if self.read_depth == 0:
                    self.conn.internal_execute("PRAGMA query_only = ON;")
                self.abort_set_query_only = True
            self.conn.install_abort_authorizer()
        except BaseException as exc:
            self.abort_guard_failed = exc

    def check_caller_connection_allowed(self, conn: _ManagedConnection) -> None:
        if self.invalidated:
            reason = self.invalidated_reason or "connection invalidated"
            raise DatabaseConnectionInvalidatedError(
                f"Database connection is invalidated and closed: {reason}"
            )
        if self.closed:
            raise RuntimeError("Database connection is closed")
        if self.tx_depth == 0 and self.read_depth == 0:
            raise RuntimeError(
                "Cannot execute SQL on Database connection outside db.read() or db.transaction()"
            )
        if self.tx_depth > 0:
            if self.tx_aborted:
                raise TransactionAbortedError(
                    "Active transaction was already aborted; further SQL is blocked to prevent autocommit"
                )
            if not conn.in_transaction:
                self.abort_active_tx()
                raise TransactionAbortedError(
                    "Active SQLite transaction was unexpectedly rolled back; further SQL is blocked"
                )

    def observe_post_caller_sql(self, conn: _ManagedConnection, *, raised: bool) -> None:
        if self.tx_depth > 0 and not conn.in_transaction:
            self.abort_active_tx()
            if not raised:
                raise TransactionAbortedError(
                    "Active SQLite transaction ended unexpectedly inside db.transaction()"
                )


class _ManagedCursor(sqlite3.Cursor):
    """Cursor bound to _ManagedConnection that enforces active transaction/scope guards."""

    def _managed_conn(self) -> _ManagedConnection:
        conn = self.connection
        if not isinstance(conn, _ManagedConnection):
            raise RuntimeError("Managed cursor is not bound to a managed connection")
        return conn

    @override
    def execute(self, sql: str, parameters: Any = (), /) -> Self:
        conn = self._managed_conn()
        conn.ensure_caller_allowed()
        try:
            result = super().execute(sql, parameters)
        except BaseException:
            conn.observe_post_caller_sql(raised=True)
            raise
        conn.observe_post_caller_sql(raised=False)
        return result

    @override
    def executemany(self, sql: str, seq_of_parameters: Iterable[Any], /) -> Self:
        conn = self._managed_conn()
        conn.ensure_caller_allowed()
        try:
            result = super().executemany(sql, seq_of_parameters)
        except BaseException:
            conn.observe_post_caller_sql(raised=True)
            raise
        conn.observe_post_caller_sql(raised=False)
        return result

    @override
    def executescript(self, sql_script: str, /) -> sqlite3.Cursor:
        conn = self._managed_conn()
        conn.ensure_caller_allowed()
        try:
            result = super().executescript(sql_script)
        except BaseException:
            conn.observe_post_caller_sql(raised=True)
            raise
        conn.observe_post_caller_sql(raised=False)
        return result


class _ManagedConnection(sqlite3.Connection):
    """sqlite3.Connection subclass that blocks autocommit leaks after aborted/exited transactions."""

    _guard: _TransactionGuard | None = None
    _enforce_guard: bool = False
    _internal_depth: int = 0
    _abort_authorizer_installed: bool = False

    def attach_guard(self, guard: _TransactionGuard) -> None:
        self._guard = guard

    def enable_guard(self) -> None:
        self._enforce_guard = True

    def internal_execute(self, sql: str, parameters: Any = ()) -> sqlite3.Cursor:
        self._internal_depth += 1
        try:
            return sqlite3.Connection.execute(self, sql, parameters)
        finally:
            self._internal_depth -= 1

    def install_abort_authorizer(self) -> None:
        if not self._abort_authorizer_installed:
            sqlite3.Connection.set_authorizer(self, _deny_all_authorizer)
            self._abort_authorizer_installed = True

    def clear_abort_authorizer(self) -> None:
        if self._abort_authorizer_installed:
            sqlite3.Connection.set_authorizer(self, None)
            self._abort_authorizer_installed = False

    def ensure_caller_allowed(self) -> None:
        if not self._enforce_guard or self._internal_depth > 0:
            return
        guard = self._guard
        if guard is None:
            return
        guard.check_caller_connection_allowed(self)

    def observe_post_caller_sql(self, *, raised: bool) -> None:
        if not self._enforce_guard or self._internal_depth > 0:
            return
        guard = self._guard
        if guard is None:
            return
        guard.observe_post_caller_sql(self, raised=raised)

    @overload
    def cursor(self, factory: None = None) -> sqlite3.Cursor: ...

    @overload
    def cursor(self, factory: Callable[[sqlite3.Connection], _CursorT]) -> _CursorT: ...

    @override
    def cursor(
        self,
        factory: Callable[[sqlite3.Connection], Any] | None = None,
    ) -> Any:
        self.ensure_caller_allowed()
        if factory is None:
            return super().cursor(_ManagedCursor)
        return super().cursor(factory)

    @override
    def execute(self, sql: str, parameters: Any = (), /) -> sqlite3.Cursor:
        self.ensure_caller_allowed()
        try:
            result = super().execute(sql, parameters)
        except BaseException:
            self.observe_post_caller_sql(raised=True)
            raise
        self.observe_post_caller_sql(raised=False)
        return result

    @override
    def executemany(self, sql: str, parameters: Iterable[Any], /) -> sqlite3.Cursor:
        self.ensure_caller_allowed()
        try:
            result = super().executemany(sql, parameters)
        except BaseException:
            self.observe_post_caller_sql(raised=True)
            raise
        self.observe_post_caller_sql(raised=False)
        return result

    @override
    def executescript(self, sql_script: str, /) -> sqlite3.Cursor:
        self.ensure_caller_allowed()
        try:
            result = super().executescript(sql_script)
        except BaseException:
            self.observe_post_caller_sql(raised=True)
            raise
        self.observe_post_caller_sql(raised=False)
        return result

    @override
    def commit(self) -> None:
        if self._enforce_guard and self._internal_depth == 0:
            guard = self._guard
            if guard is not None and guard.tx_aborted:
                raise TransactionAbortedError(
                    "Active transaction was already aborted; commit is not allowed"
                )
            raise RuntimeError(
                "Direct conn.commit() is not allowed; let db.transaction() manage commits"
            )
        super().commit()

    @override
    def rollback(self) -> None:
        if self._enforce_guard and self._internal_depth == 0:
            guard = self._guard
            if guard is not None and guard.tx_aborted:
                raise TransactionAbortedError("Active transaction was already aborted")
            raise RuntimeError(
                "Direct conn.rollback() is not allowed; raise inside db.transaction() to roll back"
            )
        super().rollback()

    @override
    def set_authorizer(
        self,
        authorizer_callback: Callable[[int, str | None, str | None, str | None, str | None], int]
        | None,
    ) -> None:
        if self._enforce_guard and self._internal_depth == 0:
            raise RuntimeError(
                "Direct conn.set_authorizer() is not allowed on a managed Database connection"
            )
        super().set_authorizer(authorizer_callback)


class Database:
    """Single-instance SQLite WAL infrastructure wrapper (no generic CRUD, no global singleton).

    Responsibilities:
      1. Open connection with safe local-first PRAGMAs (WAL, NORMAL sync, busy_timeout, FK ON).
      2. Run versioned, checksum-verified .sql migrations on initialization.
      3. Provide locked read() (enforcing PRAGMA query_only = ON) and reentrant SAVEPOINT
         BEGIN IMMEDIATE transaction() (implements shared.UnitOfWork).
      4. Maintain unique DB instance_id (device_prefix#epoch) and monotonic local sync_seq.
    """

    def __init__(
        self,
        db_path: Path | str,
        *,
        device_prefix: str = "win",
        clock: ClockPort | None = None,
        migrations_dir: Path | None = None,
        allow_real_user_data: bool = False,
    ) -> None:
        require_ascii_device_prefix(device_prefix, "device_prefix")
        raw_path = str(db_path).strip()
        if not raw_path:
            raise ValueError("db_path must be a non-empty file path or ':memory:'")
        if raw_path.lower().startswith("file:"):
            raise ValueError(f"SQLite URI db_path is not supported: {raw_path!r}")

        if raw_path != ":memory:":
            resolved = (
                Path(raw_path).expanduser().resolve()
                if allow_real_user_data
                else guard_not_real_user_data(Path(raw_path))
            )
            resolved.parent.mkdir(parents=True, exist_ok=True)
            raw_path = str(resolved)

        self._db_path = raw_path
        self._device_prefix = device_prefix
        self._migrations_dir = migrations_dir
        self._clock: ClockPort = clock or SystemClock()
        self._lock = threading.RLock()
        self._before_commit_sync_seq_hooks: list[
            Callable[[sqlite3.Connection, int, int], None]
        ] = []
        self._tx_seq_start: int | None = None
        self._tx_seq_end: int | None = None
        self._suppress_sync_seq_hooks_depth: int = 0

        self._conn: _ManagedConnection = sqlite3.connect(
            self._db_path,
            isolation_level=None,
            check_same_thread=False,
            factory=_ManagedConnection,
        )
        self._guard = _TransactionGuard(self._conn)
        self._conn.attach_guard(self._guard)
        self._conn.row_factory = sqlite3.Row
        try:
            self._configure_pragmas()
            self._newly_applied = apply_migrations(
                self._conn,
                migrations_dir=migrations_dir,
                clock=self._clock,
            )
            self._conn.enable_guard()
            self._instance_id = self._ensure_instance_meta(device_prefix)
        except BaseException:
            self._conn.close()
            self._guard.closed = True
            raise

    @property
    def db_path(self) -> str:
        return self._db_path

    @property
    def instance_id(self) -> InstanceId:
        """Unique per-database-file identifier; fresh DB reinstall always gets a new value."""
        return self._instance_id

    @property
    def clock(self) -> ClockPort:
        return self._clock

    def _cleanup_read_tx(self, conn: _ManagedConnection, *, cause: BaseException | None) -> None:
        try:
            if conn.in_transaction:
                conn.internal_execute("ROLLBACK")
            if conn.in_transaction:
                raise RuntimeError("SQLite connection remained in_transaction after read ROLLBACK")
        except BaseException as cleanup_exc:
            context = f" after {type(cause).__name__}" if cause is not None else ""
            self._guard.invalidate_connection(
                f"Read transaction rollback failed{context}: {cleanup_exc}"
            )
            raise DatabaseConnectionInvalidatedError(
                self._guard.invalidated_reason or str(cleanup_exc)
            ) from cleanup_exc

    def _cleanup_failed_outer_tx(
        self,
        conn: _ManagedConnection,
        *,
        cause: BaseException,
    ) -> None:
        if self._guard.closed:
            return
        try:
            conn.clear_abort_authorizer()
            if conn.in_transaction:
                conn.internal_execute("ROLLBACK")
            if conn.in_transaction:
                raise RuntimeError("SQLite connection remained in_transaction after ROLLBACK")
            if self._guard.abort_set_query_only and self._guard.read_depth == 0:
                conn.internal_execute("PRAGMA query_only = OFF;")
                self._guard.abort_set_query_only = False
            if self._guard.abort_guard_failed is not None:
                raise RuntimeError(
                    f"Abort guard installation failed: {self._guard.abort_guard_failed}"
                )
        except BaseException as cleanup_exc:
            self._guard.invalidate_connection(
                f"Transaction rollback cleanup failed after {type(cause).__name__}: {cleanup_exc}"
            )
            raise DatabaseConnectionInvalidatedError(
                self._guard.invalidated_reason or str(cleanup_exc)
            ) from cleanup_exc

    @property
    def newly_applied_migrations(self) -> tuple[AppliedMigration, ...]:
        return tuple(self._newly_applied)

    def applied_migrations(self) -> list[AppliedMigration]:
        with self.read() as conn:
            return list_applied_migrations(conn)

    def _configure_pragmas(self) -> None:
        # Set busy_timeout FIRST, then retry journal_mode=WAL because SQLite returns
        # SQLITE_BUSY immediately (without invoking busy_timeout) when two fresh connections
        # deadlock upgrading SHARED -> EXCLUSIVE while switching rollback journal to WAL.
        self._conn.internal_execute("PRAGMA busy_timeout = 5000;")
        for attempt in range(8):
            try:
                self._conn.internal_execute("PRAGMA journal_mode = WAL;")
                break
            except sqlite3.OperationalError as exc:
                err_code = getattr(exc, "sqlite_errorcode", None)
                is_busy = err_code in {sqlite3.SQLITE_BUSY, sqlite3.SQLITE_LOCKED} or (
                    "locked" in str(exc).lower() or "busy" in str(exc).lower()
                )
                if not is_busy or attempt == 7:
                    raise
                time.sleep(0.01 * (attempt + 1) + (secrets.randbelow(10) / 1000.0))
        self._conn.internal_execute("PRAGMA synchronous = NORMAL;")
        self._conn.internal_execute("PRAGMA foreign_keys = ON;")

    def _ensure_instance_meta(self, device_prefix: str) -> InstanceId:
        # Read-and-insert atomically inside BEGIN IMMEDIATE to prevent concurrent startup races.
        with self.transaction() as conn:
            row = conn.execute("SELECT value FROM local_meta WHERE key = 'instance_id'").fetchone()
            if row is not None:
                return InstanceId(str(row["value"]))
            inst = InstanceId(f"{device_prefix}#{uuid.uuid4().hex[:12]}")
            conn.execute(
                "INSERT INTO local_meta(key, value) VALUES ('instance_id', ?)",
                (str(inst),),
            )
            conn.execute(
                "INSERT OR IGNORE INTO local_meta(key, value) VALUES ('current_sync_seq', '0')"
            )
            return inst

    @contextmanager
    def read(self) -> Generator[sqlite3.Connection]:
        """Locked read-only access with PRAGMA query_only = ON and WAL snapshot isolation.

        Opens a top-level BEGIN DEFERRED read transaction so multi-SELECT reads observe one
        consistent SQLite WAL snapshot even when another OS process commits concurrently.
        """
        with self._lock:
            conn = self._guard.require_open_conn()
            if self._guard.tx_depth > 0 and (self._guard.tx_aborted or not conn.in_transaction):
                self._guard.abort_active_tx()
                raise TransactionAbortedError(
                    "Cannot start db.read(): active transaction was already aborted"
                )
            started_read_tx = False
            set_query_only = False
            if self._guard.read_depth == 0:
                conn.internal_execute("PRAGMA query_only = ON;")
                set_query_only = True
                if self._guard.tx_depth == 0:
                    if conn.in_transaction:
                        self._guard.invalidate_connection(
                            "Unexpected active SQLite transaction before starting db.read()"
                        )
                        raise DatabaseConnectionInvalidatedError(
                            self._guard.invalidated_reason or "unexpected active transaction"
                        )
                    try:
                        conn.internal_execute("BEGIN DEFERRED")
                    except BaseException:
                        try:
                            conn.internal_execute("PRAGMA query_only = OFF;")
                        except BaseException as cleanup_exc:
                            self._guard.invalidate_connection(
                                f"Failed to restore query_only after BEGIN DEFERRED error: {cleanup_exc}"
                            )
                            raise DatabaseConnectionInvalidatedError(
                                self._guard.invalidated_reason or str(cleanup_exc)
                            ) from cleanup_exc
                        raise
                    started_read_tx = True
            self._guard.read_depth += 1
            try:
                yield conn
            except BaseException as exc:
                if self._guard.tx_depth > 0 and not conn.in_transaction:
                    self._guard.abort_active_tx()
                if started_read_tx and not self._guard.closed:
                    self._cleanup_read_tx(conn, cause=exc)
                raise
            else:
                if self._guard.tx_depth > 0 and (self._guard.tx_aborted or not conn.in_transaction):
                    self._guard.abort_active_tx()
                    raise TransactionAbortedError(
                        "Enclosing transaction was aborted during db.read()"
                    )
                if started_read_tx and not self._guard.closed:
                    self._cleanup_read_tx(conn, cause=None)
            finally:
                self._guard.read_depth -= 1
                if (
                    self._guard.read_depth == 0
                    and set_query_only
                    and not self._guard.closed
                    and not self._guard.tx_aborted
                    and not self._guard.abort_set_query_only
                ):
                    try:
                        conn.internal_execute("PRAGMA query_only = OFF;")
                    except BaseException as cleanup_exc:
                        self._guard.invalidate_connection(
                            f"Failed to restore query_only on db.read() exit: {cleanup_exc}"
                        )
                        raise DatabaseConnectionInvalidatedError(
                            self._guard.invalidated_reason or str(cleanup_exc)
                        ) from cleanup_exc

    def register_before_commit_sync_seq_hook(
        self,
        hook: Callable[[sqlite3.Connection, int, int], None],
    ) -> None:
        """Register an in-transaction hook fired before outer COMMIT when local sync_seq advanced."""
        with self._lock:
            self._before_commit_sync_seq_hooks.append(hook)

    @contextmanager
    def suppress_sync_seq_outbox_hook(self) -> Generator[None]:
        """Suppress automatic local outbox hooks while sync-apply explicitly manages outbox rows."""
        with self._lock:
            self._suppress_sync_seq_hooks_depth += 1
        try:
            yield
        finally:
            with self._lock:
                self._suppress_sync_seq_hooks_depth -= 1

    @contextmanager
    def open_readonly_snapshot(self) -> Generator[sqlite3.Connection]:
        """Open a dedicated read-only WAL snapshot connection without blocking writers on self._lock.

        For `:memory:` databases (single-connection SQLite), falls back to locked `self.read()`.
        """
        if self._db_path == ":memory:":
            with self.read() as conn:
                yield conn
            return

        uri_path = Path(self._db_path).as_posix()
        encoded = url_quote(uri_path, safe="/:")
        uri = f"file:{encoded}?mode=ro"
        ro_conn = sqlite3.connect(
            uri,
            uri=True,
            isolation_level=None,
            check_same_thread=False,
        )
        ro_conn.row_factory = sqlite3.Row
        try:
            ro_conn.execute("PRAGMA busy_timeout = 5000;")
            ro_conn.execute("PRAGMA query_only = ON;")
            ro_conn.execute("BEGIN DEFERRED")
            # Pin the WAL MVCC read snapshot immediately via a minimal read.
            ro_conn.execute(
                "SELECT value FROM local_meta WHERE key = 'current_sync_seq'"
            ).fetchone()
            yield ro_conn
        finally:
            try:
                if ro_conn.in_transaction:
                    ro_conn.execute("ROLLBACK")
            finally:
                ro_conn.close()

    def backup_to_file(
        self,
        dest_path: Path,
        *,
        pages_per_step: int = 256,
        sleep_seconds: float = 0.005,
        timeout_seconds: float = 30.0,
        max_restarts: int = 10,
        cancel_check: Callable[[], bool] | None = None,
    ) -> None:
        """Copy a transactionally consistent SQLite snapshot to `dest_path` without blocking writers.

        For file-backed WAL databases, opens a separate read-only connection without acquiring
        `self._lock`, bounding total wall-clock time and concurrent-write restart starvation.
        For `:memory:` databases (tests), runs under `self._lock` and rejects active write tx.
        """
        if pages_per_step < 1:
            raise ValueError("pages_per_step must be >= 1")
        if timeout_seconds <= 0:
            raise ValueError("timeout_seconds must be > 0")
        if max_restarts < 0:
            raise ValueError("max_restarts must be >= 0")

        dest_path.parent.mkdir(parents=True, exist_ok=True)
        deadline = time.monotonic() + timeout_seconds
        state: dict[str, int | None] = {"prev_remaining": None, "restarts": 0}
        abort_exc: list[BaseException] = []

        def _progress(_status: int, remaining: int, _total: int) -> None:
            if cancel_check is not None and cancel_check():
                abort_exc.append(RuntimeError("SNAPSHOT_BACKUP_CANCELLED"))
                raise RuntimeError("SNAPSHOT_BACKUP_CANCELLED")
            if time.monotonic() > deadline:
                abort_exc.append(TimeoutError("SNAPSHOT_BACKUP_TIMEOUT"))
                raise TimeoutError("SNAPSHOT_BACKUP_TIMEOUT")
            prev_rem = state["prev_remaining"]
            if prev_rem is not None and remaining > prev_rem:
                restarts = (state["restarts"] or 0) + 1
                state["restarts"] = restarts
                if restarts > max_restarts:
                    abort_exc.append(TimeoutError("SNAPSHOT_BACKUP_TIMEOUT"))
                    raise TimeoutError("SNAPSHOT_BACKUP_TIMEOUT")
            state["prev_remaining"] = remaining

        def _run_backup(src_conn: sqlite3.Connection) -> None:
            dst_conn = sqlite3.connect(
                str(dest_path), isolation_level=None, check_same_thread=False
            )
            try:
                src_conn.backup(
                    dst_conn,
                    pages=pages_per_step,
                    progress=_progress,
                    sleep=sleep_seconds,
                )
            except BaseException as exc:
                if abort_exc:
                    raise abort_exc[0] from exc
                raise
            finally:
                dst_conn.close()

        if self._db_path == ":memory:":
            with self._lock:
                if self._guard.tx_depth > 0:
                    raise RuntimeError(
                        "Cannot run backup_to_file on :memory: DB inside an active write transaction"
                    )
                conn = self._guard.require_open_conn()
                _run_backup(conn)
            return

        uri_path = Path(self._db_path).as_posix()
        encoded = url_quote(uri_path, safe="/:")
        uri = f"file:{encoded}?mode=ro"
        src_conn = sqlite3.connect(
            uri,
            uri=True,
            isolation_level=None,
            check_same_thread=False,
        )
        try:
            src_conn.execute("PRAGMA busy_timeout = 5000;")
            src_conn.execute("PRAGMA query_only = ON;")
            _run_backup(src_conn)
        finally:
            src_conn.close()

    @contextmanager
    def transaction(
        self,
        *,
        before_commit: Callable[[], AbstractContextManager[None]] | None = None,
    ) -> Generator[sqlite3.Connection]:
        """Reentrant BEGIN IMMEDIATE write transaction with SAVEPOINT isolation for nesting.

        When `before_commit` is provided on an outer transaction, its context manager is entered
        immediately before SQLite `COMMIT` (preserving strict lock ordering `DB lock -> short
        coordinator state lock`) and held until `COMMIT` completes.
        """
        with self._lock:
            if self._guard.read_depth > 0:
                raise RuntimeError("Cannot start db.transaction() inside db.read()")
            conn = self._guard.require_open_conn()
            if self._guard.tx_depth > 0:
                if self._guard.tx_aborted or not conn.in_transaction:
                    self._guard.abort_active_tx()
                    raise TransactionAbortedError(
                        "Cannot start nested transaction: outer transaction was already aborted"
                    )
                sp_name = f"sp_{self._guard.tx_depth}"
                conn.internal_execute(f"SAVEPOINT {sp_name}")
                self._guard.tx_depth += 1
                try:
                    yield conn
                except BaseException:
                    if self._guard.tx_aborted or not conn.in_transaction:
                        self._guard.abort_active_tx()
                    else:
                        try:
                            conn.internal_execute(f"ROLLBACK TO SAVEPOINT {sp_name}")
                            conn.internal_execute(f"RELEASE SAVEPOINT {sp_name}")
                        except BaseException:
                            self._guard.abort_active_tx()
                            raise
                    raise
                else:
                    if self._guard.tx_aborted or not conn.in_transaction:
                        self._guard.abort_active_tx()
                        raise TransactionAbortedError(
                            "Outer transaction was aborted during nested transaction"
                        )
                    try:
                        conn.internal_execute(f"RELEASE SAVEPOINT {sp_name}")
                    except BaseException:
                        self._guard.abort_active_tx()
                        raise
                finally:
                    self._guard.tx_depth -= 1
                return

            if conn.in_transaction:
                self._guard.invalidate_connection(
                    "Unexpected active SQLite transaction before BEGIN IMMEDIATE"
                )
                raise DatabaseConnectionInvalidatedError(
                    self._guard.invalidated_reason or "unexpected active transaction"
                )

            conn.internal_execute("BEGIN IMMEDIATE")
            self._guard.tx_depth = 1
            self._guard.tx_aborted = False
            self._guard.abort_set_query_only = False
            self._guard.abort_guard_failed = None
            self._tx_seq_start = None
            self._tx_seq_end = None
            try:
                yield conn
                if self._guard.tx_aborted or not conn.in_transaction:
                    self._guard.abort_active_tx()
                    raise TransactionAbortedError(
                        "Active transaction was aborted before commit; no changes were committed"
                    )
                if (
                    self._before_commit_sync_seq_hooks
                    and self._suppress_sync_seq_hooks_depth == 0
                    and self._tx_seq_start is not None
                    and self._tx_seq_end is not None
                    and self._tx_seq_end >= self._tx_seq_start
                ):
                    prev_seq = self._tx_seq_start - 1
                    last_seq = self._tx_seq_end
                    for hook in tuple(self._before_commit_sync_seq_hooks):
                        hook(conn, prev_seq, last_seq)
                commit_ctx = before_commit() if before_commit is not None else nullcontext()
                with commit_ctx:
                    conn.internal_execute("COMMIT")
            except BaseException as exc:
                self._cleanup_failed_outer_tx(conn, cause=exc)
                raise
            finally:
                self._guard.tx_depth = 0
                self._guard.tx_aborted = False
                self._guard.abort_guard_failed = None
                self._tx_seq_start = None
                self._tx_seq_end = None

    def current_sync_seq(self) -> int:
        """Read current local monotonic sync_seq (never compared across different devices)."""
        with self.read() as conn:
            row = conn.execute(
                "SELECT value FROM local_meta WHERE key = 'current_sync_seq'"
            ).fetchone()
            return int(row["value"]) if row is not None else 0

    def next_sync_seq(self) -> int:
        """Allocate and persist the next local sync_seq. Must run inside db.transaction()."""
        with self._lock:
            if self._guard.tx_depth == 0:
                raise RuntimeError("next_sync_seq() must be called inside db.transaction()")
            if self._guard.read_depth > 0:
                raise RuntimeError("Cannot call next_sync_seq() inside db.read()")
            conn = self._guard.require_open_conn()
            if self._guard.tx_aborted or not conn.in_transaction:
                self._guard.abort_active_tx()
                raise TransactionAbortedError(
                    "Cannot allocate sync_seq: active transaction was already aborted"
                )
            row = conn.internal_execute(
                "SELECT value FROM local_meta WHERE key = 'current_sync_seq'"
            ).fetchone()
            nxt = (int(row["value"]) if row is not None else 0) + 1
            conn.internal_execute(
                "INSERT OR REPLACE INTO local_meta(key, value) VALUES ('current_sync_seq', ?)",
                (str(nxt),),
            )
            if self._suppress_sync_seq_hooks_depth == 0:
                if self._tx_seq_start is None:
                    self._tx_seq_start = nxt
                self._tx_seq_end = nxt
            return nxt

    def close(self) -> None:
        with self._lock:
            if self._guard.tx_depth > 0 or self._guard.read_depth > 0:
                raise RuntimeError("Cannot close Database while a transaction or read is active")
            if not self._guard.closed:
                self._conn.clear_abort_authorizer()
                self._conn.close()
                self._guard.closed = True

    def reopen(self) -> None:
        """Reopen a file-backed Database after an external atomic swap and reload instance_id."""
        with self._lock:
            if self._db_path == ":memory:":
                raise RuntimeError("Cannot reopen an ':memory:' Database")
            if self._guard.tx_depth > 0 or self._guard.read_depth > 0:
                raise RuntimeError("Cannot reopen Database while a transaction or read is active")
            if not self._guard.closed:
                self._conn.clear_abort_authorizer()
                self._conn.close()
                self._guard.closed = True
            self._conn = sqlite3.connect(
                self._db_path,
                isolation_level=None,
                check_same_thread=False,
                factory=_ManagedConnection,
            )
            self._guard = _TransactionGuard(self._conn)
            self._conn.attach_guard(self._guard)
            self._conn.row_factory = sqlite3.Row
            try:
                self._configure_pragmas()
                self._newly_applied = apply_migrations(
                    self._conn,
                    migrations_dir=self._migrations_dir,
                    clock=self._clock,
                )
                self._conn.enable_guard()
                self._instance_id = self._ensure_instance_meta(self._device_prefix)
            except BaseException:
                self._conn.close()
                self._guard.closed = True
                raise

    def __enter__(self) -> Self:
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc_val: BaseException | None,
        exc_tb: TracebackType | None,
    ) -> None:
        self.close()
