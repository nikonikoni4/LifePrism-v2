# ruff: noqa: RUF001
"""Strictly sandboxed file tools confined to <data_dir>/agent/."""

from __future__ import annotations

import asyncio
import os
import tempfile
from collections.abc import Callable
from enum import StrEnum
from pathlib import Path
from typing import Any, override

from myagent.agent.core.tool.tool import Tool, ToolErrorType, ToolResult

from lifeprism.contexts.chat.application import MAX_AGENTS_MD_CHARS

_MAX_FILE_BYTES = 64 * 1024
_MAX_LIST_ENTRIES = 200
_TMP_PREFIX = ".lifeprism-tmp-"


class FileFailure(StrEnum):
    NOT_FOUND = "file_not_found"
    ENCODING = "file_encoding"
    NO_MATCH = "edit_no_match"
    AMBIGUOUS = "edit_ambiguous"
    TOO_LARGE = "file_too_large"
    IO = "file_io"


class AgentPathError(ValueError):
    """Raised when a requested path escapes or violates the agent/ workspace sandbox."""


class _FileError(ValueError):
    def __init__(self, message: str, code: FileFailure) -> None:
        super().__init__(message)
        self.code = code


async def _workspace_call[**P](
    operation: Callable[P, str], *args: P.args, **kwargs: P.kwargs
) -> ToolResult | str:
    try:
        return await asyncio.to_thread(operation, *args, **kwargs)
    except AgentPathError as exc:
        return ToolResult.error(str(exc), ToolErrorType.Permission_Denied)
    except _FileError as exc:
        message, code = str(exc), exc.code
    except FileNotFoundError:
        message, code = "文件不存在，请先列出目录确认路径。", FileFailure.NOT_FOUND
    except UnicodeError:
        message, code = "文件内容不是有效的 UTF-8 文本。", FileFailure.ENCODING
    except OSError:
        message, code = "文件操作失败，请检查文件权限或占用情况。", FileFailure.IO
    return ToolResult(message, ToolErrorType.TOOL_EXECUTION, diagnostic_code=code.value)


def _is_link(path: Path) -> bool:
    return path.is_symlink() or path.is_junction()


def resolve_agent_path(agent_dir: Path, raw_path: str, *, allow_root: bool = False) -> Path:
    """Resolve a user/LLM-supplied path strictly within agent_dir (fail-closed)."""
    if "\x00" in raw_path:
        raise AgentPathError("路径不能包含空字节")
    stripped = raw_path.strip()

    if _is_link(agent_dir):
        raise AgentPathError("agent 目录不能是符号链接或联接点")
    agent_dir.mkdir(parents=True, exist_ok=True)
    root_resolved = agent_dir.resolve()

    if stripped in ("", "."):
        if allow_root:
            return root_resolved
        raise AgentPathError("请提供 agent/ 目录内的具体相对文件路径（例如 AGENTS.md）")

    candidate = Path(stripped)
    if candidate.is_absolute():
        resolved_candidate = candidate.resolve()
        if not resolved_candidate.is_relative_to(root_resolved):
            raise AgentPathError(f"路径超出允许的 agent/ 目录范围：{raw_path}")
        rel_path = resolved_candidate.relative_to(root_resolved)
    else:
        normalized_rel = stripped.replace("\\", "/")
        parts = [p for p in normalized_rel.split("/") if p not in ("", ".")]
        if not parts:
            if allow_root:
                return root_resolved
            raise AgentPathError("请提供有效的文件路径")
        for part in parts:
            if part == "..":
                raise AgentPathError("禁止使用 .. 越界访问上级目录")
            if ":" in part:
                raise AgentPathError("文件路径不能包含冒号")
            if part.startswith(_TMP_PREFIX):
                raise AgentPathError("禁止访问内部临时文件")
        rel_path = Path(*parts)

    if not rel_path.parts:
        if allow_root:
            return root_resolved
        raise AgentPathError("不能将 agent/ 根目录本身当作文件操作")

    for part in rel_path.parts:
        if part in ("", ".", "..") or ":" in part or part.startswith(_TMP_PREFIX):
            raise AgentPathError(f"非法的路径段：{part}")

    # Walk every segment from root_resolved downward and reject any symlink / junction.
    cursor = root_resolved
    for part in rel_path.parts:
        cursor = cursor / part
        if cursor.exists() or cursor.is_symlink():
            if _is_link(cursor):
                raise AgentPathError("禁止通过符号链接或联接点访问文件")
            if not cursor.resolve().is_relative_to(root_resolved):
                raise AgentPathError("路径解析结果超出 agent/ 目录范围")

    final_resolved = cursor.resolve()
    if not final_resolved.is_relative_to(root_resolved):
        raise AgentPathError("路径解析结果超出 agent/ 目录范围")
    if final_resolved == root_resolved and not allow_root:
        raise AgentPathError("不能将 agent/ 根目录本身当作文件操作")
    return final_resolved


