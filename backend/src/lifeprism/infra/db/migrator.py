from __future__ import annotations

import re
import sqlite3
from dataclasses import dataclass
from pathlib import Path

from lifeprism.shared.ids import Sha256Hex, UtcTimestamp, sha256_text
from lifeprism.shared.time import ClockPort, SystemClock, format_utc_us

_MIGRATION_NAME_RE = re.compile(r"^(?P<version>\d{4})_(?P<name>[a-z0-9_]+)\.sql$")
_FORBIDDEN_LEADING_TX_KEYWORDS = frozenset({"BEGIN", "COMMIT", "ROLLBACK", "END"})


class MigrationFormatError(ValueError):
    """Raised when a migration filename, ordering, or SQL syntax violates migrator rules."""


class MigrationChecksumError(RuntimeError):
    """Raised when an already-applied migration SQL file is modified or missing."""


@dataclass(frozen=True, slots=True)
class AppliedMigration:
    version: int
    name: str
    checksum: Sha256Hex
    applied_at: UtcTimestamp


def default_migrations_dir() -> Path:
    """Return the built-in SQL migrations directory bundled inside lifeprism.infra.db."""
    return Path(__file__).resolve().parent / "migrations"


def _split_sql_statements(sql: str) -> list[str]:
    """Lexically split SQLite SQL into individual statements without implicit COMMITs.

    Handles single/double/backtick/bracket quoting, `--` and `/* ... */` comments,
    multi-statement single lines, and `BEGIN ... END` / `CASE ... END` compound blocks.
    Forbids explicit top-level BEGIN/COMMIT/ROLLBACK inside migration scripts.
    """
    statements: list[str] = []
    n = len(sql)
    i = 0
    stmt_start = 0
    has_code_token = False
    first_keyword: str | None = None
    compound_depth = 0

    while i < n:
        ch = sql[i]

        # Line comment: -- ... \n
        if ch == "-" and i + 1 < n and sql[i + 1] == "-":
            i += 2
            while i < n and sql[i] != "\n":
                i += 1
            continue

        # Block comment: /* ... */
        if ch == "/" and i + 1 < n and sql[i + 1] == "*":
            end_idx = sql.find("*/", i + 2)
            if end_idx == -1:
                raise MigrationFormatError("Unclosed /* block comment in migration SQL")
            i = end_idx + 2
            continue

        # Quoted strings & identifiers: '...', "...", `...`
        if ch in {"'", '"', "`"}:
            quote = ch
            has_code_token = True
            i += 1
            closed = False
            while i < n:
                if sql[i] == quote:
                    if i + 1 < n and sql[i + 1] == quote:
                        i += 2
                        continue
                    i += 1
                    closed = True
                    break
                i += 1
            if not closed:
                raise MigrationFormatError(f"Unclosed {quote} literal in migration SQL")
            continue

        # Bracketed identifier: [...]
        if ch == "[":
            has_code_token = True
            end_idx = sql.find("]", i + 1)
            if end_idx == -1:
                raise MigrationFormatError("Unclosed [...] identifier in migration SQL")
            i = end_idx + 1
            continue

        # Whitespace
        if ch.isspace():
            i += 1
            continue

        # SQL keyword / identifier
        if ch.isalpha() or ch == "_":
            j = i + 1
            while j < n and (sql[j].isalnum() or sql[j] == "_"):
                j += 1
            word = sql[i:j].upper()
            has_code_token = True
            if first_keyword is None:
                first_keyword = word
                if first_keyword in _FORBIDDEN_LEADING_TX_KEYWORDS:
                    raise MigrationFormatError(
                        f"Explicit transaction statement {first_keyword!r} is forbidden in migrations"
                    )
            elif word in {"BEGIN", "CASE"}:
                compound_depth += 1
            elif word == "END" and compound_depth > 0:
                compound_depth -= 1
            i = j
            continue

        # Statement terminator
        if ch == ";" and compound_depth == 0:
            if has_code_token:
                stmt = sql[stmt_start : i + 1].strip()
                if stmt:
                    statements.append(stmt)
            i += 1
            stmt_start = i
            has_code_token = False
            first_keyword = None
            continue

        has_code_token = True
        i += 1

    if compound_depth != 0:
        raise MigrationFormatError("Unclosed BEGIN/CASE compound block in migration SQL")
    if has_code_token:
        tail = sql[stmt_start:].strip()
        raise MigrationFormatError(f"Incomplete SQL statement at end of migration: {tail!r}")
    return statements


