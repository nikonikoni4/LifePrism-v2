from __future__ import annotations

import hashlib
import json
import shutil
import sqlite3
import uuid
from contextlib import closing
from pathlib import Path

from lifeprism.contexts.sync.domain.s3_wal import PreMergeSafetyBackupReceipt
from lifeprism.contexts.sync.infra.s3_state_store import FailClosedPreMergeBackupVerifier
from lifeprism.infra.db import Database
from lifeprism.shared import Sha256Hex, ValidationError, format_utc_us


def digest(file: Path) -> Sha256Hex:
    with file.open("rb") as stream:
        return Sha256Hex(hashlib.file_digest(stream, "sha256").hexdigest())


def safe_file(root: Path, path: Path) -> None:
    if not path.is_file() or path.resolve() != root.resolve() / path.relative_to(root):
        raise ValidationError("Unsafe backup path")


class SafetyBackup:
    def __init__(
        self,
        db: Database,
        data: Path,
        verifier: FailClosedPreMergeBackupVerifier,
        mutable: tuple[tuple[str, str], ...],
    ) -> None:
        self.db = db
        self.data = data
        self.root = data / "safety-backups"
        self.verifier = verifier
        self.mutable = mutable

    def create(self) -> PreMergeSafetyBackupReceipt:
        backup_id = uuid.uuid4().hex
        folder = self.root / backup_id
        if self.root.resolve() != self.data.resolve() / "safety-backups":
            raise ValidationError("Unsafe backup root")
        folder.mkdir(parents=True)
        try:
            return self._package(folder)
        except BaseException:
            shutil.rmtree(folder, ignore_errors=True)
            raise

    def _package(self, folder: Path) -> PreMergeSafetyBackupReceipt:
        db_file = folder / "lifeprism.db"
        self.db.backup_to_file(db_file)
        files: dict[str, str] = {}
        with closing(sqlite3.connect(db_file)) as conn:
            conn.row_factory = sqlite3.Row
            conn.execute("PRAGMA journal_mode=DELETE")
            seq = int(
                conn.execute(
                    "SELECT value FROM local_meta WHERE key='current_sync_seq'"
                ).fetchone()[0]
            )
            refs = {
                (r.partition, str(r.sha256)): r.size_bytes
                for p in self.verifier.providers
                for r in p.active_blob_refs(conn)
            }
        entries: list[dict[str, object]] = []
        for (part, sha), size in sorted(refs.items()):
            rel = Path("media" if part == "media" else "session/snapshots") / sha[:2] / sha
            src = (self.data / rel).with_suffix(".bin")
            safe_file(self.data, src)
            dest = folder / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            try:
                dest.hardlink_to(src)
            except OSError:
                shutil.copyfile(src, dest)
            files[rel.as_posix()] = sha
            entries.append(dict(partition=part, sha256=sha, size_bytes=size))
        for subtree, pattern in self.mutable:
            for src in (self.data / subtree).rglob(pattern):
                safe_file(self.data, src)
                rel = src.relative_to(self.data)
                dest = folder / rel
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(src, dest)
                files[rel.as_posix()] = digest(dest)
        manifest = folder / "manifest.json"
        db_sha = digest(db_file)
        manifest.write_text(
            json.dumps(
                dict(
                    backup_id=folder.name,
                    source_instance_id=self.db.instance_id,
                    frozen_sync_seq=seq,
                    db_sha256=db_sha,
                    files=files,
                ),
                sort_keys=True,
            ),
            encoding="utf-8",
        )
        blob_digest = Sha256Hex(
            hashlib.sha256(
                json.dumps(entries, sort_keys=True, separators=(",", ":")).encode()
            ).hexdigest()
        )
        receipt = PreMergeSafetyBackupReceipt(
            folder.name,
            folder.name,
            self.db.instance_id,
            seq,
            db_sha,
            digest(manifest),
            format_utc_us(self.db.clock.now_utc()),
            blob_digest,
            len(entries),
        )
        self.verifier.verify_receipt(
            receipt, expected_instance_id=self.db.instance_id, expected_sync_seq=seq
        )
        return receipt

    def restore(self, receipt: PreMergeSafetyBackupReceipt, destination: Path) -> None:
        """Materialize into a fresh directory only. Never replace an open database."""
        self.verifier.verify_receipt(
            receipt,
            expected_instance_id=self.db.instance_id,
            expected_sync_seq=receipt.frozen_sync_seq,
        )
        source = self.root / receipt.backup_dir_rel_path
        files: dict[str, str] = json.loads((source / "manifest.json").read_bytes())["files"]
        files["lifeprism.db"] = receipt.db_sha256
        destination.mkdir()
        try:
            for rel, sha in files.items():
                if Path(rel).anchor or ".." in Path(rel).parts:
                    raise ValidationError("Unsafe restore path")
                safe_file(source, source / rel)
                dest = destination / rel
                if rel.startswith(("media/", "session/snapshots/")):
                    dest = dest.with_suffix(".bin")
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source / rel, dest)
                if digest(dest) != sha:
                    raise ValidationError("Corrupt safety backup")
        except BaseException:
            shutil.rmtree(destination, ignore_errors=True)
            raise
