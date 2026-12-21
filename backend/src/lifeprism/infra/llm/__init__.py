"""Windows model services. Import heavyweight SDKs only on first inference."""

from __future__ import annotations

import logging
import os
import threading
import time
from collections.abc import Callable
from typing import Any, Protocol

import httpx
from pydantic import Field

from lifeprism.infra.preferences import (
    CredentialChange,
    LocalModel,
    ModelConfig,
    ModelsConfig,
    ModelSnapshot,
    ModelUpdate,
    Preferences,
    Probe,
    ProbeResult,
    ProviderConfig,
)
from lifeprism.shared import ConflictError, ValidationError, new_uuid7
from lifeprism.shared.model_metrics import model_metrics

_LOG = logging.getLogger(__name__)


class Vault(Protocol):
    def read(self, ref: str) -> str: ...
    def write(self, ref: str, secret: str) -> None: ...
    def delete(self, ref: str) -> None: ...


class WindowsVault:
    @staticmethod
    def _backend() -> Any:
        from keyring.backends.Windows import WinVaultKeyring

        backend = WinVaultKeyring()
        backend.persist = "local_machine"
        return backend

    def read(self, ref: str) -> str:
        value = self._backend().get_password("LifePrism/" + ref, "api-key")
        if not value:
            raise ValueError("Missing credential")
        return str(value)

    def write(self, ref: str, secret: str) -> None:
        self._backend().set_password("LifePrism/" + ref, "api-key", secret)

    def delete(self, ref: str) -> None:
        self._backend().delete_password("LifePrism/" + ref, "api-key")


class Stored(LocalModel):
    revision: int = 0
    config: ModelsConfig = Field(
        default_factory=lambda: ModelsConfig(
            providers=[], default_model=None, classification_model=None
        )
    )
    refs: dict[str, str] = Field(default_factory=dict)


class LLMProviderPort(Protocol):
    def complete(
        self, provider: ProviderConfig, model: ModelConfig, key: str, prompt: str
    ) -> str: ...
    def discover(self, provider: ProviderConfig, key: str) -> list[str]: ...


def provider_headers(p: ProviderConfig, key: str) -> dict[str, str]:
    if p.adapter == "anthropic":
        return {"x-api-key": key, "anthropic-version": "2023-06-01"}
    return {"Authorization": "Bearer " + key} if key else {}


def provider_api_base(provider: ProviderConfig) -> str:
    base = provider.base_url.rstrip("/")
    # DeepSeek publishes the SDK base URL. Our direct Messages client adds /v1.
    if provider.adapter == "anthropic" and base == "https://api.deepseek.com/anthropic":
        return base + "/v1"
    return base


def _usage(inputs: Any, outputs: Any, reason: Any, status: Any) -> None:
    if stats := model_metrics.get():
        stats.input_tokens = inputs if isinstance(inputs, int) and inputs >= 0 else None
        stats.output_tokens = outputs if isinstance(outputs, int) and outputs >= 0 else None
        stats.truncated = reason in ("length", "max_tokens")
        if isinstance(status, int):
            stats.status = status


def _transport_error(status: int | None, err: Exception) -> str:
    if status in (401, 403):
        return "AUTH"
    if status in (400, 404, 422):
        return "PARAMETERS"
    if status == 402:
        return "PAYMENT"
    if status == 429:
        return "RATE_LIMIT"
    if (
        status == 408
        or isinstance(err, (TimeoutError, httpx.TimeoutException))
        or "timeout" in type(err).__name__.lower()
    ):
        return "TIMEOUT"
    if (
        isinstance(err, (httpx.TransportError, OSError))
        or "connection" in type(err).__name__.lower()
    ):
        return "NETWORK"
    if isinstance(err, (ValueError, KeyError, IndexError, TypeError, AttributeError)):
        return "RESPONSE"
    return "SERVICE"


def _lite(p: ProviderConfig, params: dict[str, Any], key: str) -> str:
    # Avoid fetching provider metadata or reading .env on the first local request.
    os.environ["LITELLM_LOCAL_MODEL_COST_MAP"] = "True"
    os.environ["LITELLM_MODE"] = "PRODUCTION"
    import httpx2
    import litellm
    from openai import OpenAI

    # LiteLLM normalizes the response and can discard the HTTP status.
    metrics = model_metrics.get()

    def record_status(response: httpx2.Response) -> None:
        if metrics:
            metrics.status = response.status_code

    sdk = OpenAI(
        api_key=key or "local",
        base_url=p.base_url,
        http_client=httpx2.Client(
            timeout=p.timeout,
            trust_env=False,
            follow_redirects=False,
            event_hooks={"response": [record_status]},
        ),
        max_retries=0,
        timeout=p.timeout,
    )
    # Fix the provider explicitly. A user-entered model ID must never select another endpoint.
    llm: Any = litellm
    llm.suppress_debug_info = True
    with sdk:
        response = llm.completion(
            custom_llm_provider="openai",
            client=sdk,
            api_base=p.base_url,
            api_key=key or "local",
            timeout=p.timeout,
            num_retries=0,
            **params,
        )
    usage = getattr(response, "usage", None)
    _usage(
        getattr(usage, "prompt_tokens", None),
        getattr(usage, "completion_tokens", None),
        getattr(response.choices[0], "finish_reason", None),
        getattr(response, "status_code", None),
    )
    return str(response.choices[0].message.content or "")


