# ruff: noqa: RUF001
"""LifePrism owns routing and authorization. myagent only sees ordinary tools."""

from __future__ import annotations

import asyncio
from typing import Any, override

from myagent.agent.core.tool.tool import Tool, ToolErrorType, ToolResult

from lifeprism.adapters.agent.records.queries import query
from lifeprism.adapters.agent.records.schema import (
    TOOLS,
    Access,
    Args,
    available,
    parameters,
    parse,
)
from lifeprism.adapters.agent.records.writes import dump, write
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.chat.application import Turn
from lifeprism.shared import ConflictError, DomainError, ValidationError


class RecordTool(Tool):
    def __init__(self, app: AppContainer, turn: Turn, name: str, access: Access):
        super().__init__()
        self.app = app
        self.turn = turn
        self._name = name
        self.access = access
        self._parameters = parameters(name, access)

    @property
    @override
    def name(self) -> str:
        return self._name

    @property
    @override
    def description(self) -> str:
        return TOOLS[self.name].description

    @property
    def prompt_files(self) -> tuple[str, ...]:
        return TOOLS[self.name].prompt_files

    @property
    @override
    def parameters(self) -> Args:
        return self._parameters

    def call(self, raw: Args) -> str:
        args = parse(self.name, raw)
        if self.name.startswith("write_"):
            return dump(write(self.app, self.turn, self.name, args, self.access))
        with self.app.db.read():
            access = self.access.recheck(self.app)
            if self.name not in available(access):
                raise PermissionError
            result, targets = query(self.app, self.name, args, access)
            text = dump(result)
            if len(text) > 48000:
                raise ValidationError("匹配内容过多，请减少 limit、缩小日期范围或使用统计指标")
        self.app.record_actions.add(self.turn, self.name, "read", targets)
        return text

    @override
    async def execute(self, **kwargs: Any) -> ToolResult | str:
        try:
            return await asyncio.to_thread(self.call, kwargs)
        except PermissionError:
            return ToolResult.error(
                "未授权访问或目标只读，请勿绕过权限。", ToolErrorType.Permission_Denied
            )
        except ConflictError as exc:
            return ToolResult(
                str(exc), ToolErrorType.TOOL_EXECUTION, diagnostic_code="record_conflict"
            )
        except DomainError as exc:
            return ToolResult.error(str(exc), ToolErrorType.PARAM_VALIDATION)
        except (ValueError, OverflowError):
            return ToolResult.error(
                "日期、数值或记录内容无效，请核对。", ToolErrorType.PARAM_VALIDATION
            )


def business_tools(app: AppContainer, turn: Turn) -> list[RecordTool]:
    access = Access.load(app)
    return [RecordTool(app, turn, name, access) for name in available(access)]