def _atomic_write_text(agent_dir: Path, target: Path, content: str) -> None:
    encoded = content.encode("utf-8")
    if target == agent_dir.resolve() / "AGENTS.md":
        if len(content) > MAX_AGENTS_MD_CHARS:
            raise _FileError(
                f"共享提示词不能超过 {MAX_AGENTS_MD_CHARS} 个字符", FileFailure.TOO_LARGE
            )
    elif len(encoded) > _MAX_FILE_BYTES:
        raise _FileError(f"文件内容过大（上限 {_MAX_FILE_BYTES} 字节）", FileFailure.TOO_LARGE)
    # Validate every parent directory inside agent_dir before creating it.
    root_resolved = agent_dir.resolve()
    rel_parent = target.parent.relative_to(root_resolved)
    cursor = root_resolved
    for part in rel_parent.parts:
        cursor = cursor / part
        if cursor.exists() or cursor.is_symlink():
            if _is_link(cursor):
                raise AgentPathError("父目录包含符号链接，已拒绝写入")
            if not cursor.is_dir():
                raise AgentPathError(f"父路径不是目录：{part}")
        else:
            cursor.mkdir(exist_ok=True)
    if target.exists() and (target.is_dir() or _is_link(target)):
        raise AgentPathError("目标路径不是普通文件，已拒绝写入")

    tmp_path: Path | None = None
    try:
        fd, raw_tmp = tempfile.mkstemp(prefix=_TMP_PREFIX, suffix=".tmp", dir=target.parent)
        tmp_path = Path(raw_tmp)
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as handle:
            handle.write(content)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp_path, target)
        tmp_path = None
    finally:
        if tmp_path is not None:
            tmp_path.unlink(missing_ok=True)


def _list_files_sync(agent_dir: Path, subdir: str) -> str:
    base = resolve_agent_path(agent_dir, subdir, allow_root=True)
    root_resolved = agent_dir.resolve()
    if not base.exists():
        return "目录不存在或为空。"
    if not base.is_dir():
        raise AgentPathError("指定路径不是目录")
    entries: list[str] = []
    for current, dirs, files in os.walk(base, followlinks=False):
        current_path = Path(current)
        dirs[:] = sorted(
            d for d in dirs if not _is_link(current_path / d) and not d.startswith(_TMP_PREFIX)
        )
        for name in sorted(files):
            if name.startswith(_TMP_PREFIX):
                continue
            file_path = current_path / name
            if _is_link(file_path):
                continue
            resolved = file_path.resolve()
            if not resolved.is_relative_to(root_resolved):
                continue
            rel = resolved.relative_to(root_resolved).as_posix()
            size = file_path.stat().st_size
            entries.append(f"- {rel} ({size} bytes)")
            if len(entries) >= _MAX_LIST_ENTRIES:
                entries.append(f"...（已达到最多 {_MAX_LIST_ENTRIES} 条显示上限）")
                return "\n".join(entries)
    if not entries:
        return "agent/ 目录当前没有文件。"
    return "\n".join(entries)


