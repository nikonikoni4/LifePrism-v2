from __future__ import annotations

import asyncio
import os
import shutil
import sqlite3
import threading
from datetime import UTC, datetime
from pathlib import Path
from typing import Protocol, runtime_checkable

import pytest
from hypothesis import given
from hypothesis import strategies as st

from lifeprism.infra.config import (
    AppPaths,
    Settings,
    UnsafeDataPathError,
    guard_not_real_user_data,
)
from lifeprism.infra.db import (
    Database,
    DatabaseConnectionInvalidatedError,
    MigrationChecksumError,
    MigrationFormatError,
    TransactionAbortedError,
    default_migrations_dir,
)
from lifeprism.shared import UnitOfWork


class _FixedClock:
    def __init__(self, dt: datetime) -> None:
        self._dt = dt

    def now_utc(self) -> datetime:
        return self._dt


def _accepts_uow(uow: UnitOfWork) -> None:
    with uow.transaction():
        pass


def _seed_base_migration_dir(tmp_path: Path, name: str = "migrations") -> Path:
    """Create an isolated migration directory containing only 0001_sync_base.sql."""
    mig_dir = tmp_path / name
    mig_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(default_migrations_dir() / "0001_sync_base.sql", mig_dir / "0001_sync_base.sql")
    return mig_dir


def test_database_pragmas_and_base_tables_on_file(tmp_path: Path) -> None:
    db_file = tmp_path / "lifeprism.db"
    clk = _FixedClock(datetime(2026, 12, 8, 12, 0, 0, tzinfo=UTC))
    with Database(db_file, device_prefix="win", clock=clk) as db:
        with db.read() as conn:
            mode = str(conn.execute("PRAGMA journal_mode;").fetchone()[0]).lower()
            sync_mode = int(conn.execute("PRAGMA synchronous;").fetchone()[0])
            fk = int(conn.execute("PRAGMA foreign_keys;").fetchone()[0])
            timeout = int(conn.execute("PRAGMA busy_timeout;").fetchone()[0])
            tables = {
                str(r["name"])
                for r in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type = 'table'"
                ).fetchall()
            }
        assert mode == "wal"
        assert sync_mode == 1  # NORMAL
        assert fk == 1
        assert timeout == 5000
        assert {"schema_migrations", "local_meta", "sync_peer_cursors"}.issubset(tables)
        assert not hasattr(db, "connection")
        assert len(db.newly_applied_migrations) >= 1
        assert db.newly_applied_migrations[0].version == 1
        assert db.newly_applied_migrations[0].applied_at == "2026-12-08T12:00:00.000000Z"
        _accepts_uow(db)

    # Post-close operations must fail cleanly
    with pytest.raises(RuntimeError, match="closed"):
        db.current_sync_seq()
    with pytest.raises(RuntimeError, match="closed"), db.read():
        pass
    with pytest.raises(RuntimeError, match="closed"), db.transaction():
        pass


def test_database_rejects_empty_or_uri_paths_and_close_inside_active_lock() -> None:
    with pytest.raises(ValueError, match="non-empty"):
        Database("")
    with pytest.raises(ValueError, match="URI"):
        Database("file::memory:?cache=shared")

    with Database(":memory:", device_prefix="mem") as db:
        with db.transaction(), pytest.raises(RuntimeError, match="Cannot close"):
            db.close()
        with db.read(), pytest.raises(RuntimeError, match="Cannot close"):
            db.close()
        with (
            db.read(),
            pytest.raises(RuntimeError, match=r"inside db\.read"),
            db.transaction(),
        ):
            pass


def test_read_enforces_query_only_standalone_and_inside_transaction() -> None:
    with Database(":memory:", device_prefix="ro") as db:
        # Standalone db.read() must reject autocommit writes at SQLite engine level
        with db.read() as conn, pytest.raises(sqlite3.OperationalError, match="readonly"):
            conn.execute("INSERT INTO local_meta(key, value) VALUES ('illegal', '1')")

        # Nested db.read() inside db.transaction() must reject writes, then restore outer write ability
        with db.transaction() as outer_conn:
            outer_conn.execute("INSERT INTO local_meta(key, value) VALUES ('before', 'ok')")
            with db.read() as ro_conn:
                with pytest.raises(sqlite3.OperationalError, match="readonly"):
                    ro_conn.execute("INSERT INTO local_meta(key, value) VALUES ('illegal2', '1')")
                with db.read() as inner_ro_conn:
                    assert (
                        inner_ro_conn.execute(
                            "SELECT value FROM local_meta WHERE key = 'before'"
                        ).fetchone()["value"]
                        == "ok"
                    )
            # Outer transaction must still be writable after db.read() exits
            outer_conn.execute("INSERT INTO local_meta(key, value) VALUES ('after', 'ok')")

        with db.read() as conn:
            keys = {str(r["key"]) for r in conn.execute("SELECT key FROM local_meta").fetchall()}
            assert {"before", "after"}.issubset(keys)
            assert "illegal" not in keys
            assert "illegal2" not in keys


