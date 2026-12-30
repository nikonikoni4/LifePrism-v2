"""Publish closed JSONL turns and install verified LWW winners.

The active file is mutable. Sync reads immutable snapshots so a download can never
mix two versions. The local installed_sha stays behind the manifest during transfer.
"""

from __future__ import annotations

import hashlib
import json
import logging
import os
import shutil
import sqlite3
from collections.abc import Callable, Iterable, Mapping
from pathlib import Path
from typing import Literal, Protocol
from uuid import uuid4

from lifeprism.contexts.chat.infra.projection import read_projection, rebuild
from lifeprism.contexts.chat.infra.sync_adapter import TABLE, check_id, manifest, save_manifest
from lifeprism.infra.db import Database
from lifeprism.shared import Sha256Hex, SyncRow, ValidationError, merge_lww_row, validate_sha256
from lifeprism.shared.time import hlc_next

_LOG = logging.getLogger(__name__)


class Snapshots(Protocol):
    def path_for(self, sha256: Sha256Hex) -> Path: ...
    def has_verified(self, sha256: Sha256Hex, *, expected_size: int | None = None) -> bool: ...
    def put_stream(
        self, chunks: Iterable[bytes], *, max_bytes: int | None = None
    ) -> tuple[Sha256Hex, int]: ...


def safe_dir(path: Path) -> Path:
    if path.is_symlink() or path.is_junction():
        raise ValidationError("Unsafe session directory")
    path.mkdir(exist_ok=True)
    return path


def _check_file(path: Path) -> None:
    if (
        path.is_symlink()
        or path.is_junction()
        or (path.exists() and (not path.is_file() or path.stat().st_nlink != 1))
    ):
        raise ValidationError("Unsafe session path")


def _extends(old: Path, new: Path) -> bool:
    # myagent refreshes updated_at in the metadata line on every flush.
    with old.open("rb") as a, new.open("rb") as b:
        a.readline()
        b.readline()
        while chunk := a.read(262144):
            if b.read(len(chunk)) != chunk:
                return False
    return True


def _digest(path: Path) -> str:
    with path.open("rb") as fp:
        return hashlib.file_digest(fp, "sha256").hexdigest()


SessionInstallOutcome = Literal["installed", "deferred", "obsolete"]


