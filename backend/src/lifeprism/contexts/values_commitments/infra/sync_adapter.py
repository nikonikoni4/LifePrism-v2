from __future__ import annotations

import sqlite3
from collections.abc import Callable, Iterator
from dataclasses import replace
from typing import cast

from lifeprism.contexts.values_commitments.domain import (
    Commitment,
    CommitmentStatus,
    CoreValue,
    ScenarioKind,
    ValueFilament,
    ValueScenario,
)
from lifeprism.shared import (
    InstanceId,
    SyncRow,
    TableApplyOutcome,
    UtcTimestamp,
    ValidationError,
    merge_lww_row,
    require_identifier,
    require_sqlite_non_neg_int,
)

_VALUE_KEYS = frozenset(
    {
        "roman",
        "keyword",
        "english",
        "essence",
        "accent",
        "halo_rgb",
        "world_x",
        "world_y",
        "world_z",
        "mobile_x",
        "mobile_y",
        "sort_order",
    }
)
_SCENARIO_KEYS = frozenset(
    {"value_id", "kind", "context", "commitment", "practice", "quadrant", "sort_order"}
)
_FILAMENT_KEYS = frozenset({"from_value_id", "to_value_id", "tension"})
_COMMITMENT_KEYS = frozenset({"content", "value_label", "status", "status_note"})


def _req_str(row: SyncRow, table: str, key: str) -> str:
    val = row.payload.get(key)
    if not isinstance(val, str):
        raise ValidationError(
            f"{table}.{key} must be str, got {type(val).__name__}",
            code="INVALID_SYNC_ROW",
        )
    return val


def _req_int(row: SyncRow, table: str, key: str) -> int:
    val = row.payload.get(key)
    if isinstance(val, bool) or not isinstance(val, int):
        raise ValidationError(
            f"{table}.{key} must be int, got {type(val).__name__}",
            code="INVALID_SYNC_ROW",
        )
    return val


def _req_float(row: SyncRow, table: str, key: str) -> float:
    val = row.payload.get(key)
    if isinstance(val, bool) or not isinstance(val, (int, float)):
        raise ValidationError(
            f"{table}.{key} must be float, got {type(val).__name__}",
            code="INVALID_SYNC_ROW",
        )
    return float(val)


# ==================== CoreValueSyncAdapter ====================


def _value_to_sync_row(item: CoreValue) -> SyncRow:
    return SyncRow(
        table="core_values",
        pk=item.id,
        payload={
            "roman": item.roman,
            "keyword": item.keyword,
            "english": item.english,
            "essence": item.essence,
            "accent": item.accent,
            "halo_rgb": item.halo_rgb,
            "world_x": item.world_x,
            "world_y": item.world_y,
            "world_z": item.world_z,
            "mobile_x": item.mobile_x,
            "mobile_y": item.mobile_y,
            "sort_order": item.sort_order,
        },
        created_at=item.created_at,
        updated_at=item.updated_at,
        updated_by=item.updated_by,
        deleted_at=item.deleted_at,
        received_from_peer=item.received_from_peer,
        sync_seq=item.sync_seq,
    )


def _sync_row_to_value(row: SyncRow) -> CoreValue:
    if row.table != "core_values" or frozenset(row.payload.keys()) != _VALUE_KEYS:
        raise ValidationError("Invalid core_values SyncRow", code="INVALID_SYNC_ROW")
    return CoreValue(
        id=row.pk,
        roman=_req_str(row, "core_values", "roman"),
        keyword=_req_str(row, "core_values", "keyword"),
        english=_req_str(row, "core_values", "english"),
        essence=_req_str(row, "core_values", "essence"),
        accent=_req_str(row, "core_values", "accent"),
        halo_rgb=_req_str(row, "core_values", "halo_rgb"),
        world_x=_req_float(row, "core_values", "world_x"),
        world_y=_req_float(row, "core_values", "world_y"),
        world_z=_req_float(row, "core_values", "world_z"),
        mobile_x=_req_float(row, "core_values", "mobile_x"),
        mobile_y=_req_float(row, "core_values", "mobile_y"),
        sort_order=_req_int(row, "core_values", "sort_order"),
        created_at=row.created_at,
        updated_at=row.updated_at,
        updated_by=row.updated_by,
        deleted_at=row.deleted_at,
        received_from_peer=row.received_from_peer,
        sync_seq=row.sync_seq,
    )


