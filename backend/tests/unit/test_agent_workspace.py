from __future__ import annotations

import asyncio
from pathlib import Path
from unittest.mock import patch

import pytest
from myagent.agent.core.tool.tool import ToolErrorType, ToolResult

from lifeprism.adapters.agent.prompts import render_prompt
from lifeprism.adapters.agent.tools import (
    AgentEditFileTool,
    AgentListFilesTool,
    AgentPathError,
    AgentReadFileTool,
    AgentWriteFileTool,
    WorkspaceTool,
    build_agent_workspace_tools,
    resolve_agent_path,
)
from lifeprism.contexts.chat.application import DEFAULT_BOT_NAME, MAX_AGENTS_MD_CHARS
from lifeprism.contexts.chat.infra.settings import LocalChatSettingsStore
from lifeprism.infra.db import Database
from lifeprism.infra.preferences import Preferences
from lifeprism.shared import ValidationError


def test_workspace_registration_only_includes_local_implementations(tmp_path: Path) -> None:
    class ExternalTool(WorkspaceTool):
        pass

    assert ExternalTool in WorkspaceTool.__subclasses__()
    tools = build_agent_workspace_tools(tmp_path)
    assert [type(tool) for tool in tools] == [
        AgentListFilesTool,
        AgentReadFileTool,
        AgentWriteFileTool,
        AgentEditFileTool,
    ]


def test_internal_prompt_sections_separate_identity_and_non_overridable_guardrails(
    tmp_path: Path,
) -> None:
    sections = render_prompt(
        tools=build_agent_workspace_tools(tmp_path),
        values={
            "bot_name": "阿默",
            "platform": "Windows",
            "timezone": "UTC",
            "local_time": "09:00",
        },
    ).sections
    names = [s.name for s in sections]
    assert len(sections) >= 2
    assert names == [
        "identity",
        "common/tool_policy",
        "windows/workspace",
        "windows/workspace_write",
        "safety_guardrails",
    ]
    assert [s.order for s in sections] == sorted(s.order for s in sections)
    assert "阿默" in sections[0].text
    assert "agent/" in sections[2].text
    assert "修改文件" in sections[3].text
    guardrails = sections[-1].text
    assert "严禁侮辱" in guardrails
    assert "心理危机" in guardrails
    assert "紧急医疗" in guardrails
    assert "<system-reminder>" in guardrails


def test_resolve_agent_path_blocks_traversal_and_symlinks(tmp_path: Path) -> None:
    agent_dir = tmp_path / "agent"
    agent_dir.mkdir()
    outside = tmp_path / "secret.txt"
    outside.write_text("top-secret", encoding="utf-8")

    valid = resolve_agent_path(agent_dir, "AGENTS.md")
    assert valid == (agent_dir / "AGENTS.md").resolve()

    nested = resolve_agent_path(agent_dir, "notes/prefs.md")
    assert nested == (agent_dir / "notes" / "prefs.md").resolve()

    for bad in (
        "",
        ".",
        "../secret.txt",
        "notes/../../secret.txt",
        str(outside),
        "AGENTS.md\x00.txt",
        "AGENTS.md:ads",
        ".lifeprism-tmp-123.tmp",
    ):
        with pytest.raises(AgentPathError):
            resolve_agent_path(agent_dir, bad)

    # Simulated symlink escape check (works even on Windows without Developer Mode).
    fake_link = agent_dir / "escaped.md"
    fake_link.write_text("placeholder", encoding="utf-8")

    def fake_is_symlink(path: Path) -> bool:
        return path == fake_link.resolve()

    with (
        patch.object(Path, "is_symlink", autospec=True, side_effect=fake_is_symlink),
        pytest.raises(AgentPathError, match="符号链接"),
    ):
        resolve_agent_path(agent_dir, "escaped.md")


def test_workspace_document_writes_cannot_break_device_sync(tmp_path: Path) -> None:
    directory = tmp_path / "agent"
    write = AgentWriteFileTool(directory)
    edit = AgentEditFileTool(directory)
    content = "x" * MAX_AGENTS_MD_CHARS
    assert isinstance(asyncio.run(write.execute(path="AGENTS.md", content=content)), str)
    over = asyncio.run(write.execute(path="AGENTS.md", content=content + "!"))
    assert isinstance(over, ToolResult)
    expanded = asyncio.run(edit.execute(path="AGENTS.md", old_text=content, new_text=content + "!"))
    assert isinstance(expanded, ToolResult)
    assert (directory / "AGENTS.md").read_text("utf-8") == content


