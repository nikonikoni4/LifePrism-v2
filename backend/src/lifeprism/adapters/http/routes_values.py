from __future__ import annotations

from fastapi import APIRouter, Request, Response, status
from pydantic import BaseModel, Field

from lifeprism.adapters.http.schemas import CanonicalUtcField
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.values.domain import (
    CoreValue,
    ScenarioKind,
    ValueFilament,
    ValueScenario,
)

router = APIRouter(prefix="/api/v1", tags=["values"])


# ==================== DTOs ====================


class ValueScenarioDTO(BaseModel):
    id: str
    value_id: str
    kind: ScenarioKind
    context: str
    commitment: str
    practice: str
    quadrant: int
    sort_order: int
    created_at: CanonicalUtcField
    updated_at: CanonicalUtcField


class CoreValueDTO(BaseModel):
    id: str
    roman: str
    keyword: str
    english: str
    essence: str
    accent: str
    halo_rgb: str
    world_x: float
    world_y: float
    world_z: float
    mobile_x: float
    mobile_y: float
    sort_order: int
    created_at: CanonicalUtcField
    updated_at: CanonicalUtcField
    scenarios: list[ValueScenarioDTO]


class ValueFilamentDTO(BaseModel):
    id: str
    from_value_id: str
    to_value_id: str
    tension: float


class ValueUniverseResponse(BaseModel):
    values: list[CoreValueDTO]
    filaments: list[ValueFilamentDTO]


class CreateCoreValueRequest(BaseModel):
    keyword: str = Field(..., min_length=1, max_length=32)
    english: str = Field(default="", max_length=48)
    essence: str = Field(default="", max_length=400)
    roman: str | None = Field(default=None, max_length=16)
    accent: str = Field(default="#2B4C6F", min_length=7, max_length=7)
    halo_rgb: str = Field(default="", max_length=32)
    world_x: float = 0.0
    world_y: float = 0.0
    world_z: float = 1.0
    mobile_x: float = 0.0
    mobile_y: float = 0.0


class UpdateCoreValueRequest(BaseModel):
    keyword: str | None = Field(default=None, min_length=1, max_length=32)
    english: str | None = Field(default=None, max_length=48)
    essence: str | None = Field(default=None, max_length=400)
    roman: str | None = Field(default=None, max_length=16)
    accent: str | None = Field(default=None, min_length=7, max_length=7)
    halo_rgb: str | None = Field(default=None, max_length=32)
    world_x: float | None = None
    world_y: float | None = None
    world_z: float | None = None
    mobile_x: float | None = None
    mobile_y: float | None = None
    sort_order: int | None = Field(default=None, ge=0)


class CreateScenarioRequest(BaseModel):
    kind: ScenarioKind
    context: str = Field(..., min_length=1, max_length=200)
    commitment: str = Field(..., min_length=1, max_length=400)
    practice: str = Field(default="", max_length=1000)
    quadrant: int | None = Field(default=None, ge=0, le=3)


class UpdateScenarioRequest(BaseModel):
    kind: ScenarioKind | None = None
    context: str | None = Field(default=None, min_length=1, max_length=200)
    commitment: str | None = Field(default=None, min_length=1, max_length=400)
    practice: str | None = Field(default=None, max_length=1000)
    quadrant: int | None = Field(default=None, ge=0, le=3)
    sort_order: int | None = Field(default=None, ge=0)


class CreateFilamentRequest(BaseModel):
    from_value_id: str = Field(..., min_length=1)
    to_value_id: str = Field(..., min_length=1)
    tension: float = Field(default=0.75, ge=0.0, le=1.0)


# ==================== Converters ====================


def _to_scenario_dto(sc: ValueScenario) -> ValueScenarioDTO:
    return ValueScenarioDTO(
        id=sc.id,
        value_id=sc.value_id,
        kind=sc.kind,
        context=sc.context,
        commitment=sc.commitment,
        practice=sc.practice,
        quadrant=sc.quadrant,
        sort_order=sc.sort_order,
        created_at=str(sc.created_at),
        updated_at=str(sc.updated_at),
    )


def _to_value_dto(val: CoreValue, scenarios: list[ValueScenario]) -> CoreValueDTO:
    return CoreValueDTO(
        id=val.id,
        roman=val.roman,
        keyword=val.keyword,
        english=val.english,
        essence=val.essence,
        accent=val.accent,
        halo_rgb=val.halo_rgb,
        world_x=val.world_x,
        world_y=val.world_y,
        world_z=val.world_z,
        mobile_x=val.mobile_x,
        mobile_y=val.mobile_y,
        sort_order=val.sort_order,
        created_at=str(val.created_at),
        updated_at=str(val.updated_at),
        scenarios=[_to_scenario_dto(s) for s in scenarios],
    )


