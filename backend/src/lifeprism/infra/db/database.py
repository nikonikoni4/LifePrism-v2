from __future__ import annotations

import secrets
import sqlite3
import threading
import time
import uuid
from collections.abc import Generator
from contextlib import contextmanager
from pathlib import Path
from types import TracebackType
from typing import Self

from lifeprism.infra.config.settings import guard_not_real_user_data
from lifeprism.infra.db.migrator import AppliedMigration, apply_migrations, list_applied_migrations
from lifeprism.shared.ids import InstanceId
from lifeprism.shared.time import ClockPort, SystemClock
from lifeprism.shared.validation import require_ascii_device_prefix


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
        self._clock: ClockPort = clock or SystemClock()
        self._lock = threading.RLock()
        self._tx_depth = 0
        self._read_depth = 0
        self._closed = False

        self._conn = sqlite3.connect(
            self._db_path,
            isolation_level=None,
            check_same_thread=False,
        )
        self._conn.row_factory = sqlite3.Row
        try:
            self._configure_pragmas()
            self._newly_applied = apply_migrations(
                self._conn,
                migrations_dir=migrations_dir,
                clock=self._clock,
            )
            self._instance_id = self._ensure_instance_meta(device_prefix)
        except BaseException:
            self._conn.close()
            self._closed = True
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

    def _require_open_conn(self) -> sqlite3.Connection:
        if self._closed:
            raise RuntimeError("Database connection is closed")
        return self._conn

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
        self._conn.execute("PRAGMA busy_timeout = 5000;")
        for attempt in range(8):
            try:
                self._conn.execute("PRAGMA journal_mode = WAL;")
                break
            except sqlite3.OperationalError as exc:
                err_code = getattr(exc, "sqlite_errorcode", None)
                is_busy = err_code in {sqlite3.SQLITE_BUSY, sqlite3.SQLITE_LOCKED} or (
                    "locked" in str(exc).lower() or "busy" in str(exc).lower()
                )
                if not is_busy or attempt == 7:
                    raise
                time.sleep(0.01 * (attempt + 1) + (secrets.randbelow(10) / 1000.0))
        self._conn.execute("PRAGMA synchronous = NORMAL;")
        self._conn.execute("PRAGMA foreign_keys = ON;")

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
            conn = self._require_open_conn()
            started_read_tx = False
            if self._read_depth == 0:
                conn.execute("PRAGMA query_only = ON;")
                if self._tx_depth == 0 and not conn.in_transaction:
                    try:
                        conn.execute("BEGIN DEFERRED")
                    except BaseException:
                        conn.execute("PRAGMA query_only = OFF;")
                        raise
                    started_read_tx = True
            self._read_depth += 1
            try:
                yield conn
            except BaseException:
                if started_read_tx and not self._closed and conn.in_transaction:
                    conn.execute("ROLLBACK")
                raise
            else:
                if started_read_tx and not self._closed and conn.in_transaction:
                    conn.execute("ROLLBACK")
            finally:
                self._read_depth -= 1
                if self._read_depth == 0 and not self._closed:
                    conn.execute("PRAGMA query_only = OFF;")

    @contextmanager
    def transaction(self) -> Generator[sqlite3.Connection]:
        """Reentrant BEGIN IMMEDIATE write transaction with SAVEPOINT isolation for nesting."""
        with self._lock:
            if self._read_depth > 0:
                raise RuntimeError("Cannot start db.transaction() inside db.read()")
            conn = self._require_open_conn()
            if self._tx_depth > 0:
                sp_name = f"sp_{self._tx_depth}"
                conn.execute(f"SAVEPOINT {sp_name}")
                self._tx_depth += 1
                try:
                    yield conn
                except BaseException:
                    if conn.in_transaction:
                        conn.execute(f"ROLLBACK TO SAVEPOINT {sp_name}")
                        conn.execute(f"RELEASE SAVEPOINT {sp_name}")
                    raise
                else:
                    if conn.in_transaction:
                        conn.execute(f"RELEASE SAVEPOINT {sp_name}")
                finally:
                    self._tx_depth -= 1
                return

            conn.execute("BEGIN IMMEDIATE")
            self._tx_depth = 1
            try:
                yield conn
            except BaseException:
                if conn.in_transaction:
                    conn.execute("ROLLBACK")
                raise
            else:
                if conn.in_transaction:
                    conn.execute("COMMIT")
            finally:
                self._tx_depth = 0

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
            if self._tx_depth == 0:
                raise RuntimeError("next_sync_seq() must be called inside db.transaction()")
            if self._read_depth > 0:
                raise RuntimeError("Cannot call next_sync_seq() inside db.read()")
            conn = self._require_open_conn()
            row = conn.execute(
                "SELECT value FROM local_meta WHERE key = 'current_sync_seq'"
            ).fetchone()
            nxt = (int(row["value"]) if row is not None else 0) + 1
            conn.execute(
                "INSERT OR REPLACE INTO local_meta(key, value) VALUES ('current_sync_seq', ?)",
                (str(nxt),),
            )
            return nxt

    def close(self) -> None:
        with self._lock:
            if self._tx_depth > 0 or self._read_depth > 0:
                raise RuntimeError("Cannot close Database while a transaction or read is active")
            if not self._closed:
                self._conn.close()
                self._closed = True

    def __enter__(self) -> Self:
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc_val: BaseException | None,
        exc_tb: TracebackType | None,
    ) -> None:
        self.close()
