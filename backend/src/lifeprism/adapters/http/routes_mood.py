from __future__ import annotations

from typing import Annotated

from fastapi import APIRouter, Depends, Query, Request

from lifeprism.adapters.http.schemas import (
    MoodDeleteResponse,
    MoodEntryCreateRequest,
    MoodEntryResponse,
    MoodEntryUpdateRequest,
    MoodFactorCreateRequest,
    MoodFactorResponse,
    MoodFactorUpdateRequest,
    MoodLexiconReorderRequest,
    MoodWordCreateRequest,
    MoodWordResponse,
    MoodWordUpdateRequest,
)
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.mood.application import UNSET
from lifeprism.shared import NotFoundError, ValidationError


def _get_container(request: Request) -> AppContainer:
    container: AppContainer = request.app.state.container
    return container


ContainerDep = Annotated[AppContainer, Depends(_get_container)]

router = APIRouter(prefix="/api/v1/mood", tags=["mood"])


# ==================== Mood Entries ====================


@router.get("/entries", response_model=list[MoodEntryResponse])
def list_mood_entries(
    container: ContainerDep,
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
    keyword: Annotated[str | None, Query()] = None,
    mood_word: Annotated[str | None, Query()] = None,
    factor: Annotated[str | None, Query()] = None,
) -> list[MoodEntryResponse]:
    items = container.mood_service.list_entries(
        start_time=start_time,
        end_time=end_time,
        keyword=keyword,
        mood_word=mood_word,
        factor=factor,
    )
    return [MoodEntryResponse.from_entity(item) for item in items]


@router.get("/entries/{entry_id}", response_model=MoodEntryResponse)
def get_mood_entry(entry_id: str, container: ContainerDep) -> MoodEntryResponse:
    item = container.mood_service.get_entry(entry_id)
    if item is None:
        raise NotFoundError(f"Mood entry not found: {entry_id}")
    return MoodEntryResponse.from_entity(item)


@router.post("/entries", response_model=MoodEntryResponse, status_code=201)
def create_mood_entry(
    body: MoodEntryCreateRequest,
    container: ContainerDep,
) -> MoodEntryResponse:
    created = container.mood_service.create_entry(
        score=body.score,
        mood_words=body.mood_words,
        factors=body.factors,
        content=body.content,
        occurred_at=body.occurred_at,
        entry_id=body.id,
    )
    return MoodEntryResponse.from_entity(created)


@router.patch("/entries/{entry_id}", response_model=MoodEntryResponse)
def update_mood_entry(
    entry_id: str,
    body: MoodEntryUpdateRequest,
    container: ContainerDep,
) -> MoodEntryResponse:
    fields = body.model_fields_set
    if "score" in fields and body.score is None:
        raise ValidationError("score cannot be null", code="INVALID_MOOD_ENTRY")
    if "mood_words" in fields and body.mood_words is None:
        raise ValidationError("mood_words cannot be null", code="INVALID_MOOD_ENTRY")
    if "factors" in fields and body.factors is None:
        raise ValidationError("factors cannot be null", code="INVALID_MOOD_ENTRY")
    if "content" in fields and body.content is None:
        raise ValidationError("content cannot be null", code="INVALID_MOOD_ENTRY")
    if "occurred_at" in fields and body.occurred_at is None:
        raise ValidationError("occurred_at cannot be null", code="INVALID_MOOD_ENTRY")

    updated = container.mood_service.update_entry(
        entry_id,
        score=body.score if ("score" in fields and body.score is not None) else UNSET,
        mood_words=(
            body.mood_words if ("mood_words" in fields and body.mood_words is not None) else UNSET
        ),
        factors=body.factors if ("factors" in fields and body.factors is not None) else UNSET,
        content=body.content if ("content" in fields and body.content is not None) else UNSET,
        occurred_at=(
            body.occurred_at
            if ("occurred_at" in fields and body.occurred_at is not None)
            else UNSET
        ),
    )
    return MoodEntryResponse.from_entity(updated)


@router.delete("/entries/{entry_id}", response_model=MoodDeleteResponse)
def delete_mood_entry(entry_id: str, container: ContainerDep) -> MoodDeleteResponse:
    deleted = container.mood_service.delete_entry(entry_id)
    return MoodDeleteResponse(id=entry_id, deleted=deleted)


# ==================== Mood Words Lexicon ====================


@router.get("/words", response_model=list[MoodWordResponse])
def list_mood_words(container: ContainerDep) -> list[MoodWordResponse]:
    items = container.mood_service.list_words(seed_defaults=True)
    return [MoodWordResponse.from_entity(item) for item in items]


