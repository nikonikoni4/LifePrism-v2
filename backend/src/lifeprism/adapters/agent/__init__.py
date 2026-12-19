# ruff: noqa: RUF001
"""Application-owned Agent execution. Only this package depends on myagent."""

from __future__ import annotations

import asyncio
from collections.abc import AsyncIterator, Callable, Sequence
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, cast

from myagent.agent.agent_context import AgentContext
from myagent.agent.core.agent.types import AgentConfig
from myagent.agent.core.provider import LLMResponse, Message, RawToolCall, StreamChunk
from myagent.agent.core.session import (
    AssistantMessageData,
    Session,
    SessionMetaData,
    UserMessageData,
)
from myagent.agent.core.session.types import TurnEndData
from myagent.infra.events.eventspec import SESSION_EVENT

from lifeprism.adapters.agent.monitor import RunMonitor
from lifeprism.adapters.agent.prompts import build_internal_prompt_sections
from lifeprism.adapters.agent.tools import build_agent_workspace_tools
from lifeprism.contexts.chat.application import (
    DEFAULT_BOT_NAME,
    ChatHistory,
    ChatSettingsPort,
    Turn,
    recent_pairs,
)
from lifeprism.contexts.chat.application.monitor import ChatMonitor
from lifeprism.infra.llm import ModelService
from lifeprism.infra.llm.stream import (
    ChatTextDelta,
    ChatTurnResult,
    StreamError,
    StreamFailure,
    TokenUsage,
    stream_chat,
)
from lifeprism.shared import ConflictError, ValidationError

# Conservative input budget for question + reference + system prompt + AGENTS.md + recent history.
_INPUT_BYTES = 48 * 1024
_AGENTS_MD_BUDGET_BYTES = 32 * 1024
_MAX_AGENT_STEPS = 8


@dataclass(slots=True)
class Execution:
    run_id: str
    monitor: RunMonitor
    usage: TokenUsage = field(default_factory=TokenUsage)
    chunks: asyncio.Queue[str] = field(default_factory=asyncio.Queue[str])
    task: asyncio.Task[None] | None = None


class _ChatLLMClient:
    """Bridges myagent's LLMClient contract to lifeprism's streaming HTTP transport."""

    params = None

    def __init__(
        self,
        *,
        model: str,
        call_stream: Callable[
            [list[dict[str, Any]], list[dict[str, Any]] | None],
            AsyncIterator[ChatTextDelta | ChatTurnResult],
        ],
        emit: Callable[[str], None],
    ) -> None:
        self.model = model
        self._call_stream = call_stream
        self._emit = emit
        self.emitted_segments: list[str] = []

    async def stream_chat(
        self,
        messages: list[Message],
        tools: list[dict[str, Any]] | None = None,
    ) -> AsyncIterator[StreamChunk | LLMResponse]:
        try:
            wire_messages: list[dict[str, Any]] = [
                cast(dict[str, Any], cast(Any, m).to_dict()) for m in messages
            ]
        except (TypeError, ValueError):
            raise StreamError(StreamFailure.MESSAGE_FORMAT) from None
        step_parts: list[str] = []
        step_started_emitting = False
        final_result: ChatTurnResult | None = None

        async for item in self._call_stream(wire_messages, tools or None):
            if isinstance(item, ChatTextDelta):
                if item.text:
                    if not step_started_emitting:
                        if self.emitted_segments:
                            self._emit("\n\n")
                        step_started_emitting = True
                    step_parts.append(item.text)
                    self._emit(item.text)
                    yield StreamChunk(content=item.text)
            else:
                final_result = item

        if final_result is None:
            raise StreamError(StreamFailure.DISCONNECTED)

        text = final_result.content or "".join(step_parts)
        if text.strip():
            self.emitted_segments.append(text)
        # Reject unpairable calls before any writes can happen.
        calls = final_result.tool_calls
        if any(not tc.id.strip() or not tc.name.strip() for tc in calls) or len(
            {tc.id for tc in calls}
        ) != len(calls):
            raise StreamError(StreamFailure.INVALID_TOOL_CALL)
        tool_calls = [
            RawToolCall.from_wire(tc.id, tc.name, tc.arguments) for tc in final_result.tool_calls
        ]
        if not tool_calls and not text.strip():
            raise StreamError(StreamFailure.EMPTY_RESPONSE)

        yield LLMResponse(
            content=text if text else (None if tool_calls else ""),
            tool_call_requests=tool_calls,
            reasoning_content=final_result.reasoning_content if tool_calls else None,
            finish_reason=final_result.finish_reason,
        )