def _sql_to_value(row: sqlite3.Row) -> CoreValue:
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


def _upsert_value(conn: sqlite3.Connection, stored: CoreValue) -> None:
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
            created_at         = excluded.created_at,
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
            str(stored.received_from_peer) if stored.received_from_peer is not None else None,
            stored.sync_seq,
        ),
    )


class CoreValueSyncAdapter:
    @property
    def table_name(self) -> str:
        return "core_values"

    @property
    def apply_order(self) -> int:
        return 40

    def extract_changes(
        self,
        conn: sqlite3.Connection,
        since_seq: int,
        target_peer_id: InstanceId,
    ) -> tuple[SyncRow, ...]:
        checked_since = require_sqlite_non_neg_int(since_seq, "since_seq")
        peer_str = require_identifier(str(target_peer_id), "target_peer_id")
        rows = conn.execute(
            """
            SELECT * FROM core_values
            WHERE sync_seq > ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            (checked_since, peer_str),
        ).fetchall()
        return tuple(_value_to_sync_row(_sql_to_value(r)) for r in rows)

    def iter_changes(
        self,
        conn: sqlite3.Connection,
        *,
        since_seq: int,
        upper_seq: int,
        target_peer_id: InstanceId,
    ) -> Iterator[SyncRow]:
        checked_since = require_sqlite_non_neg_int(since_seq, "since_seq")
        checked_upper = require_sqlite_non_neg_int(upper_seq, "upper_seq")
        peer_str = require_identifier(str(target_peer_id), "target_peer_id")
        cur = conn.execute(
            """
            SELECT * FROM core_values
            WHERE sync_seq > ?
              AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            (checked_since, checked_upper, peer_str),
        )
        try:
            while True:
                r = cur.fetchone()
                if r is None:
                    break
                yield _value_to_sync_row(_sql_to_value(r))
        finally:
            cur.close()

    def validate_row(self, row: SyncRow) -> None:
        _sync_row_to_value(row)

    def apply_row(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        peer_instance_id: InstanceId,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        remote_entity = _sync_row_to_value(row)
        remote_row = _value_to_sync_row(remote_entity)
        existing = conn.execute(
            "SELECT * FROM core_values WHERE id = ?",
            (remote_entity.id,),
        ).fetchone()
        local_row = _value_to_sync_row(_sql_to_value(existing)) if existing is not None else None
        merged_row, changed = merge_lww_row(local_row, remote_row, peer_instance_id)
        if not changed:
            return TableApplyOutcome(mutated=0, generated_local_merges=0)
        seq = next_sync_seq()
        merged_entity = replace(_sync_row_to_value(merged_row), sync_seq=seq)
        _upsert_value(conn, merged_entity)
        return TableApplyOutcome(
            mutated=1,
            generated_local_merges=1 if merged_entity.received_from_peer is None else 0,
            changed_keys_by_table={"core_values": frozenset({merged_entity.id})},
        )


# ==================== ValueScenarioSyncAdapter ====================


def _scenario_to_sync_row(item: ValueScenario) -> SyncRow:
    return SyncRow(
        table="value_scenarios",
        pk=item.id,
        payload={
            "value_id": item.value_id,
            "kind": item.kind,
            "context": item.context,
            "commitment": item.commitment,
            "practice": item.practice,
            "quadrant": item.quadrant,
            "sort_order": item.sort_order,
        },
        created_at=item.created_at,
        updated_at=item.updated_at,
        updated_by=item.updated_by,
        deleted_at=item.deleted_at,
        received_from_peer=item.received_from_peer,
        sync_seq=item.sync_seq,
    )


def _sync_row_to_scenario(row: SyncRow) -> ValueScenario:
    if row.table != "value_scenarios" or frozenset(row.payload.keys()) != _SCENARIO_KEYS:
        raise ValidationError("Invalid value_scenarios SyncRow", code="INVALID_SYNC_ROW")
    return ValueScenario(
        id=row.pk,
        value_id=_req_str(row, "value_scenarios", "value_id"),
        kind=cast(ScenarioKind, _req_str(row, "value_scenarios", "kind")),
        context=_req_str(row, "value_scenarios", "context"),
        commitment=_req_str(row, "value_scenarios", "commitment"),
        practice=_req_str(row, "value_scenarios", "practice"),
        quadrant=_req_int(row, "value_scenarios", "quadrant"),
        sort_order=_req_int(row, "value_scenarios", "sort_order"),
        created_at=row.created_at,
        updated_at=row.updated_at,
        updated_by=row.updated_by,
        deleted_at=row.deleted_at,
        received_from_peer=row.received_from_peer,
        sync_seq=row.sync_seq,
    )


def _sql_to_scenario(row: sqlite3.Row) -> ValueScenario:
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


def _upsert_scenario(conn: sqlite3.Connection, stored: ValueScenario) -> None:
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
            created_at         = excluded.created_at,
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
            str(stored.received_from_peer) if stored.received_from_peer is not None else None,
            stored.sync_seq,
        ),
    )


