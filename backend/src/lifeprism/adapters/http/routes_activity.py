from __future__ import annotations

from typing import Annotated, Literal

from fastapi import APIRouter
from pydantic import Field

from lifeprism.adapters.http.routes_sync_admin import ContainerDep
from lifeprism.adapters.http.schemas import UtcEpochMsField
from lifeprism.contexts.activity.application.review import (
    ActivityCategory,
    ActivityEntry,
    ActivityMapping,
)
from lifeprism.contexts.activity.domain.classification import Label, app_key
from lifeprism.infra.preferences import LocalModel
from lifeprism.shared import ValidationError, format_utc_us
from lifeprism.shared.time import epoch_ns_to_utc

router = APIRouter(prefix="/api/v1/activity", tags=["activity"])
Key = Annotated[str, Field(min_length=1, max_length=128)]
Millis = UtcEpochMsField


class PageFilter(LocalModel):
    search: str = Field(max_length=256)
    limit: int = Field(ge=1, le=1000)
    offset: int = Field(ge=0, le=2147483647)


class ActivityFilter(PageFilter):
    activity_id: Key | None = None
    start: Millis
    end: Millis
    category: str | None
    sub: Key | None
    order: Literal["oldest", "recent", "longest", "shortest"]


class MappingFilter(PageFilter):
    mode: Literal["all", "single", "multi"]


class ActivityPage(LocalModel):
    items: list[ActivityEntry]
    total: int


class MappingPage(LocalModel):
    items: list[ActivityMapping]
    total: int


class ActivityIds(LocalModel):
    ids: list[Key] = Field(min_length=1, max_length=200)


class Destination(LocalModel):
    category_id: Key
    subcategory_id: Key | None

    def label(self) -> Label:
        return Label(self.category_id, self.subcategory_id)


class SyncRange(LocalModel):
    start: Millis | None = None
    end: Millis | None = None


class EditActivities(ActivityIds):
    target: Destination
    remember: bool
    sync: SyncRange | None = None


class SaveCategory(LocalModel):
    id: Key | None
    parent_id: Key | None
    name: str = Field(min_length=1, max_length=80)
    color: str = Field(pattern=r"^#[0-9a-fA-F]{6}$")
    enabled: bool


class RemoveCategory(LocalModel):
    id: Key
    target: Destination | None


class MappingKey(LocalModel):
    app: str = Field(min_length=1, max_length=780)
    title: str = Field(max_length=12288)


class MappingKeys(LocalModel):
    keys: list[MappingKey] = Field(min_length=1, max_length=200)


class EditMappings(MappingKeys):
    target: Destination
    sync: SyncRange | None = None


def sync_range(sync: SyncRange | None) -> tuple[str | None, str | None] | None:
    if sync is None:
        return None
    if sync.start is not None and sync.end is not None and sync.end <= sync.start:
        raise ValidationError("同步结束时间必须晚于开始时间")
    start = (
        format_utc_us(epoch_ns_to_utc(sync.start * 1_000_000)) if sync.start is not None else None
    )
    end = format_utc_us(epoch_ns_to_utc(sync.end * 1_000_000)) if sync.end is not None else None
    return start, end


@router.post("/logs")
def list_activities(body: ActivityFilter, container: ContainerDep) -> ActivityPage:
    items, total = container.classification.review.logs(
        format_utc_us(epoch_ns_to_utc(body.start * 1000000)),
        format_utc_us(epoch_ns_to_utc(body.end * 1000000)),
        body.search,
        body.category,
        body.sub,
        body.order,
        body.limit,
        body.offset,
        body.activity_id,
    )
    return ActivityPage(items=items, total=total)


@router.post("/delete")
def delete_activities(body: ActivityIds, container: ContainerDep) -> None:
    container.activity_repository.delete(body.ids)


@router.put("/labels")
def edit_activities(body: EditActivities, container: ContainerDep) -> None:
    worker = container.classification
    spread = sync_range(body.sync)
    multi = (
        {app_key(name) for name in worker.state().config.multipurpose}
        if body.remember or spread is not None
        else None
    )
    worker.repo.correct_many(
        body.ids, body.target.label(), multi=multi, remember=body.remember, spread=spread
    )


@router.get("/categories")
def activity_categories(container: ContainerDep) -> list[ActivityCategory]:
    return container.classification.review.categories()


@router.put("/categories")
def save_activity_category(body: SaveCategory, container: ContainerDep) -> str:
    return container.classification.review.save_category(
        body.id, body.parent_id, body.name, body.color, body.enabled
    )


@router.post("/categories/delete")
def delete_activity_category(body: RemoveCategory, container: ContainerDep) -> None:
    container.classification.review.remove_category(
        body.id, body.target.label() if body.target else None
    )


@router.post("/mappings")
def list_activity_mappings(body: MappingFilter, container: ContainerDep) -> MappingPage:
    items, total = container.classification.review.mappings(
        body.search, body.mode, body.limit, body.offset
    )
    return MappingPage(items=items, total=total)


@router.put("/mappings")
def update_activity_mappings(body: EditMappings, container: ContainerDep) -> None:
    container.classification.review.edit_mappings(
        [(k.app, k.title) for k in body.keys], body.target.label(), spread=sync_range(body.sync)
    )


@router.post("/mappings/delete")
def delete_activity_mappings(body: MappingKeys, container: ContainerDep) -> None:
    container.classification.review.edit_mappings([(k.app, k.title) for k in body.keys], None)
