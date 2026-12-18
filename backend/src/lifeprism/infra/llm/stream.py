"""Chat LLM streaming transport supporting OpenAI-compatible and Anthropic tool-calling flows."""

from __future__ import annotations

import json
from collections.abc import AsyncIterator
from dataclasses import dataclass, field
from typing import Any, cast

import httpx

from lifeprism.infra.llm import provider_api_base, provider_headers
from lifeprism.infra.preferences import ModelConfig, ProviderConfig

_MAX_RESPONSE_CHARS = 524_288


def _empty_tool_calls() -> list[ChatToolCall]:
    return []


def _empty_str_parts() -> list[str]:
    return []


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

    def add(self, other: TokenUsage) -> None:
        if other.input_tokens is not None:
            self.input_tokens = (self.input_tokens or 0) + other.input_tokens
        if other.output_tokens is not None:
            self.output_tokens = (self.output_tokens or 0) + other.output_tokens


@dataclass(frozen=True, slots=True)
class ChatTextDelta:
    text: str


@dataclass(frozen=True, slots=True)
class ChatToolCall:
    id: str
    name: str
    arguments: str


@dataclass(frozen=True, slots=True)
class ChatTurnResult:
    content: str
    tool_calls: list[ChatToolCall] = field(default_factory=_empty_tool_calls)
    finish_reason: str | None = None


@dataclass(slots=True)
class _ToolCallAccumulator:
    id: str = ""
    name: str = ""
    arguments_parts: list[str] = field(default_factory=_empty_str_parts)

    def freeze(self) -> ChatToolCall:
        return ChatToolCall(
            id=self.id,
            name=self.name,
            arguments="".join(self.arguments_parts) or "{}",
        )


def _as_dict(value: object) -> dict[str, Any]:
    return cast(dict[str, Any], value) if isinstance(value, dict) else {}


def _as_dict_list(value: object) -> list[dict[str, Any]]:
    if not isinstance(value, list):
        return []
    return [
        cast(dict[str, Any], item) for item in cast(list[object], value) if isinstance(item, dict)
    ]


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


def _check_finish(reason: str | None, *, allow_tools: bool) -> None:
    if reason in ("length", "max_tokens"):
        raise StreamError("回复达到输出上限。请在设置中调高上限后重试")
    allowed: set[str | None] = {None, "stop", "end_turn", "stop_sequence"}
    if allow_tools:
        allowed.update({"tool_calls", "tool_use"})
    if reason not in allowed:
        raise StreamError("模型未完成回复")


def _extract_text_blocks(content: object) -> list[dict[str, Any]]:
    if isinstance(content, str):
        return [{"type": "text", "text": content}] if content else []
    blocks: list[dict[str, Any]] = []
    for item in _as_dict_list(content):
        if item.get("type") == "text":
            text = item.get("text")
            if isinstance(text, str) and text:
                blocks.append({"type": "text", "text": text})
    return blocks


def _parse_tool_input(raw_args: object) -> dict[str, Any]:
    if isinstance(raw_args, dict):
        return cast(dict[str, Any], raw_args)
    if isinstance(raw_args, str) and raw_args.strip():
        try:
            parsed: object = json.loads(raw_args)
            if isinstance(parsed, dict):
                return cast(dict[str, Any], parsed)
        except json.JSONDecodeError:
            pass
    return {}


def _to_anthropic_messages(
    messages: list[dict[str, Any]],
) -> tuple[str | None, list[dict[str, Any]]]:
    """Translate OpenAI-wire messages into Anthropic format, merging adjacent same-role turns."""
    system_parts: list[str] = []
    converted: list[dict[str, Any]] = []

    def append_turn(role: str, blocks: list[dict[str, Any]]) -> None:
        if not blocks:
            return
        if converted and converted[-1]["role"] == role:
            existing = converted[-1]["content"]
            if isinstance(existing, str):
                converted[-1]["content"] = [{"type": "text", "text": existing}, *blocks]
            else:
                cast(list[dict[str, Any]], existing).extend(blocks)
        else:
            if (
                role in ("user", "assistant")
                and len(blocks) == 1
                and blocks[0].get("type") == "text"
            ):
                converted.append({"role": role, "content": blocks[0]["text"]})
            else:
                converted.append({"role": role, "content": list(blocks)})

    for msg in messages:
        role = msg.get("role")
        if role == "system":
            content = msg.get("content")
            if isinstance(content, str) and content:
                system_parts.append(content)
            continue
        if role == "user":
            append_turn("user", _extract_text_blocks(msg.get("content")))
            continue
        if role == "assistant":
            blocks = _extract_text_blocks(msg.get("content"))
            for tc in _as_dict_list(msg.get("tool_calls")):
                fn = _as_dict(tc.get("function"))
                blocks.append(
                    {
                        "type": "tool_use",
                        "id": str(tc.get("id") or ""),
                        "name": str(fn.get("name") or ""),
                        "input": _parse_tool_input(fn.get("arguments")),
                    }
                )
            append_turn("assistant", blocks)
            continue
        if role == "tool":
            tool_content = msg.get("content")
            text = tool_content if isinstance(tool_content, str) else json.dumps(tool_content)
            append_turn(
                "user",
                [
                    {
                        "type": "tool_result",
                        "tool_use_id": str(msg.get("tool_call_id") or ""),
                        "content": text,
                    }
                ],
            )

    system_text = "\n\n".join(system_parts) if system_parts else None
    return system_text, converted


