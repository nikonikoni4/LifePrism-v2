from __future__ import annotations

import contextlib
import ctypes
import errno
import logging
import os
import sys
import threading
from pathlib import Path
from types import TracebackType
from typing import Self

from lifeprism.infra.config.settings import canonical_path_key

_LOGGER = logging.getLogger(__name__)

_IN_PROCESS_LOCK_GUARD = threading.Lock()
_IN_PROCESS_LOCK_KEYS: set[str] = set()


class DataDirLockedError(RuntimeError):
    """Raised immediately when another active backend instance holds the data directory lock."""


if sys.platform == "win32":
    import msvcrt

    _LOCKFILE_FAIL_IMMEDIATELY = 0x00000001
    _LOCKFILE_EXCLUSIVE_LOCK = 0x00000002
    _ERROR_SHARING_VIOLATION = 32
    _ERROR_LOCK_VIOLATION = 33

    class _WinOverlapped(ctypes.Structure):
        _fields_ = [
            ("Internal", ctypes.c_void_p),
            ("InternalHigh", ctypes.c_void_p),
            ("Offset", ctypes.c_uint32),
            ("OffsetHigh", ctypes.c_uint32),
            ("hEvent", ctypes.c_void_p),
        ]

    _KERNEL32 = ctypes.WinDLL("kernel32", use_last_error=True)
    _KERNEL32.LockFileEx.argtypes = [
        ctypes.c_void_p,
        ctypes.c_uint32,
        ctypes.c_uint32,
        ctypes.c_uint32,
        ctypes.c_uint32,
        ctypes.POINTER(_WinOverlapped),
    ]
    _KERNEL32.LockFileEx.restype = ctypes.c_int
    _KERNEL32.UnlockFileEx.argtypes = [
        ctypes.c_void_p,
        ctypes.c_uint32,
        ctypes.c_uint32,
        ctypes.c_uint32,
        ctypes.POINTER(_WinOverlapped),
    ]
    _KERNEL32.UnlockFileEx.restype = ctypes.c_int

    def _os_try_lock_exclusive(fd: int) -> bool:
        handle = msvcrt.get_osfhandle(fd)
        overlapped = _WinOverlapped()
        ctypes.set_last_error(0)
        ok = _KERNEL32.LockFileEx(
            ctypes.c_void_p(handle),
            _LOCKFILE_EXCLUSIVE_LOCK | _LOCKFILE_FAIL_IMMEDIATELY,
            0,
            1,
            0,
            ctypes.byref(overlapped),
        )
        if ok:
            return True
        last_err = ctypes.get_last_error()
        if last_err in (_ERROR_LOCK_VIOLATION, _ERROR_SHARING_VIOLATION):
            return False
        raise OSError(None, f"LockFileEx failed with Win32 error {last_err}", None, last_err)

    def _os_unlock_exclusive(fd: int) -> None:
        handle = msvcrt.get_osfhandle(fd)
        overlapped = _WinOverlapped()
        ctypes.set_last_error(0)
        ok = _KERNEL32.UnlockFileEx(
            ctypes.c_void_p(handle),
            0,
            1,
            0,
            ctypes.byref(overlapped),
        )
        if not ok:
            last_err = ctypes.get_last_error()
            _LOGGER.warning("UnlockFileEx returned Win32 error %s during lock release", last_err)
else:
    import fcntl

    _POSIX_CONTENTION_ERRNOS = frozenset({errno.EACCES, errno.EAGAIN, errno.EWOULDBLOCK})

    def _os_try_lock_exclusive(fd: int) -> bool:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except BlockingIOError:
            return False
        except OSError as exc:
            if exc.errno in _POSIX_CONTENTION_ERRNOS:
                return False
            raise

    def _os_unlock_exclusive(fd: int) -> None:
        try:
            fcntl.flock(fd, fcntl.LOCK_UN)
        except OSError as exc:
            _LOGGER.warning("flock(LOCK_UN) returned errno %s during lock release", exc.errno)


class DataDirLock:
    """OS-backed non-blocking exclusive lock guarding a single backend data directory.

    - Prevents concurrent SQLite / Markdown mirror mutation across processes or overlapping restarts.
    - Strictly relies on kernel lock ownership (auto-released immediately on crash/exit), NEVER on
      lock-file existence or stale-timestamp heuristic deletion.
    """

    def __init__(self, lock_path: Path) -> None:
        self._lock_path = lock_path
        self._key = canonical_path_key(lock_path)
        self._fd: int | None = None
        self._state_lock = threading.Lock()

    @property
    def lock_path(self) -> Path:
        return self._lock_path

    @property
    def is_held(self) -> bool:
        with self._state_lock:
            return self._fd is not None

    @classmethod
    def acquire(cls, lock_path: Path) -> DataDirLock:
        lock = cls(lock_path)
        lock._acquire_now()
        return lock

    def _acquire_now(self) -> None:
        self._lock_path.parent.mkdir(parents=True, exist_ok=True)
        with _IN_PROCESS_LOCK_GUARD:
            if self._key in _IN_PROCESS_LOCK_KEYS:
                raise DataDirLockedError(
                    f"Data directory is already locked by an active instance: {self._lock_path.parent}"
                )
            _IN_PROCESS_LOCK_KEYS.add(self._key)

        fd: int | None = None
        try:
            fd = os.open(str(self._lock_path), os.O_CREAT | os.O_RDWR, 0o600)
            if not _os_try_lock_exclusive(fd):
                raise DataDirLockedError(
                    f"Data directory is already locked by another process: {self._lock_path.parent}"
                )
            with self._state_lock:
                self._fd = fd
                fd = None
        except BaseException:
            if fd is not None:
                with contextlib.suppress(OSError):
                    os.close(fd)
            with _IN_PROCESS_LOCK_GUARD:
                _IN_PROCESS_LOCK_KEYS.discard(self._key)
            raise

    def release(self) -> None:
        with self._state_lock:
            fd = self._fd
            self._fd = None
        if fd is None:
            return
        try:
            with contextlib.suppress(OSError):
                _os_unlock_exclusive(fd)
            with contextlib.suppress(OSError):
                os.close(fd)
        finally:
            with _IN_PROCESS_LOCK_GUARD:
                _IN_PROCESS_LOCK_KEYS.discard(self._key)

    def __enter__(self) -> Self:
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc: BaseException | None,
        tb: TracebackType | None,
    ) -> None:
        self.release()
