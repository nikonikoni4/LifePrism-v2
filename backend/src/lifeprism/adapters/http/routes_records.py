from __future__ import annotations

from typing import Annotated, Literal

from fastapi import APIRouter, Path, Query, Request
from pydantic import BaseModel, ConfigDict

from lifeprism.adapters.http.schemas import (
    CanonicalUtcField,
    OccBaselineQuery,
    OffsetTimestampStrField,
)
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.custom_records.domain.model import (
    ENTRIES,
    TYPES,
    Entry,
    RecordField,
    RecordType,
    Source,
    Value,
    decode,
)
from lifeprism.shared import NotFoundError, SyncRow, ValidationError, normalize_utc_us

router = APIRouter(prefix="/api/v1/custom-records", tags=["custom-records"])
Key = Annotated[str, Path(pattern=r"^[a-zA-Z0-9_-]{1,128}$")]


def _container(request: Request) -> AppContainer:
    container: AppContainer = request.app.state.container
    return container


class CustomFieldDTO(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    field_key: str
    display_name: str
    kind: Literal["text", "integer", "float"]
    unit: str
    active: bool
    highlight: bool


class CustomTypeData(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    name: str
    description: str
    icon: str
    color: str
    archived: bool
    sort_order: int
    fields: list[CustomFieldDTO]


class CustomRecordData(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True, allow_inf_nan=False)
    type_id: str
    occurred_at: OffsetTimestampStrField
    content_md: str
    value_snapshot: str
    fields: dict[str, Value]


class CustomTypeWrite(OccBaselineQuery):
    data: CustomTypeData


class CustomRecordWrite(OccBaselineQuery):
    data: CustomRecordData
    remove: list[str]
    transcripts: dict[str, str]
    media_order: list[str] | None = None


class CustomTypeDTO(CustomTypeData):
    id: str
    sync_seq: int
    source_kind: Source


class CustomRecordDTO(CustomRecordData):
    id: str
    occurred_at: CanonicalUtcField
    sync_seq: int
    source_kind: Source


def serialize_custom_type_row(row: SyncRow) -> CustomTypeDTO:
    item = decode(row)
    if not isinstance(item, RecordType):
        raise TypeError("Expected type")
    return CustomTypeDTO(
        id=row.pk,
        sync_seq=row.sync_seq,
        source_kind=item.source_kind,
        name=item.name,
        description=item.description,
        icon=item.icon,
        color=item.color,
        archived=item.archived,
        sort_order=item.sort_order,
        fields=[CustomFieldDTO.model_validate(f, from_attributes=True) for f in item.fields],
    )


def serialize_custom_record_row(row: SyncRow) -> CustomRecordDTO:
    item = decode(row)
    if not isinstance(item, Entry):
        raise TypeError("Expected entry")
    return CustomRecordDTO(
        id=row.pk,
        sync_seq=row.sync_seq,
        source_kind=item.source_kind,
        type_id=item.type_id,
        occurred_at=item.occurred_at,
        content_md=item.content_md,
        value_snapshot=item.value_snapshot,
        fields=dict(item.fields),
    )


_type = serialize_custom_type_row
_entry = serialize_custom_record_row


@router.get("/types")
def list_types(
    request: Request,
    deleted_only: Annotated[
        bool, Query(description="Return only deleted schemas for historical display.")
    ] = False,
) -> list[CustomTypeDTO]:
    service = _container(request).records_service
    rows = service.deleted_types() if deleted_only else service.types()
    return [_type(row) for row in rows]


@router.get("/entries/{key}")
def get_entry(request: Request, key: Key) -> CustomRecordDTO:
    row = _container(request).records_service.lookup(ENTRIES, key)
    if row is None:
        raise NotFoundError("未找到记录")
    return _entry(row)


@router.get("/entries")
def list_entries(
    request: Request,
    limit: Annotated[int, Query(ge=1, le=200)] = 100,
    offset: Annotated[int, Query(ge=0, le=2147483647)] = 0,
    start_time: Annotated[
        str | None,
        Query(
            description=(
                "Inclusive lower bound (occurred_at >= start_time), timezone-aware ISO-8601 "
                "(Z or ±HH:MM), normalized to canonical UTC."
            ),
            json_schema_extra={"format": "date-time", "x-timezone": "offset-or-UTC"},
        ),
    ] = None,
    end_time: Annotated[
        str | None,
        Query(
            description=(
                "Inclusive upper bound (occurred_at <= end_time; closed interval), timezone-aware "
                "ISO-8601 (Z or ±HH:MM), normalized to canonical UTC."
            ),
            json_schema_extra={"format": "date-time", "x-timezone": "offset-or-UTC"},
        ),
    ] = None,
) -> list[CustomRecordDTO]:
    try:
        checked_start = (
            normalize_utc_us(start_time, field_name="start_time") if start_time else None
        )
        checked_end = normalize_utc_us(end_time, field_name="end_time") if end_time else None
    except ValueError as exc:
        raise ValidationError("记录时间范围无效") from exc
    if checked_start and checked_end and checked_start > checked_end:
        raise ValidationError("记录时间范围无效")
    return [
        _entry(row)
        for row in _container(request).records_service.entries(
            limit, offset, start_time=checked_start, end_time=checked_end
        )
    ]


@router.put("/types/{key}")
def save_type(request: Request, key: Key, body: CustomTypeWrite) -> CustomTypeDTO:
    d = body.data
    item = RecordType(
        d.name.strip(),
        d.description,
        d.icon,
        d.color,
        "manual",
        d.archived,
        d.sort_order,
        tuple(RecordField(**f.model_dump()) for f in d.fields),
    )
    return _type(
        _container(request).records_service.save_type(key, item, body.to_expected_version())
    )


@router.put("/entries/{key}")
def save_entry(request: Request, key: Key, body: CustomRecordWrite) -> CustomRecordDTO:
    d = body.data
    try:
        occurred_at = normalize_utc_us(d.occurred_at, field_name="occurred_at")
    except ValueError as exc:
        raise ValidationError("发生时间无效") from exc
    item = Entry(
        d.type_id, "manual", occurred_at, d.content_md, d.value_snapshot, tuple(d.fields.items())
    )
    return _entry(
        _container(request).records_service.save_entry(
            key, item, body.to_expected_version(), body.remove, body.transcripts, body.media_order
        )
    )


@router.delete("/{collection}/{key}")
def delete_item(
    request: Request,
    collection: Literal["types", "entries"],
    key: Key,
    occ: Annotated[OccBaselineQuery, Query()],
) -> dict[str, bool]:
    _container(request).records_service.delete(
        TYPES if collection == "types" else ENTRIES, key, occ.to_expected_version()
    )
    return {"deleted": True}