class ValueScenarioSyncAdapter:
    @property
    def table_name(self) -> str:
        return "value_scenarios"

    @property
    def apply_order(self) -> int:
        return 42

    def extract_changes(
        self,
        conn: sqlite3.Connection,
        since_seq: int,
        target_peer_id: InstanceId,
    ) -> tuple[SyncRow, ...]:
        checked_since = require_sqlite_non_neg_int(since_seq, "since_seq")
        peer_str = require_identifier(str(target_peer_id), "target_peer_id")
        rows = conn.execute(
            """
            SELECT * FROM value_scenarios
            WHERE sync_seq > ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            (checked_since, peer_str),
        ).fetchall()
        return tuple(_scenario_to_sync_row(_sql_to_scenario(r)) for r in rows)

    def iter_changes(
        self,
        conn: sqlite3.Connection,
        *,
        since_seq: int,
        upper_seq: int,
        target_peer_id: InstanceId,
    ) -> Iterator[SyncRow]:
        checked_since = require_sqlite_non_neg_int(since_seq, "since_seq")
        checked_upper = require_sqlite_non_neg_int(upper_seq, "upper_seq")
        peer_str = require_identifier(str(target_peer_id), "target_peer_id")
        cur = conn.execute(
            """
            SELECT * FROM value_scenarios
            WHERE sync_seq > ?
              AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            (checked_since, checked_upper, peer_str),
        )
        try:
            while True:
                r = cur.fetchone()
                if r is None:
                    break
                yield _scenario_to_sync_row(_sql_to_scenario(r))
        finally:
            cur.close()

    def validate_row(self, row: SyncRow) -> None:
        _sync_row_to_scenario(row)

    def apply_row(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        peer_instance_id: InstanceId,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        remote_entity = _sync_row_to_scenario(row)
        remote_row = _scenario_to_sync_row(remote_entity)
        existing = conn.execute(
            "SELECT * FROM value_scenarios WHERE id = ?",
            (remote_entity.id,),
        ).fetchone()
        local_row = (
            _scenario_to_sync_row(_sql_to_scenario(existing)) if existing is not None else None
        )
        merged_row, changed = merge_lww_row(local_row, remote_row, peer_instance_id)
        if not changed:
            return TableApplyOutcome(mutated=0, generated_local_merges=0)
        seq = next_sync_seq()
        merged_entity = replace(_sync_row_to_scenario(merged_row), sync_seq=seq)
        _upsert_scenario(conn, merged_entity)
        return TableApplyOutcome(
            mutated=1,
            generated_local_merges=1 if merged_entity.received_from_peer is None else 0,
            changed_keys_by_table={"value_scenarios": frozenset({merged_entity.id})},
        )


# ==================== ValueFilamentSyncAdapter ====================


def _filament_to_sync_row(item: ValueFilament) -> SyncRow:
    return SyncRow(
        table="value_filaments",
        pk=item.id,
        payload={
            "from_value_id": item.from_value_id,
            "to_value_id": item.to_value_id,
            "tension": item.tension,
        },
        created_at=item.created_at,
        updated_at=item.updated_at,
        updated_by=item.updated_by,
        deleted_at=item.deleted_at,
        received_from_peer=item.received_from_peer,
        sync_seq=item.sync_seq,
    )


def _sync_row_to_filament(row: SyncRow) -> ValueFilament:
    if row.table != "value_filaments" or frozenset(row.payload.keys()) != _FILAMENT_KEYS:
        raise ValidationError("Invalid value_filaments SyncRow", code="INVALID_SYNC_ROW")
    return ValueFilament(
        id=row.pk,
        from_value_id=_req_str(row, "value_filaments", "from_value_id"),
        to_value_id=_req_str(row, "value_filaments", "to_value_id"),
        tension=_req_float(row, "value_filaments", "tension"),
        created_at=row.created_at,
        updated_at=row.updated_at,
        updated_by=row.updated_by,
        deleted_at=row.deleted_at,
        received_from_peer=row.received_from_peer,
        sync_seq=row.sync_seq,
    )


def _sql_to_filament(row: sqlite3.Row) -> ValueFilament:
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


def _upsert_filament(conn: sqlite3.Connection, stored: ValueFilament) -> None:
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
            created_at         = excluded.created_at,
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
            str(stored.received_from_peer) if stored.received_from_peer is not None else None,
            stored.sync_seq,
        ),
    )


