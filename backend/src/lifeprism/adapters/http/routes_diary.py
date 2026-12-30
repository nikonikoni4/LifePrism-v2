from __future__ import annotations

from typing import Annotated

from fastapi import APIRouter, Depends, Path, Query, Request

from lifeprism.adapters.http.schemas import (
    DiaryConflictResponse,
    DiaryDeleteResponse,
    DiaryResponse,
    DiarySaveRequest,
    DiarySaveResponse,
    MirrorReconcileRequest,
    MirrorReconcileResponse,
    OccBaselineQuery,
)
from lifeprism.bootstrap import AppContainer
from lifeprism.shared import ResourceNotFoundError, ValidationError


def _get_container(request: Request) -> AppContainer:
    container: AppContainer = request.app.state.container
    return container


ContainerDep = Annotated[AppContainer, Depends(_get_container)]

router = APIRouter(prefix="/api/v1/diaries", tags=["diary"])


_LOCAL_DATE_META = {"format": "date", "x-timezone": "local"}
LocalDateQuery = Annotated[
    str | None,
    Query(
        description="Local civil calendar date (YYYY-MM-DD).",
        json_schema_extra=_LOCAL_DATE_META,
    ),
]
LocalDatePath = Annotated[
    str,
    Path(
        description="Local civil calendar date (YYYY-MM-DD).",
        json_schema_extra=_LOCAL_DATE_META,
    ),
]


@router.get("", response_model=list[DiaryResponse])
def list_diaries(
    container: ContainerDep,
    start_date: LocalDateQuery = None,
    end_date: LocalDateQuery = None,
    keyword: Annotated[str | None, Query()] = None,
) -> list[DiaryResponse]:
    entries = container.diary_service.list_diaries(
        start_date=start_date,
        end_date=end_date,
        keyword=keyword,
    )
    local_instance_id = container.diary_service.instance_id
    return [DiaryResponse.from_entity(e, instance_id=local_instance_id) for e in entries]


@router.get("/conflicts", response_model=list[DiaryConflictResponse])
def list_conflicts(
    container: ContainerDep,
    diary_date: LocalDateQuery = None,
    unresolved_only: Annotated[bool, Query()] = False,
) -> list[DiaryConflictResponse]:
    conflicts = container.diary_service.list_conflicts(
        diary_date=diary_date,
        unresolved_only=unresolved_only,
    )
    known = container.device_identity.list_known_devices()
    from lifeprism.contexts.sync.domain import format_device_label

    return [
        DiaryConflictResponse.from_entity(
            c,
            source_device_label=format_device_label(str(c.source_device), known),
        )
        for c in conflicts
    ]


@router.post("/conflicts/{conflict_id}/resolve", response_model=DiaryConflictResponse)
def resolve_conflict(
    conflict_id: str,
    container: ContainerDep,
) -> DiaryConflictResponse:
    resolved = container.diary_service.resolve_conflict(conflict_id)
    label = container.device_identity.resolve_display_label(str(resolved.source_device))
    return DiaryConflictResponse.from_entity(resolved, source_device_label=label)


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
        res = mirror.reconcile_date_detailed(body.date, force=body.force)
        if res.mirror.status == "synced":
            return MirrorReconcileResponse(actions={body.date: res.action}, errors={})
        return MirrorReconcileResponse(
            actions={},
            errors={body.date: res.mirror.error or res.mirror.error_code or res.mirror.status},
        )
    report = mirror.reconcile_all(force=body.force)
    return MirrorReconcileResponse(
        actions={str(d): a for d, a in report.actions.items()},
        errors={str(d): msg for d, msg in report.errors.items()},
    )


@router.get("/{diary_date}", response_model=DiaryResponse)
def get_diary(diary_date: LocalDatePath, container: ContainerDep) -> DiaryResponse:
    snapshot = container.diary_service.get_diary_snapshot(diary_date)
    if snapshot.entry is None:
        raise ResourceNotFoundError(
            f"Diary entry not found: {diary_date}",
            snapshot=snapshot.to_version_snapshot(),
        )
    return DiaryResponse.from_entity(snapshot.entry, instance_id=snapshot.instance_id)


@router.put("/{diary_date}", response_model=DiarySaveResponse)
def save_diary(
    diary_date: LocalDatePath,
    body: DiarySaveRequest,
    container: ContainerDep,
) -> DiarySaveResponse:
    result = container.diary_service.save_diary(
        diary_date,
        body.content_md,
        expected=body.to_expected_version(),
    )
    return DiarySaveResponse.from_result(result, instance_id=container.diary_service.instance_id)


@router.delete("/{diary_date}", response_model=DiaryDeleteResponse)
def delete_diary(
    diary_date: LocalDatePath,
    occ: Annotated[OccBaselineQuery, Query()],
    container: ContainerDep,
) -> DiaryDeleteResponse:
    result = container.diary_service.delete_diary(
        diary_date,
        expected=occ.to_expected_version(),
    )
    return DiaryDeleteResponse.from_result(result)
