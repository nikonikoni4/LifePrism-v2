from __future__ import annotations

import os
import stat as stat_mod
import time
import uuid
from collections.abc import Callable
from pathlib import Path

from lifeprism.contexts.diary.domain import (
    DiskDiaryFile,
    DiskFileStat,
    normalize_diary_content,
)
from lifeprism.shared import LocalDate, parse_local_date, sha256_text


class LocalDiaryFileStore:
    """Windows local .md file adapter storing diaries at <diary_dir>/YYYY/MM/YYYY-MM-DD.md."""

    def __init__(
        self,
        diary_dir: Path,
        *,
        replace_retries: int = 4,
        retry_base_delay_s: float = 0.02,
        retry_sleep: Callable[[float], None] = time.sleep,
    ) -> None:
        if isinstance(replace_retries, bool) or replace_retries < 1:
            raise ValueError("replace_retries must be an int >= 1 (not bool)")
        if isinstance(retry_base_delay_s, bool) or retry_base_delay_s < 0:
            raise ValueError("retry_base_delay_s must be >= 0")
        self._root = diary_dir.expanduser().resolve()
        self._root.mkdir(parents=True, exist_ok=True)
        self._replace_retries = replace_retries
        self._retry_base_delay_s = retry_base_delay_s
        self._retry_sleep = retry_sleep

    @property
    def root_dir(self) -> Path:
        return self._root

    def _run_with_permission_retry(self, op: Callable[[], None]) -> None:
        """Retry transient Windows PermissionError (Defender/Obsidian/OneDrive lock) with backoff."""
        for attempt in range(self._replace_retries):
            try:
                op()
                return
            except PermissionError:
                if attempt + 1 >= self._replace_retries:
                    raise
                self._retry_sleep(self._retry_base_delay_s * (2**attempt))

    def path_for_date(self, diary_date: LocalDate) -> Path:
        valid = parse_local_date(str(diary_date))
        year, month, _ = str(valid).split("-")
        target = (self._root / year / month / f"{valid}.md").resolve()
        if not target.is_relative_to(self._root):
            raise ValueError(f"Diary path escaped root directory: {target}")
        return target

    def stat(self, diary_date: LocalDate) -> DiskFileStat | None:
        path = self.path_for_date(diary_date)
        try:
            st = path.stat()
        except FileNotFoundError:
            return None
        if not stat_mod.S_ISREG(st.st_mode):
            return None
        return DiskFileStat(mtime_ns=st.st_mtime_ns, file_size=st.st_size)

    def read(self, diary_date: LocalDate) -> DiskDiaryFile:
        path = self.path_for_date(diary_date)
        try:
            with path.open("rb") as fp:
                st = os.fstat(fp.fileno())
                if not stat_mod.S_ISREG(st.st_mode):
                    return DiskDiaryFile(
                        exists=False, content_md="", content_hash="", mtime_ns=0, file_size=0
                    )
                raw = fp.read()
        except (FileNotFoundError, IsADirectoryError):
            return DiskDiaryFile(
                exists=False, content_md="", content_hash="", mtime_ns=0, file_size=0
            )
        except PermissionError:
            # On Windows, opening a directory in binary mode raises PermissionError (Errno 13).
            if path.is_dir():
                return DiskDiaryFile(
                    exists=False, content_md="", content_hash="", mtime_ns=0, file_size=0
                )
            raise
        text = normalize_diary_content(raw.decode("utf-8-sig"))
        return DiskDiaryFile(
            exists=True,
            content_md=text,
            content_hash=str(sha256_text(text)),
            mtime_ns=st.st_mtime_ns,
            file_size=st.st_size,
        )

    def write_atomic(self, diary_date: LocalDate, content_md: str) -> DiskFileStat:
        path = self.path_for_date(diary_date)
        path.parent.mkdir(parents=True, exist_ok=True)
        payload = normalize_diary_content(content_md).encode("utf-8")
        tmp = path.parent / f".{path.name}.{uuid.uuid4().hex[:8]}.tmp"
        try:
            with tmp.open("wb") as fp:
                fp.write(payload)
                fp.flush()
                st = os.fstat(fp.fileno())
            self._run_with_permission_retry(lambda: os.replace(tmp, path))
        finally:
            if tmp.exists():
                tmp.unlink(missing_ok=True)
        return DiskFileStat(mtime_ns=st.st_mtime_ns, file_size=st.st_size)

    def remove_if_exists(self, diary_date: LocalDate) -> None:
        path = self.path_for_date(diary_date)
        self._run_with_permission_retry(lambda: path.unlink(missing_ok=True))

    def list_dates(self) -> list[LocalDate]:
        """Scan strictly canonical <root>/YYYY/MM/YYYY-MM-DD.md paths (ignoring stray files/symlinks)."""
        found: list[LocalDate] = []
        if not self._root.is_dir():
            return found
        for year_dir in self._root.iterdir():
            if year_dir.is_symlink() or not year_dir.is_dir():
                continue
            if len(year_dir.name) != 4 or not year_dir.name.isdigit():
                continue
            for month_dir in year_dir.iterdir():
                if month_dir.is_symlink() or not month_dir.is_dir():
                    continue
                if len(month_dir.name) != 2 or not month_dir.name.isdigit():
                    continue
                for md in month_dir.iterdir():
                    if md.is_symlink() or md.suffix != ".md" or not md.is_file():
                        continue
                    try:
                        valid = parse_local_date(md.stem)
                    except ValueError:
                        continue
                    if md.resolve() == self.path_for_date(valid):
                        found.append(valid)
        return sorted(set(found))