def test_agent_workspace_tools_crud_and_containment(tmp_path: Path) -> None:
    agent_dir = tmp_path / "agent"
    outside = tmp_path / "lifeprism.db"
    outside.write_text("db-content", encoding="utf-8")

    list_tool = AgentListFilesTool(agent_dir)
    read_tool = AgentReadFileTool(agent_dir)
    write_tool = AgentWriteFileTool(agent_dir)
    edit_tool = AgentEditFileTool(agent_dir)

    async def exercise() -> None:
        assert "没有文件" in str(await list_tool.execute())

        write_res = await write_tool.execute(path="AGENTS.md", content="# 偏好\n- 简洁\n- 克制\n")
        assert isinstance(write_res, str)
        assert "AGENTS.md" in write_res
        assert (agent_dir / "AGENTS.md").read_text(encoding="utf-8") == "# 偏好\n- 简洁\n- 克制\n"

        note_res = await write_tool.execute(path="notes/focus.md", content="记录要点")
        assert isinstance(note_res, str)
        assert "notes/focus.md" in note_res

        listing = await list_tool.execute()
        assert isinstance(listing, str)
        assert "AGENTS.md" in listing
        assert "notes/focus.md" in listing

        read_res = await read_tool.execute(path="AGENTS.md")
        assert read_res == "# 偏好\n- 简洁\n- 克制\n"

        edit_res = await edit_tool.execute(
            path="AGENTS.md",
            old_text="- 克制",
            new_text="- 克制且先给结论",
        )
        assert isinstance(edit_res, str)
        assert "替换 1 处" in edit_res
        assert "克制且先给结论" in (agent_dir / "AGENTS.md").read_text(encoding="utf-8")

        missing_edit = await edit_tool.execute(
            path="AGENTS.md",
            old_text="不存在的句子",
            new_text="x",
        )
        assert isinstance(missing_edit, ToolResult)
        assert missing_edit.error_type == ToolErrorType.TOOL_EXECUTION

        # Escape attempts fail closed with Permission_Denied.
        escaped_read = await read_tool.execute(path="../lifeprism.db")
        assert isinstance(escaped_read, ToolResult)
        assert escaped_read.error_type == ToolErrorType.Permission_Denied

        escaped_write = await write_tool.execute(path="../pwn.txt", content="bad")
        assert isinstance(escaped_write, ToolResult)
        assert escaped_write.error_type == ToolErrorType.Permission_Denied
        assert not (tmp_path / "pwn.txt").exists()

        # No leftover atomic temp files.
        assert not [p for p in agent_dir.rglob(".lifeprism-tmp-*")]

    asyncio.run(exercise())


def test_local_chat_settings_store_validation_and_persistence(tmp_path: Path) -> None:
    db_path = tmp_path / "chat_settings.db"
    agent_dir = tmp_path / "agent"
    with Database(db_path) as db:
        store = LocalChatSettingsStore(Preferences(db), agent_dir)
        initial = store.get()
        assert initial.bot_name == DEFAULT_BOT_NAME
        assert initial.agents_md == ""
        assert Path(initial.agent_dir) == agent_dir
        assert agent_dir.is_dir()

        saved = store.save(bot_name="  阿默  ", agents_md="第一行\r\n第二行")
        assert saved.bot_name == "阿默"
        assert saved.agents_md == "第一行\n第二行"
        assert (agent_dir / "AGENTS.md").read_text(encoding="utf-8") == "第一行\n第二行"

        reloaded = store.get()
        assert reloaded == saved

        for bad_name in ("", "   ", "a" * 25, "bad\nname"):
            with pytest.raises(ValidationError):
                store.save(bot_name=bad_name, agents_md="")

        with pytest.raises(ValidationError):
            store.save(bot_name="小屿", agents_md="a" * (MAX_AGENTS_MD_CHARS + 1))

        with pytest.raises(ValidationError):
            store.save(bot_name="小屿", agents_md="abc\x00def")