class Gateway:
    def discover(self, provider: ProviderConfig, key: str) -> list[str]:
        with httpx.Client(timeout=provider.timeout, trust_env=False) as client:
            response = client.get(
                provider_api_base(provider) + "/models", headers=provider_headers(provider, key)
            )
            data: Any = response.raise_for_status().json()["data"]
            names = [
                str(m["id"]) for m in data if isinstance(m["id"], str) and 0 < len(m["id"]) <= 160
            ]
            return sorted(set(names))[:1000]

    def complete(self, provider: ProviderConfig, model: ModelConfig, key: str, prompt: str) -> str:
        params: dict[str, Any] = {
            "model": model.name,
            "messages": [{"role": "user", "content": prompt}],
            "max_tokens": model.max_tokens,
        }
        if model.temperature is not None:
            params["temperature"] = model.temperature
        with httpx.Client(timeout=provider.timeout, trust_env=False) as client:
            if provider.adapter == "openai":
                return _lite(provider, params, key)
            anthropic = provider.adapter == "anthropic"
            path = "/messages" if anthropic else "/chat/completions"
            res = client.post(
                provider_api_base(provider) + path,
                json=params,
                headers=provider_headers(provider, key),
            )
            if stats := model_metrics.get():
                stats.status = res.status_code
            data: Any = res.raise_for_status().json()
            usage: dict[str, Any] = data["usage"] if isinstance(data.get("usage"), dict) else {}
            _usage(
                usage.get("input_tokens" if anthropic else "prompt_tokens"),
                usage.get("output_tokens" if anthropic else "completion_tokens"),
                data.get("stop_reason") if anthropic else data["choices"][0].get("finish_reason"),
                res.status_code,
            )
            text = (
                "".join(
                    block["text"]
                    for block in data["content"]
                    if block.get("type", "text") == "text"
                )
                if anthropic
                else data["choices"][0]["message"]["content"]
            )
            if not isinstance(text, str):
                raise ValueError("No text")
            return text