class ValueFilamentSyncAdapter:
    @property
    def table_name(self) -> str:
        return "value_filaments"

    @property
    def apply_order(self) -> int:
        return 44

    def extract_changes(
        self,
        conn: sqlite3.Connection,
        since_seq: int,
        target_peer_id: InstanceId,
    ) -> tuple[SyncRow, ...]:
        checked_since = require_sqlite_non_neg_int(since_seq, "since_seq")
        peer_str = require_identifier(str(target_peer_id), "target_peer_id")
        rows = conn.execute(
            """
            SELECT * FROM value_filaments
            WHERE sync_seq > ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            (checked_since, peer_str),
        ).fetchall()
        return tuple(_filament_to_sync_row(_sql_to_filament(r)) for r in rows)

    def iter_changes(
        self,
        conn: sqlite3.Connection,
        *,
        since_seq: int,
        upper_seq: int,
        target_peer_id: InstanceId,
    ) -> Iterator[SyncRow]:
        checked_since = require_sqlite_non_neg_int(since_seq, "since_seq")
        checked_upper = require_sqlite_non_neg_int(upper_seq, "upper_seq")
        peer_str = require_identifier(str(target_peer_id), "target_peer_id")
        cur = conn.execute(
            """
            SELECT * FROM value_filaments
            WHERE sync_seq > ?
              AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            (checked_since, checked_upper, peer_str),
        )
        try:
            while True:
                r = cur.fetchone()
                if r is None:
                    break
                yield _filament_to_sync_row(_sql_to_filament(r))
        finally:
            cur.close()

    def validate_row(self, row: SyncRow) -> None:
        _sync_row_to_filament(row)

    def apply_row(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        peer_instance_id: InstanceId,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        remote_entity = _sync_row_to_filament(row)
        remote_row = _filament_to_sync_row(remote_entity)
        existing = conn.execute(
            "SELECT * FROM value_filaments WHERE id = ?",
            (remote_entity.id,),
        ).fetchone()
        local_row = (
            _filament_to_sync_row(_sql_to_filament(existing)) if existing is not None else None
        )
        merged_row, changed = merge_lww_row(local_row, remote_row, peer_instance_id)
        if not changed:
            return TableApplyOutcome(mutated=0, generated_local_merges=0)
        seq = next_sync_seq()
        merged_entity = replace(_sync_row_to_filament(merged_row), sync_seq=seq)
        _upsert_filament(conn, merged_entity)
        return TableApplyOutcome(
            mutated=1,
            generated_local_merges=1 if merged_entity.received_from_peer is None else 0,
            changed_keys_by_table={"value_filaments": frozenset({merged_entity.id})},
        )


# ==================== CommitmentSyncAdapter ====================


def _commitment_to_sync_row(item: Commitment) -> SyncRow:
    return SyncRow(
        table="commitments",
        pk=item.id,
        payload={
            "content": item.content,
            "value_label": item.value_label,
            "status": item.status,
            "status_note": item.status_note,
        },
        created_at=item.created_at,
        updated_at=item.updated_at,
        updated_by=item.updated_by,
        deleted_at=item.deleted_at,
        received_from_peer=item.received_from_peer,
        sync_seq=item.sync_seq,
    )


def _sync_row_to_commitment(row: SyncRow) -> Commitment:
    if row.table != "commitments" or frozenset(row.payload.keys()) != _COMMITMENT_KEYS:
        raise ValidationError("Invalid commitments SyncRow", code="INVALID_SYNC_ROW")
    return Commitment(
        id=row.pk,
        content=_req_str(row, "commitments", "content"),
        value_label=_req_str(row, "commitments", "value_label"),
        status=cast(CommitmentStatus, _req_str(row, "commitments", "status")),
        status_note=_req_str(row, "commitments", "status_note"),
        created_at=row.created_at,
        updated_at=row.updated_at,
        updated_by=row.updated_by,
        deleted_at=row.deleted_at,
        received_from_peer=row.received_from_peer,
        sync_seq=row.sync_seq,
    )


def _sql_to_commitment(row: sqlite3.Row) -> Commitment:
    return Commitment(
        id=str(row["id"]),
        content=str(row["content"]),
        value_label=str(row["value_label"]),
        status=cast(CommitmentStatus, str(row["status"])),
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


def _upsert_commitment(conn: sqlite3.Connection, stored: Commitment) -> None:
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
            created_at         = excluded.created_at,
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
            str(stored.received_from_peer) if stored.received_from_peer is not None else None,
            stored.sync_seq,
        ),
    )