def _to_filament_dto(fil: ValueFilament) -> ValueFilamentDTO:
    return ValueFilamentDTO(
        id=fil.id,
        from_value_id=fil.from_value_id,
        to_value_id=fil.to_value_id,
        tension=fil.tension,
    )


def _container(request: Request) -> AppContainer:
    return request.app.state.container


# ==================== Values Routes ====================


@router.get("/values/universe", response_model=ValueUniverseResponse)
def get_values_universe(request: Request) -> ValueUniverseResponse:
    snap = _container(request).values_service.get_universe()
    return ValueUniverseResponse(
        values=[_to_value_dto(item.value, item.scenarios) for item in snap.values],
        filaments=[_to_filament_dto(f) for f in snap.filaments],
    )


@router.post("/values", response_model=CoreValueDTO, status_code=status.HTTP_201_CREATED)
def create_core_value(request: Request, body: CreateCoreValueRequest) -> CoreValueDTO:
    created = _container(request).values_service.create_value(
        keyword=body.keyword,
        english=body.english,
        essence=body.essence,
        roman=body.roman,
        accent=body.accent,
        halo_rgb=body.halo_rgb,
        world_x=body.world_x,
        world_y=body.world_y,
        world_z=body.world_z,
        mobile_x=body.mobile_x,
        mobile_y=body.mobile_y,
    )
    return _to_value_dto(created, [])


@router.patch("/values/{value_id}", response_model=CoreValueDTO)
def update_core_value(
    request: Request,
    value_id: str,
    body: UpdateCoreValueRequest,
) -> CoreValueDTO:
    svc = _container(request).values_service
    updated = svc.update_value(
        value_id,
        keyword=body.keyword,
        english=body.english,
        essence=body.essence,
        roman=body.roman,
        accent=body.accent,
        halo_rgb=body.halo_rgb,
        world_x=body.world_x,
        world_y=body.world_y,
        world_z=body.world_z,
        mobile_x=body.mobile_x,
        mobile_y=body.mobile_y,
        sort_order=body.sort_order,
    )
    snap = svc.get_universe()
    empty_scenarios: list[ValueScenario] = []
    scenarios = next(
        (v.scenarios for v in snap.values if v.value.id == updated.id), empty_scenarios
    )
    return _to_value_dto(updated, scenarios)


@router.delete("/values/{value_id}", status_code=status.HTTP_204_NO_CONTENT)
def delete_core_value(request: Request, value_id: str) -> Response:
    _container(request).values_service.delete_value(value_id)
    return Response(status_code=status.HTTP_204_NO_CONTENT)


@router.post(
    "/values/{value_id}/scenarios",
    response_model=ValueScenarioDTO,
    status_code=status.HTTP_201_CREATED,
)
def create_value_scenario(
    request: Request,
    value_id: str,
    body: CreateScenarioRequest,
) -> ValueScenarioDTO:
    created = _container(request).values_service.create_scenario(
        value_id=value_id,
        kind=body.kind,
        context=body.context,
        commitment=body.commitment,
        practice=body.practice,
        quadrant=body.quadrant,
    )
    return _to_scenario_dto(created)


@router.patch("/values/scenarios/{scenario_id}", response_model=ValueScenarioDTO)
def update_value_scenario(
    request: Request,
    scenario_id: str,
    body: UpdateScenarioRequest,
) -> ValueScenarioDTO:
    updated = _container(request).values_service.update_scenario(
        scenario_id,
        kind=body.kind,
        context=body.context,
        commitment=body.commitment,
        practice=body.practice,
        quadrant=body.quadrant,
        sort_order=body.sort_order,
    )
    return _to_scenario_dto(updated)


@router.delete("/values/scenarios/{scenario_id}", status_code=status.HTTP_204_NO_CONTENT)
def delete_value_scenario(request: Request, scenario_id: str) -> Response:
    _container(request).values_service.delete_scenario(scenario_id)
    return Response(status_code=status.HTTP_204_NO_CONTENT)


@router.post(
    "/values/filaments",
    response_model=ValueFilamentDTO,
    status_code=status.HTTP_201_CREATED,
)
def create_value_filament(request: Request, body: CreateFilamentRequest) -> ValueFilamentDTO:
    created = _container(request).values_service.create_filament(
        from_value_id=body.from_value_id,
        to_value_id=body.to_value_id,
        tension=body.tension,
    )
    return _to_filament_dto(created)


@router.delete("/values/filaments/{filament_id}", status_code=status.HTTP_204_NO_CONTENT)
def delete_value_filament(request: Request, filament_id: str) -> Response:
    _container(request).values_service.delete_filament(filament_id)
    return Response(status_code=status.HTTP_204_NO_CONTENT)
