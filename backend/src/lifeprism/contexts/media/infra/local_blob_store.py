from __future__ import annotations

import hashlib
import os
import stat as stat_mod
import time
import uuid
from collections.abc import Callable, Sequence
from pathlib import Path

from lifeprism.shared import (
    DataIntegrityError,
    Sha256Hex,
    sha256_bytes,
    validate_sha256,
)


class LocalBlobStore:
    """Immutable content-addressed SHA-256 blob store: <root>/<sha[:2]>/<sha>.bin.

    Satisfies both media's BlobStorePort and sync's SyncBlobPort via structural typing.
    Rejects symlinks (both external and internal) so put() can never overwrite an unrelated blob,
    and streams existing files via hashlib.file_digest during dedup to avoid 2x RAM spikes.
    """

    def __init__(
        self,
        root_dir: Path,
        *,
        replace_retries: int = 4,
        retry_base_delay_s: float = 0.02,
        retry_sleep: Callable[[float], None] = time.sleep,
    ) -> None:
        if isinstance(replace_retries, bool) or replace_retries < 1:
            raise ValueError("replace_retries must be an int >= 1 (not bool)")
        if isinstance(retry_base_delay_s, bool) or retry_base_delay_s < 0:
            raise ValueError("retry_base_delay_s must be >= 0")
        self._root = root_dir.expanduser().resolve()
        self._root.mkdir(parents=True, exist_ok=True)
        self._replace_retries = replace_retries
        self._retry_base_delay_s = retry_base_delay_s
        self._retry_sleep = retry_sleep

    @property
    def root_dir(self) -> Path:
        return self._root

    def _run_with_permission_retry(self, op: Callable[[], None]) -> None:
        for attempt in range(self._replace_retries):
            try:
                op()
                return
            except PermissionError:
                if attempt + 1 >= self._replace_retries:
                    raise
                self._retry_sleep(self._retry_base_delay_s * (2**attempt))

    def path_for(self, sha256: Sha256Hex | str) -> Path:
        checked = validate_sha256(str(sha256))
        shard = self._root / checked[:2]
        raw = shard / f"{checked}.bin"
        if shard.is_symlink() or raw.is_symlink():
            raise DataIntegrityError(
                f"Symlink is forbidden inside content-addressed blob store: {raw}",
                code="BLOB_SYMLINK_FORBIDDEN",
            )
        resolved = raw.resolve()
        if not resolved.is_relative_to(self._root) or resolved != raw:
            raise DataIntegrityError(
                f"Blob path failed canonical root verification: {raw} -> {resolved}",
                code="BLOB_PATH_INVALID",
            )
        return raw

    def _existing_matches_digest(self, path: Path, expected: Sha256Hex) -> bool:
        """Stream-hash an existing blob file without loading its entire payload into RAM."""
        try:
            with path.open("rb") as fp:
                st = os.fstat(fp.fileno())
                if not stat_mod.S_ISREG(st.st_mode):
                    return False
                digest = hashlib.file_digest(fp, "sha256").hexdigest()
        except (FileNotFoundError, IsADirectoryError):
            return False
        except PermissionError:
            if path.is_dir():
                raise DataIntegrityError(
                    f"Expected regular blob file but found directory: {path}",
                    code="BLOB_IS_DIRECTORY",
                ) from None
            raise
        return digest == str(expected)

    def has(self, sha256: Sha256Hex) -> bool:
        path = self.path_for(sha256)
        try:
            st = path.lstat()
        except FileNotFoundError:
            return False
        return stat_mod.S_ISREG(st.st_mode)

    def get(self, sha256: Sha256Hex, *, verify: bool = True) -> bytes | None:
        checked = validate_sha256(str(sha256))
        path = self.path_for(checked)
        try:
            with path.open("rb") as fp:
                st = os.fstat(fp.fileno())
                if not stat_mod.S_ISREG(st.st_mode):
                    return None
                data = fp.read()
        except (FileNotFoundError, IsADirectoryError):
            return None
        except PermissionError:
            # On Windows, opening a directory in binary mode raises PermissionError (Errno 13).
            if path.is_dir():
                return None
            raise
        if verify:
            actual = sha256_bytes(data)
            if actual != checked:
                raise DataIntegrityError(
                    f"Corrupted blob on disk for {checked}: actual SHA-256 is {actual}",
                    code="BLOB_CORRUPTED",
                )
        return data

    def put(self, data: bytes, *, expected_sha256: Sha256Hex | None = None) -> Sha256Hex:
        actual = sha256_bytes(data)
        if expected_sha256 is not None:
            expected = validate_sha256(str(expected_sha256))
            if actual != expected:
                raise DataIntegrityError(
                    f"Blob SHA-256 mismatch: expected {expected}, got {actual}",
                    code="BLOB_HASH_MISMATCH",
                )
        target = self.path_for(actual)
        if target.is_dir():
            raise DataIntegrityError(
                f"Expected regular blob file but found directory: {target}",
                code="BLOB_IS_DIRECTORY",
            )
        # Skip rewrite if an intact verified copy already exists (streaming hash, zero 2x RAM);
        # heal automatically if bitrot altered the on-disk file.
        if self._existing_matches_digest(target, actual):
            return actual

        target.parent.mkdir(parents=True, exist_ok=True)
        tmp = target.parent / f".{actual}.{uuid.uuid4().hex[:8]}.tmp"
        try:
            with tmp.open("wb") as fp:
                fp.write(data)
                fp.flush()
            self._run_with_permission_retry(lambda: os.replace(tmp, target))
        finally:
            if tmp.exists():
                tmp.unlink(missing_ok=True)
        return actual

    def missing_from(self, sha256_list: Sequence[Sha256Hex]) -> list[Sha256Hex]:
        unique_sorted = sorted({validate_sha256(str(s)) for s in sha256_list})
        return [s for s in unique_sorted if not self.has(s)]