def _read_file_sync(agent_dir: Path, path: str) -> str:
    target = resolve_agent_path(agent_dir, path, allow_root=False)
    if not target.exists():
        raise FileNotFoundError(f"文件不存在：{path}")
    if target.is_dir():
        raise AgentPathError(f"目标是目录而非文件：{path}")
    size = target.stat().st_size
    limit = (
        MAX_AGENTS_MD_CHARS * 4 if target == agent_dir.resolve() / "AGENTS.md" else _MAX_FILE_BYTES
    )
    if size > limit:
        raise _FileError(f"文件过大（{size} 字节，上限 {limit} 字节）", FileFailure.TOO_LARGE)
    text = target.read_text(encoding="utf-8")
    # A tool message must be non-empty even when reading a new, zero-byte AGENTS.md.
    return text or "文件为空（0 字节）。"


def _write_file_sync(agent_dir: Path, path: str, content: str) -> str:
    if "\x00" in content:
        raise AgentPathError("文件内容不能包含空字节")
    target = resolve_agent_path(agent_dir, path, allow_root=False)
    normalized = content.replace("\r\n", "\n").replace("\r", "\n")
    _atomic_write_text(agent_dir, target, normalized)
    rel = target.relative_to(agent_dir.resolve()).as_posix()
    return f"已写入 agent/{rel}（{len(normalized.encode('utf-8'))} 字节）。"


def _edit_file_sync(
    agent_dir: Path,
    path: str,
    old_text: str,
    new_text: str,
    replace_all: bool,
) -> str:
    if not old_text:
        raise AgentPathError("old_text 不能为空")
    if "\x00" in new_text:
        raise AgentPathError("new_text 不能包含空字节")
    target = resolve_agent_path(agent_dir, path, allow_root=False)
    if not target.exists():
        raise FileNotFoundError(f"文件不存在：{path}")
    if target.is_dir():
        raise AgentPathError(f"目标是目录而非文件：{path}")
    current = target.read_text(encoding="utf-8").replace("\r\n", "\n").replace("\r", "\n")
    needle = old_text.replace("\r\n", "\n").replace("\r", "\n")
    replacement = new_text.replace("\r\n", "\n").replace("\r", "\n")
    occurrences = current.count(needle)
    if occurrences == 0:
        raise _FileError("未在文件中找到完全匹配的 old_text", FileFailure.NO_MATCH)
    if occurrences > 1 and not replace_all:
        raise _FileError(
            f"old_text 在文件中匹配了 {occurrences} 次；请提供更长上下文或传 replace_all=true",
            FileFailure.AMBIGUOUS,
        )
    updated = (
        current.replace(needle, replacement)
        if replace_all
        else current.replace(needle, replacement, 1)
    )
    _atomic_write_text(agent_dir, target, updated)
    rel = target.relative_to(agent_dir.resolve()).as_posix()
    count = occurrences if replace_all else 1
    return f"已更新 agent/{rel}（替换 {count} 处）。"


class WorkspaceTool(Tool):
    prompt_files: tuple[str, ...] = ("windows/workspace",)

    def __init__(self, agent_dir: Path) -> None:
        super().__init__()
        self._agent_dir = agent_dir


class AgentListFilesTool(WorkspaceTool):
    @property
    @override
    def name(self) -> str:
        return "agent_list_files"

    @property
    @override
    def description(self) -> str:
        return (
            "列出 agent/ 工作目录内的文件列表（含 AGENTS.md 及子目录文件）。"
            "仅在需要查看 agent/ 中已有哪些偏好、规则或笔记文件时调用。"
        )

    @property
    @override
    def parameters(self) -> dict[str, Any]:
        return {
            "type": "object",
            "properties": {
                "subdir": {
                    "type": "string",
                    "description": "可选：agent/ 下的相对子目录路径，留空表示列出整个 agent/ 目录。",
                }
            },
            "required": [],
        }

    @override
    async def execute(self, subdir: str = "") -> ToolResult | str:
        return await _workspace_call(_list_files_sync, self._agent_dir, subdir)


