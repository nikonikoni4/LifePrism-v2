from __future__ import annotations

from typing import Annotated

from fastapi import APIRouter, Depends, Query, Request

from lifeprism.adapters.http.schemas import (
    DiaryConflictResponse,
    DiaryDeleteResponse,
    DiaryResponse,
    DiarySaveRequest,
    MirrorReconcileRequest,
    MirrorReconcileResponse,
)
from lifeprism.bootstrap import AppContainer
from lifeprism.shared import NotFoundError, ValidationError


def _get_container(request: Request) -> AppContainer:
    container: AppContainer = request.app.state.container
    return container


ContainerDep = Annotated[AppContainer, Depends(_get_container)]

router = APIRouter(prefix="/api/v1/diaries", tags=["diary"])


@router.get("", response_model=list[DiaryResponse])
def list_diaries(
    container: ContainerDep,
    start_date: Annotated[str | None, Query()] = None,
    end_date: Annotated[str | None, Query()] = None,
    keyword: Annotated[str | None, Query()] = None,
) -> list[DiaryResponse]:
    entries = container.diary_service.list_diaries(
        start_date=start_date,
        end_date=end_date,
        keyword=keyword,
    )
    return [DiaryResponse.from_entity(e) for e in entries]


@router.get("/conflicts", response_model=list[DiaryConflictResponse])
def list_conflicts(
    container: ContainerDep,
    diary_date: Annotated[str | None, Query()] = None,
    unresolved_only: Annotated[bool, Query()] = False,
) -> list[DiaryConflictResponse]:
    conflicts = container.diary_service.list_conflicts(
        diary_date=diary_date,
        unresolved_only=unresolved_only,
    )
    return [DiaryConflictResponse.from_entity(c) for c in conflicts]


@router.post("/conflicts/{conflict_id}/resolve", response_model=DiaryConflictResponse)
def resolve_conflict(
    conflict_id: str,
    container: ContainerDep,
) -> DiaryConflictResponse:
    resolved = container.diary_service.resolve_conflict(conflict_id)
    return DiaryConflictResponse.from_entity(resolved)


@router.post("/mirror/reconcile", response_model=MirrorReconcileResponse)
def reconcile_mirror(
    body: MirrorReconcileRequest,
    container: ContainerDep,
) -> MirrorReconcileResponse:
    mirror = container.diary_mirror
    if mirror is None:
        raise ValidationError(
            "Windows .md diary mirror is disabled on this instance",
            code="MIRROR_DISABLED",
        )
    if body.date is not None:
        try:
            action = mirror.reconcile_date(body.date, force=body.force)
        except (OSError, UnicodeDecodeError) as exc:
            return MirrorReconcileResponse(
                actions={},
                errors={body.date: f"{type(exc).__name__}: {exc}"},
            )
        return MirrorReconcileResponse(actions={body.date: action}, errors={})
    report = mirror.reconcile_all(force=body.force)
    return MirrorReconcileResponse(
        actions={str(d): a for d, a in report.actions.items()},
        errors={str(d): msg for d, msg in report.errors.items()},
    )


@router.get("/{diary_date}", response_model=DiaryResponse)
def get_diary(diary_date: str, container: ContainerDep) -> DiaryResponse:
    entry = container.diary_service.get_diary(diary_date)
    if entry is None:
        raise NotFoundError(f"Diary entry not found: {diary_date}")
    return DiaryResponse.from_entity(entry)


@router.put("/{diary_date}", response_model=DiaryResponse)
def save_diary(
    diary_date: str,
    body: DiarySaveRequest,
    container: ContainerDep,
) -> DiaryResponse:
    saved = container.diary_service.save_diary(diary_date, body.content_md)
    return DiaryResponse.from_entity(saved)


@router.delete("/{diary_date}", response_model=DiaryDeleteResponse)
def delete_diary(diary_date: str, container: ContainerDep) -> DiaryDeleteResponse:
    deleted = container.diary_service.delete_diary(diary_date)
    return DiaryDeleteResponse(date=diary_date, deleted=deleted)
