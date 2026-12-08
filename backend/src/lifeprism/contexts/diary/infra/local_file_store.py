from __future__ import annotations

import os
import uuid
from pathlib import Path

from lifeprism.contexts.diary.domain import DiskDiaryFile
from lifeprism.shared import LocalDate, parse_local_date, sha256_text


class LocalDiaryFileStore:
    """Windows local .md file adapter storing diaries at <diary_dir>/YYYY/MM/YYYY-MM-DD.md."""

    def __init__(self, diary_dir: Path) -> None:
        self._root = diary_dir.expanduser().resolve()
        self._root.mkdir(parents=True, exist_ok=True)

    @property
    def root_dir(self) -> Path:
        return self._root

    def path_for_date(self, diary_date: LocalDate) -> Path:
        valid = parse_local_date(str(diary_date))
        year, month, _ = str(valid).split("-")
        target = (self._root / year / month / f"{valid}.md").resolve()
        if not target.is_relative_to(self._root):
            raise ValueError(f"Diary path escaped root directory: {target}")
        return target

    def stat_mtime_ns(self, diary_date: LocalDate) -> int | None:
        path = self.path_for_date(diary_date)
        if not path.is_file():
            return None
        return path.stat().st_mtime_ns

    def read(self, diary_date: LocalDate) -> DiskDiaryFile:
        path = self.path_for_date(diary_date)
        if not path.is_file():
            return DiskDiaryFile(exists=False, content_md="", content_hash="", mtime_ns=0)
        stat_res = path.stat()
        text = path.read_bytes().decode("utf-8-sig")
        return DiskDiaryFile(
            exists=True,
            content_md=text,
            content_hash=str(sha256_text(text)),
            mtime_ns=stat_res.st_mtime_ns,
        )

    def write_atomic(self, diary_date: LocalDate, content_md: str) -> int:
        path = self.path_for_date(diary_date)
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.parent / f".{path.name}.{uuid.uuid4().hex[:8]}.tmp"
        try:
            tmp.write_bytes(content_md.encode("utf-8"))
            os.replace(tmp, path)
        finally:
            if tmp.exists():
                tmp.unlink(missing_ok=True)
        return path.stat().st_mtime_ns

    def remove_if_exists(self, diary_date: LocalDate) -> None:
        path = self.path_for_date(diary_date)
        if path.is_file():
            path.unlink()

    def list_dates(self) -> list[LocalDate]:
        found: list[LocalDate] = []
        for md in self._root.rglob("*.md"):
            if not md.is_file():
                continue
            try:
                found.append(parse_local_date(md.stem))
            except ValueError:
                continue
        return sorted(set(found))
