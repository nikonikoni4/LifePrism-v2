from __future__ import annotations

import hashlib
import logging
import os
import stat as stat_mod
import threading
import time
import uuid
from collections import OrderedDict
from collections.abc import Callable, Generator, Iterable, Iterator, Sequence
from contextlib import AbstractContextManager, contextmanager, nullcontext
from dataclasses import dataclass
from io import BufferedReader, BufferedWriter
from pathlib import Path
from typing import Literal

from lifeprism.shared import (
    DataIntegrityError,
    Sha256Hex,
    ValidationError,
    require_sqlite_non_neg_int,
    sha256_bytes,
    validate_sha256,
)

_LOGGER = logging.getLogger(__name__)

DEFAULT_VERIFY_BLOCK_BYTES = 1024 * 1024  # 1 MiB fixed verification block size
DEFAULT_MAX_BLOCK_CACHE_ENTRIES = 256
DEFAULT_MAX_BLOCK_CACHE_DIGEST_BYTES = 4 * 1024 * 1024  # 4 MiB (~128 GiB of blobs)
_MAX_CORRUPT_LOG_ENTRIES = 1024
_SHA256_DIGEST_BYTES = 32
_VerifyStatus = Literal["ok", "missing", "corrupt"]


def _read_exact_up_to(fp: BufferedReader, count: int) -> bytes:
    """Read up to `count` bytes, looping past short reads until EOF or `count` reached."""
    if count <= 0:
        return b""
    first = fp.read(count)
    if not first or len(first) == count:
        return first
    chunks = [first]
    remaining = count - len(first)
    while remaining > 0:
        piece = fp.read(remaining)
        if not piece:
            break
        chunks.append(piece)
        remaining -= len(piece)
    return b"".join(chunks)