class AgentReadFileTool(WorkspaceTool):
    @property
    @override
    def name(self) -> str:
        return "agent_read_file"

    @property
    @override
    def description(self) -> str:
        return (
            "读取 agent/ 工作目录内的 UTF-8 文本文件内容（如 AGENTS.md 或其他笔记文件）。"
            "只能访问 agent/ 内的相对路径。"
        )

    @property
    @override
    def parameters(self) -> dict[str, Any]:
        return {
            "type": "object",
            "properties": {
                "path": {
                    "type": "string",
                    "description": "相对于 agent/ 目录的文件路径，例如 AGENTS.md 或 notes/style.md。",
                }
            },
            "required": ["path"],
        }

    @override
    async def execute(self, path: str = "") -> ToolResult | str:
        return await _workspace_call(_read_file_sync, self._agent_dir, path)


class AgentWriteFileTool(WorkspaceTool):
    prompt_files = (*WorkspaceTool.prompt_files, "windows/workspace_write")

    @property
    @override
    def name(self) -> str:
        return "agent_write_file"

    @property
    @override
    def description(self) -> str:
        return (
            "在 agent/ 工作目录内创建或完整覆盖写入一个 UTF-8 文本文件（如 AGENTS.md 或子目录笔记）。"
            "仅在用户明确要求保存、记住或整理偏好/笔记时调用；会覆盖已有文件内容，局部修改优先使用 agent_edit_file。"
        )

    @property
    @override
    def parameters(self) -> dict[str, Any]:
        return {
            "type": "object",
            "properties": {
                "path": {
                    "type": "string",
                    "description": "相对于 agent/ 目录的文件路径，例如 AGENTS.md。",
                },
                "content": {
                    "type": "string",
                    "description": "要写入的完整 UTF-8 文本内容。",
                },
            },
            "required": ["path", "content"],
        }

    @override
    async def execute(self, path: str = "", content: str = "") -> ToolResult | str:
        return await _workspace_call(_write_file_sync, self._agent_dir, path, content)


class AgentEditFileTool(WorkspaceTool):
    prompt_files = (*WorkspaceTool.prompt_files, "windows/workspace_write")

    @property
    @override
    def name(self) -> str:
        return "agent_edit_file"

    @property
    @override
    def description(self) -> str:
        return (
            "对 agent/ 工作目录内已存在的文本文件执行精确文本替换（如更新 AGENTS.md 中的某一段）。"
            "修改前若不确定原文，请先调用 agent_read_file。"
        )

    @property
    @override
    def parameters(self) -> dict[str, Any]:
        return {
            "type": "object",
            "properties": {
                "path": {
                    "type": "string",
                    "description": "相对于 agent/ 目录的文件路径，例如 AGENTS.md。",
                },
                "old_text": {
                    "type": "string",
                    "description": "文件中需要被替换的原文片段（必须精确匹配）。",
                },
                "new_text": {
                    "type": "string",
                    "description": "替换后的新文本（传空字符串表示删除该片段）。",
                },
                "replace_all": {
                    "type": "boolean",
                    "description": "可选：是否替换全部匹配项，默认 false。",
                },
            },
            "required": ["path", "old_text", "new_text"],
        }

    @override
    async def execute(
        self,
        path: str = "",
        old_text: str = "",
        new_text: str = "",
        replace_all: bool = False,
    ) -> ToolResult | str:
        return await _workspace_call(
            _edit_file_sync, self._agent_dir, path, old_text, new_text, replace_all
        )


def build_agent_workspace_tools(agent_dir: Path) -> list[WorkspaceTool]:
    """Only direct workspace implementations in this module are built-ins."""
    return [
        tool(agent_dir) for tool in WorkspaceTool.__subclasses__() if tool.__module__ == __name__
    ]
