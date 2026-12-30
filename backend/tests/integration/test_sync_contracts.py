from __future__ import annotations

import asyncio
import json
import os
import subprocess
import sys
from collections.abc import AsyncIterator
from pathlib import Path
from typing import Any
from unittest.mock import patch

import pytest

from lifeprism.adapters.agent import AgentRuntime
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.chat.infra.projection import read_projection
from lifeprism.contexts.sync.domain import SyncChangesBatch
from lifeprism.infra.config import Settings
from lifeprism.infra.llm.stream import ChatTurnResult
from lifeprism.shared import (
    InstanceId,
    MobileTypeCreationProof,
    SyncApplyContext,
    SyncRow,
    UtcTimestamp,
    ValidationError,
    sha256_bytes,
)
from tests.integration.test_agent_runtime import configure

REPO_ROOT = Path(__file__).resolve().parents[3]
CONTRACTS_DIR = REPO_ROOT / "contracts"
EXPORT_SCRIPT = REPO_ROOT / "scripts" / "export_sync_contracts.py"


def _row_from_fixture(raw: dict[str, Any]) -> SyncRow:
    return SyncRow(
        table=str(raw["table"]),
        pk=str(raw["pk"]),
        payload=dict(raw["payload"]),
        created_at=UtcTimestamp(str(raw["created_at"])),
        updated_at=UtcTimestamp(str(raw["updated_at"])),
        updated_by=InstanceId(str(raw["updated_by"])),
        deleted_at=UtcTimestamp(str(raw["deleted_at"])) if raw["deleted_at"] is not None else None,
    )


def test_sync_contracts_export_is_deterministic_across_hash_seeds_and_matches_tracked(
    tmp_path: Path,
) -> None:
    expected_rel_paths = (
        "sync-api.openapi.json",
        "sync-schema.v2.json",
        "fixtures/presets_v1.json",
        "fixtures/sync_tables_v2.json",
    )
    outputs_by_seed: list[dict[str, str]] = []
    for seed in ("1", "2"):
        out_dir = tmp_path / f"seed-{seed}"
        env = dict(os.environ)
        env["PYTHONHASHSEED"] = seed
        env.pop("PYTEST_CURRENT_TEST", None)
        proc = subprocess.run(
            [sys.executable, str(EXPORT_SCRIPT), "--contracts-dir", str(out_dir)],
            capture_output=True,
            text=True,
            env=env,
            check=False,
        )
        assert proc.returncode == 0, f"export failed (seed={seed}): {proc.stderr}"
        outputs_by_seed.append(
            {rel: (out_dir / rel).read_text(encoding="utf-8") for rel in expected_rel_paths}
        )

    assert outputs_by_seed[0] == outputs_by_seed[1]
    for rel in expected_rel_paths:
        tracked = CONTRACTS_DIR / rel
        assert tracked.exists(), f"Missing tracked contract file: {tracked}"
        assert tracked.read_text(encoding="utf-8") == outputs_by_seed[0][rel]


def test_sync_tables_v2_golden_vectors_and_windows_only_authority(tmp_path: Path) -> None:
    fixture = json.loads((CONTRACTS_DIR / "fixtures" / "sync_tables_v2.json").read_text("utf-8"))
    schema = json.loads((CONTRACTS_DIR / "sync-schema.v2.json").read_text("utf-8"))

    with AppContainer.build(Settings.for_testing(tmp_path), enable_diary_mirror=False) as app:
        adapters = {a.table_name: a for a in app.sync_store.registered_adapters}
        assert sorted(adapters.keys()) == schema["registered_tables"]

        cases = fixture["all_tables_canonical_cases"]
        assert len(cases) == len(adapters) == 19
        for case in cases:
            row = _row_from_fixture(case["row"])
            adapters[row.table].validate_row(row)
            assert row.canonical_json() == case["expected_canonical_json"]
            assert str(row.canonical_hash()) == case["expected_canonical_hash"]

        nested = fixture["nested_json_jcs_case"]
        nested_row = _row_from_fixture(nested["row"])
        assert nested_row.payload["fields_json"] == nested["expected_fields_json"]
        assert nested_row.canonical_json() == nested["expected_canonical_json"]
        assert str(nested_row.canonical_hash()) == nested["expected_canonical_hash"]

        # Verify strictly Windows-only tables reject mobile pushes with WINDOWS_ONLY_TABLE.
        peer = InstanceId("ios#000000000099")
        rows_by_table = {case["table"]: _row_from_fixture(case["row"]) for case in cases}
        for table_name in fixture["windows_only_push_rejection_tables"]:
            row = rows_by_table[table_name]
            batch = SyncChangesBatch(
                from_instance_id=peer,
                max_seq=1,
                tables={table_name: (row,)},
            )
            with pytest.raises(ValidationError) as exc_info:
                app.sync_store.apply_batch(batch)
            assert exc_info.value.code == fixture["expected_windows_only_error_code"]

        # Legacy Windows-authored non-UUIDv7 type (`type-reading`) is rejected from mobile_client
        # but restores cleanly under trusted_role="windows_primary".
        legacy_type_row = rows_by_table["custom_record_types"]
        with pytest.raises(ValidationError) as exc_info:
            app.sync_store.apply_batch(
                SyncChangesBatch(
                    from_instance_id=peer,
                    max_seq=1,
                    tables={"custom_record_types": (legacy_type_row,)},
                )
            )
        assert exc_info.value.code == fixture["expected_windows_only_error_code"]

        restored_legacy = app.sync_store.apply_batch(
            SyncChangesBatch(
                from_instance_id=InstanceId("win#000000000001"),
                max_seq=1,
                tables={"custom_record_types": (legacy_type_row,)},
            ),
            apply_context=SyncApplyContext.for_lan_pull(
                peer_instance_id=InstanceId("win#000000000001"),
                trusted_role="windows_primary",
            ),
        )
        assert restored_legacy.mutated == 1

        # Verify custom_record_types scoped mobile authority: creating a new canonical UUIDv7
        # manual type with a valid creation proof succeeds, while mutating it rejects.
        mobile_type_row = SyncRow(
            table=legacy_type_row.table,
            pk="01950000-0000-7000-8000-000000000901",
            payload=dict(legacy_type_row.payload),
            created_at=legacy_type_row.created_at,
            updated_at=legacy_type_row.updated_at,
            updated_by=peer,
        )
        created = app.sync_store.apply_batch(
            SyncChangesBatch(
                from_instance_id=peer,
                max_seq=1,
                tables={"custom_record_types": (mobile_type_row,)},
                creation_proofs=(MobileTypeCreationProof.for_row(mobile_type_row),),
            )
        )
        assert created.mutated == 1
        mutated_type = SyncRow(
            table=mobile_type_row.table,
            pk=mobile_type_row.pk,
            payload=dict(mobile_type_row.payload, name="非法移动端改名"),
            created_at=mobile_type_row.created_at,
            updated_at=UtcTimestamp("2099-01-01T00:00:00.000000Z"),
            updated_by=peer,
        )
        with pytest.raises(ValidationError) as exc_info:
            app.sync_store.apply_batch(
                SyncChangesBatch(
                    from_instance_id=peer,
                    max_seq=2,
                    tables={"custom_record_types": (mutated_type,)},
                    creation_proofs=(MobileTypeCreationProof.for_row(mutated_type),),
                )
            )
        assert exc_info.value.code == fixture["expected_windows_only_error_code"]


