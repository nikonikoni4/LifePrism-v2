from __future__ import annotations

import os
import stat as stat_mod
import time
import uuid
from collections.abc import Callable
from pathlib import Path

from lifeprism.contexts.diary.domain import (
    BackupFileSnapshot,
    DiskDiaryFile,
    DiskFileStat,
    MirrorInvalidTargetError,
    normalize_diary_content,
)
from lifeprism.shared import LocalDate, parse_local_date, sha256_bytes, sha256_text


def _validate_single_filename(name: str, field_name: str) -> str:
    if (
        not name
        or name != name.strip()
        or "/" in name
        or "\\" in name
        or name in {".", ".."}
        or Path(name).name != name
    ):
        raise ValueError(f"Invalid {field_name}: {name!r}")
    return name


class LocalDiaryFileStore:
    """Windows local .md file adapter storing diaries at <diary_dir>/YYYY/MM/YYYY-MM-DD.md.

    Implements M2+ capture-and-no-overwrite publishing using a private same-volume recovery
    directory outside <diary_dir> so external editors/tools never index backup files.
    """

    def __init__(
        self,
        diary_dir: Path,
        *,
        backup_dir: Path | None = None,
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
        resolved_backup = (
            backup_dir.expanduser().resolve()
            if backup_dir is not None
            else (self._root.parent / ".lifeprism-mirror-recovery").resolve()
        )
        self._backup_root = resolved_backup
        self._backup_root.mkdir(parents=True, exist_ok=True)
        self._replace_retries = replace_retries
        self._retry_base_delay_s = retry_base_delay_s
        self._retry_sleep = retry_sleep

    @property
    def root_dir(self) -> Path:
        return self._root

    @property
    def backup_dir(self) -> Path:
        return self._backup_root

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

    def _rename_no_replace(self, src: Path, dst: Path) -> None:
        """Atomically rename src -> dst, failing with FileExistsError if dst already exists.

        Never falls back to os.replace(). On Windows os.rename() rejects existing destinations;
        on POSIX os.link() provides atomic no-overwrite creation followed by unlinking src.
        """
        if os.name == "nt":
            self._run_with_permission_retry(lambda: os.rename(src, dst))
            return

        def _posix_no_replace() -> None:
            os.link(src, dst)
            src.unlink(missing_ok=True)

        self._run_with_permission_retry(_posix_no_replace)

    def path_for_date(self, diary_date: LocalDate) -> Path:
        valid = parse_local_date(str(diary_date))
        year, month, _ = str(valid).split("-")
        target = (self._root / year / month / f"{valid}.md").resolve()
        if not target.is_relative_to(self._root):
            raise ValueError(f"Diary path escaped root directory: {target}")
        return target

    def backup_path_for(self, backup_filename: str) -> Path:
        safe_name = _validate_single_filename(backup_filename, "backup_filename")
        target = (self._backup_root / safe_name).resolve()
        if not target.is_relative_to(self._backup_root):
            raise ValueError(f"Backup path escaped recovery directory: {target}")
        return target

    def _staged_path_for(self, diary_date: LocalDate, staged_name: str) -> Path:
        safe_name = _validate_single_filename(staged_name, "staged_name")
        parent = self.path_for_date(diary_date).parent
        target = (parent / safe_name).resolve()
        if not target.is_relative_to(self._root):
            raise ValueError(f"Staged path escaped root directory: {target}")
        return target

    def stat(self, diary_date: LocalDate) -> DiskFileStat | None:
        path = self.path_for_date(diary_date)
        try:
            st = path.lstat()
        except FileNotFoundError:
            return None
        if stat_mod.S_ISLNK(st.st_mode) or not stat_mod.S_ISREG(st.st_mode):
            raise MirrorInvalidTargetError(
                f"Mirror target path is not a regular file for {diary_date}"
            )
        return DiskFileStat(mtime_ns=st.st_mtime_ns, file_size=st.st_size)

    def read(self, diary_date: LocalDate) -> DiskDiaryFile:
        path = self.path_for_date(diary_date)
        try:
            lstat = path.lstat()
        except FileNotFoundError:
            return DiskDiaryFile(
                exists=False,
                content_md="",
                content_hash="",
                mtime_ns=0,
                file_size=0,
                raw_sha256="",
            )
        if stat_mod.S_ISLNK(lstat.st_mode) or not stat_mod.S_ISREG(lstat.st_mode):
            raise MirrorInvalidTargetError(
                f"Mirror target path is not a regular file for {diary_date}"
            )
        try:
            with path.open("rb") as fp:
                st = os.fstat(fp.fileno())
                if not stat_mod.S_ISREG(st.st_mode):
                    raise MirrorInvalidTargetError(
                        f"Mirror target path is not a regular file for {diary_date}"
                    )
                raw = fp.read()
        except FileNotFoundError:
            return DiskDiaryFile(
                exists=False,
                content_md="",
                content_hash="",
                mtime_ns=0,
                file_size=0,
                raw_sha256="",
            )
        except IsADirectoryError as exc:
            raise MirrorInvalidTargetError(
                f"Mirror target path is a directory for {diary_date}"
            ) from exc
        except PermissionError as exc:
            if path.is_dir():
                raise MirrorInvalidTargetError(
                    f"Mirror target path is a directory for {diary_date}"
                ) from exc
            raise
        raw_sha = str(sha256_bytes(raw))
        text = normalize_diary_content(raw.decode("utf-8-sig"))
        return DiskDiaryFile(
            exists=True,
            content_md=text,
            content_hash=str(sha256_text(text)),
            mtime_ns=st.st_mtime_ns,
            file_size=st.st_size,
            raw_sha256=raw_sha,
        )

    def write_staged_temp(self, diary_date: LocalDate, content_md: str) -> tuple[str, DiskFileStat]:
        path = self.path_for_date(diary_date)
        path.parent.mkdir(parents=True, exist_ok=True)
        payload = normalize_diary_content(content_md).encode("utf-8")
        staged_name = f".{path.name}.{uuid.uuid4().hex[:8]}.tmp"
        tmp = path.parent / staged_name
        try:
            with tmp.open("wb") as fp:
                fp.write(payload)
                fp.flush()
                os.fsync(fp.fileno())
                st = os.fstat(fp.fileno())
        except BaseException:
            tmp.unlink(missing_ok=True)
            raise
        return staged_name, DiskFileStat(mtime_ns=st.st_mtime_ns, file_size=st.st_size)

    def cleanup_staged_temp(self, diary_date: LocalDate, staged_name: str) -> None:
        tmp = self._staged_path_for(diary_date, staged_name)
        if tmp.exists():
            tmp.unlink(missing_ok=True)

    def capture_target_to_backup(self, diary_date: LocalDate, backup_filename: str) -> bool:
        target = self.path_for_date(diary_date)
        backup = self.backup_path_for(backup_filename)
        backup.parent.mkdir(parents=True, exist_ok=True)
        try:
            lstat = target.lstat()
        except FileNotFoundError:
            return False
        if stat_mod.S_ISLNK(lstat.st_mode) or not stat_mod.S_ISREG(lstat.st_mode):
            raise MirrorInvalidTargetError(
                f"Mirror target path is not a regular file for {diary_date}"
            )
        if backup.exists():
            raise FileExistsError(f"Backup file already exists: {backup_filename}")
        try:
            self._rename_no_replace(target, backup)
        except FileNotFoundError:
            return False
        return True

    def publish_staged_no_replace(self, diary_date: LocalDate, staged_name: str) -> DiskFileStat:
        target = self.path_for_date(diary_date)
        target.parent.mkdir(parents=True, exist_ok=True)
        staged = self._staged_path_for(diary_date, staged_name)
        self._rename_no_replace(staged, target)
        st = target.stat()
        return DiskFileStat(mtime_ns=st.st_mtime_ns, file_size=st.st_size)

    def restore_backup_no_replace(
        self, diary_date: LocalDate, backup_filename: str
    ) -> DiskFileStat:
        target = self.path_for_date(diary_date)
        target.parent.mkdir(parents=True, exist_ok=True)
        backup = self.backup_path_for(backup_filename)
        self._rename_no_replace(backup, target)
        st = target.stat()
        return DiskFileStat(mtime_ns=st.st_mtime_ns, file_size=st.st_size)

    def read_backup(self, backup_filename: str) -> BackupFileSnapshot:
        backup = self.backup_path_for(backup_filename)
        try:
            with backup.open("rb") as fp:
                st = os.fstat(fp.fileno())
                if not stat_mod.S_ISREG(st.st_mode):
                    raise MirrorInvalidTargetError(
                        f"Backup file is not a regular file: {backup_filename}"
                    )
                raw = fp.read()
        except FileNotFoundError:
            return BackupFileSnapshot(exists=False, filename=backup_filename)
        return BackupFileSnapshot(
            exists=True,
            filename=backup_filename,
            raw_bytes=raw,
            raw_sha256=str(sha256_bytes(raw)),
            mtime_ns=st.st_mtime_ns,
            file_size=st.st_size,
        )

    def delete_backup(self, backup_filename: str) -> None:
        backup = self.backup_path_for(backup_filename)
        self._run_with_permission_retry(lambda: backup.unlink(missing_ok=True))

    def list_backups(self) -> list[str]:
        if not self._backup_root.is_dir():
            return []
        found: list[str] = []
        for entry in self._backup_root.iterdir():
            if entry.is_symlink() or not entry.is_file():
                continue
            if entry.suffix == ".bak":
                found.append(entry.name)
        return sorted(found)

    def remove_if_exists(self, diary_date: LocalDate) -> None:
        """Direct file removal helper for external-delete simulation in tests."""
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
                    if md.is_symlink() or md.suffix != ".md":
                        continue
                    try:
                        valid = parse_local_date(md.stem)
                    except ValueError:
                        continue
                    if md.resolve() == self.path_for_date(valid):
                        found.append(valid)
        return sorted(set(found))
