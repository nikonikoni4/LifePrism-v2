from datetime import date
from hashlib import sha256
from typing import Annotated, Literal
from uuid import UUID

from fastapi import APIRouter, Query, Request
from pydantic import BaseModel, ConfigDict, Field

from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.habits.application import Command, HabitProfile, HabitSnapshot

router = APIRouter(prefix="/api/v1/habits", tags=["habits"])


class HabitFields(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    name: str = Field(min_length=1, max_length=80)
    icon: str = Field(min_length=1, max_length=32)
    cue: str = Field(max_length=200)
    minimum: str = Field(max_length=200)
    motivation: str = Field(max_length=500)


class HabitWrite(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    request_id: UUID
    instance_id: str = Field(min_length=1, max_length=128)
    zone: str = Field(min_length=1, max_length=100)
    today: date
    action: Literal[
        "save",
        "check",
        "undo",
        "delete",
        "pause",
        "resume",
        "restart",
        "backfill",
        "chain",
        "remove_chain",
    ]
    id: str = Field(default="", max_length=36)
    revision: int = Field(default=0, ge=0, strict=True)
    profile: HabitFields | None = None
    level: int = Field(default=0, ge=0, le=4, strict=True)
    frequency: Literal["daily", "workdays", "weekend", "custom"] = "daily"
    days: tuple[Annotated[int, Field(ge=1, le=7, strict=True)], ...] = Field(
        default=(), max_length=7
    )
    confirmed: bool = False
    dates: tuple[date, ...] = Field(default=(), max_length=6)
    name: str = Field(default="", max_length=80)
    anchor: str = Field(default="", max_length=100)
    reminder: str = Field(default="", pattern=r"^(?:|(?:[01]\d|2[0-3]):[0-5]\d)$")
    steps: list[UUID] = Field(default_factory=list[UUID], max_length=50)


@router.get("", operation_id="listHabits")
def list_habits(
    request: Request, zone: Annotated[str, Query(min_length=1, max_length=100)]
) -> HabitSnapshot:
    app: AppContainer = request.app.state.container
    return app.habit_service.read(zone)


@router.post("", operation_id="applyHabitCommand")
def apply_habit(request: Request, body: HabitWrite) -> HabitSnapshot:
    app: AppContainer = request.app.state.container
    cmd = Command(
        str(body.request_id),
        body.instance_id,
        body.today,
        body.action,
        body.id,
        body.revision,
        HabitProfile(**body.profile.model_dump()) if body.profile else None,
        body.level,
        body.frequency,
        body.days,
        body.confirmed,
        body.dates,
        body.name,
        body.anchor,
        body.reminder,
        list(map(str, body.steps)),
    )
    return app.habit_service.execute(
        body.zone, cmd, sha256(body.model_dump_json().encode()).hexdigest()
    )