class CommitmentSyncAdapter:
    @property
    def table_name(self) -> str:
        return "commitments"

    @property
    def apply_order(self) -> int:
        return 46

    def extract_changes(
        self,
        conn: sqlite3.Connection,
        since_seq: int,
        target_peer_id: InstanceId,
    ) -> tuple[SyncRow, ...]:
        checked_since = require_sqlite_non_neg_int(since_seq, "since_seq")
        peer_str = require_identifier(str(target_peer_id), "target_peer_id")
        rows = conn.execute(
            """
            SELECT * FROM commitments
            WHERE sync_seq > ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            (checked_since, peer_str),
        ).fetchall()
        return tuple(_commitment_to_sync_row(_sql_to_commitment(r)) for r in rows)

    def iter_changes(
        self,
        conn: sqlite3.Connection,
        *,
        since_seq: int,
        upper_seq: int,
        target_peer_id: InstanceId,
    ) -> Iterator[SyncRow]:
        checked_since = require_sqlite_non_neg_int(since_seq, "since_seq")
        checked_upper = require_sqlite_non_neg_int(upper_seq, "upper_seq")
        peer_str = require_identifier(str(target_peer_id), "target_peer_id")
        cur = conn.execute(
            """
            SELECT * FROM commitments
            WHERE sync_seq > ?
              AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            (checked_since, checked_upper, peer_str),
        )
        try:
            while True:
                r = cur.fetchone()
                if r is None:
                    break
                yield _commitment_to_sync_row(_sql_to_commitment(r))
        finally:
            cur.close()

    def validate_row(self, row: SyncRow) -> None:
        _sync_row_to_commitment(row)

    def apply_row(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        peer_instance_id: InstanceId,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        remote_entity = _sync_row_to_commitment(row)
        remote_row = _commitment_to_sync_row(remote_entity)
        existing = conn.execute(
            "SELECT * FROM commitments WHERE id = ?",
            (remote_entity.id,),
        ).fetchone()
        local_row = (
            _commitment_to_sync_row(_sql_to_commitment(existing)) if existing is not None else None
        )
        merged_row, changed = merge_lww_row(local_row, remote_row, peer_instance_id)
        if not changed:
            return TableApplyOutcome(mutated=0, generated_local_merges=0)
        seq = next_sync_seq()
        merged_entity = replace(_sync_row_to_commitment(merged_row), sync_seq=seq)
        _upsert_commitment(conn, merged_entity)
        return TableApplyOutcome(
            mutated=1,
            generated_local_merges=1 if merged_entity.received_from_peer is None else 0,
            changed_keys_by_table={"commitments": frozenset({merged_entity.id})},
        )