class ModelService:
    def __init__(self, prefs: Preferences, vault: Vault, gateway: LLMProviderPort):
        self.prefs = prefs
        self.vault = vault
        self.gateway = gateway
        self._lock = threading.RLock()

    def _load(self) -> Stored:
        raw = self.prefs.read("models.v1")
        return Stored.model_validate_json(raw) if raw else Stored()

    def _snapshot(self, data: Stored) -> ModelSnapshot:
        return ModelSnapshot(
            instance_id=str(self.prefs.db.instance_id),
            revision=data.revision,
            config=data.config,
            secured=sorted(data.refs),
        )

    def snapshot(self) -> ModelSnapshot:
        with self._lock:
            return self._snapshot(self._load())

    def transfer_keys(self, revision: int, provider_ids: list[str]) -> dict[str, str]:
        """Resolve only the keys selected by a live one-off grant at this exact revision."""
        with self._lock:
            current = self._load()
            if revision != current.revision:
                raise ConflictError("模型配置已更新。请重新授权")
            providers = {p.id: p for p in current.config.providers}
            result: dict[str, str] = {}
            for pid in provider_ids:
                key = self._credential(current, providers[pid], None)
                if (
                    not key
                    or len(key) > 1024
                    or not key.isascii()
                    or any(ord(c) <= 32 or ord(c) == 127 for c in key)
                ):
                    raise ValidationError("请重新配置服务凭据")
                result[pid] = key
            return result

    def _checked(self, command: ModelUpdate | Probe) -> Stored:
        current = self._load()
        if command.instance_id != self.prefs.db.instance_id or command.revision != current.revision:
            raise ConflictError("模型配置已更新。请刷新后重试")
        return current

    def _credential(
        self, current: Stored, provider: ProviderConfig, change: CredentialChange | None
    ) -> str:
        if change:
            if change.provider_id != provider.id:
                raise ValidationError("密钥与服务商不匹配")
            key = change.key.get_secret_value() if change.key else ""
            if key and (not key.isascii() or any(ord(c) <= 32 or ord(c) == 127 for c in key)):
                raise ValidationError("密钥包含无效字符")
            return key
        if provider.id not in current.refs:
            return ""
        old = next(p for p in current.config.providers if p.id == provider.id)
        if (old.base_url, old.adapter) != (provider.base_url, provider.adapter):
            raise ValidationError("接口地址或协议已更改。请重新填写或移除密钥")
        try:
            return self.vault.read(current.refs[provider.id])
        except Exception:
            raise ValidationError("无法读取 Windows 凭据。请重新配置密钥") from None

    def _discard(self, ref: str) -> None:
        try:
            self.vault.delete(ref)
        except Exception:
            _LOG.warning("Could not remove superseded Windows credential")

    def save(self, command: ModelUpdate) -> ModelSnapshot:
        with self._lock:
            old = self._checked(command)
            change = command.credential
            providers = {p.id: p for p in command.config.providers}
            refs = {pid: r for pid, r in old.refs.items() if pid in providers}
            new_ref = None
            for prev in old.config.providers:
                nxt = providers.get(prev.id)
                if (
                    nxt
                    and prev.id in refs
                    and (not change or change.provider_id != prev.id)
                    and (prev.base_url, prev.adapter) != (nxt.base_url, nxt.adapter)
                ):
                    raise ValidationError("接口地址或协议已更改。请重新填写或移除密钥")
            if change:
                if change.provider_id not in providers:
                    raise ValidationError("服务商不存在")
                key = self._credential(old, providers[change.provider_id], change)
                refs.pop(change.provider_id, None)
                if key:
                    new_ref = new_uuid7()
                    try:
                        self.vault.write(new_ref, key)
                    except Exception:
                        raise ValidationError("Windows 凭据管理器写入失败。配置未保存") from None
                    refs[change.provider_id] = new_ref
            updated = Stored(revision=old.revision + 1, config=command.config, refs=refs)
            try:
                self.prefs.write("models.v1", updated.model_dump_json())
            except Exception:
                if new_ref:
                    self._discard(new_ref)
                raise
            for retired in set(old.refs.values()) - set(refs.values()):
                self._discard(retired)
            return self._snapshot(updated)

    def _invoke(
        self,
        provider: ProviderConfig,
        key: str,
        model_name: str | None,
        prompt: str,
        permitted: Callable[[], bool] | None = None,
    ) -> list[str]:
        selected = next((m for m in provider.models if m.name == model_name), None)
        if model_name is not None and selected is None:
            raise ValidationError("请选择已配置的模型")
        stats = model_metrics.get()
        if stats and selected:
            stats.temperature = selected.temperature
            stats.max_tokens = selected.max_tokens
        for attempt in range(provider.retries + 1):
            if permitted is not None and not permitted():
                raise ValidationError("分类已停止")
            try:
                if selected is None:
                    names = self.gateway.discover(provider, key)
                    return [name for name in names if not key or key not in name]
                if stats:
                    stats.attempts += 1
                    stats.status = stats.error = None
                    stats.truncated = False
                text = self.gateway.complete(provider, selected, key, prompt)
                if not text.strip():
                    if stats:
                        stats.error = "TRUNCATED" if stats.truncated else "EMPTY"
                    raise ValidationError("模型返回空内容。请检查输出上限")
                return [text]
            except ValidationError:
                raise
            except Exception as err:
                status = getattr(err, "status_code", None)
                if isinstance(err, httpx.HTTPStatusError):
                    status = err.response.status_code
                if stats:
                    if isinstance(status, int):
                        stats.status = status
                    stats.error = _transport_error(stats.status, err)
                    stats.errors.append(stats.error)
                if status in (401, 403):
                    raise ValidationError("认证失败。请检查密钥和访问权限") from None
                if status in (400, 404, 422):
                    raise ValidationError("请检查接口地址、模型名称及模型参数") from None
                if attempt == provider.retries:
                    raise ValidationError("请求超时或服务不可用。请检查连接及响应格式") from None
                time.sleep(0.25 * 2**attempt)
        raise ValidationError("模型请求失败")

    def probe(self, command: Probe) -> ProbeResult:
        with self._lock:
            current = self._checked(command)
            key = self._credential(current, command.provider, command.credential)
        if command.action == "test" and not command.model:
            raise ValidationError("请先添加并选择一个模型")
        start = time.monotonic()
        result = self._invoke(
            command.provider,
            key,
            command.model if command.action == "test" else None,
            "Reply with just OK.",
        )
        return ProbeResult(
            models=result if command.action == "list" else [],
            elapsed_ms=round((time.monotonic() - start) * 1000),
        )

    def chat_model(self, revision: int) -> tuple[ProviderConfig, ModelConfig, str]:
        """Resolve the exact destination the user saw before sending personal text."""
        with self._lock:
            data = self._load()
            if data.revision != revision:
                raise ConflictError("模型配置已变更。请核对后重新发送")
            ref = data.config.default_model
            if ref is None:
                raise ValidationError("请先在设置中指定默认模型")
            provider = next(p for p in data.config.providers if p.id == ref.provider_id)
            selected = next(m for m in provider.models if m.name == ref.model)
            return provider, selected, self._credential(data, provider, None)

    def complete(
        self,
        prompt: str,
        *,
        classification: bool = False,
        permitted: Callable[[], bool] | None = None,
    ) -> str:
        with self._lock:
            data = self._load()
            ref = (
                data.config.classification_model if classification else None
            ) or data.config.default_model
            stats = model_metrics.get()
            if not ref:
                if stats:
                    stats.error = "NO_MODEL"
                raise ValidationError("尚未指定模型")
            provider = next(p for p in data.config.providers if p.id == ref.provider_id)
            if stats:
                stats.provider, stats.model = provider.name, ref.model
            try:
                key = self._credential(data, provider, None)
            except ValidationError:
                if stats:
                    stats.error = "CREDENTIAL"
                raise
        return self._invoke(provider, key, ref.model, prompt, permitted)[0]
