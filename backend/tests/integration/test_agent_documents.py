from pathlib import Path

from lifeprism.bootstrap import AppContainer
from lifeprism.infra.config import Settings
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