@router.post("/words", response_model=MoodWordResponse, status_code=201)
def create_mood_word(
    body: MoodWordCreateRequest,
    container: ContainerDep,
) -> MoodWordResponse:
    created = container.mood_service.create_word(
        name=body.name,
        icon=body.icon,
        color=body.color,
        suggested_score=body.suggested_score,
        sort_order=body.sort_order,
    )
    return MoodWordResponse.from_entity(created)


@router.put("/words/order", response_model=list[MoodWordResponse])
def reorder_mood_words(
    body: MoodLexiconReorderRequest,
    container: ContainerDep,
) -> list[MoodWordResponse]:
    items = container.mood_service.reorder_words(body.ordered_ids)
    return [MoodWordResponse.from_entity(item) for item in items]


@router.patch("/words/{word_id}", response_model=MoodWordResponse)
def update_mood_word(
    word_id: str,
    body: MoodWordUpdateRequest,
    container: ContainerDep,
) -> MoodWordResponse:
    fields = body.model_fields_set
    if "name" in fields and body.name is None:
        raise ValidationError("name cannot be null", code="INVALID_MOOD_WORD")
    if "icon" in fields and body.icon is None:
        raise ValidationError("icon cannot be null", code="INVALID_MOOD_WORD")
    if "color" in fields and body.color is None:
        raise ValidationError("color cannot be null", code="INVALID_MOOD_WORD")
    if "suggested_score" in fields and body.suggested_score is None:
        raise ValidationError("suggested_score cannot be null", code="INVALID_MOOD_WORD")
    if "sort_order" in fields and body.sort_order is None:
        raise ValidationError("sort_order cannot be null", code="INVALID_MOOD_WORD")

    updated = container.mood_service.update_word(
        word_id,
        name=body.name if ("name" in fields and body.name is not None) else UNSET,
        icon=body.icon if ("icon" in fields and body.icon is not None) else UNSET,
        color=body.color if ("color" in fields and body.color is not None) else UNSET,
        suggested_score=(
            body.suggested_score
            if ("suggested_score" in fields and body.suggested_score is not None)
            else UNSET
        ),
        sort_order=(
            body.sort_order if ("sort_order" in fields and body.sort_order is not None) else UNSET
        ),
    )
    return MoodWordResponse.from_entity(updated)


@router.delete("/words/{word_id}", response_model=MoodDeleteResponse)
def delete_mood_word(word_id: str, container: ContainerDep) -> MoodDeleteResponse:
    deleted = container.mood_service.delete_word(word_id)
    return MoodDeleteResponse(id=word_id, deleted=deleted)


# ==================== Mood Factors Lexicon ====================


@router.get("/factors", response_model=list[MoodFactorResponse])
def list_mood_factors(container: ContainerDep) -> list[MoodFactorResponse]:
    items = container.mood_service.list_factors(seed_defaults=True)
    return [MoodFactorResponse.from_entity(item) for item in items]


@router.post("/factors", response_model=MoodFactorResponse, status_code=201)
def create_mood_factor(
    body: MoodFactorCreateRequest,
    container: ContainerDep,
) -> MoodFactorResponse:
    created = container.mood_service.create_factor(
        name=body.name,
        sort_order=body.sort_order,
    )
    return MoodFactorResponse.from_entity(created)


@router.put("/factors/order", response_model=list[MoodFactorResponse])
def reorder_mood_factors(
    body: MoodLexiconReorderRequest,
    container: ContainerDep,
) -> list[MoodFactorResponse]:
    items = container.mood_service.reorder_factors(body.ordered_ids)
    return [MoodFactorResponse.from_entity(item) for item in items]


@router.patch("/factors/{factor_id}", response_model=MoodFactorResponse)
def update_mood_factor(
    factor_id: str,
    body: MoodFactorUpdateRequest,
    container: ContainerDep,
) -> MoodFactorResponse:
    fields = body.model_fields_set
    if "name" in fields and body.name is None:
        raise ValidationError("name cannot be null", code="INVALID_MOOD_FACTOR")
    if "sort_order" in fields and body.sort_order is None:
        raise ValidationError("sort_order cannot be null", code="INVALID_MOOD_FACTOR")

    updated = container.mood_service.update_factor(
        factor_id,
        name=body.name if ("name" in fields and body.name is not None) else UNSET,
        sort_order=(
            body.sort_order if ("sort_order" in fields and body.sort_order is not None) else UNSET
        ),
    )
    return MoodFactorResponse.from_entity(updated)


@router.delete("/factors/{factor_id}", response_model=MoodDeleteResponse)
def delete_mood_factor(factor_id: str, container: ContainerDep) -> MoodDeleteResponse:
    deleted = container.mood_service.delete_factor(factor_id)
    return MoodDeleteResponse(id=factor_id, deleted=deleted)
