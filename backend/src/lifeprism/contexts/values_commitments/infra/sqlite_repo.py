from __future__ import annotations

import sqlite3
from dataclasses import replace
from typing import Literal, cast

from lifeprism.contexts.values_commitments.domain import (
    Commitment,
    CommitmentStatus,
    CoreValue,
    ScenarioKind,
    ValueFilament,
    ValueScenario,
)
from lifeprism.infra.db import Database
from lifeprism.shared import InstanceId, UtcTimestamp


def _row_to_value(row: sqlite3.Row) -> CoreValue:
    return CoreValue(
        id=str(row["id"]),
        roman=str(row["roman"]),
        keyword=str(row["keyword"]),
        english=str(row["english"]),
        essence=str(row["essence"]),
        accent=str(row["accent"]),
        halo_rgb=str(row["halo_rgb"]),
        world_x=float(row["world_x"]),
        world_y=float(row["world_y"]),
        world_z=float(row["world_z"]),
        mobile_x=float(row["mobile_x"]),
        mobile_y=float(row["mobile_y"]),
        sort_order=int(row["sort_order"]),
        created_at=UtcTimestamp(str(row["created_at"])),
        updated_at=UtcTimestamp(str(row["updated_at"])),
        updated_by=InstanceId(str(row["updated_by"])),
        deleted_at=UtcTimestamp(str(row["deleted_at"])) if row["deleted_at"] is not None else None,
        received_from_peer=(
            InstanceId(str(row["received_from_peer"]))
            if row["received_from_peer"] is not None
            else None
        ),
        sync_seq=int(row["sync_seq"]),
    )


def _row_to_scenario(row: sqlite3.Row) -> ValueScenario:
    return ValueScenario(
        id=str(row["id"]),
        value_id=str(row["value_id"]),
        kind=cast(ScenarioKind, str(row["kind"])),
        context=str(row["context"]),
        commitment=str(row["commitment"]),
        practice=str(row["practice"]),
        quadrant=int(row["quadrant"]),
        sort_order=int(row["sort_order"]),
        created_at=UtcTimestamp(str(row["created_at"])),
        updated_at=UtcTimestamp(str(row["updated_at"])),
        updated_by=InstanceId(str(row["updated_by"])),
        deleted_at=UtcTimestamp(str(row["deleted_at"])) if row["deleted_at"] is not None else None,
        received_from_peer=(
            InstanceId(str(row["received_from_peer"]))
            if row["received_from_peer"] is not None
            else None
        ),
        sync_seq=int(row["sync_seq"]),
    )


def _row_to_filament(row: sqlite3.Row) -> ValueFilament:
    return ValueFilament(
        id=str(row["id"]),
        from_value_id=str(row["from_value_id"]),
        to_value_id=str(row["to_value_id"]),
        tension=float(row["tension"]),
        created_at=UtcTimestamp(str(row["created_at"])),
        updated_at=UtcTimestamp(str(row["updated_at"])),
        updated_by=InstanceId(str(row["updated_by"])),
        deleted_at=UtcTimestamp(str(row["deleted_at"])) if row["deleted_at"] is not None else None,
        received_from_peer=(
            InstanceId(str(row["received_from_peer"]))
            if row["received_from_peer"] is not None
            else None
        ),
        sync_seq=int(row["sync_seq"]),
    )


def _row_to_commitment(row: sqlite3.Row) -> Commitment:
    return Commitment(
        id=str(row["id"]),
        content=str(row["content"]),
        value_label=str(row["value_label"]),
        status=cast(Literal["active", "completed", "archived"], str(row["status"])),
        status_note=str(row["status_note"]),
        created_at=UtcTimestamp(str(row["created_at"])),
        updated_at=UtcTimestamp(str(row["updated_at"])),
        updated_by=InstanceId(str(row["updated_by"])),
        deleted_at=UtcTimestamp(str(row["deleted_at"])) if row["deleted_at"] is not None else None,
        received_from_peer=(
            InstanceId(str(row["received_from_peer"]))
            if row["received_from_peer"] is not None
            else None
        ),
        sync_seq=int(row["sync_seq"]),
    )


