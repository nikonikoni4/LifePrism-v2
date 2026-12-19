"""Pure cleanup and classification keys; durations always refer to one input span."""

from __future__ import annotations

import re
from dataclasses import dataclass

_TAB_SUFFIX = re.compile(r"\s*和另外\s*\d+\s*个标签页.*$")


def app_key(name: str) -> str:
    return name.strip().casefold().removesuffix(".exe").strip()


def clean_title(title: str) -> str:
    return _TAB_SUFFIX.sub("", title.strip()).strip()


def entry_key(app: str, title: str, multi: bool) -> tuple[str, str]:
    return (app_key(app), clean_title(title).casefold() if multi else "")


@dataclass(frozen=True, slots=True)
class Category:
    id: str
    name: str
    parent_id: str | None
    color: str


@dataclass(frozen=True, slots=True)
class Label:
    category_id: str
    subcategory_id: str | None

    def valid(self, tree: dict[str, Category]) -> bool:
        parent = tree.get(self.category_id)
        child = tree.get(self.subcategory_id) if self.subcategory_id else None
        return bool(
            parent
            and parent.parent_id is None
            and (self.subcategory_id is None or (child and child.parent_id == parent.id))
        )


@dataclass(frozen=True, slots=True)
class Item:
    id: str
    seq: int
    app: str
    title: str
    seconds: int
    multi: bool

    @property
    def key(self) -> tuple[str, str]:
        return (self.app, self.title.casefold() if self.multi else "")

    def branch(self, threshold: int) -> str:
        if not self.multi:
            return "single"
        return "long" if self.seconds >= threshold else "short"


def clean(
    key: str, seq: int, app: str, title: str, seconds: int, minimum: int, multipurpose: set[str]
) -> Item | None:
    app = app_key(app)
    title = clean_title(title)
    multi = app in multipurpose
    if not app or seconds < minimum or (multi and not title):
        return None
    return Item(key, seq, app, title, seconds, multi)