def _discover_migrations(migrations_dir: Path) -> list[tuple[int, str, Path]]:
    if not migrations_dir.is_dir():
        raise MigrationFormatError(f"Migrations directory does not exist: {migrations_dir}")
    discovered: list[tuple[int, str, Path]] = []
    seen_versions: set[int] = set()
    for path in sorted(migrations_dir.glob("*.sql")):
        match = _MIGRATION_NAME_RE.match(path.name)
        if match is None:
            raise MigrationFormatError(
                f"Invalid migration filename {path.name!r}; expected NNNN_lowercase_name.sql"
            )
        version = int(match.group("version"))
        if version in seen_versions:
            raise MigrationFormatError(
                f"Duplicate migration version {version:04d} in {migrations_dir}"
            )
        seen_versions.add(version)
        discovered.append((version, match.group("name"), path))
    discovered.sort(key=lambda item: item[0])
    return discovered


def _ensure_migrations_table(conn: sqlite3.Connection) -> None:
    conn.execute("BEGIN IMMEDIATE")
    try:
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS schema_migrations (
                version    INTEGER PRIMARY KEY NOT NULL,
                name       TEXT NOT NULL,
                checksum   TEXT NOT NULL,
                applied_at TEXT NOT NULL
            )
            """
        )
    except BaseException:
        if conn.in_transaction:
            conn.execute("ROLLBACK")
        raise
    else:
        if conn.in_transaction:
            conn.execute("COMMIT")


def list_applied_migrations(conn: sqlite3.Connection) -> list[AppliedMigration]:
    rows = conn.execute(
        "SELECT version, name, checksum, applied_at FROM schema_migrations ORDER BY version ASC"
    ).fetchall()
    return [
        AppliedMigration(
            version=int(r["version"]),
            name=str(r["name"]),
            checksum=Sha256Hex(str(r["checksum"])),
            applied_at=UtcTimestamp(str(r["applied_at"])),
        )
        for r in rows
    ]


def apply_migrations(
    conn: sqlite3.Connection,
    migrations_dir: Path | None = None,
    *,
    clock: ClockPort | None = None,
) -> list[AppliedMigration]:
    """Apply pending versioned .sql migrations atomically with tamper/order checks and concurrency safety."""
    target_dir = migrations_dir or default_migrations_dir()
    clk = clock or SystemClock()
    discovered = _discover_migrations(target_dir)
    discovered_versions = {v for v, _, _ in discovered}

    _ensure_migrations_table(conn)
    newly_applied: list[AppliedMigration] = []

    # Check missing/out-of-order migrations under BEGIN IMMEDIATE to avoid startup TOCTOU races.
    conn.execute("BEGIN IMMEDIATE")
    try:
        initial_existing = {m.version: m for m in list_applied_migrations(conn)}
        missing_versions = sorted(set(initial_existing.keys()) - discovered_versions)
        if missing_versions:
            raise MigrationChecksumError(
                f"Database has applied migrations missing from disk: {missing_versions}"
            )
        if initial_existing:
            highest_applied = max(initial_existing.keys())
            for version, name, _ in discovered:
                if version not in initial_existing and version < highest_applied:
                    raise MigrationFormatError(
                        f"Out-of-order pending migration {version:04d}_{name}.sql "
                        f"is older than highest applied version {highest_applied:04d}"
                    )
    except BaseException:
        if conn.in_transaction:
            conn.execute("ROLLBACK")
        raise
    else:
        if conn.in_transaction:
            conn.execute("COMMIT")

    for version, name, path in discovered:
        # utf-8-sig strips Windows UTF-8 BOM; CRLF -> LF keeps cross-OS checksums identical.
        normalized_sql = path.read_text(encoding="utf-8-sig").replace("\r\n", "\n")
        checksum = sha256_text(normalized_sql)
        statements = _split_sql_statements(normalized_sql)

        conn.execute("BEGIN IMMEDIATE")
        try:
            # Re-read inside write lock to prevent concurrent startup races (TOCTOU).
            existing = {m.version: m for m in list_applied_migrations(conn)}
            prior = existing.get(version)
            if prior is not None:
                if prior.checksum != checksum or prior.name != name:
                    raise MigrationChecksumError(
                        f"Migration {version:04d}_{name}.sql changed after being applied "
                        f"(recorded {prior.version:04d}_{prior.name} sha={prior.checksum[:12]}, "
                        f"current sha={checksum[:12]})."
                    )
                conn.execute("COMMIT")
                continue

            applied_at = format_utc_us(clk.now_utc())
            for stmt in statements:
                conn.execute(stmt)
            conn.execute(
                """
                INSERT INTO schema_migrations(version, name, checksum, applied_at)
                VALUES (?, ?, ?, ?)
                """,
                (version, name, str(checksum), str(applied_at)),
            )
        except BaseException:
            if conn.in_transaction:
                conn.execute("ROLLBACK")
            raise
        else:
            if conn.in_transaction:
                conn.execute("COMMIT")

        newly_applied.append(
            AppliedMigration(
                version=version,
                name=name,
                checksum=checksum,
                applied_at=applied_at,
            )
        )

    return newly_applied
