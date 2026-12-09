from __future__ import annotations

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
    """

    def __init__(
        self,
        root_dir: Path,
        *,
        replace_retries: int = 4,
        retry_base_delay_s: float = 0.02,
        retry_sleep: Callable[[float], None] = time.sleep,
    ) -> None:
        if replace_retries < 1:
            raise ValueError("replace_retries must be >= 1")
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
        target = (self._root / checked[:2] / f"{checked}.bin").resolve()
        if not target.is_relative_to(self._root):
            raise ValueError(f"Blob path escaped root directory: {target}")
        return target

    def has(self, sha256: Sha256Hex) -> bool:
        path = self.path_for(sha256)
        try:
            st = path.stat()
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
        # Skip rewrite if an intact verified copy already exists; heal silently if bitrot occurred.
        try:
            existing = self.get(actual, verify=True)
        except DataIntegrityError:
            existing = None
        if existing is not None:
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