class SessionFiles:
    def __init__(
        self,
        db: Database,
        root: Path,
        store: Snapshots,
        max_bytes: int,
        *,
        is_snapshot_pinned_in_tx: Callable[[sqlite3.Connection, str], bool] | None = None,
    ):
        self.db = db
        self.root = root
        self.store = store
        self.max_bytes = max_bytes
        self._is_snapshot_pinned_in_tx = is_snapshot_pinned_in_tx

    def set_snapshot_pin_checker(
        self,
        checker: Callable[[sqlite3.Connection, str], bool] | None,
    ) -> None:
        """Late-bind the narrow in-transaction snapshot upload lease check from bootstrap."""
        self._is_snapshot_pinned_in_tx = checker

    @property
    def folder(self) -> Path:
        return safe_dir(safe_dir(self.root) / "chat")

    def owns(self, sha: Sha256Hex) -> bool:
        with self.db.read() as conn:
            return (
                conn.execute(
                    "SELECT 1 FROM chat_session_files WHERE sha256=? AND deleted_at IS NULL", (sha,)
                ).fetchone()
                is not None
            )

    def _snapshot(self, path: Path) -> tuple[Sha256Hex, int]:
        _check_file(path)
        with path.open("rb") as stream:
            return self.store.put_stream(
                iter(lambda: stream.read(262144), b""), max_bytes=self.max_bytes
            )

    def _retire(self, conn: sqlite3.Connection, sha: str | None) -> None:
        # Only discard reproducible, unreferenced transfer copies. Conflict
        # archives, active upload pins (wal_staging/wal/snapshot), and live JSONL
        # files have separate lifetimes.
        if (
            not sha
            or conn.execute(
                "SELECT 1 FROM chat_session_files WHERE sha256=? AND deleted_at IS NULL", (sha,)
            ).fetchone()
        ):
            return
        if self._is_snapshot_pinned_in_tx is not None and self._is_snapshot_pinned_in_tx(conn, sha):
            return
        try:
            self.store.path_for(validate_sha256(sha)).unlink(missing_ok=True)
        except OSError:
            _LOG.warning("Could not retire a previous chat snapshot")

    def publish(self, conn: sqlite3.Connection, sid: str, trace_id: str) -> None:
        path = self.folder / (check_id(trace_id) + ".jsonl")
        digest, size = self._snapshot(path)
        prev = manifest(conn, sid)
        installed = conn.execute(
            "SELECT installed_sha FROM chat_sessions WHERE id=?", (sid,)
        ).fetchone()[0]
        if prev and prev.payload["sha256"] == digest and not prev.is_deleted:
            conn.execute("UPDATE chat_sessions SET installed_sha=? WHERE id=?", (digest, sid))
            return
        # A pending download is not the parent of an in-flight local turn.
        parent = prev if prev and prev.payload["sha256"] == installed else None
        stamp = hlc_next(self.db.clock.now_utc(), parent.updated_at if parent else None)
        local = SyncRow(
            table=TABLE,
            pk=sid,
            payload={
                "trace_id": trace_id,
                "sha256": digest,
                "size_bytes": size,
                "format_version": 1,
            },
            created_at=prev.created_at if prev else stamp,
            updated_at=stamp,
            updated_by=self.db.instance_id,
            sync_seq=self.db.next_sync_seq(),
        )
        if prev and not merge_lww_row(prev, local, self.db.instance_id)[1]:
            # Retain the local branch until the winning bytes arrive.
            conn.execute("UPDATE chat_sessions SET installed_sha=? WHERE id=?", (digest, sid))
            self._install(conn, sid)
            return
        save_manifest(conn, local)
        conn.execute("UPDATE chat_sessions SET installed_sha=? WHERE id=?", (digest, sid))
        self._retire(conn, installed)

    def _archive(self, path: Path) -> None:
        _check_file(path)
        dest = safe_dir(safe_dir(self.root / "conflicts") / check_id(path.stem)) / (
            _digest(path) + ".jsonl"
        )
        _check_file(dest)
        if not dest.exists():
            _replace(path, dest)

    def validate_jsonl_file(self, staged_path: Path) -> None:
        """Read-only JSONL syntax and projection check without assuming current manifest rows."""
        _check_file(staged_path)
        try:
            read_projection(staged_path)
        except (ValueError, TypeError, KeyError, AttributeError, IndexError, OverflowError) as exc:
            raise ValidationError("Invalid session snapshot") from exc

    def validate_staged_snapshot(self, staged_path: Path, sha: Sha256Hex) -> None:
        """Read-only pre-validation of a staged snapshot before acquiring any commit permit."""
        _check_file(staged_path)
        with self.db.read() as conn:
            targets = conn.execute(
                "SELECT id, trace_id FROM chat_session_files WHERE sha256=? AND deleted_at IS NULL",
                (str(sha),),
            ).fetchall()
        if not targets:
            return
        try:
            projection = read_projection(staged_path)
        except (ValueError, TypeError, KeyError, AttributeError, IndexError, OverflowError) as exc:
            raise ValidationError("Invalid session snapshot") from exc
        for row in targets:
            if (projection.sid, projection.trace_id) != (str(row["id"]), str(row["trace_id"])):
                raise ValidationError("Session identity mismatch")

    def _install(self, conn: sqlite3.Connection, sid: str) -> SessionInstallOutcome:
        row = manifest(conn, sid)
        if row is None:
            return "obsolete"
        current = conn.execute(
            "SELECT trace_id,installed_sha FROM chat_sessions WHERE id=?", (sid,)
        ).fetchone()
        if conn.execute(
            """SELECT 1 FROM chat_runs r JOIN chat_turns t ON t.seq=r.turn_seq
            WHERE t.session_id=? AND r.state='running'""",
            (sid,),
        ).fetchone():
            return "deferred"
        old = self.folder / (check_id(current[0]) + ".jsonl") if current and current[0] else None
        if row.is_deleted:
            if old and old.exists():
                self._archive(old)
                old.unlink()
            conn.execute("DELETE FROM chat_sessions WHERE id=?", (sid,))
            if current:
                self._retire(conn, current[1])
            return "installed"
        sha = validate_sha256(str(row.payload["sha256"]))
        if current and current[1] == sha:
            return "installed"
        if not self.store.has_verified(sha, expected_size=int(str(row.payload["size_bytes"]))):
            return "deferred"
        source = self.store.path_for(sha)
        _check_file(source)
        try:
            projection = read_projection(source)
        except (ValueError, TypeError, KeyError, AttributeError, IndexError, OverflowError) as exc:
            raise ValidationError("Invalid session snapshot") from exc
        if (projection.sid, projection.trace_id) != (sid, row.payload["trace_id"]):
            raise ValidationError("Session identity mismatch")
        path = self.folder / (projection.trace_id + ".jsonl")
        _check_file(path)
        if path != old and path.exists() and _digest(path) != sha:
            raise ValidationError("Session file already owned")
        if old and old.exists():
            _check_file(old)
            if path != old or not _extends(old, source):
                self._archive(old)
        # Validate all foreign keys and run identities before replacing the live file.
        rebuild(conn, projection, sha)
        _replace(source, path, sha)
        if old and path != old:
            old.unlink(missing_ok=True)
        if current:
            self._retire(conn, current[1])
        return "installed"

    def received_with_status(self, sha: Sha256Hex) -> SessionInstallOutcome:
        """Install a received snapshot and return explicit installed/deferred/obsolete status."""
        with self.db.transaction() as conn:
            rows = conn.execute(
                "SELECT id FROM chat_session_files WHERE sha256=? AND deleted_at IS NULL",
                (sha,),
            ).fetchall()
            if not rows:
                return "obsolete"
            any_deferred = False
            any_installed = False
            for row in rows:
                outcome = self._install(conn, str(row[0]))
                if outcome == "deferred":
                    any_deferred = True
                elif outcome == "installed":
                    any_installed = True
            if any_deferred:
                return "deferred"
            if any_installed:
                return "installed"
            return "obsolete"

    def received(self, sha: Sha256Hex) -> None:
        with self.db.transaction() as conn:
            for row in conn.execute(
                "SELECT id FROM chat_session_files WHERE sha256=?", (sha,)
            ).fetchall():
                self._install(conn, row[0])

    def count_running_sessions(self) -> int:
        with self.db.read() as conn:
            row = conn.execute(
                "SELECT COUNT(DISTINCT t.session_id) FROM chat_runs r JOIN chat_turns t ON t.seq=r.turn_seq WHERE r.state='running'"
            ).fetchone()
            return int(row[0]) if row is not None else 0

    def reconcile_pending_installs_online(self) -> tuple[int, int, int, int]:
        """Runtime-safe idempotent pending install reconciliation (NEVER invokes offline recover()).

        Returns `(installed_count, deferred_count, failed_count, running_session_count)`.
        """
        running_count = self.count_running_sessions()
        with self.db.read() as conn:
            pending = [
                str(r[0])
                for r in conn.execute(
                    """SELECT f.id FROM chat_session_files f
                       LEFT JOIN chat_sessions s ON s.id = f.id
                       WHERE s.installed_sha IS NULL OR s.installed_sha <> f.sha256
                          OR f.deleted_at IS NOT NULL"""
                ).fetchall()
            ]
        installed = 0
        deferred = 0
        failed = 0
        for sid in pending:
            try:
                with self.db.transaction() as conn:
                    outcome = self._install(conn, sid)
                if outcome == "installed":
                    installed += 1
                elif outcome == "deferred":
                    deferred += 1
            except (OSError, ValidationError, ValueError):
                failed += 1
        return installed, deferred, failed, running_count

    def discard_uninstalled_snapshot(self, sha: Sha256Hex) -> None:
        """Remove a newly finalized snapshot that failed semantic validation unless installed or pinned.

        Executes check + unlink inside a single SQLite write transaction so concurrent upload
        pin registration cannot slip between check and deletion.
        """
        with self.db.transaction() as conn:
            if conn.execute("SELECT 1 FROM chat_sessions WHERE installed_sha=?", (sha,)).fetchone():
                return
            if self._is_snapshot_pinned_in_tx is not None and self._is_snapshot_pinned_in_tx(
                conn, str(sha)
            ):
                return
            try:
                self.store.path_for(sha).unlink(missing_ok=True)
            except OSError:
                _LOG.warning("Could not discard invalid session snapshot %s", sha)

    def on_sync_applied(self, changed_keys_by_table: Mapping[str, frozenset[str]]) -> bool:
        for sid in changed_keys_by_table.get(TABLE, ()):
            with self.db.transaction() as conn:
                self._install(conn, sid)
        return False

    def _upgrade_legacy(self, path: Path) -> None:
        """Attach missing display fields once. Keep native messages, steps and chunks byte-for-byte."""
        with path.open("rb") as stream:
            meta = json.loads(stream.readline())
        if "lifeprism" in meta.get("extra", {}):
            return
        with self.db.read() as conn:
            owner = conn.execute(
                """SELECT id,name FROM chat_sessions WHERE trace_id=? AND installed_sha IS NULL""",
                (path.stem,),
            ).fetchone()
            if not owner or manifest(conn, owner[0]):
                return
            runs = {
                r["trace_turn"]: r
                for r in conn.execute(
                    """SELECT r.trace_turn,r.id AS run_id,r.retry_of,t.created_at,t.question,t.reference,
                    r.state,r.error,r.input_tokens,r.output_tokens
                    FROM chat_runs r JOIN chat_turns t ON r.turn_seq=t.seq
                    WHERE t.session_id=? AND r.trace_turn IS NOT NULL""",
                    (owner[0],),
                )
            }
        if not runs:
            return
        temp = path.with_name(f".{uuid4()}.tmp")
        try:
            with path.open("rb") as src, temp.open("xb") as dst:
                for raw in src:
                    row = json.loads(raw)
                    if row["type"] == "meta_data":
                        row.setdefault("extra", {})["lifeprism"] = {
                            "version": 1,
                            "session_id": owner[0],
                        }
                        row.update(cwd=".", name=owner[1])
                    elif row["type"] in {"turn/start", "turn/end"} and row["turn"] in runs:
                        run = runs[row["turn"]]
                        keys = (
                            ("run_id", "retry_of", "created_at", "question", "reference")
                            if row["type"] == "turn/start"
                            else ("state", "error", "input_tokens", "output_tokens")
                        )
                        row["data"].setdefault("extra", {})["lifeprism"] = {k: run[k] for k in keys}
                    else:
                        dst.write(raw)
                        continue
                    dst.write(json.dumps(row, ensure_ascii=False).encode() + b"\n")
                dst.flush()
                os.fsync(dst.fileno())
            if read_projection(temp).trace_id != path.stem:
                raise ValueError("Invalid legacy session identity")
            os.replace(temp, path)
        finally:
            temp.unlink(missing_ok=True)

    def recover(self) -> None:
        """Recover an absent index or a crash between a file replace and SQLite commit."""
        for path in self.folder.glob("*.jsonl"):
            try:
                _check_file(path)
                check_id(path.stem)
                self._upgrade_legacy(path)
                projection = read_projection(path)
                if projection.trace_id != path.stem:
                    raise ValueError
                sid = projection.sid
                digest = _digest(path)
                with self.db.transaction() as conn:
                    current = conn.execute(
                        "SELECT trace_id,installed_sha FROM chat_sessions WHERE id=?", (sid,)
                    ).fetchone()
                    winner = manifest(conn, sid)
                    if winner and winner.is_deleted:
                        self._archive(path)
                        path.unlink()
                        continue
                    if (
                        current
                        and current[0] != path.stem
                        and (not winner or winner.payload["sha256"] != digest)
                    ):
                        continue
                    # Even an intact manifest does not imply an intact search index.
                    rebuild(conn, projection, digest)
                    if not winner or (
                        winner.payload["sha256"] != digest and current and current[1] != digest
                    ):
                        self.publish(conn, sid, path.stem)
                    elif winner.payload["sha256"] == digest and not self.store.has_verified(
                        validate_sha256(digest), expected_size=path.stat().st_size
                    ):
                        self._snapshot(path)
            except (
                OSError,
                ValueError,
                TypeError,
                KeyError,
                IndexError,
                AttributeError,
                ValidationError,
            ):
                # An unclosed turn is repaired by myagent on its next bind. Never
                # substitute an older snapshot for incomplete or corrupt live data.
                _LOG.warning("Leaving an incomplete or invalid chat session untouched")
        with self.db.read() as conn:
            pending = [
                r[0]
                for r in conn.execute("""SELECT f.id FROM chat_session_files f LEFT JOIN chat_sessions s ON s.id=f.id
                WHERE s.installed_sha IS NULL OR s.installed_sha<>f.sha256 OR f.deleted_at IS NOT NULL""")
            ]
        for sid in pending:
            try:
                with self.db.transaction() as conn:
                    self._install(conn, sid)
            except (OSError, ValidationError, ValueError):
                _LOG.warning("Could not install a pending session snapshot")


def _replace(source: Path, target: Path, expected: str | None = None) -> None:
    temp = target.with_name(f".{uuid4()}.tmp")
    try:
        with source.open("rb") as src, temp.open("xb") as dst:
            shutil.copyfileobj(src, dst, 262144)
            dst.flush()
            os.fsync(dst.fileno())
        if expected and _digest(temp) != expected:
            raise ValidationError("Session file changed during copy")
        os.replace(temp, target)
    finally:
        temp.unlink(missing_ok=True)
