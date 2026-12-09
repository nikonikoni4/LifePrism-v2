from __future__ import annotations

from datetime import datetime, timedelta
from typing import Literal

from lifeprism.contexts.diary.domain.entities import (
    DiaryEntry,
    DiaryMirrorState,
    DiskDiaryFile,
)
from lifeprism.shared import epoch_ns_to_utc, parse_utc_us

# Allow small positive OS clock jitter on local files while preventing wildly future file
# mtimes (e.g. year 2035 from ZIP/USB) from winning conflicts or poisoning monotonic HLC.
MAX_EXTERNAL_MTIME_FUTURE_SKEW = timedelta(seconds=5)

MirrorAction = Literal[
    "noop",
    "db_to_file",
    "db_delete_to_file",
    "file_to_db",
    "file_delete_to_db",
    "aligned_same_content",
    "external_edit_beats_delete",
    "db_edit_beats_file_delete",
    "conflict_file_wins",
    "conflict_db_wins",
]


def safe_disk_mtime_utc(mtime_ns: int, *, now_utc: datetime | None = None) -> datetime:
    """Convert raw file mtime_ns to a safe UTC datetime bounded against future clock poisoning."""
    clamp_max = (now_utc + MAX_EXTERNAL_MTIME_FUTURE_SKEW) if now_utc is not None else None
    return epoch_ns_to_utc(mtime_ns, clamp_max=clamp_max)


def decide_mirror_action(
    *,
    db_entry: DiaryEntry | None,
    disk_file: DiskDiaryFile,
    mirror_state: DiaryMirrorState | None,
    now_utc: datetime | None = None,
) -> MirrorAction:
    """Pure domain policy deciding how Windows .md file and SQLite diary reconcile.

    Zero disk/DB IO so all 10 branches can be exhaustively unit-tested in milliseconds.
    """
    db_active = db_entry is not None and not db_entry.is_deleted
    db_hash = db_entry.content_hash if (db_entry is not None and db_active) else ""

    mirrored_exists = mirror_state.mirrored_exists if mirror_state is not None else False
    mirrored_hash = mirror_state.last_mirrored_hash if mirror_state is not None else ""

    db_changed = (db_active != mirrored_exists) or (db_hash != mirrored_hash)
    disk_changed = (disk_file.exists != mirrored_exists) or (
        disk_file.content_hash != mirrored_hash
    )

    if not db_changed and not disk_changed:
        return "noop"

    if db_changed and not disk_changed:
        return "db_to_file" if db_active else "db_delete_to_file"

    if disk_changed and not db_changed:
        return "file_to_db" if disk_file.exists else "file_delete_to_db"

    # Both DB and disk diverged since last mirror baseline
    if db_active == disk_file.exists and db_hash == disk_file.content_hash:
        return "aligned_same_content"

    if not db_active and disk_file.exists:
        # DB soft-deleted while external editor wrote content -> external edit wins (zero loss)
        return "external_edit_beats_delete"

    if db_active and not disk_file.exists:
        # DB active edit while external file vanished -> active DB wins (zero loss)
        return "db_edit_beats_file_delete"

    if db_entry is None:
        raise RuntimeError("Unreachable: both-active mirror branch requires non-None db_entry")
    disk_dt = safe_disk_mtime_utc(disk_file.mtime_ns, now_utc=now_utc)
    db_dt = parse_utc_us(db_entry.updated_at)
    return "conflict_file_wins" if disk_dt > db_dt else "conflict_db_wins"
