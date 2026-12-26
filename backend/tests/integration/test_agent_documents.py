import sqlite3
from dataclasses import replace
from pathlib import Path

import pytest

from lifeprism.bootstrap import AppContainer
from lifeprism.infra.config import Settings
from lifeprism.shared import ValidationError
from tests.integration.test_sync_and_bootstrap import InMemorySyncTransport


def _revisions(app: AppContainer) -> dict[str, str]:
    with app.db.read() as conn:
        return dict(conn.execute("SELECT id,content_md FROM agent_documents"))


def test_share_only_agents_document_and_keep_concurrent_text(tmp_path: Path) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path / "host")) as host,
        AppContainer.build(Settings.for_testing(tmp_path / "phone")) as phone,
    ):
        transport = InMemorySyncTransport(host.sync_engine)
        host.chat_settings.save(bot_name="桌面", agents_md="行一\r\n行二")
        other = host.settings.paths.agent_dir / "other.md"
        other.write_text("本机资料", "utf-8")
        phone.sync_engine.sync_with(transport)
        assert phone.chat_settings.read_agents_md() == "行一\n行二"
        assert phone.chat_settings.bot_name() != "桌面"
        assert not (phone.settings.paths.agent_dir / "other.md").exists()
        assert _revisions(host) == _revisions(phone) == {"AGENTS.md": "行一\n行二"}

        phone.chat_settings.save(bot_name="移动", agents_md="先说结论")
        phone.sync_engine.sync_with(transport)
        assert host.chat_settings.read_agents_md() == "先说结论"
        assert host.chat_settings.bot_name() == "桌面"
        (host.settings.paths.agent_dir / "AGENTS.md").write_text("直接编辑", "utf-8")
        phone.chat_settings.save(bot_name="移动", agents_md="离线修改")
        phone.sync_engine.sync_with(transport)
        phone.sync_engine.sync_with(transport)
        assert _revisions(host) == _revisions(phone)
        assert set(_revisions(host).values()) == {"直接编辑", "离线修改"}
        assert host.chat_settings.read_agents_md() == phone.chat_settings.read_agents_md()
        before = (host.db.current_sync_seq(), phone.db.current_sync_seq())
        phone.sync_engine.sync_with(transport)
        assert before == (host.db.current_sync_seq(), phone.db.current_sync_seq())

        (host.settings.paths.agent_dir / "AGENTS.md").unlink()
        phone.sync_engine.sync_with(transport)
        assert phone.chat_settings.read_agents_md() == ""
        assert other.read_text("utf-8") == "本机资料"
        assert len(_revisions(host)) == 2


@pytest.mark.parametrize(
    "invalid",
    [b"x" * 32769, b"\xff\xfeinvalid", b"local\x00prompt"],
    ids=["too-long", "invalid-utf8", "nul"],
)
def test_invalid_local_prompt_preserves_file_and_syncs_other_data_and_remote_prompt(
    tmp_path: Path, invalid: bytes
) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path / "host")) as host,
        AppContainer.build(Settings.for_testing(tmp_path / "phone")) as phone,
    ):
        transport = InMemorySyncTransport(host.sync_engine)
        host.chat_settings.save(bot_name="桌面", agents_md="共同基线")
        phone.sync_engine.sync_with(transport)
        path = host.settings.paths.agent_dir / "AGENTS.md"
        path.write_bytes(invalid)
        day = "2026-12-20"
        host.diary_service.save_diary(
            day,
            "普通日记",
            expected=host.diary_service.get_diary_snapshot(day).to_expected_version(),
        )
        phone.chat_settings.save(bot_name="移动", agents_md="来自手机")
        phone.sync_engine.sync_with(transport)
        assert path.read_bytes() == invalid
        assert _revisions(host) == _revisions(phone) == {"AGENTS.md": "来自手机"}
        entry = phone.diary_service.get_diary(day)
        assert entry is not None
        assert entry.content_md == "普通日记"
        # The runtime reads this port before building the prompt.
        with pytest.raises(ValidationError):
            host.chat_settings.read_agents_md()
        before = host.db.current_sync_seq(), phone.db.current_sync_seq()
        phone.sync_engine.sync_with(transport)
        assert before == (host.db.current_sync_seq(), phone.db.current_sync_seq())
        assert path.read_bytes() == invalid

        path.write_text("本地修复版", encoding="utf-8")
        phone.sync_engine.sync_with(transport)
        assert _revisions(host) == _revisions(phone)
        assert set(_revisions(host).values()) == {"来自手机", "本地修复版"}
        assert (
            host.chat_settings.read_agents_md()
            == phone.chat_settings.read_agents_md()
            == "本地修复版"
        )
        before = host.db.current_sync_seq(), phone.db.current_sync_seq()
        phone.sync_engine.sync_with(transport)
        assert before == (host.db.current_sync_seq(), phone.db.current_sync_seq())


def test_local_prompt_isolation_does_not_mask_unsafe_path_bad_remote_or_db_error(
    tmp_path: Path,
) -> None:
    with (
        AppContainer.build(Settings.for_testing(tmp_path / "host")) as host,
        AppContainer.build(Settings.for_testing(tmp_path / "phone")) as phone,
    ):
        path = host.settings.paths.agent_dir / "AGENTS.md"
        path.mkdir(parents=True)
        with pytest.raises(ValidationError, match="不能是目录"):
            host.sync_engine.handle_pull(phone.instance_id, 0)
        path.rmdir()
        path.write_bytes(b"\xff")
        phone.chat_settings.save(bot_name="移动", agents_md="来自手机")
        batch = phone.sync_engine.handle_pull(host.instance_id, 0).batch
        row = batch.tables["agent_documents"][0]
        bad = replace(row, payload={**row.payload, "content_md": "bad\x00remote"})
        with pytest.raises(ValidationError) as exc:
            host.sync_engine.handle_push(replace(batch, tables={"agent_documents": (bad,)}))
        assert exc.value.code == "INVALID_SYNC_ROW"
        assert _revisions(host) == {}

        with host.db.transaction() as conn:
            conn.execute(
                "CREATE TRIGGER reject_document BEFORE INSERT ON agent_documents "
                "BEGIN SELECT RAISE(ABORT, 'storage error'); END"
            )
        with pytest.raises(sqlite3.IntegrityError, match="storage error"):
            host.sync_engine.handle_push(batch)
        assert _revisions(host) == {}
        assert path.read_bytes() == b"\xff"
