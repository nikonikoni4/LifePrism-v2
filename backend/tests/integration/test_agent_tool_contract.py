"""Regenerate the iOS signatures with uv --directory backend run python -m tests.integration.test_agent_tool_contract."""

import json
from pathlib import Path

from lifeprism.adapters.agent.records.schema import TOOLS, Access, parameters

TARGET = (
    Path(__file__).resolve().parents[3]
    / "ios/Packages/LifePrismCore/Sources/LifePrismBootstrap/RecordOperation.swift"
)


def render() -> str:
    lines = [
        "// Generated from Windows record tools. See backend/tests/integration/test_agent_tool_contract.py.",
        "import Foundation",
        "import LifePrismShared",
        "",
        "enum RecordOperation: String, CaseIterable, Sendable {",
    ]
    lines.extend(f"    case {name}" for name in TOOLS)
    lines.extend(
        [
            "",
            "    var spec: (source: String, description: String, prompts: [String], schema: Data) {",
            "        switch self {",
        ]
    )
    for name, spec in TOOLS.items():
        schema = json.dumps(parameters(name, Access()), ensure_ascii=False, separators=(",", ":"))
        prompts = json.dumps(spec.prompt_files)
        lines.extend(
            [
                f"        case .{name}:",
                f'            return ("{spec.source}", "{spec.description}", {prompts},',
                f'                    Data(##"{schema}"##.utf8))',
            ]
        )
    return "\n".join([*lines, "        }", "    }", "}", ""])


def test_ios_record_operations_match_registered_windows_tools() -> None:
    assert TARGET.read_text("utf-8") == render()


if __name__ == "__main__":
    TARGET.write_text(render(), "utf-8", newline="\n")
