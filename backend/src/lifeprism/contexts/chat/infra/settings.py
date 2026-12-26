"""Machine-local chat assistant settings and agent/AGENTS.md file persistence."""

from __future__ import annotations

import json
import os
import tempfile
from pathlib import Path
from typing import cast

from lifeprism.contexts.chat.application import (
    DEFAULT_BOT_NAME,
    MAX_AGENTS_MD_CHARS,
    MAX_BOT_NAME_CHARS,
    ChatSettings,
)
from lifeprism.infra.preferences import Preferences
from lifeprism.shared import ValidationError

_PREFS_KEY = "chat_bot.v1"
_AGENTS_MD_NAME = "AGENTS.md"


class InvalidAgentDocumentContent(ValidationError):
    """Only content errors can be isolated from sync. Path and I/O errors must propagate."""


def _validate_bot_name(raw: str) -> str:
    cleaned = raw.strip()
    if not cleaned:
        raise ValidationError("机器人名称不能为空")
    if len(cleaned) > MAX_BOT_NAME_CHARS:
        raise ValidationError(f"机器人名称不能超过 {MAX_BOT_NAME_CHARS} 个字符")
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in cleaned):
        raise ValidationError("机器人名称不能包含控制字符")
    return cleaned


def validate_agents_md(raw: str) -> str:
    if "\x00" in raw:
        raise InvalidAgentDocumentContent("自定义提示词不能包含空字节")
    normalized = raw.replace("\r\n", "\n").replace("\r", "\n")
    if len(normalized) > MAX_AGENTS_MD_CHARS:
        raise InvalidAgentDocumentContent(f"自定义提示词不能超过 {MAX_AGENTS_MD_CHARS} 个字符")
    return normalized


def _assert_safe_local_file(root: Path, target: Path) -> None:
    if root.is_symlink() or root.is_junction():
        raise ValidationError("agent 目录不能是符号链接或联接点")
    resolved_root = root.resolve()
    if target.is_symlink() or target.is_junction():
        raise ValidationError("AGENTS.md 不能是符号链接")
    if target.exists():
        if target.stat().st_nlink != 1:
            raise ValidationError("AGENTS.md 不能是硬链接")
        if target.is_dir():
            raise ValidationError("AGENTS.md 不能是目录")
        if not target.resolve().is_relative_to(resolved_root):
            raise ValidationError("AGENTS.md 路径越界")


class LocalChatSettingsStore:
    """Stores bot display name in local_meta and custom prompt in <data_dir>/agent/AGENTS.md."""

    def __init__(self, preferences: Preferences, agent_dir: Path) -> None:
        self._preferences = preferences
        self._agent_dir = agent_dir

    @property
    def agent_dir(self) -> Path:
        return self._agent_dir

    @property
    def agents_md_path(self) -> Path:
        return self._agent_dir / _AGENTS_MD_NAME

    def bot_name(self) -> str:
        raw = self._preferences.read(_PREFS_KEY)
        if not raw:
            return DEFAULT_BOT_NAME
        try:
            payload = json.loads(raw)
        except json.JSONDecodeError:
            return DEFAULT_BOT_NAME
        if isinstance(payload, dict):
            payload_dict = cast(dict[str, object], payload)
            name = payload_dict.get("bot_name")
            if isinstance(name, str):
                try:
                    return _validate_bot_name(name)
                except ValidationError:
                    return DEFAULT_BOT_NAME
        return DEFAULT_BOT_NAME

    def _read_document_text(self) -> str:
        target = self.agents_md_path
        _assert_safe_local_file(self._agent_dir, target)
        if not target.exists():
            return ""
        try:
            text = target.read_text(encoding="utf-8")
        except UnicodeDecodeError as exc:
            raise InvalidAgentDocumentContent("AGENTS.md 不是有效的 UTF-8 文本文件") from exc
        return text

    def read_agents_md(self) -> str:
        return validate_agents_md(self._read_document_text())

    def get(self) -> ChatSettings:
        self._agent_dir.mkdir(parents=True, exist_ok=True)
        return ChatSettings(
            bot_name=self.bot_name(),
            # Let the settings editor repair decodable text even when it cannot be injected.
            agents_md=self._read_document_text(),
            agent_dir=str(self._agent_dir),
        )

    def write_document(self, agents_md: str) -> None:
        cleaned_md = validate_agents_md(agents_md)
        self._agent_dir.mkdir(parents=True, exist_ok=True)
        target = self.agents_md_path
        _assert_safe_local_file(self._agent_dir, target)

        tmp_path: Path | None = None
        try:
            fd, raw_tmp = tempfile.mkstemp(
                prefix=".lifeprism-tmp-",
                suffix=".md",
                dir=self._agent_dir,
            )
            tmp_path = Path(raw_tmp)
            with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as handle:
                handle.write(cleaned_md)
                handle.flush()
                os.fsync(handle.fileno())
            os.replace(tmp_path, target)
            tmp_path = None
        finally:
            if tmp_path is not None:
                tmp_path.unlink(missing_ok=True)

    def save(self, *, bot_name: str, agents_md: str) -> ChatSettings:
        cleaned_name = _validate_bot_name(bot_name)
        cleaned_md = validate_agents_md(agents_md)
        self.write_document(cleaned_md)
        self._preferences.write(
            _PREFS_KEY,
            json.dumps({"bot_name": cleaned_name}, ensure_ascii=False),
        )
        return ChatSettings(
            bot_name=cleaned_name,
            agents_md=cleaned_md,
            agent_dir=str(self._agent_dir),
        )