def test_presets_v1_fixture_matches_live_seeded_sync_rows(tmp_path: Path) -> None:
    fixture = json.loads((CONTRACTS_DIR / "fixtures" / "presets_v1.json").read_text("utf-8"))
    with AppContainer.build(Settings.for_testing(tmp_path), enable_diary_mirror=False) as app:
        app.mood_service.list_words()
        app.mood_service.list_factors()
        app.values_service.get_universe()
        batch = app.sync_store.get_changes_since(0, InstanceId("ios#verify"))
        adapters = {a.table_name: a for a in app.sync_store.registered_adapters}

        for table_name, expected_items in fixture["shared_deterministic_presets"].items():
            actual_by_pk = {r.pk: r for r in batch.tables.get(table_name, ())}
            assert len(actual_by_pk) == len(expected_items)
            for item in expected_items:
                expected_row = _row_from_fixture(item["row"])
                adapters[table_name].validate_row(expected_row)
                actual = actual_by_pk[expected_row.pk]
                assert actual.canonical_json() == item["expected_canonical_json"]
                assert str(actual.canonical_hash()) == item["expected_canonical_hash"]


def test_ios_minimal_chat_session_jsonl_loads_and_resumes_in_windows_myagent(
    tmp_path: Path,
) -> None:
    """Prove an iOS-authored minimal 4-event JSONL v1 turn resumes seamlessly on Windows myagent."""
    fixture = json.loads((CONTRACTS_DIR / "fixtures" / "sync_tables_v2.json").read_text("utf-8"))
    chat_case = fixture["chat_session_ios_minimal_turn_v1"]
    raw_bytes = str(chat_case["jsonl"]).encode("utf-8")
    assert len(raw_bytes) == chat_case["size_bytes"]
    assert str(sha256_bytes(raw_bytes)) == chat_case["sha256"]

    trace_id = str(chat_case["trace_id"])
    chat_dir = tmp_path / "session" / "chat"
    chat_dir.mkdir(parents=True)
    session_file = chat_dir / f"{trace_id}.jsonl"
    session_file.write_bytes(raw_bytes)

    projection = read_projection(session_file)
    assert projection.sid == chat_case["logical_session_id"]
    assert projection.trace_id == trace_id
    assert len(projection.runs) == 1
    expected_run = chat_case["expected_runs"][0]
    assert projection.runs[0].run_id == expected_run["run_id"]
    assert projection.runs[0].question == expected_run["question"]
    assert projection.runs[0].answer == expected_run["answer"]
    assert projection.runs[0].state == expected_run["state"]

    # Boot full AppContainer and resume the iOS-authored session inside Windows myagent runtime.
    with AppContainer.build(Settings.for_testing(tmp_path), enable_diary_mirror=False) as app:
        configure(app, "openai")
        [initial] = app.chat.history("default")
        assert initial.answer == expected_run["answer"]

        seen_prompts: list[str] = []

        async def _fake_stream(*args: Any) -> AsyncIterator[ChatTurnResult]:
            seen_prompts.append(str(args[4]))
            yield ChatTurnResult("Windows 端已成功续聊。")

        async def _continue_turn() -> None:
            runtime = AgentRuntime(
                app.chat,
                app.models,
                agent_dir=app.settings.paths.agent_dir,
                monitor=app.chat_monitor,
            )
            with patch("lifeprism.adapters.agent.stream_chat", _fake_stream):
                _, execution = await runtime.start(
                    "default", "win-run-2", "继续展开说说", None, None, 1
                )
                assert execution is not None
                assert execution.task is not None
                await execution.task
            await runtime.close()

        asyncio.run(_continue_turn())
        turns = app.chat.history("default")
        assert [t.run_id for t in turns] == ["ios-run-1", "win-run-2"]
        assert turns[1].answer == "Windows 端已成功续聊。"
        assert expected_run["answer"] in seen_prompts[-1]