def _to_anthropic_tools(tools: list[dict[str, Any]]) -> list[dict[str, Any]]:
    converted: list[dict[str, Any]] = []
    for tool in tools:
        fn = _as_dict(tool.get("function")) if tool.get("type") == "function" else tool
        name = fn.get("name")
        if not isinstance(name, str) or not name:
            continue
        converted.append(
            {
                "name": name,
                "description": str(fn.get("description") or ""),
                "input_schema": _as_dict(fn.get("parameters"))
                or {"type": "object", "properties": {}},
            }
        )
    return converted


async def _read_chat(
    response: httpx.Response,
    anthropic: bool,
    usage: TokenUsage,
    *,
    allow_tools: bool,
) -> AsyncIterator[ChatTextDelta | ChatTurnResult]:
    text_parts: list[str] = []
    text_length = 0

    def record_text(part: str) -> ChatTextDelta | None:
        nonlocal text_length
        if not part:
            return None
        text_length += len(part)
        if text_length > _MAX_RESPONSE_CHARS:
            raise StreamError("模型返回的内容过长")
        text_parts.append(part)
        return ChatTextDelta(part)

    if "application/json" in response.headers.get("content-type", ""):
        data: Any = json.loads(await response.aread())
        usage.observe(data)
        tool_calls: list[ChatToolCall] = []
        if anthropic:
            finish_reason: str | None = data.get("stop_reason")
            _check_finish(finish_reason, allow_tools=allow_tools)
            for block in _as_dict_list(data.get("content")):
                block_type = block.get("type")
                if block_type == "text":
                    text = block.get("text")
                    if not isinstance(text, str):
                        raise StreamError("模型未返回文本")
                    delta = record_text(text)
                    if delta is not None:
                        yield delta
                elif block_type == "tool_use" and allow_tools:
                    args_str = json.dumps(_as_dict(block.get("input")), ensure_ascii=False)
                    tool_calls.append(
                        ChatToolCall(
                            id=str(block.get("id") or ""),
                            name=str(block.get("name") or ""),
                            arguments=args_str,
                        )
                    )
        else:
            choice = _as_dict(data["choices"][0])
            finish_reason = cast(str | None, choice.get("finish_reason"))
            _check_finish(finish_reason, allow_tools=allow_tools)
            msg = _as_dict(choice.get("message"))
            content = msg.get("content")
            if isinstance(content, str):
                delta = record_text(content)
                if delta is not None:
                    yield delta
            elif content is not None:
                raise StreamError("模型未返回文本")
            if allow_tools:
                for tc in _as_dict_list(msg.get("tool_calls")):
                    fn = _as_dict(tc.get("function"))
                    tool_calls.append(
                        ChatToolCall(
                            id=str(tc.get("id") or ""),
                            name=str(fn.get("name") or ""),
                            arguments=str(fn.get("arguments") or "{}"),
                        )
                    )
        yield ChatTurnResult(
            content="".join(text_parts),
            tool_calls=tool_calls,
            finish_reason=finish_reason,
        )
        return

    finished = False
    finish_reason = None
    openai_tools: dict[int, _ToolCallAccumulator] = {}
    anthropic_tools: dict[int, _ToolCallAccumulator] = {}
    anthropic_block_order: list[int] = []

    def freeze_tools() -> list[ChatToolCall]:
        if anthropic:
            return [anthropic_tools[idx].freeze() for idx in anthropic_block_order]
        return [openai_tools[idx].freeze() for idx in sorted(openai_tools)]

    async for event in _events(response):
        if event == "[DONE]" and not anthropic:
            yield ChatTurnResult(
                content="".join(text_parts),
                tool_calls=freeze_tools(),
                finish_reason=finish_reason or "stop",
            )
            return
        payload = _as_dict(json.loads(event))
        usage.observe(payload)
        if "error" in payload:
            raise StreamError("模型服务未能完成回复")
        if anthropic:
            kind = payload.get("type")
            if kind == "message_stop":
                yield ChatTurnResult(
                    content="".join(text_parts),
                    tool_calls=freeze_tools(),
                    finish_reason=finish_reason,
                )
                return
            if kind == "message_delta":
                stop_reason = cast(str | None, _as_dict(payload.get("delta")).get("stop_reason"))
                _check_finish(stop_reason, allow_tools=allow_tools)
                if stop_reason is not None:
                    finish_reason = stop_reason
            elif kind == "content_block_start":
                block = _as_dict(payload.get("content_block"))
                block_type = block.get("type")
                if block_type == "text":
                    text = block.get("text")
                    if not isinstance(text, str):
                        raise StreamError("模型未返回文本")
                    delta = record_text(text)
                    if delta is not None:
                        yield delta
                elif block_type == "tool_use" and allow_tools:
                    raw_index = payload.get("index")
                    idx = raw_index if isinstance(raw_index, int) else len(anthropic_block_order)
                    acc = _ToolCallAccumulator(
                        id=str(block.get("id") or ""),
                        name=str(block.get("name") or ""),
                    )
                    initial_input = _as_dict(block.get("input"))
                    if initial_input:
                        acc.arguments_parts.append(json.dumps(initial_input, ensure_ascii=False))
                    anthropic_tools[idx] = acc
                    anthropic_block_order.append(idx)
            elif kind == "content_block_delta":
                delta_obj = _as_dict(payload.get("delta"))
                delta_type = delta_obj.get("type")
                if delta_type == "text_delta":
                    text = delta_obj.get("text")
                    if not isinstance(text, str):
                        raise StreamError("模型未返回文本")
                    delta = record_text(text)
                    if delta is not None:
                        yield delta
                elif delta_type == "input_json_delta" and allow_tools:
                    raw_index = payload.get("index")
                    idx = raw_index if isinstance(raw_index, int) else 0
                    partial_json = delta_obj.get("partial_json")
                    if idx in anthropic_tools and isinstance(partial_json, str):
                        anthropic_tools[idx].arguments_parts.append(partial_json)
        elif payload.get("choices"):
            choices = _as_dict_list(payload.get("choices"))
            if not choices:
                continue
            choice = choices[0]
            reason = cast(str | None, choice.get("finish_reason"))
            _check_finish(reason, allow_tools=allow_tools)
            if reason is not None:
                finish_reason = reason
            delta_obj = _as_dict(choice.get("delta"))
            value = delta_obj.get("content")
            if value is not None:
                if not isinstance(value, str):
                    raise StreamError("模型未返回文本")
                delta = record_text(value)
                if delta is not None:
                    yield delta
            if allow_tools:
                for raw_tc in _as_dict_list(delta_obj.get("tool_calls")):
                    raw_idx = raw_tc.get("index")
                    idx = raw_idx if isinstance(raw_idx, int) else 0
                    acc = openai_tools.setdefault(idx, _ToolCallAccumulator())
                    tc_id = raw_tc.get("id")
                    if isinstance(tc_id, str) and tc_id:
                        acc.id = tc_id
                    fn = _as_dict(raw_tc.get("function"))
                    fn_name = fn.get("name")
                    if isinstance(fn_name, str) and fn_name:
                        acc.name = fn_name
                    fn_args = fn.get("arguments")
                    if isinstance(fn_args, str):
                        acc.arguments_parts.append(fn_args)
            if reason in ("stop", "tool_calls"):
                # OpenAI may send usage in a final choices=[] event before [DONE].
                finished = True
    if not finished:
        raise StreamError("模型连接中断。请重试")
    yield ChatTurnResult(
        content="".join(text_parts),
        tool_calls=freeze_tools(),
        finish_reason=finish_reason,
    )


