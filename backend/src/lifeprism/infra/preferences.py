"""Machine-local configuration, deliberately outside the sync table set."""

from __future__ import annotations

import os
from pathlib import Path
from typing import Annotated, Literal, Self
from urllib.parse import urlsplit

from pydantic import BaseModel, ConfigDict, Field, SecretStr, StringConstraints, model_validator

from lifeprism.infra.db import Database
from lifeprism.shared import format_utc_us

Id = Annotated[str, StringConstraints(pattern=r"^[a-zA-Z0-9_-]{1,64}$")]
Name = Annotated[
    str,
    StringConstraints(
        strip_whitespace=True, min_length=1, max_length=160, pattern=r"^[^\x00-\x1f]+$"
    ),
]


class LocalModel(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)


class ModelConfig(LocalModel):
    name: Name
    temperature: float | None = Field(ge=0, le=2)
    max_tokens: int = Field(ge=1, le=131072)


class ProviderConfig(LocalModel):
    id: Id
    name: Name
    adapter: Literal["openai", "anthropic", "custom"]
    base_url: str = Field(max_length=1024)
    models: list[ModelConfig] = Field(max_length=256)
    timeout: int = Field(ge=1, le=120)
    retries: int = Field(ge=0, le=3)

    @model_validator(mode="after")
    def validate_provider(self) -> Self:
        url = urlsplit(self.base_url)
        if (
            not url.hostname
            or url.username is not None
            or url.query
            or url.fragment
            or url.port == 0
            or "\\" in self.base_url
            or any(ord(c) <= 32 for c in self.base_url)
            or (
                url.scheme != "https"
                and not (url.scheme == "http" and url.hostname in {"localhost", "127.0.0.1", "::1"})
            )
        ):
            raise ValueError("请使用 HTTPS 或本机回环地址。不支持凭据和查询参数")
        if len({m.name for m in self.models}) != len(self.models):
            raise ValueError("模型名称重复")
        return self


class ModelRef(LocalModel):
    provider_id: Id
    model: Name


class ModelsConfig(LocalModel):
    providers: list[ProviderConfig] = Field(max_length=32)
    default_model: ModelRef | None
    classification_model: ModelRef | None

    @model_validator(mode="after")
    def valid_assignments(self) -> Self:
        ids = {p.id for p in self.providers}
        if len(ids) != len(self.providers) or len(
            {p.name.casefold() for p in self.providers}
        ) != len(ids):
            raise ValueError("服务商名称或标识重复")
        available = {(p.id, m.name) for p in self.providers for m in p.models}
        for ref in (self.default_model, self.classification_model):
            if ref and (ref.provider_id, ref.model) not in available:
                raise ValueError("请先解除被删除模型的功能分配")
        return self


class CredentialChange(LocalModel):
    provider_id: Id
    key: SecretStr | None = Field(min_length=1, max_length=1024)


class ModelUpdate(LocalModel):
    instance_id: str
    revision: int
    config: ModelsConfig
    credential: CredentialChange | None


class ModelSnapshot(LocalModel):
    instance_id: str
    revision: int
    config: ModelsConfig
    secured: list[str]


class Probe(LocalModel):
    instance_id: str
    revision: int
    provider: ProviderConfig
    model: str | None
    credential: CredentialChange | None
    action: Literal["test", "list"]


class ProbeResult(LocalModel):
    models: list[str]
    elapsed_ms: int


class ClassificationSettings(LocalModel):
    enabled: bool
    interval_minutes: int = Field(ge=1, le=1440)
    minimum_seconds: int = Field(ge=1, le=3600)
    long_seconds: int = Field(ge=1, le=86400)
    multipurpose: list[Name] = Field(max_length=128)

    @model_validator(mode="after")
    def check_thresholds(self) -> Self:
        if self.minimum_seconds > self.long_seconds:
            raise ValueError("长时活动阈值不能小于最短时长")
        return self


class ClassificationState(LocalModel):
    config: ClassificationSettings
    running: bool
    pending: int
    failed: int
    classified: int
    error: str | None
    retrying: int
    last_checked: str | None
    last_run: str | None
    last_result: str | None
    trace_enabled: bool
    monitor_error: str | None


class CaptureSettings(LocalModel):
    enabled: bool
    interval: int = Field(ge=1, le=10)
    idle_seconds: int = Field(ge=1, le=86400)


class CaptureState(LocalModel):
    config: CaptureSettings
    status: Literal["starting", "active", "idle", "paused", "error"]
    error: str | None


class SyncEvent(LocalModel):
    at: str
    device: str
    operation: str
    status: int
    device_id: str | None = None
    device_name_snapshot: str | None = None
    channel: Literal["lan", "s3"] = "lan"


class SyncHistory(LocalModel):
    events: list[SyncEvent]


def _normalize_legacy_history(history: SyncHistory) -> SyncHistory:
    normalized = [
        ev.model_copy(
            update={
                "device_name_snapshot": ev.device_name_snapshot or ev.device,
                "channel": ev.channel,
            }
        )
        for ev in history.events
    ]
    return SyncHistory(events=normalized)


class Preferences:
    def __init__(self, db: Database):
        self.db = db

    def read(self, key: str) -> str | None:
        with self.db.read() as conn:
            row = conn.execute("SELECT value FROM local_meta WHERE key=?", (key,)).fetchone()
            return str(row[0]) if row else None

    def write(self, key: str, value: str) -> None:
        with self.db.transaction() as conn:
            conn.execute(
                "INSERT INTO local_meta(key,value) VALUES (?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                (key, value),
            )

    def capture(self, fallback: CaptureSettings) -> CaptureSettings:
        raw = self.read("capture.v1")
        return CaptureSettings.model_validate_json(raw) if raw else fallback

    def history(self) -> SyncHistory:
        raw_v2 = self.read("sync_history.v2")
        if raw_v2:
            return _normalize_legacy_history(SyncHistory.model_validate_json(raw_v2))
        raw_v1 = self.read("sync_history.v1")
        if raw_v1:
            return _normalize_legacy_history(SyncHistory.model_validate_json(raw_v1))
        return SyncHistory(events=[])

    def record(
        self,
        device: str,
        operation: str,
        status: int,
        *,
        device_id: str | None = None,
        channel: Literal["lan", "s3"] = "lan",
    ) -> None:
        with self.db.transaction() as conn:
            row = conn.execute(
                "SELECT value FROM local_meta WHERE key='sync_history.v2'"
            ).fetchone()
            if row is None:
                row = conn.execute(
                    "SELECT value FROM local_meta WHERE key='sync_history.v1'"
                ).fetchone()
            events = (
                _normalize_legacy_history(SyncHistory.model_validate_json(row[0])).events
                if row
                else []
            )
            event = SyncEvent(
                at=format_utc_us(self.db.clock.now_utc()),
                device=device,
                operation=operation,
                status=status,
                device_id=device_id,
                device_name_snapshot=device,
                channel=channel,
            )
            recent = SyncHistory(events=[event, *events[:49]])
            conn.execute(
                "INSERT INTO local_meta(key,value) VALUES ('sync_history.v2',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                (recent.model_dump_json(),),
            )


def disk_usage(path: Path) -> int:
    total = 0
    for directory, dirs, files in os.walk(path, followlinks=False):
        dirs[:] = [d for d in dirs if not (Path(directory) / d).is_junction()]
        for name in files:
            file = Path(directory) / name
            try:
                if not file.is_symlink():
                    total += file.stat().st_size
            except FileNotFoundError:
                continue
    return total