async def _run_agent_turn(
    *,
    monitor: RunMonitor,
    model: str,
    bot_name: str,
    agents_md: str,
    agent_dir: Path | None,
    history: Sequence[tuple[str, str]],
    prompt: str,
    call_stream: Callable[
        [list[dict[str, Any]], list[dict[str, Any]] | None],
        AsyncIterator[ChatTextDelta | ChatTurnResult],
    ],
    emit: Callable[[str], None],
) -> str:
    session = Session(SessionMetaData(cwd=str(agent_dir) if agent_dir else "."))
    session_any = cast(Any, session)
    for question, answer in history:
        session_any.append(
            "user/message",
            UserMessageData(Message("user", question)),
            surface_op="append",
        )
        session_any.append(
            "assistant/message",
            AssistantMessageData(Message("assistant", answer)),
            surface_op="append",
        )

    client = _ChatLLMClient(model=model, call_stream=call_stream, emit=emit)
    has_tools = agent_dir is not None
    ctx = AgentContext(
        "chat",
        session,
        AgentConfig(step_limit=_MAX_AGENT_STEPS if has_tools else 1, max_retry_count=0),
        client,
        {},
    )
    try:
        ctx.system_prompt.clear()
        for section in build_internal_prompt_sections(
            bot_name=bot_name,
            has_agent_tools=has_tools,
        ):
            ctx.system_prompt.register_section(section)
        if agents_md.strip():
            cast(Any, ctx.system_prompt).register_system_reminder(agents_md.strip())
        if agent_dir is not None:
            tools = build_agent_workspace_tools(agent_dir)
            ctx.agent_loop.tool_register.register(tools)
            monitor.names = {tool.name for tool in tools}
        cast(Any, ctx.event_service).register(SESSION_EVENT.name, monitor.observe)

        await cast(Any, ctx.agent_loop).turn(Message("user", prompt))
        end = session.record_list[-1]
        if (
            end.type != "turn/end"
            or not isinstance(end.data, TurnEndData)
            or end.data.reason_type != "success"
        ):
            raise RuntimeError("Incomplete turn")
        if client.emitted_segments:
            return "\n\n".join(client.emitted_segments)
        final = session.derive_messages()[-1]
        final_content: object = cast(Any, final).content
        if (
            final.role != "assistant"
            or not isinstance(final_content, str)
            or not final_content.strip()
        ):
            raise StreamError(StreamFailure.EMPTY_RESPONSE)
        return final_content
    finally:
        await ctx.close()