@pytest.mark.parametrize("exc_cls", [asyncio.CancelledError, KeyboardInterrupt])
def test_base_exception_rolls_back_and_does_not_wedge_transaction(
    exc_cls: type[BaseException],
) -> None:
    def _dirty_then_raise(db: Database) -> None:
        with db.transaction() as conn:
            conn.execute("INSERT INTO local_meta(key, value) VALUES ('dirty', '1')")
            assert db.next_sync_seq() == 1
            raise exc_cls()

    with Database(":memory:", device_prefix="cancel") as db:
        with pytest.raises(exc_cls):
            _dirty_then_raise(db)

        # Database must be rolled back and immediately usable for new transactions
        assert db.current_sync_seq() == 0
        with db.transaction() as conn:
            assert db.next_sync_seq() == 1
            row = conn.execute("SELECT value FROM local_meta WHERE key = 'dirty'").fetchone()
            assert row is None


def test_on_conflict_rollback_does_not_mask_original_integrity_error() -> None:
    with Database(":memory:", device_prefix="rb") as db:
        with db.transaction() as conn:
            conn.execute("CREATE TABLE uniq_t (id TEXT PRIMARY KEY NOT NULL)")
            conn.execute("INSERT INTO uniq_t VALUES ('dup')")

        with pytest.raises(sqlite3.IntegrityError), db.transaction() as conn:
            # SQLite auto-rolls-back the active transaction on ON CONFLICT ROLLBACK
            conn.execute("INSERT OR ROLLBACK INTO uniq_t VALUES ('dup')")

        # Subsequent transaction must succeed cleanly
        with db.transaction() as conn:
            conn.execute("INSERT INTO uniq_t VALUES ('ok')")


def test_nested_transaction_savepoint_rolls_back_inner_on_caught_error() -> None:
    def _failing_inner(db: Database) -> None:
        with db.transaction() as inner:
            inner.execute("INSERT INTO local_meta(key, value) VALUES ('inner_k', 'v2')")
            assert db.next_sync_seq() == 1
            raise ValueError("inner_boom")

    with Database(":memory:", device_prefix="sp") as db:
        with db.transaction() as outer:
            outer.execute("INSERT INTO local_meta(key, value) VALUES ('outer_k', 'v1')")
            with pytest.raises(ValueError, match="inner_boom"):
                _failing_inner(db)
            # Outer catches inner error and continues cleanly
            outer.execute("INSERT INTO local_meta(key, value) VALUES ('outer_k2', 'v3')")

        assert db.current_sync_seq() == 0
        with db.read() as conn:
            rows = {
                str(r["key"]): str(r["value"])
                for r in conn.execute("SELECT key, value FROM local_meta").fetchall()
            }
        assert rows["outer_k"] == "v1"
        assert rows["outer_k2"] == "v3"
        assert "inner_k" not in rows


def _nested_abort_insert(db: Database, val: int) -> None:
    with db.transaction() as inner:
        inner.execute("INSERT INTO items VALUES (?)", (val,))
        raise RuntimeError("abort")


@given(
    ops=st.lists(
        st.tuples(
            st.sampled_from(["write", "nested_commit", "nested_abort"]),
            st.integers(min_value=1, max_value=100),
        ),
        min_size=1,
        max_size=12,
    ),
    outer_abort=st.booleans(),
)
def test_nested_savepoint_matches_reference_model(
    ops: list[tuple[str, int]],
    outer_abort: bool,
) -> None:
    with Database(":memory:", device_prefix="hyp") as db:
        with db.transaction() as conn:
            conn.execute("CREATE TABLE items (val INTEGER NOT NULL)")

        expected: list[int] = []
        try:
            with db.transaction() as outer:
                working: list[int] = []
                for kind, val in ops:
                    if kind == "write":
                        outer.execute("INSERT INTO items VALUES (?)", (val,))
                        working.append(val)
                    elif kind == "nested_commit":
                        with db.transaction() as inner:
                            inner.execute("INSERT INTO items VALUES (?)", (val,))
                            working.append(val)
                    else:
                        with pytest.raises(RuntimeError, match="abort"):
                            _nested_abort_insert(db, val)
                if outer_abort:
                    raise RuntimeError("outer_abort")
                expected = working
        except RuntimeError:
            expected = []

        with db.read() as conn:
            actual = [
                int(r["val"])
                for r in conn.execute("SELECT val FROM items ORDER BY rowid").fetchall()
            ]
        assert actual == expected


