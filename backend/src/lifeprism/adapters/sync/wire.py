from __future__ import annotations

import json

from pydantic import BaseModel, ConfigDict, Field, StrictBool, StrictFloat, StrictInt, StrictStr

from lifeprism.contexts.sync.domain import (
    MAX_MISSING_BLOBS_BATCH,
    ClaimedPairing,
    PushAck,
    SyncChangesBatch,
    SyncChangesPage,
    SyncHello,
)
from lifeprism.shared import InstanceId, SyncRow, SyncScalar, UtcTimestamp, ValidationError

StrictWireScalar = StrictBool | StrictInt | StrictFloat | StrictStr | None

_STRICT_WIRE_CONFIG = ConfigDict(extra="forbid", allow_inf_nan=False)


class PairClaimRequest(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    pair_code: StrictStr = Field(min_length=1, max_length=256)
    display_name: StrictStr = Field(min_length=1, max_length=128)
    client_instance_id: StrictStr = Field(min_length=1, max_length=128)


class PairClaimResponse(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    peer_id: StrictStr
    peer_instance_id: StrictStr
    display_name: StrictStr
    bearer_token: StrictStr
    host_instance_id: StrictStr
    protocol_version: StrictInt
    created_at: StrictStr

    @classmethod
    def from_domain(cls, claimed: ClaimedPairing) -> PairClaimResponse:
        return cls(
            peer_id=claimed.peer.peer_id,
            peer_instance_id=str(claimed.peer.peer_instance_id),
            display_name=claimed.peer.display_name,
            bearer_token=claimed.bearer_token,
            host_instance_id=str(claimed.host_instance_id),
            protocol_version=claimed.protocol_version,
            created_at=str(claimed.peer.created_at),
        )


class SyncHelloWire(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    instance_id: StrictStr
    protocol_version: StrictInt
    current_sync_seq: StrictInt
    server_time_utc: StrictStr
    registered_tables: list[StrictStr]


class SyncRowWire(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    table: StrictStr
    pk: StrictStr
    payload: dict[StrictStr, StrictWireScalar]
    created_at: StrictStr
    updated_at: StrictStr
    updated_by: StrictStr
    deleted_at: StrictStr | None = None
    received_from_peer: StrictStr | None = None
    sync_seq: StrictInt = 0


class SyncChangesBatchWire(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    from_instance_id: StrictStr
    max_seq: StrictInt
    tables: dict[StrictStr, list[SyncRowWire]]
    has_more: StrictBool = False


class SyncChangesPageWire(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    from_instance_id: StrictStr
    max_seq: StrictInt
    upper_seq: StrictInt
    current_seq: StrictInt
    tables: dict[StrictStr, list[SyncRowWire]]
    has_more: StrictBool = False


class PushAckWire(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    host_instance_id: StrictStr
    acked_client_seq: StrictInt
    mutated: StrictInt
    host_current_seq: StrictInt
    requires_repull: StrictBool = False


class MissingBlobsRequest(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    sha256_list: list[StrictStr] = Field(max_length=MAX_MISSING_BLOBS_BATCH)


class MissingBlobsResponse(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    missing: list[StrictStr]


class BlobUploadOffsetResponse(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    sha256: StrictStr
    offset: StrictInt


class BlobChunkAckResponse(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    sha256: StrictStr
    next_offset: StrictInt


class BlobFinalizeResponse(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    sha256: StrictStr
    committed: StrictBool


def hello_to_wire(hello: SyncHello) -> SyncHelloWire:
    return SyncHelloWire(
        instance_id=str(hello.instance_id),
        protocol_version=hello.protocol_version,
        current_sync_seq=hello.current_sync_seq,
        server_time_utc=str(hello.server_time_utc),
        registered_tables=list(hello.registered_tables),
    )


def wire_to_hello(wire: SyncHelloWire) -> SyncHello:
    try:
        return SyncHello(
            instance_id=InstanceId(wire.instance_id),
            protocol_version=wire.protocol_version,
            current_sync_seq=wire.current_sync_seq,
            server_time_utc=UtcTimestamp(wire.server_time_utc),
            registered_tables=tuple(wire.registered_tables),
        )
    except ValueError as exc:
        raise ValidationError(str(exc), code="INVALID_SYNC_HELLO") from exc


def row_to_wire(row: SyncRow) -> SyncRowWire:
    return SyncRowWire(
        table=row.table,
        pk=row.pk,
        payload=dict(row.payload),
        created_at=str(row.created_at),
        updated_at=str(row.updated_at),
        updated_by=str(row.updated_by),
        deleted_at=str(row.deleted_at) if row.deleted_at is not None else None,
        received_from_peer=(
            str(row.received_from_peer) if row.received_from_peer is not None else None
        ),
        sync_seq=row.sync_seq,
    )


def wire_to_row(wire: SyncRowWire) -> SyncRow:
    payload: dict[str, SyncScalar] = dict(wire.payload)
    try:
        return SyncRow(
            table=wire.table,
            pk=wire.pk,
            payload=payload,
            created_at=UtcTimestamp(wire.created_at),
            updated_at=UtcTimestamp(wire.updated_at),
            updated_by=InstanceId(wire.updated_by),
            deleted_at=UtcTimestamp(wire.deleted_at) if wire.deleted_at is not None else None,
            received_from_peer=(
                InstanceId(wire.received_from_peer) if wire.received_from_peer is not None else None
            ),
            sync_seq=wire.sync_seq,
        )
    except ValueError as exc:
        raise ValidationError(str(exc), code="INVALID_SYNC_ROW") from exc


def batch_to_wire(batch: SyncChangesBatch, *, has_more: bool = False) -> SyncChangesBatchWire:
    return SyncChangesBatchWire(
        from_instance_id=str(batch.from_instance_id),
        max_seq=batch.max_seq,
        tables={
            table_name: [row_to_wire(r) for r in rows] for table_name, rows in batch.tables.items()
        },
        has_more=has_more,
    )


def wire_to_batch(wire: SyncChangesBatchWire) -> SyncChangesBatch:
    if wire.has_more:
        raise ValidationError(
            "Paginated push batches (has_more=true) are not allowed on push endpoints",
            code="UNSUPPORTED_PAGINATION",
        )
    try:
        return SyncChangesBatch(
            from_instance_id=InstanceId(wire.from_instance_id),
            max_seq=wire.max_seq,
            tables={
                table_name: tuple(wire_to_row(r) for r in rows)
                for table_name, rows in wire.tables.items()
            },
        )
    except ValueError as exc:
        raise ValidationError(str(exc), code="INVALID_SYNC_BATCH") from exc


def page_to_wire(page: SyncChangesPage) -> SyncChangesPageWire:
    return SyncChangesPageWire(
        from_instance_id=str(page.batch.from_instance_id),
        max_seq=page.batch.max_seq,
        upper_seq=page.upper_seq,
        current_seq=page.current_seq,
        tables={
            table_name: [row_to_wire(r) for r in rows]
            for table_name, rows in page.batch.tables.items()
        },
        has_more=page.has_more,
    )


def wire_to_page(wire: SyncChangesPageWire) -> SyncChangesPage:
    try:
        batch = SyncChangesBatch(
            from_instance_id=InstanceId(wire.from_instance_id),
            max_seq=wire.max_seq,
            tables={
                table_name: tuple(wire_to_row(r) for r in rows)
                for table_name, rows in wire.tables.items()
            },
        )
    except ValueError as exc:
        raise ValidationError(str(exc), code="INVALID_SYNC_BATCH") from exc
    try:
        return SyncChangesPage(
            batch=batch,
            upper_seq=wire.upper_seq,
            current_seq=wire.current_seq,
            has_more=wire.has_more,
        )
    except ValueError as exc:
        raise ValidationError(str(exc), code="INVALID_SYNC_PAGE") from exc


def encode_page_wire_bytes(page: SyncChangesPage) -> bytes:
    """Serialize a SyncChangesPage to compact UTF-8 JSON matching SqliteSyncStore byte sizing."""
    if page.encoded_wire_bytes is not None:
        return page.encoded_wire_bytes
    return json.dumps(
        page_to_wire(page).model_dump(),
        ensure_ascii=False,
        separators=(",", ":"),
    ).encode("utf-8")


def encode_push_batch_wire_bytes(batch: SyncChangesBatch) -> bytes:
    """Serialize a push SyncChangesBatch to compact UTF-8 JSON without double encoding."""
    return json.dumps(
        batch_to_wire(batch, has_more=False).model_dump(),
        ensure_ascii=False,
        separators=(",", ":"),
    ).encode("utf-8")


def ack_to_wire(ack: PushAck) -> PushAckWire:
    return PushAckWire(
        host_instance_id=str(ack.host_instance_id),
        acked_client_seq=ack.acked_client_seq,
        mutated=ack.mutated,
        host_current_seq=ack.host_current_seq,
        requires_repull=ack.requires_repull,
    )


def wire_to_ack(wire: PushAckWire) -> PushAck:
    try:
        return PushAck(
            host_instance_id=InstanceId(wire.host_instance_id),
            acked_client_seq=wire.acked_client_seq,
            mutated=wire.mutated,
            host_current_seq=wire.host_current_seq,
            requires_repull=wire.requires_repull,
        )
    except ValueError as exc:
        raise ValidationError(str(exc), code="INVALID_PUSH_ACK") from exc
