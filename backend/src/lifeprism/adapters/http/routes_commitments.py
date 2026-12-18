from __future__ import annotations

from typing import Annotated, Literal

from fastapi import APIRouter, Query, Request, Response, status
from pydantic import BaseModel, Field

from lifeprism.adapters.http.schemas import CanonicalUtcField
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.commitments.domain import Commitment, CommitmentStatus

router = APIRouter(prefix="/api/v1", tags=["commitments"])


# ==================== DTOs ====================


class CommitmentDTO(BaseModel):
    id: str
    content: str
    value_label: str
    status: CommitmentStatus
    status_note: str
    created_at: CanonicalUtcField
    updated_at: CanonicalUtcField


class CommitmentListResponse(BaseModel):
    items: list[CommitmentDTO]
    total: int


class CreateCommitmentRequest(BaseModel):
    content: str = Field(..., min_length=1, max_length=500)
    value_label: str = Field(default="", max_length=120)


class UpdateCommitmentRequest(BaseModel):
    content: str | None = Field(default=None, min_length=1, max_length=500)
    value_label: str | None = Field(default=None, max_length=120)
    status: Literal["active", "completed", "archived"] | None = None
    status_note: str | None = Field(default=None, max_length=300)


# ==================== Converters ====================


def _to_commitment_dto(item: Commitment) -> CommitmentDTO:
    return CommitmentDTO(
        id=item.id,
        content=item.content,
        value_label=item.value_label,
        status=item.status,
        status_note=item.status_note,
        created_at=str(item.created_at),
        updated_at=str(item.updated_at),
    )


def _container(request: Request) -> AppContainer:
    return request.app.state.container


# ==================== Commitments Routes ====================


@router.get("/commitments", response_model=CommitmentListResponse)
def list_commitments(
    request: Request,
    status_filter: Annotated[CommitmentStatus | None, Query(alias="status")] = None,
) -> CommitmentListResponse:
    items = _container(request).commitment_service.list_commitments(status=status_filter)
    return CommitmentListResponse(
        items=[_to_commitment_dto(i) for i in items],
        total=len(items),
    )


@router.post("/commitments", response_model=CommitmentDTO, status_code=status.HTTP_201_CREATED)
def create_commitment(request: Request, body: CreateCommitmentRequest) -> CommitmentDTO:
    created = _container(request).commitment_service.create_commitment(
        content=body.content,
        value_label=body.value_label,
    )
    return _to_commitment_dto(created)


@router.patch("/commitments/{commitment_id}", response_model=CommitmentDTO)
def update_commitment(
    request: Request,
    commitment_id: str,
    body: UpdateCommitmentRequest,
) -> CommitmentDTO:
    updated = _container(request).commitment_service.update_commitment(
        commitment_id,
        content=body.content,
        value_label=body.value_label,
        status=body.status,
        status_note=body.status_note,
    )
    return _to_commitment_dto(updated)


@router.delete("/commitments/{commitment_id}", status_code=status.HTTP_204_NO_CONTENT)
def delete_commitment(request: Request, commitment_id: str) -> Response:
    _container(request).commitment_service.delete_commitment(commitment_id)
    return Response(status_code=status.HTTP_204_NO_CONTENT)
