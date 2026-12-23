import json
from pathlib import Path
from typing import NamedTuple

import pytest

from lifeprism.adapters.agent.prompts import load_templates, render_prompt
from lifeprism.adapters.agent.records.schema import TOOLS
from lifeprism.adapters.agent.tools import AgentListFilesTool, AgentReadFileTool

ROOT = Path(__file__).resolve().parents[3]


class ExampleTool(NamedTuple):
    prompt_files: tuple[str, ...]


def test_plain_chat_never_mentions_workspace() -> None:
    values = {"bot_name": "test", "platform": "iOS", "local_time": "09:00", "timezone": "UTC"}
    result = render_prompt(tools=[], values=values)
    assert all("agent/" not in section.text for section in result.sections)


def test_partial_tool_groups_do_not_advertise_other_tools(tmp_path: Path) -> None:
    values = {"bot_name": "test", "platform": "Windows", "local_time": "09:00", "timezone": "UTC"}
    for tool in (AgentListFilesTool(tmp_path), AgentReadFileTool(tmp_path)):
        result = render_prompt(tools=[tool], values=values)
        assert [s.name for s in result.sections] == [
            "identity",
            "common/tool_policy",
            "windows/workspace",
            "safety_guardrails",
        ]
        assert "agent/" in result.sections[2].text
        assert all(
            "agent_write_file" not in s.text and "修改文件" not in s.text for s in result.sections
        )
    result = render_prompt(tools=[TOOLS["search_records"]], values=values)
    assert all("get_record" not in s.text and "agent/" not in s.text for s in result.sections)


def test_shared_prompt_cases() -> None:
    cases = json.loads((ROOT / "contracts/fixtures/agent_prompts_v1.json").read_bytes())
    for case in cases:
        tools = [ExampleTool(tuple(tool["promptFiles"])) for tool in case["tools"]]
        result = render_prompt(tools=tools, values=case["values"])
        assert [s.name for s in result.sections] == case["systemIDs"]
        assert result.reminder == case["reminder"]
        assert result.runtime == case["runtime"]
        system = "\n".join(s.text for s in result.sections)
        assert case["values"]["bot_name"] in system
        assert case["values"].get("model_prompt", "") in system
        assert "<environment>" not in system
        assert "agent/" not in system
        assert len(set(case["systemIDs"])) == len(result.sections)
        with pytest.raises(ValueError, match="Invalid tool prompt"):
            render_prompt(tools=[ExampleTool(("ios/placeholder",))], values=case["values"])


def test_registry_rejects_invalid_templates(tmp_path: Path) -> None:
    with pytest.raises(KeyError, match="platform"):
        render_prompt(tools=[], values={"bot_name": "test"})
    section = {"id": "test", "type": "system", "order": 0, "file": "test.md"}
    (tmp_path / "test.md").write_text("{{undeclared}}", encoding="utf-8")
    for entries in [[section], [section, section], [{**section, "file": "../test.md"}]]:
        (tmp_path / "registry.json").write_text(
            json.dumps({"version": 1, "sections": entries}), encoding="utf-8"
        )
        with pytest.raises(ValueError, match="Invalid prompt"):
            load_templates(tmp_path)
        (tmp_path / "test.md").write_text("ok", encoding="utf-8")
