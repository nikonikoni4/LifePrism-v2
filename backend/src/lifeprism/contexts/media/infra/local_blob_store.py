from __future__ import annotations

import hashlib
import os
import stat as stat_mod
import threading
import time
import uuid
from collections.abc import Callable, Generator, Iterable, Iterator, Sequence
from contextlib import contextmanager
from dataclasses import dataclass
from io import BufferedReader, BufferedWriter
from pathlib import Path

from lifeprism.shared import (
    DataIntegrityError,
    Sha256Hex,
    ValidationError,
    require_sqlite_non_neg_int,
    sha256_bytes,
    validate_sha256,
)


@dataclass(slots=True)
class _PartialLockEntry:
    lock: threading.Lock
    waiters: int = 0


class _LocalBlobReadStream:
    """Single-descriptor read stream for Range/full media playback without repeated open()."""

    def __init__(self, fp: BufferedReader, size: int) -> None:
        self._fp = fp
        self._size = size
        self._closed = False

    @property
    def size(self) -> int:
        return self._size

    def iter_range(
        self,
        start: int,
        end_inclusive: int,
        *,
        chunk_size: int = 256 * 1024,
    ) -> Iterator[bytes]:
        if self._closed:
            raise RuntimeError("BlobReadStream is already closed")
        if start < 0 or end_inclusive < start or end_inclusive >= self._size:
            raise ValidationError(
                f"Invalid byte range [{start}, {end_inclusive}] for blob size {self._size}",
                code="BLOB_OFFSET_OUT_OF_RANGE",
            )
        self._fp.seek(start)
        remaining = end_inclusive - start + 1
        while remaining > 0:
            data = self._fp.read(min(chunk_size, remaining))
            if not data:
                break
            yield data
            remaining -= len(data)

    def close(self) -> None:
        if not self._closed:
            self._closed = True
            self._fp.close()


class _LocalBlobIngestWriter:
    """Constant-memory streaming ingest writer committing atomically into LocalBlobStore."""

    def __init__(
        self,
        tmp_path: Path,
        fp: BufferedWriter,
        *,
        on_commit: Callable[[Path, Sha256Hex], Sha256Hex],
        max_bytes: int | None,
        expected_sha256: Sha256Hex | None,
    ) -> None:
        self._tmp = tmp_path
        self._fp = fp
        self._on_commit = on_commit
        self._max_bytes = max_bytes
        self._expected = expected_sha256
        self._hasher = hashlib.sha256()
        self._total_size = 0
        self._done = False

    def write(self, chunk: bytes) -> None:
        if self._done:
            raise RuntimeError("BlobIngestWriter is already finalized or aborted")
        if not chunk:
            return
        self._total_size += len(chunk)
        if self._max_bytes is not None and self._total_size > self._max_bytes:
            self.abort()
            raise ValidationError(
                f"Streamed blob size exceeds limit {self._max_bytes} bytes",
                code="BLOB_TOO_LARGE",
            )
        self._hasher.update(chunk)
        self._fp.write(chunk)

    def commit(self) -> tuple[Sha256Hex, int]:
        if self._done:
            raise RuntimeError("BlobIngestWriter is already finalized or aborted")
        self._done = True
        try:
            self._fp.flush()
            self._fp.close()
            actual = Sha256Hex(self._hasher.hexdigest())
            if self._expected is not None and actual != self._expected:
                raise DataIntegrityError(
                    f"Blob SHA-256 mismatch: expected {self._expected}, got {actual}",
                    code="BLOB_HASH_MISMATCH",
                )
            return self._on_commit(self._tmp, actual), self._total_size
        finally:
            if not self._fp.closed:
                self._fp.close()
            if self._tmp.exists():
                self._tmp.unlink(missing_ok=True)

    def abort(self) -> None:
        if self._done:
            return
        self._done = True
        try:
            if not self._fp.closed:
                self._fp.close()
        finally:
            if self._tmp.exists():
                self._tmp.unlink(missing_ok=True)


