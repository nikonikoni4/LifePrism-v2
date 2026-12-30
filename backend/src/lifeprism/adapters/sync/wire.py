from __future__ import annotations

import json
from typing import Literal

from pydantic import BaseModel, ConfigDict, Field, StrictBool, StrictFloat, StrictInt, StrictStr

from lifeprism.contexts.sync.domain import (
    DEFAULT_LAN_SESSION_TTL_SECONDS,
    MAX_DEVICE_NAME_LENGTH,
    MAX_LAN_SESSION_TTL_SECONDS,
    MAX_MISSING_BLOBS_BATCH,
    MIN_LAN_SESSION_TTL_SECONDS,
    ClaimedPairing,
    DevicePlatform,
    LanSyncSessionLease,
    LocalDeviceProfile,
    PushAck,
    SyncChangesBatch,
    SyncChangesPage,
    SyncHello,
)
from lifeprism.shared import (
    InstanceId,
    MobileTypeCreationProof,
    RecordTypeDependencyHint,
    Sha256Hex,
    SyncRow,
    SyncScalar,
    UtcTimestamp,
    ValidationError,
)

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


class LanSessionAcquireRequest(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    ttl_seconds: StrictFloat | StrictInt = Field(
        default=DEFAULT_LAN_SESSION_TTL_SECONDS,
        ge=MIN_LAN_SESSION_TTL_SECONDS,
        le=MAX_LAN_SESSION_TTL_SECONDS,
    )


class LanSessionRefRequest(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    session_id: StrictStr = Field(min_length=1, max_length=128)
    lease_generation: StrictInt = Field(ge=1)
    ttl_seconds: StrictFloat | StrictInt | None = Field(
        default=None,
        ge=MIN_LAN_SESSION_TTL_SECONDS,
        le=MAX_LAN_SESSION_TTL_SECONDS,
    )


class LanSessionLeaseResponse(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    session_id: StrictStr
    lease_generation: StrictInt
    expires_at: StrictStr
    ttl_seconds: StrictFloat

    @classmethod
    def from_domain(cls, lease: LanSyncSessionLease) -> LanSessionLeaseResponse:
        return cls(
            session_id=lease.session_id,
            lease_generation=lease.lease_generation,
            expires_at=str(lease.expires_at),
            ttl_seconds=lease.ttl_seconds,
        )


class LanSessionReleaseResponse(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    released: StrictBool


class SyncHelloWire(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    instance_id: StrictStr
    protocol_version: StrictInt
    current_sync_seq: StrictInt
    server_time_utc: StrictStr
    registered_tables: list[StrictStr]


class DeviceProfileExchangeRequest(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    instance_id: StrictStr = Field(min_length=1, max_length=128)
    device_name: StrictStr = Field(min_length=1, max_length=MAX_DEVICE_NAME_LENGTH)
    platform: Literal["windows", "ios", "unknown"] = "ios"


class DeviceProfileExchangeResponse(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    instance_id: StrictStr
    device_name: StrictStr
    platform: DevicePlatform

    @classmethod
    def from_domain(cls, profile: LocalDeviceProfile) -> DeviceProfileExchangeResponse:
        return cls(
            instance_id=str(profile.instance_id),
            device_name=profile.device_name,
            platform=profile.platform,
        )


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


class MobileTypeCreationProofWire(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    type_pk: StrictStr
    creator_instance_id: StrictStr
    event_digest: StrictStr


class RecordTypeDependencyHintWire(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    table: StrictStr
    pk: StrictStr
    depends_on_table: StrictStr
    depends_on_pk: StrictStr
    type_updated_at: StrictStr
    type_deleted_at: StrictStr | None = None
    type_updated_by: StrictStr
    type_schema_digest: StrictStr


def _empty_creation_proofs() -> list[MobileTypeCreationProofWire]:
    return []


def _empty_dependency_hints() -> list[RecordTypeDependencyHintWire]:
    return []


class SyncChangesBatchWire(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    from_instance_id: StrictStr
    max_seq: StrictInt
    tables: dict[StrictStr, list[SyncRowWire]]
    creation_proofs: list[MobileTypeCreationProofWire] = Field(
        default_factory=_empty_creation_proofs
    )
    dependency_hints: list[RecordTypeDependencyHintWire] = Field(
        default_factory=_empty_dependency_hints
    )
    has_more: StrictBool = False


class SyncChangesPageWire(BaseModel):
    model_config = _STRICT_WIRE_CONFIG

    from_instance_id: StrictStr
    max_seq: StrictInt
    upper_seq: StrictInt
    current_seq: StrictInt
    tables: dict[StrictStr, list[SyncRowWire]]
    creation_proofs: list[MobileTypeCreationProofWire] = Field(
        default_factory=_empty_creation_proofs
    )
    dependency_hints: list[RecordTypeDependencyHintWire] = Field(
        default_factory=_empty_dependency_hints
    )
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


def proof_to_wire(proof: MobileTypeCreationProof) -> MobileTypeCreationProofWire:
    return MobileTypeCreationProofWire(
        type_pk=proof.type_pk,
        creator_instance_id=str(proof.creator_instance_id),
        event_digest=str(proof.event_digest),
    )


def wire_to_proof(wire: MobileTypeCreationProofWire) -> MobileTypeCreationProof:
    try:
        return MobileTypeCreationProof(
            type_pk=wire.type_pk,
            creator_instance_id=InstanceId(wire.creator_instance_id),
            event_digest=Sha256Hex(wire.event_digest),
        )
    except ValueError as exc:
        raise ValidationError(str(exc), code="INVALID_SYNC_BATCH") from exc


def hint_to_wire(hint: RecordTypeDependencyHint) -> RecordTypeDependencyHintWire:
    return RecordTypeDependencyHintWire(
        table=hint.table,
        pk=hint.pk,
        depends_on_table=hint.depends_on_table,
        depends_on_pk=hint.depends_on_pk,
        type_updated_at=str(hint.type_updated_at),
        type_deleted_at=str(hint.type_deleted_at) if hint.type_deleted_at is not None else None,
        type_updated_by=str(hint.type_updated_by),
        type_schema_digest=str(hint.type_schema_digest),
    )


def wire_to_hint(wire: RecordTypeDependencyHintWire) -> RecordTypeDependencyHint:
    try:
        return RecordTypeDependencyHint(
            table=wire.table,
            pk=wire.pk,
            depends_on_table=wire.depends_on_table,
            depends_on_pk=wire.depends_on_pk,
            type_updated_at=UtcTimestamp(wire.type_updated_at),
            type_deleted_at=(
                UtcTimestamp(wire.type_deleted_at) if wire.type_deleted_at is not None else None
            ),
            type_updated_by=InstanceId(wire.type_updated_by),
            type_schema_digest=Sha256Hex(wire.type_schema_digest),
        )
    except ValueError as exc:
        raise ValidationError(str(exc), code="INVALID_SYNC_BATCH") from exc


def batch_to_wire(batch: SyncChangesBatch, *, has_more: bool = False) -> SyncChangesBatchWire:
    return SyncChangesBatchWire(
        from_instance_id=str(batch.from_instance_id),
        max_seq=batch.max_seq,
        tables={
            table_name: [row_to_wire(r) for r in rows] for table_name, rows in batch.tables.items()
        },
        creation_proofs=[proof_to_wire(p) for p in batch.creation_proofs],
        dependency_hints=[hint_to_wire(h) for h in batch.dependency_hints],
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
            creation_proofs=tuple(wire_to_proof(p) for p in wire.creation_proofs),
            dependency_hints=tuple(wire_to_hint(h) for h in wire.dependency_hints),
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
        creation_proofs=[proof_to_wire(p) for p in page.batch.creation_proofs],
        dependency_hints=[hint_to_wire(h) for h in page.batch.dependency_hints],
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
            creation_proofs=tuple(wire_to_proof(p) for p in wire.creation_proofs),
            dependency_hints=tuple(wire_to_hint(h) for h in wire.dependency_hints),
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
