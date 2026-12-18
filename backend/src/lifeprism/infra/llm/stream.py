"""Text-only chat transport. A truncated or failed stream must never look successful."""

from __future__ import annotations

import json
from collections.abc import AsyncIterator
from dataclasses import dataclass
from typing import Any

import httpx

from lifeprism.infra.llm import provider_api_base, provider_headers
from lifeprism.infra.preferences import ModelConfig, ProviderConfig


class StreamError(Exception):
    """Only static, display-safe messages may cross the adapter boundary."""


@dataclass(slots=True)
class TokenUsage:
    """A missing count is unknown. Never estimate a bill from text length."""

    input_tokens: int | None = None
    output_tokens: int | None = None

    def observe(self, payload: dict[str, Any]) -> None:
        usage: dict[str, Any] = payload.get("usage") or {}
        if payload.get("type") == "message_start":
            usage = payload["message"].get("usage") or {}
        incoming = usage.get("input_tokens", usage.get("prompt_tokens"))
        outgoing = usage.get("output_tokens", usage.get("completion_tokens"))
        if type(incoming) is int and 0 <= incoming < 2**63:
            self.input_tokens = incoming
        if type(outgoing) is int and 0 <= outgoing < 2**63:
            self.output_tokens = outgoing


async def _events(response: httpx.Response) -> AsyncIterator[str]:
    lines: list[str] = []
    size = 0
    async for line in response.aiter_lines():
        if line.startswith("data:"):
            size += len(line)
            if size > 1_000_000:
                raise StreamError("模型返回的数据过长")
            lines.append(line[5:].lstrip())
        elif not line and lines:
            yield "\n".join(lines)
            lines.clear()
            size = 0
    if lines:
        yield "\n".join(lines)


def _check_finish(reason: str | None) -> None:
    if reason in ("length", "max_tokens"):
        raise StreamError("回复达到输出上限。请在设置中调高上限后重试")
    if reason not in (None, "stop", "end_turn", "stop_sequence"):
        raise StreamError("模型未完成文本回复")


async def _read(
    response: httpx.Response, anthropic: bool, usage: TokenUsage
) -> AsyncIterator[object]:
    if "application/json" in response.headers.get("content-type", ""):
        data: Any = json.loads(await response.aread())
        usage.observe(data)
        if anthropic:
            _check_finish(data.get("stop_reason"))
            for block in data["content"]:
                if block["type"] == "text":
                    yield block["text"]
        else:
            choice = data["choices"][0]
            _check_finish(choice.get("finish_reason"))
            yield choice["message"]["content"]
        return
    finished = False
    async for event in _events(response):
        if event == "[DONE]" and not anthropic:
            return
        payload: Any = json.loads(event)
        usage.observe(payload)
        if "error" in payload:
            raise StreamError("模型服务未能完成回复")
        if anthropic:
            kind = payload["type"]
            if kind == "message_stop":
                return
            if kind == "message_delta":
                _check_finish(payload["delta"].get("stop_reason"))
            if kind == "content_block_delta" and payload["delta"]["type"] == "text_delta":
                yield payload["delta"]["text"]
            if kind == "content_block_start" and payload["content_block"]["type"] == "text":
                yield payload["content_block"]["text"]
        elif payload.get("choices"):
            choice = payload["choices"][0]
            _check_finish(choice.get("finish_reason"))
            value = choice.get("delta", {}).get("content")
            if value:
                yield value
            if choice.get("finish_reason") == "stop":
                # OpenAI may send usage in a final choices=[] event before [DONE].
                finished = True
    if not finished:
        raise StreamError("模型连接中断。请重试")


async def stream_text(
    provider: ProviderConfig,
    model: ModelConfig,
    key: str,
    usage: TokenUsage,
    messages: list[dict[str, str]],
) -> AsyncIterator[str]:
    anthropic = provider.adapter == "anthropic"
    path = "/messages" if anthropic else "/chat/completions"
    params: dict[str, Any] = dict(
        model=model.name, max_tokens=model.max_tokens, stream=True, messages=messages
    )
    if model.temperature is not None:
        params["temperature"] = model.temperature
    if provider.adapter == "openai":
        params["stream_options"] = {"include_usage": True}
    if anthropic and messages[0]["role"] == "system":
        params.update(system=messages[0]["content"], messages=messages[1:])
    try:
        async with (
            httpx.AsyncClient(
                timeout=provider.timeout, trust_env=False, follow_redirects=False
            ) as client,
            client.stream(
                "POST",
                provider_api_base(provider) + path,
                headers=provider_headers(provider, key),
                json=params,
            ) as response,
        ):
            response.raise_for_status()
            length = 0
            async for part in _read(response, anthropic, usage):
                if not isinstance(part, str):
                    raise StreamError("模型未返回文本")
                length += len(part)
                if length > 524288:
                    raise StreamError("模型返回的内容过长")
                if part:
                    yield part
    except httpx.HTTPStatusError as err:
        if err.response.status_code in (401, 403):
            raise StreamError("认证失败。请检查模型密钥和访问权限") from None
        if err.response.status_code == 429:
            raise StreamError("模型服务暂时限流。请稍后重试") from None
        raise StreamError("模型请求失败。请检查模型地址、名称和参数") from None
    except httpx.TimeoutException:
        raise StreamError("模型响应超时。请重试") from None
    except httpx.HTTPError:
        raise StreamError("无法连接模型服务。请检查网络和接口地址") from None