class SqliteValuesRepository:
    def __init__(self, db: Database) -> None:
        self._db = db

    def get_meta(self, key: str) -> str | None:
        with self._db.read() as conn:
            row = conn.execute("SELECT value FROM local_meta WHERE key = ?", (key,)).fetchone()
        return str(row["value"]) if row is not None else None

    def set_meta(self, key: str, value: str) -> None:
        with self._db.transaction() as conn:
            conn.execute(
                """
                INSERT INTO local_meta (key, value) VALUES (?, ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value
                """,
                (key, value),
            )

    def count_all_values(self) -> int:
        with self._db.read() as conn:
            row = conn.execute("SELECT COUNT(*) AS cnt FROM core_values").fetchone()
        return int(row["cnt"]) if row is not None else 0

    def list_values(self) -> list[CoreValue]:
        with self._db.read() as conn:
            rows = conn.execute(
                """
                SELECT * FROM core_values
                WHERE deleted_at IS NULL
                ORDER BY sort_order ASC, created_at ASC, id ASC
                """
            ).fetchall()
        return [_row_to_value(r) for r in rows]

    def get_value(self, value_id: str) -> CoreValue | None:
        with self._db.read() as conn:
            row = conn.execute(
                "SELECT * FROM core_values WHERE id = ?",
                (value_id,),
            ).fetchone()
        return _row_to_value(row) if row is not None else None

    def save_value(self, item: CoreValue) -> CoreValue:
        with self._db.transaction() as conn:
            seq = self._db.next_sync_seq()
            stored = replace(item, sync_seq=seq)
            conn.execute(
                """
                INSERT INTO core_values (
                    id, roman, keyword, english, essence, accent, halo_rgb,
                    world_x, world_y, world_z, mobile_x, mobile_y, sort_order,
                    created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    roman              = excluded.roman,
                    keyword            = excluded.keyword,
                    english            = excluded.english,
                    essence            = excluded.essence,
                    accent             = excluded.accent,
                    halo_rgb           = excluded.halo_rgb,
                    world_x            = excluded.world_x,
                    world_y            = excluded.world_y,
                    world_z            = excluded.world_z,
                    mobile_x           = excluded.mobile_x,
                    mobile_y           = excluded.mobile_y,
                    sort_order         = excluded.sort_order,
                    updated_at         = excluded.updated_at,
                    updated_by         = excluded.updated_by,
                    deleted_at         = excluded.deleted_at,
                    received_from_peer = excluded.received_from_peer,
                    sync_seq           = excluded.sync_seq
                """,
                (
                    stored.id,
                    stored.roman,
                    stored.keyword,
                    stored.english,
                    stored.essence,
                    stored.accent,
                    stored.halo_rgb,
                    stored.world_x,
                    stored.world_y,
                    stored.world_z,
                    stored.mobile_x,
                    stored.mobile_y,
                    stored.sort_order,
                    str(stored.created_at),
                    str(stored.updated_at),
                    str(stored.updated_by),
                    str(stored.deleted_at) if stored.deleted_at is not None else None,
                    str(stored.received_from_peer)
                    if stored.received_from_peer is not None
                    else None,
                    stored.sync_seq,
                ),
            )
            return stored

    def list_scenarios(self, *, value_id: str | None = None) -> list[ValueScenario]:
        with self._db.read() as conn:
            if value_id is not None:
                rows = conn.execute(
                    """
                    SELECT * FROM value_scenarios
                    WHERE deleted_at IS NULL AND value_id = ?
                    ORDER BY sort_order ASC, created_at ASC, id ASC
                    """,
                    (value_id,),
                ).fetchall()
            else:
                rows = conn.execute(
                    """
                    SELECT * FROM value_scenarios
                    WHERE deleted_at IS NULL
                    ORDER BY sort_order ASC, created_at ASC, id ASC
                    """
                ).fetchall()
        return [_row_to_scenario(r) for r in rows]

    def get_scenario(self, scenario_id: str) -> ValueScenario | None:
        with self._db.read() as conn:
            row = conn.execute(
                "SELECT * FROM value_scenarios WHERE id = ?",
                (scenario_id,),
            ).fetchone()
        return _row_to_scenario(row) if row is not None else None

    def save_scenario(self, item: ValueScenario) -> ValueScenario:
        with self._db.transaction() as conn:
            seq = self._db.next_sync_seq()
            stored = replace(item, sync_seq=seq)
            conn.execute(
                """
                INSERT INTO value_scenarios (
                    id, value_id, kind, context, commitment, practice, quadrant, sort_order,
                    created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    value_id           = excluded.value_id,
                    kind               = excluded.kind,
                    context            = excluded.context,
                    commitment         = excluded.commitment,
                    practice           = excluded.practice,
                    quadrant           = excluded.quadrant,
                    sort_order         = excluded.sort_order,
                    updated_at         = excluded.updated_at,
                    updated_by         = excluded.updated_by,
                    deleted_at         = excluded.deleted_at,
                    received_from_peer = excluded.received_from_peer,
                    sync_seq           = excluded.sync_seq
                """,
                (
                    stored.id,
                    stored.value_id,
                    stored.kind,
                    stored.context,
                    stored.commitment,
                    stored.practice,
                    stored.quadrant,
                    stored.sort_order,
                    str(stored.created_at),
                    str(stored.updated_at),
                    str(stored.updated_by),
                    str(stored.deleted_at) if stored.deleted_at is not None else None,
                    str(stored.received_from_peer)
                    if stored.received_from_peer is not None
                    else None,
                    stored.sync_seq,
                ),
            )
            return stored

    def list_filaments(self) -> list[ValueFilament]:
        with self._db.read() as conn:
            rows = conn.execute(
                """
                SELECT * FROM value_filaments
                WHERE deleted_at IS NULL
                ORDER BY created_at ASC, id ASC
                """
            ).fetchall()
        return [_row_to_filament(r) for r in rows]

    def get_filament(self, filament_id: str) -> ValueFilament | None:
        with self._db.read() as conn:
            row = conn.execute(
                "SELECT * FROM value_filaments WHERE id = ?",
                (filament_id,),
            ).fetchone()
        return _row_to_filament(row) if row is not None else None

    def save_filament(self, item: ValueFilament) -> ValueFilament:
        with self._db.transaction() as conn:
            seq = self._db.next_sync_seq()
            stored = replace(item, sync_seq=seq)
            conn.execute(
                """
                INSERT INTO value_filaments (
                    id, from_value_id, to_value_id, tension,
                    created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    from_value_id      = excluded.from_value_id,
                    to_value_id        = excluded.to_value_id,
                    tension            = excluded.tension,
                    updated_at         = excluded.updated_at,
                    updated_by         = excluded.updated_by,
                    deleted_at         = excluded.deleted_at,
                    received_from_peer = excluded.received_from_peer,
                    sync_seq           = excluded.sync_seq
                """,
                (
                    stored.id,
                    stored.from_value_id,
                    stored.to_value_id,
                    stored.tension,
                    str(stored.created_at),
                    str(stored.updated_at),
                    str(stored.updated_by),
                    str(stored.deleted_at) if stored.deleted_at is not None else None,
                    str(stored.received_from_peer)
                    if stored.received_from_peer is not None
                    else None,
                    stored.sync_seq,
                ),
            )
            return stored


