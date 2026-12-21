from __future__ import annotations

from typing import Annotated

from fastapi import APIRouter, Path, Query, Request, Response, status
from pydantic import BaseModel, ConfigDict, Field

from lifeprism.adapters.http.schemas import (
    CanonicalUtcField,
    OffsetTimestampStrField,
    UtcEpochMsField,
)
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.time_blocks.domain import TIME_BLOCK_MAX_CONTENT_LEN, TimeBlock
from lifeprism.shared import (
    ExpectedVersion,
    InstanceId,
    ResourceState,
    ValidationError,
    epoch_ns_to_utc,
    format_utc_us,
)

router = APIRouter(prefix="/api/v1", tags=["time-blocks"])
BlockId = Annotated[str, Path(pattern=r"^[a-zA-Z0-9_-]{1,128}$")]


class TimeBlockDTO(BaseModel):
    id: str
    content: str
    started_at: CanonicalUtcField
    ended_at: CanonicalUtcField
    color: str
    created_at: CanonicalUtcField
    updated_at: CanonicalUtcField
    sync_seq: int
    instance_id: str


class TimeBlockListResponse(BaseModel):
    items: list[TimeBlockDTO]
    total: int


class CreateTimeBlockRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    content: str = Field(..., min_length=1, max_length=TIME_BLOCK_MAX_CONTENT_LEN)
    started_at: OffsetTimestampStrField
    ended_at: OffsetTimestampStrField
    color: str = Field(..., pattern=r"^#[0-9a-fA-F]{6}$")


class UpdateTimeBlockRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    content: str | None = Field(default=None, min_length=1, max_length=TIME_BLOCK_MAX_CONTENT_LEN)
    started_at: OffsetTimestampStrField | None = None
    ended_at: OffsetTimestampStrField | None = None
    color: str | None = Field(default=None, pattern=r"^#[0-9a-fA-F]{6}$")
    expected_state: ResourceState | None = None
    expected_sync_seq: int | None = None
    expected_instance_id: str | None = None


def to_time_block_dto(item: TimeBlock, *, instance_id: InstanceId) -> TimeBlockDTO:
    return TimeBlockDTO(
        id=item.id,
        content=item.content,
        started_at=str(item.started_at),
        ended_at=str(item.ended_at),
        color=item.color,
        created_at=str(item.created_at),
        updated_at=str(item.updated_at),
        sync_seq=item.sync_seq,
        instance_id=str(instance_id),
    )


def _optional_expected(
    *,
    expected_state: ResourceState | None,
    expected_sync_seq: int | None,
    expected_instance_id: str | None,
) -> ExpectedVersion | None:
    if expected_state is None and expected_sync_seq is None and expected_instance_id is None:
        return None
    if expected_state is None or expected_sync_seq is None or expected_instance_id is None:
        raise ValidationError(
            "expected_state, expected_sync_seq, and expected_instance_id must be provided together",
            code="INVALID_OCC_BASELINE",
        )
    try:
        return ExpectedVersion(
            instance_id=InstanceId(expected_instance_id),
            state=expected_state,
            sync_seq=expected_sync_seq,
        )
    except ValueError as exc:
        raise ValidationError(str(exc), code="INVALID_OCC_BASELINE") from exc


def _container(request: Request) -> AppContainer:
    container: AppContainer = request.app.state.container
    return container


@router.get("/time-blocks", response_model=TimeBlockListResponse)
def list_time_blocks(
    request: Request,
    start: Annotated[UtcEpochMsField, Query(description="Range start in UTC epoch ms.")],
    end: Annotated[UtcEpochMsField, Query(description="Range end in UTC epoch ms (exclusive).")],
) -> TimeBlockListResponse:
    c = _container(request)
    items = c.time_block_service.list_blocks(
        start_utc=format_utc_us(epoch_ns_to_utc(start * 1_000_000)),
        end_utc=format_utc_us(epoch_ns_to_utc(end * 1_000_000)),
    )
    return TimeBlockListResponse(
        items=[to_time_block_dto(item, instance_id=c.instance_id) for item in items],
        total=len(items),
    )


@router.post("/time-blocks", response_model=TimeBlockDTO, status_code=status.HTTP_201_CREATED)
def create_time_block(request: Request, body: CreateTimeBlockRequest) -> TimeBlockDTO:
    c = _container(request)
    created = c.time_block_service.create_block(
        content=body.content,
        started_at=body.started_at,
        ended_at=body.ended_at,
        color=body.color,
    )
    return to_time_block_dto(created, instance_id=c.instance_id)


@router.patch("/time-blocks/{block_id}", response_model=TimeBlockDTO)
def update_time_block(
    request: Request,
    block_id: BlockId,
    body: UpdateTimeBlockRequest,
) -> TimeBlockDTO:
    c = _container(request)
    expected = _optional_expected(
        expected_state=body.expected_state,
        expected_sync_seq=body.expected_sync_seq,
        expected_instance_id=body.expected_instance_id,
    )
    updated = c.time_block_service.update_block(
        block_id,
        content=body.content,
        started_at=body.started_at,
        ended_at=body.ended_at,
        color=body.color,
        expected=expected,
    )
    return to_time_block_dto(updated, instance_id=c.instance_id)


@router.delete("/time-blocks/{block_id}", status_code=status.HTTP_204_NO_CONTENT)
def delete_time_block(
    request: Request,
    block_id: BlockId,
    expected_state: Annotated[ResourceState | None, Query()] = None,
    expected_sync_seq: Annotated[int | None, Query()] = None,
    expected_instance_id: Annotated[str | None, Query()] = None,
) -> Response:
    c = _container(request)
    expected = _optional_expected(
        expected_state=expected_state,
        expected_sync_seq=expected_sync_seq,
        expected_instance_id=expected_instance_id,
    )
    c.time_block_service.delete_block(block_id, expected=expected)
    return Response(status_code=status.HTTP_204_NO_CONTENT)