@dataclass(slots=True)
class _KeyLockEntry:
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
        verify_block_bytes: int = DEFAULT_VERIFY_BLOCK_BYTES,
        max_block_cache_entries: int = DEFAULT_MAX_BLOCK_CACHE_ENTRIES,
        max_block_cache_digest_bytes: int = DEFAULT_MAX_BLOCK_CACHE_DIGEST_BYTES,
    ) -> None:
        if isinstance(replace_retries, bool) or replace_retries < 1:
            raise ValueError("replace_retries must be an int >= 1 (not bool)")
        if isinstance(retry_base_delay_s, bool) or retry_base_delay_s < 0:
            raise ValueError("retry_base_delay_s must be >= 0")
        if isinstance(verify_block_bytes, bool) or verify_block_bytes < 1:
            raise ValueError("verify_block_bytes must be an int >= 1 (not bool)")
        if isinstance(max_block_cache_entries, bool) or max_block_cache_entries < 1:
            raise ValueError("max_block_cache_entries must be an int >= 1 (not bool)")
        if isinstance(max_block_cache_digest_bytes, bool) or max_block_cache_digest_bytes < 32:
            raise ValueError("max_block_cache_digest_bytes must be an int >= 32 (not bool)")
        self._root = root_dir.expanduser().resolve()
        # Isolated S3 restores can put the SHA-256 filename beyond MAX_PATH.
        # Extend only the resolved absolute root, before deriving and checking children.
        if os.name == "nt":
            root = str(self._root)
            longest = self._root / "ff" / ("." + "f" * 64 + ".12345678.tmp")
            if len(str(longest).encode("utf-16-le")) >= 260 * 2 and not root.startswith("\\\\?\\"):
                if root.startswith("\\\\"):
                    self._root = Path("\\\\?\\UNC\\" + root[2:])
                else:
                    self._root = Path("\\\\?\\" + root)
        self._root.mkdir(parents=True, exist_ok=True)
        self._replace_retries = replace_retries
        self._retry_base_delay_s = retry_base_delay_s
        self._retry_sleep = retry_sleep
        self._verify_block_bytes = verify_block_bytes
        self._max_cache_entries = max_block_cache_entries
        self._max_cache_digest_bytes = max_block_cache_digest_bytes
        self._blob_locks_guard = threading.Lock()
        self._blob_locks: dict[Sha256Hex, _KeyLockEntry] = {}
        self._verify_locks_guard = threading.Lock()
        self._verify_locks: dict[Sha256Hex, _KeyLockEntry] = {}
        self._cache_lock = threading.Lock()
        self._block_cache: OrderedDict[tuple[Sha256Hex, int, int], tuple[bytes, ...]] = (
            OrderedDict()
        )
        self._cache_digest_bytes = 0
        self._logged_corrupt: set[Sha256Hex] = set()
        self._verified_hash_bytes_total = 0

    @contextmanager
    def _acquire_keyed_lock(
        self,
        guard: threading.Lock,
        table: dict[Sha256Hex, _KeyLockEntry],
        sha256: Sha256Hex,
    ) -> Generator[None]:
        with guard:
            entry = table.get(sha256)
            if entry is None:
                entry = _KeyLockEntry(lock=threading.Lock(), waiters=1)
                table[sha256] = entry
            else:
                entry.waiters += 1
        entry.lock.acquire()
        try:
            yield
        finally:
            entry.lock.release()
            with guard:
                entry.waiters -= 1
                if entry.waiters == 0:
                    del table[sha256]

    @contextmanager
    def _lock_blob(self, sha256: Sha256Hex) -> Generator[None]:
        with self._acquire_keyed_lock(self._blob_locks_guard, self._blob_locks, sha256):
            yield

    @contextmanager
    def _lock_verify_build(self, sha256: Sha256Hex) -> Generator[None]:
        with self._acquire_keyed_lock(self._verify_locks_guard, self._verify_locks, sha256):
            yield

    @property
    def root_dir(self) -> Path:
        return self._root

    @property
    def verified_hash_bytes_total(self) -> int:
        """Total bytes hashed by integrity verification paths (for telemetry & O(N) tests)."""
        with self._cache_lock:
            return self._verified_hash_bytes_total

    def _record_hashed_bytes(self, count: int) -> None:
        if count > 0:
            with self._cache_lock:
                self._verified_hash_bytes_total += count

    def _log_corruption_once(self, sha256: Sha256Hex, reason: str) -> None:
        should_log = False
        with self._cache_lock:
            if sha256 not in self._logged_corrupt:
                if len(self._logged_corrupt) >= _MAX_CORRUPT_LOG_ENTRIES:
                    self._logged_corrupt.clear()
                self._logged_corrupt.add(sha256)
                should_log = True
        if should_log:
            _LOGGER.warning("Blob integrity failure [BLOB_CORRUPTED] for %s: %s", sha256, reason)

    def _clear_corruption_log(self, sha256: Sha256Hex) -> None:
        with self._cache_lock:
            self._logged_corrupt.discard(sha256)

    def _cache_get(self, key: tuple[Sha256Hex, int, int]) -> tuple[bytes, ...] | None:
        with self._cache_lock:
            val = self._block_cache.get(key)
            if val is not None:
                self._block_cache.move_to_end(key)
            return val

    def _cache_put(self, key: tuple[Sha256Hex, int, int], digests: tuple[bytes, ...]) -> None:
        entry_bytes = len(digests) * _SHA256_DIGEST_BYTES
        if entry_bytes > self._max_cache_digest_bytes:
            return
        with self._cache_lock:
            prev = self._block_cache.pop(key, None)
            if prev is not None:
                self._cache_digest_bytes -= len(prev) * _SHA256_DIGEST_BYTES
            self._block_cache[key] = digests
            self._cache_digest_bytes += entry_bytes
            while (
                len(self._block_cache) > self._max_cache_entries
                or self._cache_digest_bytes > self._max_cache_digest_bytes
            ):
                _old_key, old_val = self._block_cache.popitem(last=False)
                self._cache_digest_bytes -= len(old_val) * _SHA256_DIGEST_BYTES

    def _cache_invalidate(self, sha256: Sha256Hex) -> None:
        with self._cache_lock:
            stale_keys = [k for k in self._block_cache if k[0] == sha256]
            for k in stale_keys:
                old_val = self._block_cache.pop(k)
                self._cache_digest_bytes -= len(old_val) * _SHA256_DIGEST_BYTES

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

    def _verify_file_and_build_blocks(
        self,
        path: Path,
        expected: Sha256Hex,
        *,
        expected_size: int | None = None,
        capture_range: tuple[int, int] | None = None,
    ) -> tuple[_VerifyStatus, tuple[bytes, ...] | None, bytes]:
        """Stream-verify a regular blob file on disk (O(N) IO, O(block_size + range) RAM).

        Populates the bounded fixed-block digest cache on success; logs corruption (deduped)
        and invalidates cache on mismatch without deleting the on-disk file.
        """
        block_size = self._verify_block_bytes
        try:
            with path.open("rb") as fp:
                st = os.fstat(fp.fileno())
                if not stat_mod.S_ISREG(st.st_mode):
                    raise DataIntegrityError(
                        f"Expected regular blob file: {path}",
                        code="BLOB_NOT_REGULAR",
                    )
                actual_size = int(st.st_size)
                if expected_size is not None and actual_size != expected_size:
                    self._cache_invalidate(expected)
                    self._log_corruption_once(
                        expected,
                        f"size mismatch (on_disk={actual_size}, expected={expected_size})",
                    )
                    return "corrupt", None, b""

                overall = hashlib.sha256()
                digests: list[bytes] = []
                captured_parts: list[bytes] = []
                cap_start, cap_end = capture_range if capture_range is not None else (0, 0)
                total_read = 0

                while True:
                    block = _read_exact_up_to(fp, block_size)
                    if not block:
                        break
                    block_start = total_read
                    block_len = len(block)
                    total_read += block_len
                    overall.update(block)
                    digests.append(hashlib.sha256(block).digest())
                    self._record_hashed_bytes(block_len)

                    if capture_range is not None:
                        ov_start = max(cap_start, block_start)
                        ov_end = min(cap_end, block_start + block_len)
                        if ov_start < ov_end:
                            captured_parts.append(
                                block[ov_start - block_start : ov_end - block_start]
                            )
        except FileNotFoundError:
            self._cache_invalidate(expected)
            return "missing", None, b""
        except IsADirectoryError:
            raise DataIntegrityError(
                f"Expected regular blob file but found directory: {path}",
                code="BLOB_IS_DIRECTORY",
            ) from None
        except PermissionError:
            if path.is_dir():
                raise DataIntegrityError(
                    f"Expected regular blob file but found directory: {path}",
                    code="BLOB_IS_DIRECTORY",
                ) from None
            raise

        if total_read != actual_size or (expected_size is not None and total_read != expected_size):
            self._cache_invalidate(expected)
            self._log_corruption_once(
                expected,
                f"file changed during verification (read={total_read}, stat={actual_size})",
            )
            return "corrupt", None, b""

        actual_digest = overall.hexdigest()
        if actual_digest != str(expected):
            self._cache_invalidate(expected)
            self._log_corruption_once(
                expected,
                f"SHA-256 mismatch (actual={actual_digest[:16]}...)",
            )
            return "corrupt", None, b""

        frozen_digests = tuple(digests)
        self._clear_corruption_log(expected)
        self._cache_put((expected, total_read, block_size), frozen_digests)
        return "ok", frozen_digests, b"".join(captured_parts)

    def _existing_matches_digest(
        self,
        path: Path,
        expected: Sha256Hex,
        *,
        expected_size: int | None = None,
    ) -> bool:
        """Stream-hash an existing blob file without loading its entire payload into RAM."""
        status, _, _ = self._verify_file_and_build_blocks(
            path,
            expected,
            expected_size=expected_size,
        )
        return status == "ok"

    def has(self, sha256: Sha256Hex) -> bool:
        """Fast O(1) metadata check: returns True iff a regular file exists at the blob path."""
        return self.stat_size(sha256) is not None

    def has_verified(
        self,
        sha256: Sha256Hex,
        *,
        expected_size: int | None = None,
    ) -> bool:
        """Full O(N) integrity check: regular file exists, matches optional size and SHA-256."""
        checked = validate_sha256(str(sha256))
        checked_size: int | None = None
        if expected_size is not None:
            try:
                checked_size = require_sqlite_non_neg_int(expected_size, "expected_size")
            except ValueError as exc:
                raise ValidationError(str(exc), code="INVALID_CHUNK_RANGE") from exc
        path = self.path_for(checked)
        status, _, _ = self._verify_file_and_build_blocks(
            path,
            checked,
            expected_size=checked_size,
        )
        return status == "ok"

    def stat_size(self, sha256: Sha256Hex) -> int | None:
        path = self.path_for(sha256)
        try:
            st = path.lstat()
        except FileNotFoundError:
            return None
        if not stat_mod.S_ISREG(st.st_mode):
            return None
        return int(st.st_size)

    def read_verified_chunk(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        length: int,
        expected_size: int,
    ) -> bytes | None:
        """Read an integrity-verified byte slice `[offset, offset + length)` using fixed-block digests.

        - Never trusts mtime/stat to skip content verification: every returned byte is covered
          by a SHA-256 verification of its enclosing fixed block(s) against digests derived from
          a verified full-file SHA-256 pass.
        - Avoids O(N^2) per-chunk full-file re-hashing on sequential downloads.
        - Returns None if the blob is missing or confirmed corrupted on disk (never deletes it).
        """
        checked = validate_sha256(str(sha256))
        try:
            checked_offset = require_sqlite_non_neg_int(offset, "offset")
            checked_length = require_sqlite_non_neg_int(length, "length")
            checked_expected = require_sqlite_non_neg_int(expected_size, "expected_size")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_CHUNK_RANGE") from exc
        if checked_length < 1:
            raise ValidationError(
                f"Chunk length must be >= 1, got {length!r}",
                code="INVALID_CHUNK_RANGE",
            )
        if checked_offset > checked_expected:
            raise ValidationError(
                f"Chunk offset {checked_offset} exceeds blob size {checked_expected}",
                code="BLOB_OFFSET_OUT_OF_RANGE",
            )

        path = self.path_for(checked)
        if checked_expected == 0:
            status, _, _ = self._verify_file_and_build_blocks(
                path,
                checked,
                expected_size=0,
            )
            return b"" if status == "ok" else None

        block_size = self._verify_block_bytes
        cache_key = (checked, checked_expected, block_size)

        if checked_offset == checked_expected:
            cached = self._cache_get(cache_key)
            if cached is None:
                with self._lock_verify_build(checked):
                    cached = self._cache_get(cache_key)
                    if cached is None:
                        status, _, _ = self._verify_file_and_build_blocks(
                            path,
                            checked,
                            expected_size=checked_expected,
                        )
                        return b"" if status == "ok" else None
            try:
                st = path.lstat()
            except FileNotFoundError:
                self._cache_invalidate(checked)
                return None
            if not stat_mod.S_ISREG(st.st_mode):
                if path.is_dir():
                    raise DataIntegrityError(
                        f"Expected regular blob file but found directory: {path}",
                        code="BLOB_IS_DIRECTORY",
                    )
                raise DataIntegrityError(
                    f"Expected regular blob file: {path}",
                    code="BLOB_NOT_REGULAR",
                )
            if int(st.st_size) != checked_expected:
                self._cache_invalidate(checked)
                self._log_corruption_once(
                    checked,
                    f"size mismatch at EOF (on_disk={st.st_size}, expected={checked_expected})",
                )
                return None
            return b""

        end = min(checked_expected, checked_offset + checked_length)
        cached = self._cache_get(cache_key)
        if cached is None:
            with self._lock_verify_build(checked):
                cached = self._cache_get(cache_key)
                if cached is None:
                    status, _, captured = self._verify_file_and_build_blocks(
                        path,
                        checked,
                        expected_size=checked_expected,
                        capture_range=(checked_offset, end),
                    )
                    if status != "ok":
                        return None
                    return captured

        first_block = checked_offset // block_size
        last_block = (end - 1) // block_size
        if last_block >= len(cached):
            self._cache_invalidate(checked)
            return None

        out_parts: list[bytes] = []
        try:
            with path.open("rb") as fp:
                st = os.fstat(fp.fileno())
                if not stat_mod.S_ISREG(st.st_mode):
                    raise DataIntegrityError(
                        f"Expected regular blob file: {path}",
                        code="BLOB_NOT_REGULAR",
                    )
                if int(st.st_size) != checked_expected:
                    self._cache_invalidate(checked)
                    self._log_corruption_once(
                        checked,
                        f"size mismatch during chunk read (on_disk={st.st_size}, "
                        f"expected={checked_expected})",
                    )
                    return None
                fp.seek(first_block * block_size)
                for block_idx in range(first_block, last_block + 1):
                    block_start = block_idx * block_size
                    expected_block_len = min(block_size, checked_expected - block_start)
                    block_bytes = _read_exact_up_to(fp, expected_block_len)
                    self._record_hashed_bytes(len(block_bytes))
                    if (
                        len(block_bytes) != expected_block_len
                        or hashlib.sha256(block_bytes).digest() != cached[block_idx]
                    ):
                        self._cache_invalidate(checked)
                        self._log_corruption_once(
                            checked,
                            f"block {block_idx} digest mismatch at offset {block_start}",
                        )
                        return None
                    ov_start = max(checked_offset, block_start)
                    ov_end = min(end, block_start + expected_block_len)
                    if ov_start < ov_end:
                        out_parts.append(block_bytes[ov_start - block_start : ov_end - block_start])
        except FileNotFoundError:
            self._cache_invalidate(checked)
            return None
        except IsADirectoryError:
            raise DataIntegrityError(
                f"Expected regular blob file but found directory: {path}",
                code="BLOB_IS_DIRECTORY",
            ) from None
        except PermissionError:
            if path.is_dir():
                raise DataIntegrityError(
                    f"Expected regular blob file but found directory: {path}",
                    code="BLOB_IS_DIRECTORY",
                ) from None
            raise

        return b"".join(out_parts)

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

    def _write_atomic_bytes_unlocked(
        self,
        target: Path,
        data: bytes,
        actual: Sha256Hex,
    ) -> None:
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

    def _cleanup_stale_partial_unlocked(self, sha256: Sha256Hex) -> None:
        part = self.partial_path_for(sha256)
        try:
            st = part.lstat()
        except FileNotFoundError:
            return
        if stat_mod.S_ISREG(st.st_mode):
            part.unlink(missing_ok=True)

    def _commit_ingest_temp(self, tmp: Path, actual: Sha256Hex) -> Sha256Hex:
        with self._lock_blob(actual):
            target = self.path_for(actual)
            if target.is_dir():
                raise DataIntegrityError(
                    f"Expected regular blob file but found directory: {target}",
                    code="BLOB_IS_DIRECTORY",
                )
            if self._existing_matches_digest(target, actual):
                self._cleanup_stale_partial_unlocked(actual)
                return actual
            target.parent.mkdir(parents=True, exist_ok=True)
            self._run_with_permission_retry(lambda: os.replace(tmp, target))
            self._cleanup_stale_partial_unlocked(actual)
            self._cache_invalidate(actual)
            self._clear_corruption_log(actual)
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
        with self._lock_blob(checked):
            part = self.partial_path_for(checked)
            return self._partial_size_unlocked(part)

    def reset_partial_if_oversized(
        self,
        sha256: Sha256Hex,
        *,
        expected_size: int,
    ) -> int:
        """Atomically inspect `.partial/<sha>.part` under lock, resetting to 0 if > expected_size."""
        checked = validate_sha256(str(sha256))
        try:
            checked_expected = require_sqlite_non_neg_int(expected_size, "expected_size")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_CHUNK_RANGE") from exc
        with self._lock_blob(checked):
            part = self.partial_path_for(checked)
            staged = self._partial_size_unlocked(part)
            if staged > checked_expected:
                part.unlink(missing_ok=True)
                return 0
            return staged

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

        with self._lock_blob(checked):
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
        with self._lock_blob(checked):
            part = self.partial_path_for(checked)
            if part.is_dir():
                raise DataIntegrityError(
                    f"Expected regular partial blob file but found directory: {part}",
                    code="BLOB_PARTIAL_INVALID",
                )
            part.unlink(missing_ok=True)

    def verify_partial(
        self,
        sha256: Sha256Hex,
        *,
        expected_total_size: int,
    ) -> Path | None:
        """Read-only verification of `.partial/<sha>.part` before acquiring any commit permit.

        Returns the verified `.part` path if `.bin` still needs replacement, or `None` if an
        intact `.bin` already exists on disk (idempotent fast path).
        """
        checked = validate_sha256(str(sha256))
        try:
            checked_total = require_sqlite_non_neg_int(expected_total_size, "expected_total_size")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_CHUNK_RANGE") from exc

        with self._lock_blob(checked):
            target = self.path_for(checked)
            if target.is_dir():
                raise DataIntegrityError(
                    f"Expected regular blob file but found directory: {target}",
                    code="BLOB_IS_DIRECTORY",
                )
            part = self.partial_path_for(checked)
            if part.is_dir():
                raise DataIntegrityError(
                    f"Expected regular partial blob file but found directory: {part}",
                    code="BLOB_PARTIAL_INVALID",
                )
            existing_status, _, _ = self._verify_file_and_build_blocks(
                target, checked, expected_size=checked_total
            )
            if existing_status == "ok":
                return None
            if checked_total == 0 and not part.exists():
                if sha256_bytes(b"") != checked:
                    raise DataIntegrityError(
                        f"Blob SHA-256 mismatch for empty payload: expected {checked}",
                        code="BLOB_HASH_MISMATCH",
                    )
                return part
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
            return part

    def install_staged_file(
        self,
        staged_path: Path,
        *,
        expected_sha256: Sha256Hex,
        expected_size: int,
        before_replace: Callable[[], AbstractContextManager[None]] | None = None,
    ) -> Sha256Hex:
        """Verify an external staged plaintext file (non-symlink) and atomically install it."""
        checked = validate_sha256(str(expected_sha256))
        try:
            checked_size = require_sqlite_non_neg_int(expected_size, "expected_size")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_CHUNK_RANGE") from exc
        if staged_path.is_symlink() or staged_path.is_junction():
            raise DataIntegrityError(
                f"Symlink staged file is forbidden: {staged_path}",
                code="BLOB_SYMLINK_FORBIDDEN",
            )
        try:
            with staged_path.open("rb") as fp:
                st = os.fstat(fp.fileno())
                if not stat_mod.S_ISREG(st.st_mode):
                    raise DataIntegrityError(
                        f"Expected regular staged file: {staged_path}",
                        code="BLOB_NOT_REGULAR",
                    )
                actual_size = int(st.st_size)
                actual_digest = hashlib.file_digest(fp, "sha256").hexdigest()
        except FileNotFoundError:
            raise DataIntegrityError(
                f"Missing staged blob file: {staged_path}",
                code="BLOB_STAGED_MISSING",
            ) from None
        if actual_size != checked_size:
            raise DataIntegrityError(
                f"Staged blob {checked} size {actual_size} != expected {checked_size}",
                code="BLOB_SIZE_MISMATCH",
            )
        if actual_digest != str(checked):
            raise DataIntegrityError(
                f"Staged blob SHA-256 mismatch: expected {checked}, got {actual_digest}",
                code="BLOB_HASH_MISMATCH",
            )

        with self._lock_blob(checked):
            target = self.path_for(checked)
            if target.is_dir():
                raise DataIntegrityError(
                    f"Expected regular blob file but found directory: {target}",
                    code="BLOB_IS_DIRECTORY",
                )
            existing_status, _, _ = self._verify_file_and_build_blocks(
                target, checked, expected_size=checked_size
            )
            if existing_status == "ok":
                self._cleanup_stale_partial_unlocked(checked)
                return checked
            target.parent.mkdir(parents=True, exist_ok=True)
            tmp = target.parent / f".{checked}.{uuid.uuid4().hex[:8]}.tmp"
            try:
                with staged_path.open("rb") as src, tmp.open("wb") as dst:
                    while chunk := src.read(262144):
                        dst.write(chunk)
                    dst.flush()
                    os.fsync(dst.fileno())
                replace_ctx = before_replace() if before_replace is not None else nullcontext()
                with replace_ctx:
                    self._run_with_permission_retry(lambda: os.replace(tmp, target))
            finally:
                tmp.unlink(missing_ok=True)
            self._cleanup_stale_partial_unlocked(checked)
            self._cache_invalidate(checked)
            self._clear_corruption_log(checked)
            post_status, _, _ = self._verify_file_and_build_blocks(
                target, checked, expected_size=checked_size
            )
            if post_status != "ok":
                raise DataIntegrityError(
                    f"Installed blob {checked} failed post-commit verification",
                    code="BLOB_CORRUPTED",
                )
            return checked

    def finalize_partial(
        self,
        sha256: Sha256Hex,
        *,
        expected_total_size: int,
        commit_permit_factory: Callable[[], AbstractContextManager[None]] | None = None,
    ) -> Sha256Hex:
        """Atomically ensure a verified blob exists at `.bin`, healing corrupt targets from `.part`.

        Under a single per-SHA lock:
        - If `.bin` already passes full size + SHA-256 verification: cleans up any redundant
          regular `.part` and returns idempotently.
        - Otherwise (missing or corrupt `.bin`): stream-verifies `.part` size & SHA-256,
          atomically replaces `.bin` (retaining healthy `.part` if `os.replace` raises
          PermissionError), and verifies the final on-disk `.bin` before reporting success.
        """
        checked = validate_sha256(str(sha256))
        try:
            checked_total = require_sqlite_non_neg_int(expected_total_size, "expected_total_size")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_CHUNK_RANGE") from exc

        with self._lock_blob(checked):
            target = self.path_for(checked)
            if target.is_dir():
                raise DataIntegrityError(
                    f"Expected regular blob file but found directory: {target}",
                    code="BLOB_IS_DIRECTORY",
                )

            part = self.partial_path_for(checked)
            if part.is_dir():
                raise DataIntegrityError(
                    f"Expected regular partial blob file but found directory: {part}",
                    code="BLOB_PARTIAL_INVALID",
                )

            # Healthy-target priority: idempotent duplicate finalize succeeds & drops stale .part.
            existing_status, _, _ = self._verify_file_and_build_blocks(
                target,
                checked,
                expected_size=checked_total,
            )
            if existing_status == "ok":
                part.unlink(missing_ok=True)
                return checked

            was_corrupt = existing_status == "corrupt"

            if checked_total == 0 and not part.exists():
                if sha256_bytes(b"") != checked:
                    raise DataIntegrityError(
                        f"Blob SHA-256 mismatch for empty payload: expected {checked}",
                        code="BLOB_HASH_MISMATCH",
                    )
                replace_ctx = (
                    commit_permit_factory() if commit_permit_factory is not None else nullcontext()
                )
                with replace_ctx:
                    self._write_atomic_bytes_unlocked(target, b"", checked)
                post_status, _, _ = self._verify_file_and_build_blocks(
                    target,
                    checked,
                    expected_size=0,
                )
                if post_status != "ok":
                    raise DataIntegrityError(
                        f"Finalized empty blob {checked} failed post-commit verification",
                        code="BLOB_CORRUPTED",
                    )
                if was_corrupt:
                    _LOGGER.info("Repaired corrupted empty blob %s atomically", checked)
                return checked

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

            target.parent.mkdir(parents=True, exist_ok=True)
            # Keep verified `.part` intact if os.replace fails due to transient file lock so
            # the next finalize attempt can retry without re-uploading all chunks.
            replace_ctx = (
                commit_permit_factory() if commit_permit_factory is not None else nullcontext()
            )
            with replace_ctx:
                self._run_with_permission_retry(lambda: os.replace(part, target))
            self._cache_invalidate(checked)

            post_status, _, _ = self._verify_file_and_build_blocks(
                target,
                checked,
                expected_size=checked_total,
            )
            if post_status != "ok":
                raise DataIntegrityError(
                    f"Finalized blob {checked} failed post-commit verification",
                    code="BLOB_CORRUPTED",
                )
            if was_corrupt:
                _LOGGER.info(
                    "Repaired corrupted blob %s atomically (%d bytes)",
                    checked,
                    checked_total,
                )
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
        with self._lock_blob(actual):
            target = self.path_for(actual)
            if target.is_dir():
                raise DataIntegrityError(
                    f"Expected regular blob file but found directory: {target}",
                    code="BLOB_IS_DIRECTORY",
                )
            # Skip rewrite if an intact verified copy already exists (streaming hash, zero 2x RAM);
            # heal automatically if bitrot altered the on-disk file.
            if self._existing_matches_digest(target, actual, expected_size=len(data)):
                self._cleanup_stale_partial_unlocked(actual)
                return actual

            self._write_atomic_bytes_unlocked(target, data, actual)
            self._cleanup_stale_partial_unlocked(actual)
            self._cache_invalidate(actual)
            self._clear_corruption_log(actual)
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
