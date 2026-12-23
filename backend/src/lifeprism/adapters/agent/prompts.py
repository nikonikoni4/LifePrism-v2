"""Render the shared, bundled LifePrism prompt registry once per turn."""

from __future__ import annotations

import re
from dataclasses import dataclass
from datetime import datetime
from functools import cache
from pathlib import Path
from typing import Literal

from pydantic import BaseModel, ConfigDict

_TOKEN = re.compile(r"\{\{([a-z][a-z0-9_]*)\}\}")


class Section(BaseModel):
    model_config = ConfigDict(extra="forbid", frozen=True)
    id: str
    type: Literal["system", "system_reminder", "runtime"]
    order: int
    file: str | None = None
    source: Literal["agents_md", "model_prompt"] | None = None
    params: tuple[str, ...] = ()
    requires_tools: bool | None = None
    requires_any_tool: tuple[str, ...] = ()
    when_present: str | None = None


class Registry(BaseModel):
    model_config = ConfigDict(extra="forbid", frozen=True)
    version: Literal[1]
    sections: tuple[Section, ...]


@dataclass(frozen=True)
class RenderedSection:
    name: str
    order: int
    text: str


@dataclass(frozen=True)
class Prompt:
    sections: tuple[RenderedSection, ...]
    reminder: str
    runtime: str


def load_templates(root: Path) -> tuple[tuple[Section, str], ...]:
    registry = Registry.model_validate_json((root / "registry.json").read_bytes(), strict=True)
    templates: list[tuple[Section, str]] = []
    seen: set[str] = set()
    for s in sorted(registry.sections, key=lambda item: item.order):
        if s.id in seen or (s.file is None) == (s.source is None):
            raise ValueError(f"Invalid prompt section: {s.id}")
        seen.add(s.id)
        body = ""
        if s.file is not None:
            path = (root / s.file).resolve()
            if not path.is_relative_to(root.resolve()) or path.suffix != ".md":
                raise ValueError(f"Invalid prompt file: {s.id}")
            body = path.read_text(encoding="utf-8").strip()
            if not body:
                raise ValueError(f"Empty prompt: {s.id}")
        rest = _TOKEN.sub("", body)
        if "{{" in rest or "}}" in rest or set(_TOKEN.findall(body)) != set(s.params):
            raise ValueError(f"Invalid prompt parameters: {s.id}")
        templates.append((s, body))
    return tuple(templates)


@cache
def bundled_templates() -> tuple[tuple[Section, str], ...]:
    # Installed wheels carry their own copy. Editable checkouts use the source directly.
    path = Path(__file__).resolve()
    bundled = path.with_name("_prompts")
    return load_templates(bundled if bundled.is_dir() else path.parents[5] / "shared/agent/prompts")


def render_prompt(*, tools: set[str], values: dict[str, str]) -> Prompt:
    sections: list[RenderedSection] = []
    reminders: list[str] = []
    runtime: list[str] = []
    for s, body in bundled_templates():
        if s.requires_tools is not None and s.requires_tools != bool(tools):
            continue
        if s.requires_any_tool and tools.isdisjoint(s.requires_any_tool):
            continue
        if s.when_present and not values.get(s.when_present, "").strip():
            continue
        if s.source:
            text = values.get(s.source, "").strip()
            if not text:
                continue
        else:
            # Replace once. Values such as a user's name are never parsed as templates.
            text = _TOKEN.sub(lambda match: values[match[1]], body)
        if s.type == "system":
            sections.append(RenderedSection(name=s.id, order=s.order, text=text))
        elif s.type == "system_reminder":
            reminders.append(text)
        else:
            runtime.append(text)
    if not {"identity", "safety_guardrails"}.issubset(s.name for s in sections):
        raise ValueError("Missing required system sections")
    return Prompt(tuple(sections), "\n".join(reminders), "\n".join(runtime))


def windows_values(bot_name: str, agents_md: str, now: datetime, decisions: str) -> dict[str, str]:
    local = now.astimezone()
    offset = local.strftime("%z")
    return {
        "bot_name": bot_name,
        "platform": "Windows",
        "local_time": local.strftime("%Y-%m-%dT%H:%M"),
        "timezone": f"UTC{offset[:3]}:{offset[3:]}",
        "agents_md": agents_md,
        "recent_decisions": decisions,
    }