class SqliteCommitmentRepository:
    def __init__(self, db: Database) -> None:
        self._db = db

    def list_commitments(
        self,
        *,
        status: CommitmentStatus | None = None,
    ) -> list[Commitment]:
        with self._db.read() as conn:
            if status is not None:
                rows = conn.execute(
                    """
                    SELECT * FROM commitments
                    WHERE deleted_at IS NULL AND status = ?
                    ORDER BY created_at DESC, id DESC
                    """,
                    (status,),
                ).fetchall()
            else:
                rows = conn.execute(
                    """
                    SELECT * FROM commitments
                    WHERE deleted_at IS NULL
                    ORDER BY created_at DESC, id DESC
                    """
                ).fetchall()
        return [_row_to_commitment(r) for r in rows]

    def get_commitment(self, commitment_id: str) -> Commitment | None:
        with self._db.read() as conn:
            row = conn.execute(
                "SELECT * FROM commitments WHERE id = ?",
                (commitment_id,),
            ).fetchone()
        return _row_to_commitment(row) if row is not None else None

    def save_commitment(self, item: Commitment) -> Commitment:
        with self._db.transaction() as conn:
            seq = self._db.next_sync_seq()
            stored = replace(item, sync_seq=seq)
            conn.execute(
                """
                INSERT INTO commitments (
                    id, content, value_label, status, status_note,
                    created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    content            = excluded.content,
                    value_label        = excluded.value_label,
                    status             = excluded.status,
                    status_note        = excluded.status_note,
                    updated_at         = excluded.updated_at,
                    updated_by         = excluded.updated_by,
                    deleted_at         = excluded.deleted_at,
                    received_from_peer = excluded.received_from_peer,
                    sync_seq           = excluded.sync_seq
                """,
                (
                    stored.id,
                    stored.content,
                    stored.value_label,
                    stored.status,
                    stored.status_note,
                    str(stored.created_at),
                    str(stored.updated_at),
                    str(stored.updated_by),
                    str(stored.deleted_at) if stored.deleted_at is not None else None,
                    str(stored.received_from_peer)
                    if stored.received_from_peer is not None
                    else None,
                    stored.sync_seq,
                ),
            )
            return stored
