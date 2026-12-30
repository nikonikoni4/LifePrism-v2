from __future__ import annotations

import sqlite3

from lifeprism.contexts.sync.domain.devices import (
    KnownDevice,
    validate_device_platform,
)
from lifeprism.infra.db import Database
from lifeprism.shared import InstanceId, UtcTimestamp

_LOCAL_DEVICE_NAME_KEY = "device_name"


def _row_to_known_device(row: sqlite3.Row) -> KnownDevice:
    return KnownDevice(
        scope=str(row["scope"]),
        instance_id=InstanceId(str(row["instance_id"])),
        display_name=str(row["display_name"]),
        platform=validate_device_platform(str(row["platform"])),
        last_seen_at=(
            UtcTimestamp(str(row["last_seen_at"])) if row["last_seen_at"] is not None else None
        ),
        updated_at=UtcTimestamp(str(row["updated_at"])),
    )


class SqliteKnownDeviceRepository:
    """Explicit-SQL local-only repository for `local_meta['device_name']` and `sync_known_devices`."""

    def __init__(self, db: Database) -> None:
        self._db = db

    def get_local_device_name(self) -> str | None:
        with self._db.read() as conn:
            row = conn.execute(
                "SELECT value FROM local_meta WHERE key = ?",
                (_LOCAL_DEVICE_NAME_KEY,),
            ).fetchone()
        return str(row["value"]) if row is not None else None

    def set_local_device_name(self, name: str) -> None:
        with self._db.transaction() as conn:
            conn.execute(
                """
                INSERT INTO local_meta(key, value) VALUES (?, ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value
                """,
                (_LOCAL_DEVICE_NAME_KEY, name),
            )

    def upsert_known_device(self, device: KnownDevice) -> KnownDevice:
        with self._db.transaction() as conn:
            conn.execute(
                """
                INSERT INTO sync_known_devices(
                    scope, instance_id, display_name, platform, last_seen_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(scope, instance_id) DO UPDATE SET
                    display_name = excluded.display_name,
                    platform = excluded.platform,
                    last_seen_at = COALESCE(excluded.last_seen_at, sync_known_devices.last_seen_at),
                    updated_at = excluded.updated_at
                """,
                (
                    device.scope,
                    str(device.instance_id),
                    device.display_name,
                    device.platform,
                    str(device.last_seen_at) if device.last_seen_at is not None else None,
                    str(device.updated_at),
                ),
            )
        return device

    def list_known_devices(self, *, scope: str | None = None) -> list[KnownDevice]:
        with self._db.read() as conn:
            if scope is None:
                rows = conn.execute(
                    """
                    SELECT scope, instance_id, display_name, platform, last_seen_at, updated_at
                    FROM sync_known_devices
                    ORDER BY updated_at DESC, instance_id ASC
                    """
                ).fetchall()
            else:
                rows = conn.execute(
                    """
                    SELECT scope, instance_id, display_name, platform, last_seen_at, updated_at
                    FROM sync_known_devices
                    WHERE scope = ?
                    ORDER BY updated_at DESC, instance_id ASC
                    """,
                    (scope,),
                ).fetchall()
        return [_row_to_known_device(r) for r in rows]