class LocalBlobStore:
    """Immutable content-addressed SHA-256 blob store: <root>/<sha[:2]>/<sha>.bin.

    Supports both whole-blob helpers (`get`/`put`, for MediaService small payloads) and
    constant-memory streaming/resumable chunked transfer via `.partial/<sha>.part`
    (`stat_size`, `read_chunk`, `partial_size`, `write_chunk`, `finalize_partial`,
    `abort_partial`).

    Satisfies both media's BlobStorePort and sync's SyncBlobPort via structural typing.
    Rejects symlinks (both external and internal) so writes can never escape or clobber
    unrelated blobs, and streams digests via hashlib.file_digest to avoid full-file RAM spikes.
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
        self._partial_locks_guard = threading.Lock()
        self._partial_locks: dict[Sha256Hex, _PartialLockEntry] = {}

    @contextmanager
    def _lock_partial(self, sha256: Sha256Hex) -> Generator[None]:
        with self._partial_locks_guard:
            entry = self._partial_locks.get(sha256)
            if entry is None:
                entry = _PartialLockEntry(lock=threading.Lock(), waiters=1)
                self._partial_locks[sha256] = entry
            else:
                entry.waiters += 1
        entry.lock.acquire()
        try:
            yield
        finally:
            entry.lock.release()
            with self._partial_locks_guard:
                entry.waiters -= 1
                if entry.waiters == 0:
                    del self._partial_locks[sha256]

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

    def _verify_canonical_child(self, parent: Path, child: Path) -> Path:
        if parent.is_symlink() or child.is_symlink():
            raise DataIntegrityError(
                f"Symlink is forbidden inside content-addressed blob store: {child}",
                code="BLOB_SYMLINK_FORBIDDEN",
            )
        resolved = child.resolve()
        if not resolved.is_relative_to(self._root) or resolved != child:
            raise DataIntegrityError(
                f"Blob path failed canonical root verification: {child} -> {resolved}",
                code="BLOB_PATH_INVALID",
            )
        return child

    def path_for(self, sha256: Sha256Hex | str) -> Path:
        checked = validate_sha256(str(sha256))
        shard = self._root / checked[:2]
        raw = shard / f"{checked}.bin"
        return self._verify_canonical_child(shard, raw)

    def partial_path_for(self, sha256: Sha256Hex | str) -> Path:
        checked = validate_sha256(str(sha256))
        partial_dir = self._root / ".partial"
        raw = partial_dir / f"{checked}.part"
        return self._verify_canonical_child(partial_dir, raw)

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
        return self.stat_size(sha256) is not None

    def stat_size(self, sha256: Sha256Hex) -> int | None:
        path = self.path_for(sha256)
        try:
            st = path.lstat()
        except FileNotFoundError:
            return None
        if not stat_mod.S_ISREG(st.st_mode):
            return None
        return int(st.st_size)

    def read_chunk(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        length: int,
    ) -> bytes | None:
        """Read a byte slice `[offset, offset + length)` from an immutable blob in O(length) RAM."""
        checked = validate_sha256(str(sha256))
        try:
            checked_offset = require_sqlite_non_neg_int(offset, "offset")
            checked_length = require_sqlite_non_neg_int(length, "length")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_CHUNK_RANGE") from exc
        if checked_length < 1:
            raise ValidationError(
                f"Chunk length must be >= 1, got {length!r}",
                code="INVALID_CHUNK_RANGE",
            )

        path = self.path_for(checked)
        try:
            with path.open("rb") as fp:
                st = os.fstat(fp.fileno())
                if not stat_mod.S_ISREG(st.st_mode):
                    return None
                if checked_offset > st.st_size:
                    raise ValidationError(
                        f"Chunk offset {checked_offset} exceeds blob size {st.st_size}",
                        code="BLOB_OFFSET_OUT_OF_RANGE",
                    )
                fp.seek(checked_offset)
                return fp.read(checked_length)
        except (FileNotFoundError, IsADirectoryError):
            return None
        except PermissionError:
            if path.is_dir():
                return None
            raise

    def open_read_stream(self, sha256: Sha256Hex) -> _LocalBlobReadStream | None:
        """Open a single verified OS file descriptor for Range/streaming playback."""
        checked = validate_sha256(str(sha256))
        path = self.path_for(checked)
        try:
            fp = path.open("rb")
        except (FileNotFoundError, IsADirectoryError):
            return None
        except PermissionError:
            if path.is_dir():
                return None
            raise
        try:
            st = os.fstat(fp.fileno())
            if not stat_mod.S_ISREG(st.st_mode):
                fp.close()
                return None
            return _LocalBlobReadStream(fp, int(st.st_size))
        except BaseException:
            fp.close()
            raise

    def _commit_ingest_temp(self, tmp: Path, actual: Sha256Hex) -> Sha256Hex:
        target = self.path_for(actual)
        if target.is_dir():
            raise DataIntegrityError(
                f"Expected regular blob file but found directory: {target}",
                code="BLOB_IS_DIRECTORY",
            )
        if self._existing_matches_digest(target, actual):
            return actual
        target.parent.mkdir(parents=True, exist_ok=True)
        self._run_with_permission_retry(lambda: os.replace(tmp, target))
        return actual

    def _partial_size_unlocked(self, part: Path) -> int:
        try:
            st = part.lstat()
        except FileNotFoundError:
            return 0
        if not stat_mod.S_ISREG(st.st_mode):
            raise DataIntegrityError(
                f"Expected regular partial blob file: {part}",
                code="BLOB_PARTIAL_INVALID",
            )
        return int(st.st_size)

    def partial_size(self, sha256: Sha256Hex) -> int:
        """Return committed staged byte offset in `.partial/<sha>.part` (0 if absent)."""
        checked = validate_sha256(str(sha256))
        with self._lock_partial(checked):
            part = self.partial_path_for(checked)
            return self._partial_size_unlocked(part)

    def write_chunk(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        data: bytes,
        expected_total_size: int | None = None,
    ) -> int:
        """Append a contiguous chunk at `offset` into `.partial/<sha>.part`, returning new size."""
        checked = validate_sha256(str(sha256))
        try:
            checked_offset = require_sqlite_non_neg_int(offset, "offset")
            checked_total = (
                require_sqlite_non_neg_int(expected_total_size, "expected_total_size")
                if expected_total_size is not None
                else None
            )
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_CHUNK_RANGE") from exc
        if not data:
            raise ValidationError(
                f"Chunk data must be non-empty for {checked}",
                code="BLOB_CHUNK_EMPTY",
            )

        with self._lock_partial(checked):
            part = self.partial_path_for(checked)
            if checked_total is not None and checked_offset + len(data) > checked_total:
                raise DataIntegrityError(
                    f"Chunk end {checked_offset + len(data)} exceeds expected size {checked_total} "
                    f"for {checked}",
                    code="BLOB_SIZE_MISMATCH",
                )

            current = self._partial_size_unlocked(part)
            if checked_offset != current:
                raise ValidationError(
                    f"Expected chunk offset {current} for {checked}, got {checked_offset}",
                    code="BLOB_OFFSET_MISMATCH",
                )

            part.parent.mkdir(parents=True, exist_ok=True)
            part = self.partial_path_for(checked)
            if part.is_dir():
                raise DataIntegrityError(
                    f"Expected regular partial blob file but found directory: {part}",
                    code="BLOB_PARTIAL_INVALID",
                )

            with part.open("ab") as fp:
                st = os.fstat(fp.fileno())
                if not stat_mod.S_ISREG(st.st_mode):
                    raise DataIntegrityError(
                        f"Expected regular partial blob file: {part}",
                        code="BLOB_PARTIAL_INVALID",
                    )
                if st.st_size != checked_offset:
                    raise ValidationError(
                        f"Expected chunk offset {st.st_size} for {checked}, got {checked_offset}",
                        code="BLOB_OFFSET_MISMATCH",
                    )
                fp.write(data)
                fp.flush()
                return int(st.st_size + len(data))

    def abort_partial(self, sha256: Sha256Hex) -> None:
        """Remove any staged `.partial/<sha>.part` file safely."""
        checked = validate_sha256(str(sha256))
        with self._lock_partial(checked):
            part = self.partial_path_for(checked)
            if part.is_dir():
                raise DataIntegrityError(
                    f"Expected regular partial blob file but found directory: {part}",
                    code="BLOB_PARTIAL_INVALID",
                )
            part.unlink(missing_ok=True)

    def finalize_partial(
        self,
        sha256: Sha256Hex,
        *,
        expected_total_size: int,
    ) -> Sha256Hex:
        """Stream-verify `.partial/<sha>.part` size + SHA-256, then atomically commit to `.bin`.

        Cleans up corrupt/mismatched `.part` files automatically so subsequent retries start fresh.
        """
        checked = validate_sha256(str(sha256))
        try:
            checked_total = require_sqlite_non_neg_int(expected_total_size, "expected_total_size")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_CHUNK_RANGE") from exc

        with self._lock_partial(checked):
            target = self.path_for(checked)
            if target.is_dir():
                raise DataIntegrityError(
                    f"Expected regular blob file but found directory: {target}",
                    code="BLOB_IS_DIRECTORY",
                )

            part = self.partial_path_for(checked)
            if checked_total == 0 and not part.exists():
                if sha256_bytes(b"") != checked:
                    raise DataIntegrityError(
                        f"Blob SHA-256 mismatch for empty payload: expected {checked}",
                        code="BLOB_HASH_MISMATCH",
                    )
                return self.put(b"", expected_sha256=checked)

            actual_size: int
            actual_digest: str
            try:
                with part.open("rb") as fp:
                    st = os.fstat(fp.fileno())
                    if not stat_mod.S_ISREG(st.st_mode):
                        raise DataIntegrityError(
                            f"Expected regular partial blob file: {part}",
                            code="BLOB_PARTIAL_INVALID",
                        )
                    actual_size = int(st.st_size)
                    actual_digest = hashlib.file_digest(fp, "sha256").hexdigest()
            except FileNotFoundError:
                raise DataIntegrityError(
                    f"Missing partial blob file for {checked}",
                    code="BLOB_PARTIAL_MISSING",
                ) from None
            except PermissionError:
                if part.is_dir():
                    raise DataIntegrityError(
                        f"Expected regular partial blob file but found directory: {part}",
                        code="BLOB_PARTIAL_INVALID",
                    ) from None
                raise

            if actual_size != checked_total:
                part.unlink(missing_ok=True)
                raise DataIntegrityError(
                    f"Partial blob {checked} size {actual_size} != expected {checked_total}",
                    code="BLOB_SIZE_MISMATCH",
                )
            if actual_digest != str(checked):
                part.unlink(missing_ok=True)
                raise DataIntegrityError(
                    f"Partial blob SHA-256 mismatch: expected {checked}, got {actual_digest}",
                    code="BLOB_HASH_MISMATCH",
                )

            if self._existing_matches_digest(target, checked):
                part.unlink(missing_ok=True)
                return checked

            target.parent.mkdir(parents=True, exist_ok=True)
            self._run_with_permission_retry(lambda: os.replace(part, target))
            return checked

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

    def begin_ingest(
        self,
        *,
        max_bytes: int | None = None,
        expected_sha256: Sha256Hex | None = None,
    ) -> _LocalBlobIngestWriter:
        """Open an incremental temp writer in `.partial/` with zero `%TEMP%` spooling."""
        checked_max: int | None = None
        if max_bytes is not None:
            try:
                checked_max = require_sqlite_non_neg_int(max_bytes, "max_bytes")
            except ValueError as exc:
                raise ValidationError(str(exc), code="INVALID_MAX_BYTES") from exc
        checked_expected = (
            validate_sha256(str(expected_sha256)) if expected_sha256 is not None else None
        )

        partial_dir = self._root / ".partial"
        if partial_dir.is_symlink():
            raise DataIntegrityError(
                f"Symlink is forbidden inside content-addressed blob store: {partial_dir}",
                code="BLOB_SYMLINK_FORBIDDEN",
            )
        partial_dir.mkdir(parents=True, exist_ok=True)
        tmp = self._verify_canonical_child(
            partial_dir,
            partial_dir / f".ingest.{uuid.uuid4().hex}.tmp",
        )
        fp = tmp.open("wb")
        return _LocalBlobIngestWriter(
            tmp,
            fp,
            on_commit=self._commit_ingest_temp,
            max_bytes=checked_max,
            expected_sha256=checked_expected,
        )

    def put_stream(
        self,
        chunks: Iterable[bytes],
        *,
        max_bytes: int | None = None,
        expected_sha256: Sha256Hex | None = None,
    ) -> tuple[Sha256Hex, int]:
        """Stream chunks into a content-addressed blob in O(chunk_size) RAM."""
        writer = self.begin_ingest(max_bytes=max_bytes, expected_sha256=expected_sha256)
        try:
            for chunk in chunks:
                writer.write(chunk)
            return writer.commit()
        except BaseException:
            writer.abort()
            raise

    def missing_from(self, sha256_list: Sequence[Sha256Hex]) -> list[Sha256Hex]:
        unique_sorted = sorted({validate_sha256(str(s)) for s in sha256_list})
        return [s for s in unique_sorted if not self.has(s)]
