from dataclasses import dataclass


@dataclass(frozen=True)
class ActivityEntry:
    id: str
    app: str
    title: str
    started_at: str
    ended_at: str
    category_id: str | None
    subcategory_id: str | None
    app_description: str | None


@dataclass(frozen=True)
class ActivityCategory:
    id: str
    parent_id: str | None
    name: str
    color: str
    enabled: bool


@dataclass(frozen=True)
class ActivityMapping:
    app: str
    title: str
    category_id: str
    subcategory_id: str | None
    description: str | None