def test_instance_id_persists_across_reopen_and_rotates_on_reinstall(tmp_path: Path) -> None:
    db_file = tmp_path / "lifeprism.db"
    with Database(db_file, device_prefix="win") as db1:
        inst1 = db1.instance_id
        assert inst1.startswith("win#")

    with Database(db_file, device_prefix="win") as db2:
        assert db2.instance_id == inst1
        assert db2.newly_applied_migrations == ()

    for artifact in tmp_path.glob("lifeprism.db*"):
        artifact.unlink()
    with Database(db_file, device_prefix="win") as db3:
        assert db3.instance_id != inst1


def test_migrator_handles_multi_stmt_line_block_comments_triggers_and_bom(tmp_path: Path) -> None:
    mig_dir = _seed_base_migration_dir(tmp_path)
    complex_sql = (
        "\ufeff"  # Windows UTF-8 BOM
        "/* leading block comment */\n"
        "CREATE TABLE a (id TEXT PRIMARY KEY NOT NULL, v TEXT); "
        "CREATE TABLE b (id TEXT PRIMARY KEY NOT NULL, note TEXT);\n"
        "CREATE TRIGGER trg_a AFTER INSERT ON a BEGIN\n"
        "  INSERT INTO b(id, note) VALUES (NEW.id, CASE WHEN NEW.v = 'x;y' THEN 'semi' ELSE 'ok' END);\n"
        "END;\n"
        "/* trailing block comment */\n"
    )
    (mig_dir / "0002_complex.sql").write_bytes(complex_sql.encode("utf-8"))

    with Database(tmp_path / "app.db", migrations_dir=mig_dir) as db:
        with db.transaction() as conn:
            conn.execute("INSERT INTO a VALUES ('1', 'x;y')")
        with db.read() as conn:
            note = conn.execute("SELECT note FROM b WHERE id = '1'").fetchone()["note"]
        assert note == "semi"


def test_migrator_rejects_tamper_missing_out_of_order_and_explicit_commit(tmp_path: Path) -> None:
    mig_dir = _seed_base_migration_dir(tmp_path)
    db_file = tmp_path / "app.db"

    with Database(db_file, migrations_dir=mig_dir) as db:
        assert len(db.applied_migrations()) == 1

    # CRLF <-> LF must keep checksum stable
    m1 = mig_dir / "0001_sync_base.sql"
    original = m1.read_text(encoding="utf-8")
    m1.write_bytes(original.replace("\n", "\r\n").encode("utf-8"))
    with Database(db_file, migrations_dir=mig_dir) as db:
        assert db.newly_applied_migrations == ()

    # Tampering must fail
    m1.write_text(original + "\n-- tampered\n", encoding="utf-8")
    with pytest.raises(MigrationChecksumError, match="changed after being applied"):
        Database(db_file, migrations_dir=mig_dir)
    m1.write_text(original, encoding="utf-8")

    # Apply 0003, then inject out-of-order 0002 -> must fail
    (mig_dir / "0003_third.sql").write_text(
        "CREATE TABLE t3 (id TEXT PRIMARY KEY NOT NULL);", encoding="utf-8"
    )
    with Database(db_file, migrations_dir=mig_dir) as db:
        assert [m.version for m in db.applied_migrations()] == [1, 3]
    (mig_dir / "0002_late.sql").write_text(
        "CREATE TABLE t2 (id TEXT PRIMARY KEY NOT NULL);", encoding="utf-8"
    )
    with pytest.raises(MigrationFormatError, match="Out-of-order"):
        Database(db_file, migrations_dir=mig_dir)
    (mig_dir / "0002_late.sql").unlink()

    # Delete already-applied 0003 -> missing migration must fail
    (mig_dir / "0003_third.sql").unlink()
    with pytest.raises(MigrationChecksumError, match="missing from disk"):
        Database(db_file, migrations_dir=mig_dir)

    # Explicit COMMIT inside migration must be rejected
    bad_tx_dir = tmp_path / "m_tx"
    bad_tx_dir.mkdir()
    (bad_tx_dir / "0001_bad_tx.sql").write_text("COMMIT;", encoding="utf-8")
    with pytest.raises(MigrationFormatError, match="Explicit transaction"):
        Database(":memory:", migrations_dir=bad_tx_dir)

    # Malformed filename and duplicate version prefix must be rejected
    bad_name_dir = tmp_path / "m_bad_name"
    bad_name_dir.mkdir()
    (bad_name_dir / "bad_name.sql").write_text("SELECT 1;", encoding="utf-8")
    with pytest.raises(MigrationFormatError, match="Invalid migration filename"):
        Database(":memory:", migrations_dir=bad_name_dir)

    dup_dir = tmp_path / "m_dup"
    dup_dir.mkdir()
    (dup_dir / "0001_first.sql").write_text("SELECT 1;", encoding="utf-8")
    (dup_dir / "0001_second.sql").write_text("SELECT 1;", encoding="utf-8")
    with pytest.raises(MigrationFormatError, match="Duplicate migration version"):
        Database(":memory:", migrations_dir=dup_dir)