async def stream_chat(
    provider: ProviderConfig,
    model: ModelConfig,
    key: str,
    usage: TokenUsage,
    messages: list[dict[str, Any]],
    tools: list[dict[str, Any]] | None = None,
) -> AsyncIterator[ChatTextDelta | ChatTurnResult]:
    anthropic = provider.adapter == "anthropic"
    path = "/messages" if anthropic else "/chat/completions"
    allow_tools = bool(tools)
    params: dict[str, Any] = dict(
        model=model.name,
        max_tokens=model.max_tokens,
        stream=True,
    )
    if model.temperature is not None:
        params["temperature"] = model.temperature
    if anthropic:
        system_text, anth_messages = _to_anthropic_messages(messages)
        params["messages"] = anth_messages
        if system_text:
            params["system"] = system_text
        if tools:
            params["tools"] = _to_anthropic_tools(tools)
    else:
        params["messages"] = messages
        if provider.adapter == "openai":
            params["stream_options"] = {"include_usage": True}
        if tools:
            params["tools"] = tools

    step_usage = TokenUsage()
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
            async for item in _read_chat(response, anthropic, step_usage, allow_tools=allow_tools):
                yield item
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
    finally:
        usage.add(step_usage)


async def stream_text(
    provider: ProviderConfig,
    model: ModelConfig,
    key: str,
    usage: TokenUsage,
    messages: list[dict[str, str]],
) -> AsyncIterator[str]:
    async for item in stream_chat(provider, model, key, usage, list(messages), tools=None):
        if isinstance(item, ChatTextDelta):
            yield item.text
