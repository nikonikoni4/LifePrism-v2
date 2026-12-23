import json
from pathlib import Path

import pytest

from lifeprism.adapters.agent.prompts import load_templates, render_prompt

ROOT = Path(__file__).resolve().parents[3]


def test_shared_prompt_cases() -> None:
    cases = json.loads((ROOT / "contracts/fixtures/agent_prompts_v1.json").read_bytes())
    for case in cases:
        result = render_prompt(tools=set(case["tools"]), values=case["values"])
        assert [s.name for s in result.sections] == case["systemIDs"]
        assert result.reminder == case["reminder"]
        assert result.runtime == case["runtime"]
        system = "\n".join(s.text for s in result.sections)
        assert case["values"]["bot_name"] in system
        assert case["values"].get("model_prompt", "") in system
        assert "<environment>" not in system
        assert ("write_diary" in system) == ("write_diary" in case["tools"])
        assert ("search_records" in system) == ("search_records" in case["tools"])


def test_registry_rejects_invalid_templates(tmp_path: Path) -> None:
    with pytest.raises(KeyError, match="platform"):
        render_prompt(tools=set(), values={"bot_name": "test"})
    section = {"id": "test", "type": "system", "order": 0, "file": "test.md"}
    (tmp_path / "test.md").write_text("{{undeclared}}", encoding="utf-8")
    for entries in [[section], [section, section], [{**section, "file": "../test.md"}]]:
        (tmp_path / "registry.json").write_text(
            json.dumps({"version": 1, "sections": entries}), encoding="utf-8"
        )
        with pytest.raises(ValueError, match="Invalid prompt"):
            load_templates(tmp_path)
        (tmp_path / "test.md").write_text("ok", encoding="utf-8")