def test_migrator_rolls_back_partially_failing_script_atomically(tmp_path: Path) -> None:
    mig_dir = _seed_base_migration_dir(tmp_path)
    bad = mig_dir / "0002_broken.sql"
    bad.write_text(
        "CREATE TABLE should_not_exist (id TEXT PRIMARY KEY NOT NULL);\nTHIS IS INVALID SQL;\n",
        encoding="utf-8",
    )
    db_file = tmp_path / "app.db"
    with pytest.raises(sqlite3.OperationalError):
        Database(db_file, migrations_dir=mig_dir)

    bad.unlink()
    with Database(db_file, migrations_dir=mig_dir) as db:
        with db.read() as conn:
            row = conn.execute(
                "SELECT name FROM sqlite_master WHERE type='table' AND name='should_not_exist'"
            ).fetchone()
        assert row is None
        assert [m.version for m in db.applied_migrations()] == [1]


def test_concurrent_two_connection_startup_on_fresh_db_has_no_race(tmp_path: Path) -> None:
    db_file = tmp_path / "concurrent_init.db"
    barrier = threading.Barrier(2)
    instances: list[str] = []
    errors: list[BaseException] = []

    def _open() -> None:
        try:
            barrier.wait(timeout=5.0)
            with Database(db_file, device_prefix="win") as db:
                instances.append(str(db.instance_id))
        except BaseException as exc:
            errors.append(exc)

    threads = [threading.Thread(target=_open) for _ in range(2)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=10.0)
        assert not t.is_alive()
    assert not errors
    assert len(instances) == 2
    assert instances[0] == instances[1]


def test_read_blocks_cross_thread_dirty_read_deterministically() -> None:
    """Verify db.read() actually blocks until an in-flight transaction rolls back (race-free)."""
    with Database(":memory:", device_prefix="conc") as db:
        entered_tx = threading.Event()
        reader_started = threading.Event()
        reader_acquired = threading.Event()
        allow_rollback = threading.Event()
        observed_seq: list[int] = []
        thread_errors: list[BaseException] = []

        def _write_and_abort() -> None:
            with db.transaction():
                assert db.next_sync_seq() == 1
                entered_tx.set()
                assert allow_rollback.wait(timeout=5.0)
                raise RuntimeError("force_rollback")

        def _writer() -> None:
            try:
                with pytest.raises(RuntimeError, match="force_rollback"):
                    _write_and_abort()
            except BaseException as exc:
                thread_errors.append(exc)

        def _reader() -> None:
            try:
                assert entered_tx.wait(timeout=5.0)
                reader_started.set()
                with db.read() as conn:
                    reader_acquired.set()
                    row = conn.execute(
                        "SELECT value FROM local_meta WHERE key = 'current_sync_seq'"
                    ).fetchone()
                    observed_seq.append(int(row["value"]))
            except BaseException as exc:
                thread_errors.append(exc)

        t_w = threading.Thread(target=_writer)
        t_r = threading.Thread(target=_reader)
        t_w.start()
        t_r.start()
        assert reader_started.wait(timeout=5.0)
        # Reader must remain blocked on _lock while writer holds the uncommitted transaction
        assert not reader_acquired.wait(timeout=0.05)
        allow_rollback.set()
        t_w.join(timeout=5.0)
        t_r.join(timeout=5.0)
        assert not t_w.is_alive()
        assert not t_r.is_alive()
        assert not thread_errors
        assert reader_acquired.is_set()
        assert observed_seq == [0]