class AgentRuntime:
    def __init__(
        self,
        history: ChatHistory,
        models: ModelService,
        chat_settings: ChatSettingsPort | None = None,
        agent_dir: Path | None = None,
        monitor: ChatMonitor | None = None,
    ) -> None:
        self.history = history
        self.models = models
        self.chat_settings = chat_settings
        self.agent_dir = agent_dir
        self.monitor = monitor
        self.active: dict[str, Execution] = {}

    def _load_bot_context(self) -> tuple[str, str]:
        if self.chat_settings is None:
            return DEFAULT_BOT_NAME, ""
        return self.chat_settings.bot_name(), self.chat_settings.read_agents_md()

    async def start(
        self,
        sid: str,
        run_id: str,
        question: str,
        reference: str | None,
        retry_of: str | None,
        revision: int,
    ) -> tuple[Turn, Execution | None]:
        existing = self.history.get(sid, run_id)
        if existing is not None:
            return self.history.begin(sid, run_id, question, reference, retry_of)[0], None
        # Resolve key & local AGENTS.md off the event loop before claiming the turn.
        provider, model, key = await asyncio.to_thread(self.models.chat_model, revision)
        bot_name, agents_md = await asyncio.to_thread(self._load_bot_context)
        sections = build_internal_prompt_sections(
            bot_name=bot_name,
            has_agent_tools=self.agent_dir is not None,
        )
        system_bytes = sum(
            len(section_text.encode("utf-8"))
            for section in sections
            if isinstance((section_text := cast(object, cast(Any, section).text)), str)
        )
        agents_bytes = len(agents_md.strip().encode("utf-8"))
        if agents_bytes > _AGENTS_MD_BUDGET_BYTES:
            raise ValidationError("AGENTS.md 内容过长，请精简后再试")
        if (
            len(question.encode("utf-8"))
            + len((reference or "").encode("utf-8"))
            + system_bytes
            + 256
            > _INPUT_BYTES
        ):
            raise ValidationError("本条消息过长。请缩短正文或引用后重试")

        turn, fresh = self.history.begin(sid, run_id, question, reference, retry_of)
        if not fresh:
            return turn, None
        execution = Execution(run_id, RunMonitor(self.monitor, run_id, model.name))
        self.active[sid] = execution

        def call_stream(
            messages: list[dict[str, Any]],
            tools: list[dict[str, Any]] | None,
        ) -> AsyncIterator[ChatTextDelta | ChatTurnResult]:
            return stream_chat(provider, model, key, execution.usage, messages, tools)

        async def run() -> None:
            try:
                prompt = turn.prompt()
                history_budget = max(
                    0,
                    _INPUT_BYTES
                    - len(prompt.encode("utf-8"))
                    - system_bytes
                    - min(agents_bytes, _INPUT_BYTES // 3),
                )
                pairs = recent_pairs(
                    self.history.history(sid, before=turn.seq, limit=64),
                    history_budget,
                )
                async with asyncio.timeout(240):
                    answer = await _run_agent_turn(
                        monitor=execution.monitor,
                        model=model.name,
                        bot_name=bot_name,
                        agents_md=agents_md,
                        agent_dir=self.agent_dir,
                        history=pairs,
                        prompt=prompt,
                        call_stream=call_stream,
                        emit=execution.chunks.put_nowait,
                    )
                self.history.finish(
                    sid,
                    run_id,
                    "completed",
                    answer=answer,
                    input_tokens=execution.usage.input_tokens,
                    output_tokens=execution.usage.output_tokens,
                )
            except asyncio.CancelledError:
                self.history.finish(sid, run_id, "interrupted")
                raise
            except Exception as exc:
                error = execution.monitor.describe_failure(exc)
                self.history.finish(
                    sid,
                    run_id,
                    "failed",
                    error=error,
                    input_tokens=execution.usage.input_tokens,
                    output_tokens=execution.usage.output_tokens,
                )
            finally:
                execution.monitor.finish(execution.usage)
                if self.active.get(sid) is execution:
                    self.active.pop(sid)
                execution.chunks.put_nowait("")

        execution.task = asyncio.create_task(run())
        return turn, execution

    async def stop(self, sid: str, run_id: str, *, shutdown: bool = False) -> Turn:
        execution = self.active.get(sid)
        if execution is None or execution.run_id != run_id:
            turn = self.history.get(sid, run_id)
            if turn is None:
                raise ConflictError("找不到本次回复")
            return turn
        # Also cover cancellation before the task has entered its try/finally.
        turn = self.history.finish(
            sid,
            run_id,
            "interrupted" if shutdown else "cancelled",
            input_tokens=execution.usage.input_tokens,
            output_tokens=execution.usage.output_tokens,
        )
        self.active.pop(sid)
        if execution.task:
            execution.task.cancel()
            await asyncio.gather(execution.task, return_exceptions=True)
        execution.monitor.finish(execution.usage)
        execution.chunks.put_nowait("")
        return turn

    async def close(self) -> None:
        for sid, execution in list(self.active.items()):
            await self.stop(sid, execution.run_id, shutdown=True)