def test_real_user_data_guard_blocks_bypasses(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fake_roaming = tmp_path / "AppData" / "Roaming"
    fake_real_root = fake_roaming / "LifePrism"
    monkeypatch.setenv("APPDATA", str(fake_roaming))

    # Direct protected path + legacy LifeWatch name + bare APPDATA root
    with pytest.raises(UnsafeDataPathError):
        guard_not_real_user_data(fake_real_root / "lifeprism.db")
    with pytest.raises(UnsafeDataPathError):
        guard_not_real_user_data(fake_roaming / "LifeWatch" / "data.db")
    with pytest.raises(UnsafeDataPathError):
        guard_not_real_user_data(fake_roaming)
    with pytest.raises(UnsafeDataPathError):
        Database(fake_real_root / "lifeprism.db")

    # Windows extended-length prefix \\?\ and mixed casing must NOT bypass guard
    if os.name == "nt":
        ext_path = Path("\\\\?\\" + str((fake_real_root / "lifeprism.db").resolve()))
        with pytest.raises(UnsafeDataPathError):
            guard_not_real_user_data(ext_path)
        mixed_case = fake_roaming / "LIFEPRISM" / "lifeprism.db"
        with pytest.raises(UnsafeDataPathError):
            guard_not_real_user_data(mixed_case)

    # Even with APPDATA unset, Path.home() / AppData / Roaming / LifePrism stays blocked
    monkeypatch.delenv("APPDATA", raising=False)
    monkeypatch.delenv("LOCALAPPDATA", raising=False)
    with pytest.raises(UnsafeDataPathError):
        guard_not_real_user_data(Path.home() / "AppData" / "Roaming" / "LifePrism" / "lifeprism.db")

    safe_settings = Settings.for_testing(tmp_path / "isolated")
    safe_settings.paths.ensure_dirs()
    assert safe_settings.paths.db_path == (tmp_path / "isolated" / "lifeprism.db").resolve()

    dev_settings = Settings.for_local_dev(tmp_path / "repo")
    assert dev_settings.paths == AppPaths(data_dir=(tmp_path / "repo" / ".local").resolve())

    with pytest.raises(ValueError, match="device_prefix"):
        Settings(paths=AppPaths(data_dir=tmp_path / "ok"), device_prefix="win#bad")
    with pytest.raises(ValueError, match="device_prefix"):
        Settings(paths=AppPaths(data_dir=tmp_path / "ok"), device_prefix=" win ")
    with pytest.raises(ValueError, match="printable ASCII"):
        Settings(paths=AppPaths(data_dir=tmp_path / "ok"), device_prefix="电脑")


def test_read_provides_wal_snapshot_isolation_across_two_database_handles(tmp_path: Path) -> None:
    """Two separate Database handles on the same WAL file must not observe cross-table torn reads."""
    db_file = tmp_path / "wal_snapshot.db"
    clk = _FixedClock(datetime(2026, 12, 8, 12, 0, 0, tzinfo=UTC))
    with (
        Database(db_file, device_prefix="win", clock=clk) as db_reader,
        Database(db_file, device_prefix="win", clock=clk) as db_writer,
    ):
        with db_reader.read() as rconn:
            seq1 = int(
                rconn.execute(
                    "SELECT value FROM local_meta WHERE key = 'current_sync_seq'"
                ).fetchone()["value"]
            )
            assert seq1 == 0

            # External connection commits a new WAL transaction mid-read
            with db_writer.transaction() as wconn:
                nxt = db_writer.next_sync_seq()
                assert nxt == 1
                wconn.execute(
                    "INSERT INTO local_meta(key, value) VALUES ('external_marker', 'committed')"
                )

            # Same read() block MUST still observe the original WAL snapshot (zero torn read)
            seq2 = int(
                rconn.execute(
                    "SELECT value FROM local_meta WHERE key = 'current_sync_seq'"
                ).fetchone()["value"]
            )
            marker = rconn.execute(
                "SELECT value FROM local_meta WHERE key = 'external_marker'"
            ).fetchone()
            assert seq2 == 0
            assert marker is None

        # Next fresh read() immediately observes the committed snapshot
        assert db_reader.current_sync_seq() == 1
        with db_reader.read() as rconn2:
            row = rconn2.execute(
                "SELECT value FROM local_meta WHERE key = 'external_marker'"
            ).fetchone()
            assert row is not None
            assert str(row["value"]) == "committed"

        # 0001_sync_base.sql CHECK constraints block empty/padded peer IDs and negative cursors
        for bad_peer, pulled, pushed in [
            ("", 0, 0),
            ("   ", 0, 0),
            (" ios#1 ", 0, 0),
            ("ios#1", -1, 0),
            ("ios#1", 0, -5),
        ]:
            with pytest.raises(sqlite3.IntegrityError), db_writer.transaction() as wconn:
                wconn.execute(
                    """
                    INSERT INTO sync_peer_cursors(
                        peer_instance_id, last_pulled_seq, last_pushed_seq
                    ) VALUES (?, ?, ?)
                    """,
                    (bad_peer, pulled, pushed),
                )


@pytest.mark.parametrize("use_file", [False, True])
def test_deferred_fk_commit_failure_rolls_back_and_keeps_connection_usable(
    tmp_path: Path,
    use_file: bool,
) -> None:
    db_target: Path | str = tmp_path / "deferred_fk.db" if use_file else ":memory:"
    with Database(db_target, device_prefix="fk") as db:
        with db.transaction() as conn:
            conn.execute("CREATE TABLE parent (id INTEGER PRIMARY KEY NOT NULL)")
            conn.execute(
                """
                CREATE TABLE child (
                    id INTEGER PRIMARY KEY NOT NULL,
                    parent_id INTEGER NOT NULL
                        REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED
                )
                """
            )

        def _insert_orphan_with_seq() -> None:
            with db.transaction() as tx_conn:
                assert db.next_sync_seq() == 1
                tx_conn.execute("INSERT INTO child(id, parent_id) VALUES (1, 999)")

        with pytest.raises(sqlite3.IntegrityError):
            _insert_orphan_with_seq()

        # Must not leave uncommitted transaction open or leak dirty sync_seq
        assert db.current_sync_seq() == 0
        with db.read() as conn:
            assert int(conn.execute("SELECT COUNT(*) FROM child").fetchone()[0]) == 0

        # Subsequent independent write transaction must succeed cleanly
        with db.transaction() as conn:
            assert db.next_sync_seq() == 1
            conn.execute("INSERT INTO parent(id) VALUES (1)")
            conn.execute("INSERT INTO child(id, parent_id) VALUES (1, 1)")

        assert db.current_sync_seq() == 1
        with db.read() as conn:
            assert int(conn.execute("SELECT COUNT(*) FROM child").fetchone()[0]) == 1


def test_nested_on_conflict_rollback_blocks_all_post_catch_autocommit_paths() -> None:
    with Database(":memory:", device_prefix="nestrb") as db:
        with db.transaction() as conn:
            conn.execute("CREATE TABLE uniq_t (id TEXT PRIMARY KEY NOT NULL)")
            conn.execute("CREATE TABLE audit_log (entry TEXT NOT NULL)")
            conn.execute("INSERT INTO uniq_t VALUES ('dup')")

        def _inner_conflict_rollback() -> None:
            with db.transaction() as inner:
                inner.execute("INSERT OR ROLLBACK INTO uniq_t VALUES ('dup')")

        def _outer_catches_inner_and_attempts_all_escape_hatches() -> None:
            with db.transaction() as outer:
                outer.execute("INSERT INTO audit_log VALUES ('before')")
                assert db.next_sync_seq() == 1
                pre_cursor = outer.cursor()

                with pytest.raises(sqlite3.IntegrityError):
                    _inner_conflict_rollback()

                # Every write escape hatch after catching inner rollback MUST fail without autocommit
                with pytest.raises(TransactionAbortedError):
                    outer.execute("INSERT INTO audit_log VALUES ('after_execute')")
                with pytest.raises(TransactionAbortedError):
                    outer.executemany("INSERT INTO audit_log VALUES (?)", [("after_executemany",)])
                with pytest.raises(TransactionAbortedError):
                    outer.executescript("INSERT INTO audit_log VALUES ('after_executescript');")
                with pytest.raises(TransactionAbortedError):
                    pre_cursor.execute("INSERT INTO audit_log VALUES ('after_pre_cursor')")
                with pytest.raises(sqlite3.DatabaseError, match="not authorized"):
                    sqlite3.Connection.execute(
                        outer, "INSERT INTO audit_log VALUES ('after_raw_base_execute')"
                    )
                with pytest.raises(TransactionAbortedError):
                    outer.commit()
                with pytest.raises(TransactionAbortedError):
                    outer.rollback()
                with pytest.raises(RuntimeError, match="set_authorizer"):
                    outer.set_authorizer(None)
                with pytest.raises(TransactionAbortedError), db.transaction():
                    pass
                with pytest.raises(TransactionAbortedError), db.read():
                    pass
                with pytest.raises(TransactionAbortedError):
                    db.next_sync_seq()
                # Exiting outer block normally must raise TransactionAbortedError rather than
                # pretending commit succeeded.

        with pytest.raises(TransactionAbortedError):
            _outer_catches_inner_and_attempts_all_escape_hatches()

        # Zero rows committed, sync_seq rolled back, and next independent transaction works
        assert db.current_sync_seq() == 0
        with db.read() as conn:
            entries = [
                str(r["entry"])
                for r in conn.execute("SELECT entry FROM audit_log ORDER BY rowid").fetchall()
            ]
        assert entries == []

        with db.transaction() as conn:
            conn.execute("INSERT INTO audit_log VALUES ('fresh_tx_ok')")
        with db.read() as conn:
            entries = [
                str(r["entry"]) for r in conn.execute("SELECT entry FROM audit_log").fetchall()
            ]
        assert entries == ["fresh_tx_ok"]


def test_direct_on_conflict_rollback_caught_in_outer_blocks_autocommit() -> None:
    with Database(":memory:", device_prefix="outrb") as db:
        with db.transaction() as conn:
            conn.execute("CREATE TABLE uniq_t (id TEXT PRIMARY KEY NOT NULL)")
            conn.execute("CREATE TABLE audit_log (entry TEXT NOT NULL)")
            conn.execute("INSERT INTO uniq_t VALUES ('dup')")

        def _outer_catches_direct_rollback() -> None:
            with db.transaction() as outer:
                outer.execute("INSERT INTO audit_log VALUES ('before')")
                pre_cursor = outer.cursor()
                with pytest.raises(sqlite3.IntegrityError):
                    outer.execute("INSERT OR ROLLBACK INTO uniq_t VALUES ('dup')")

                with pytest.raises(TransactionAbortedError):
                    outer.execute("INSERT INTO audit_log VALUES ('after_direct')")
                with pytest.raises(TransactionAbortedError):
                    pre_cursor.execute("INSERT INTO audit_log VALUES ('after_direct_cursor')")
                with pytest.raises(sqlite3.DatabaseError, match="not authorized"):
                    sqlite3.Connection.execute(
                        outer, "INSERT INTO audit_log VALUES ('after_direct_raw')"
                    )

        with pytest.raises(TransactionAbortedError):
            _outer_catches_direct_rollback()

        with db.read() as conn:
            entries = [
                str(r["entry"]) for r in conn.execute("SELECT entry FROM audit_log").fetchall()
            ]
        assert entries == []


def test_manual_rollback_inside_transaction_aborts_unit_of_work() -> None:
    with Database(":memory:", device_prefix="manrb") as db:
        with db.transaction() as conn:
            conn.execute("CREATE TABLE audit_log (entry TEXT NOT NULL)")

        def _manual_rollback_then_write() -> None:
            with db.transaction() as outer:
                outer.execute("INSERT INTO audit_log VALUES ('before')")
                with pytest.raises(TransactionAbortedError):
                    outer.execute("ROLLBACK")
                with pytest.raises(TransactionAbortedError):
                    outer.execute("INSERT INTO audit_log VALUES ('after')")

        with pytest.raises(TransactionAbortedError):
            _manual_rollback_then_write()

        with db.read() as conn:
            assert conn.execute("SELECT COUNT(*) FROM audit_log").fetchone()[0] == 0


@runtime_checkable
class _SupportsInternalExecute(Protocol):
    def internal_execute(self, sql: str, parameters: object = ()) -> sqlite3.Cursor: ...


def test_nested_savepoint_cleanup_failure_poisons_outer_transaction(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    with Database(":memory:", device_prefix="spfail") as db:
        with db.transaction() as conn:
            conn.execute("CREATE TABLE audit_log (entry TEXT NOT NULL)")
            managed_conn = conn

        assert isinstance(managed_conn, _SupportsInternalExecute)
        real_internal_execute = managed_conn.internal_execute

        def _fail_savepoint_rollback(sql: str, parameters: object = ()) -> sqlite3.Cursor:
            if sql.startswith("ROLLBACK TO SAVEPOINT"):
                raise sqlite3.OperationalError("simulated savepoint rollback failure")
            return real_internal_execute(sql, parameters)

        monkeypatch.setattr(managed_conn, "internal_execute", _fail_savepoint_rollback)

        def _failing_inner() -> None:
            with db.transaction() as inner:
                inner.execute("INSERT INTO audit_log VALUES ('inner')")
                raise ValueError("trigger_sp_rollback")

        def _outer_catches_sp_failure() -> None:
            with db.transaction() as outer:
                outer.execute("INSERT INTO audit_log VALUES ('outer_before')")
                with pytest.raises(sqlite3.OperationalError, match="savepoint rollback failure"):
                    _failing_inner()
                with pytest.raises(TransactionAbortedError):
                    outer.execute("INSERT INTO audit_log VALUES ('outer_after')")

        with pytest.raises(TransactionAbortedError):
            _outer_catches_sp_failure()

        # Outer transaction must have been rolled back cleanly; next tx works
        monkeypatch.setattr(managed_conn, "internal_execute", real_internal_execute)
        with db.read() as conn:
            assert conn.execute("SELECT COUNT(*) FROM audit_log").fetchone()[0] == 0
        with db.transaction() as conn:
            conn.execute("INSERT INTO audit_log VALUES ('recovered')")
        with db.read() as conn:
            assert conn.execute("SELECT COUNT(*) FROM audit_log").fetchone()[0] == 1


def test_rollback_cleanup_failure_invalidates_and_closes_connection(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    with Database(":memory:", device_prefix="inv") as db:
        with db.transaction() as conn:
            conn.execute("CREATE TABLE parent (id INTEGER PRIMARY KEY NOT NULL)")
            conn.execute(
                """
                CREATE TABLE child (
                    id INTEGER PRIMARY KEY NOT NULL,
                    parent_id INTEGER NOT NULL
                        REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED
                )
                """
            )
            managed_conn = conn

        assert isinstance(managed_conn, _SupportsInternalExecute)
        real_internal_execute = managed_conn.internal_execute

        def _fail_rollback(sql: str, parameters: object = ()) -> sqlite3.Cursor:
            if sql == "ROLLBACK":
                raise sqlite3.OperationalError("simulated disk I/O rollback failure")
            return real_internal_execute(sql, parameters)

        monkeypatch.setattr(managed_conn, "internal_execute", _fail_rollback)

        with (
            pytest.raises(DatabaseConnectionInvalidatedError, match=r"invalidated|rollback"),
            db.transaction() as conn,
        ):
            conn.execute("INSERT INTO child(id, parent_id) VALUES (1, 999)")

        # Connection must stay permanently disabled for all subsequent operations
        with pytest.raises(DatabaseConnectionInvalidatedError):
            db.current_sync_seq()
        with pytest.raises(DatabaseConnectionInvalidatedError), db.read():
            pass
        with pytest.raises(DatabaseConnectionInvalidatedError), db.transaction():
            pass
        # Closing an already invalidated Database must be an idempotent no-op
        db.close()


def test_read_cleanup_failure_invalidates_and_nested_read_detects_aborted_outer_tx(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # 1. Nested db.read() must detect outer tx loss and keep abort guard armed on exit
    with Database(":memory:", device_prefix="readtx") as db:
        with db.transaction() as conn:
            conn.execute("CREATE TABLE audit_log (entry TEXT NOT NULL)")

        def _abort_outer_inside_nested_read() -> None:
            with db.transaction() as outer:
                outer.execute("INSERT INTO audit_log VALUES ('before')")
                with pytest.raises(TransactionAbortedError), db.read() as ro_conn:
                    sqlite3.Connection.execute(ro_conn, "ROLLBACK")
                with pytest.raises(TransactionAbortedError):
                    outer.execute("INSERT INTO audit_log VALUES ('after_nested_read')")
                with pytest.raises(sqlite3.DatabaseError, match="not authorized"):
                    sqlite3.Connection.execute(
                        outer, "INSERT INTO audit_log VALUES ('after_nested_read_raw')"
                    )

        with pytest.raises(TransactionAbortedError):
            _abort_outer_inside_nested_read()

        with db.read() as conn:
            assert conn.execute("SELECT COUNT(*) FROM audit_log").fetchone()[0] == 0

    # 2. Standalone db.read() ROLLBACK failure must invalidate and close the connection
    with Database(":memory:", device_prefix="readinv") as db:
        with db.read() as ro_conn:
            managed_conn = ro_conn

        assert isinstance(managed_conn, _SupportsInternalExecute)
        real_internal_execute = managed_conn.internal_execute

        def _fail_read_rollback(sql: str, parameters: object = ()) -> sqlite3.Cursor:
            if sql == "ROLLBACK":
                raise sqlite3.OperationalError("simulated read rollback failure")
            return real_internal_execute(sql, parameters)

        monkeypatch.setattr(managed_conn, "internal_execute", _fail_read_rollback)

        with pytest.raises(DatabaseConnectionInvalidatedError), db.read() as conn:
            conn.execute("SELECT 1").fetchone()

        with pytest.raises(DatabaseConnectionInvalidatedError), db.read():
            pass
        with pytest.raises(DatabaseConnectionInvalidatedError), db.transaction():
            pass


def test_leaked_connection_cannot_execute_outside_managed_scope() -> None:
    with Database(":memory:", device_prefix="leak") as db:
        with db.transaction() as conn:
            conn.execute("CREATE TABLE audit_log (entry TEXT NOT NULL)")
            leaked_conn = conn
            leaked_cursor = conn.cursor()

        with pytest.raises(RuntimeError, match=r"outside db\.read\(\) or db\.transaction\(\)"):
            leaked_conn.execute("INSERT INTO audit_log VALUES ('leaked')")
        with pytest.raises(RuntimeError, match=r"outside db\.read\(\) or db\.transaction\(\)"):
            leaked_cursor.execute("INSERT INTO audit_log VALUES ('leaked_cur')")

        with db.read() as conn:
            assert conn.execute("SELECT COUNT(*) FROM audit_log").fetchone()[0] == 0
