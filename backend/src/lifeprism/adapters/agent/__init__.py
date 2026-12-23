# ruff: noqa: RUF001
"""Application-owned Agent execution. Only this package depends on myagent."""

from __future__ import annotations

import asyncio
import json
from collections.abc import AsyncIterator, Awaitable, Callable
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any, Literal, cast

from myagent.agent.agent_context import AgentContext, AgentPolicySpec
from myagent.agent.core.agent.types import AgentConfig, FinalResult
from myagent.agent.core.provider import (
    ChatParams,
    LLMResponse,
    Message,
    RawToolCall,
    StreamChunk,
    Usage,
)
from myagent.agent.core.session import Session, SessionRecordData
from myagent.agent.core.session.types import TurnEndData
from myagent.agent.core.systemprompt import PrompSection
from myagent.infra.events.eventspec import REQUEST_ERROR, SESSION_EVENT
from myagent.infra.events.payload import RequestErrorPayLoad, SessionEventPayload

from lifeprism.adapters.agent import images as chat_images
from lifeprism.adapters.agent.monitor import RunMonitor
from lifeprism.adapters.agent.prompts import render_prompt, windows_values
from lifeprism.adapters.agent.records import business_tools
from lifeprism.adapters.agent.records.schema import TOOLS, Access
from lifeprism.adapters.agent.sessions import (
    SessionError,
    check_trace,
    flush,
    open_session,
    reserve_trace,
    start_extra,
)
from lifeprism.adapters.agent.tools import build_agent_workspace_tools
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.chat.application import (
    DEFAULT_BOT_NAME,
    ChatHistory,
    ChatSettingsPort,
    Turn,
)
from lifeprism.contexts.chat.application.monitor import ChatMonitor
from lifeprism.infra.llm import ModelService
from lifeprism.infra.llm.stream import (
    ChatTextDelta,
    ChatTraceDelta,
    ChatTurnResult,
    StreamError,
    StreamFailure,
    TokenUsage,
    stream_chat,
)
from lifeprism.infra.preferences import ModelConfig, ProviderConfig
from lifeprism.shared import ClockPort, ConflictError, SystemClock, ValidationError

# Conservative input budget for question + reference + system prompt.
_INPUT_BYTES = 48 * 1024
_AGENTS_MD_BUDGET_BYTES = 32 * 1024
_MAX_AGENT_STEPS = 20


@dataclass(slots=True)
class Execution:
    run_id: str
    monitor: RunMonitor
    usage: TokenUsage = field(default_factory=TokenUsage)
    chunks: asyncio.Queue[str | dict[str, str]] = field(
        default_factory=asyncio.Queue[str | dict[str, str]]
    )
    task: asyncio.Task[None] | None = None
    stopped: Literal["cancelled", "interrupted"] = "interrupted"

    def end_extra(self, result: FinalResult, failure: Exception | None) -> dict[str, object]:
        return {
            "lifeprism": {
                "state": self.stopped
                if result.reason_type == "interrupted"
                else ("failed" if failure else "completed"),
                "error": self.monitor.describe_failure(failure) if failure else "",
                "input_tokens": self.usage.input_tokens,
                "output_tokens": self.usage.output_tokens,
            }
        }


@dataclass(slots=True)
class _Request:
    execution: Execution
    provider: ProviderConfig
    model: ModelConfig
    key: str = field(repr=False)
    photos: list[chat_images.InlineTurn] = field(
        default_factory=list[chat_images.InlineTurn], repr=False
    )
    runtime: str = field(default="", repr=False)


class _ChatLLMClient:
    """Per-session bridge. A request and its key live only for the active turn."""

    request: _Request | None = None

    def _active(self) -> _Request:
        if self.request is None:
            raise RuntimeError("No active turn")
        return self.request

    @property
    def model(self) -> str:
        return self._active().model.name

    @property
    def params(self) -> ChatParams:
        model = self._active().model
        return ChatParams(temperature=model.temperature, max_tokens=model.max_tokens)

    def observe(self, event: SessionEventPayload[SessionRecordData]) -> None:
        if self.request:
            self.request.execution.monitor.observe(event)
            if event.session_record.type == "tool/call":
                name = getattr(event.session_record.data, "tool_name", "")
                if name in self.request.execution.monitor.names and name in TOOLS:
                    self.request.execution.chunks.put_nowait({"tool": name})

    async def retry(
        self,
        payload: RequestErrorPayLoad[BaseException],
        next_handler: Callable[[], Awaitable[Any]],
    ) -> Any:
        error = payload.error_type
        if (
            self.request
            and self.request.provider.retries
            and isinstance(error, StreamError)
            and error.retryable
        ):
            return {
                "decision": "backoff_retry",
                "policy": {"base_delay": 1.0, "multiplier": 2.0, "cap": 30.0},
            }
        return await next_handler()

    async def stream_chat(
        self,
        messages: list[Message],
        tools: list[dict[str, Any]] | None = None,
    ) -> AsyncIterator[StreamChunk | LLMResponse]:
        request = self._active()
        execution = request.execution
        try:
            wire_messages: list[dict[str, Any]] = [
                cast(dict[str, Any], cast(Any, m).to_dict()) for m in messages
            ]
        except (TypeError, ValueError):
            raise StreamError(StreamFailure.MESSAGE_FORMAT) from None
        # DeepSeek needs reasoning for tool continuations within this turn only.
        last_user = next(
            (i for i in reversed(range(len(messages))) if messages[i].role == "user"), None
        )
        if last_user is None:
            raise StreamError(StreamFailure.MESSAGE_FORMAT)
        for prior in wire_messages[:last_user]:
            prior.pop("reasoning_content", None)
        # Only the transport copy gets the live environment. Keep JSONL v1 messages
        # as strings, and never replay another device's time or pending decisions.
        if request.runtime:
            current = wire_messages[last_user]
            current["content"] = current["content"] + "\n\n" + request.runtime
        chat_images.apply_images(wire_messages, request.photos)
        step_parts: list[str] = []
        step_usage = TokenUsage()
        partial = False
        final_result: ChatTurnResult | None = None
        try:
            async for item in stream_chat(
                request.provider,
                request.model,
                request.key,
                step_usage,
                wire_messages,
                tools or None,
            ):
                if isinstance(item, ChatTextDelta):
                    if item.text:
                        partial = True
                        step_parts.append(item.text)
                        execution.chunks.put_nowait(item.text)
                        yield StreamChunk(content=item.text)
                elif isinstance(item, ChatTraceDelta):
                    partial = True
                    yield StreamChunk(**asdict(item))
                else:
                    final_result = item
            if final_result is None:
                raise StreamError(StreamFailure.DISCONNECTED)
        except StreamError as exc:
            if exc.code in {"http_400", "http_413", "http_415", "http_422"} and any(
                turn.images for turn in request.photos
            ):
                raise StreamError(StreamFailure.IMAGE_REJECTED) from exc
            if partial:
                exc.retryable = False
            raise
        finally:
            if step_usage.requests:
                execution.usage.add(step_usage)

        text = final_result.content or "".join(step_parts)
        calls = final_result.tool_calls
        if any(not tc.id.strip() or not tc.name.strip() for tc in calls) or len(
            {tc.id for tc in calls}
        ) != len(calls):
            raise StreamError(StreamFailure.INVALID_TOOL_CALL)
        tool_calls = [RawToolCall.from_wire(tc.id, tc.name, tc.arguments) for tc in calls]
        if not tool_calls and not text.strip():
            raise StreamError(StreamFailure.EMPTY_RESPONSE)
        incoming, outgoing = step_usage.input_tokens or 0, step_usage.output_tokens or 0
        yield LLMResponse(
            content=text if text else (None if tool_calls else ""),
            tool_call_requests=tool_calls,
            reasoning_content=final_result.reasoning_content,
            finish_reason=final_result.finish_reason,
            usage=Usage(incoming, outgoing, incoming + outgoing),
        )


class _Slot:
    def __init__(self, session: Session, generation: int) -> None:
        self.generation = generation
        self.client = _ChatLLMClient()
        self.names: set[str] = set()
        self.ctx = AgentContext(
            "chat",
            session,
            AgentConfig(step_limit=_MAX_AGENT_STEPS, max_retry_count=0),
            cast(Any, self.client),
            {},
        )

    def register(self, agent_dir: Path | None) -> None:
        if agent_dir is not None:
            tools = build_agent_workspace_tools(agent_dir)
            self.ctx.agent_loop.tool_register.register(tools)
            self.names = {tool.name for tool in tools}
        cast(Any, self.ctx.event_service).register(SESSION_EVENT.name, self.client.observe)
        cast(Any, self.ctx).register_policy(
            [AgentPolicySpec(REQUEST_ERROR, [self.client.retry], self.client)]
        )

    async def turn(
        self,
        request: _Request,
        turn: Turn,
        retry_of: str | None,
        values: dict[str, str],
        app: AppContainer | None,
    ) -> str:
        ctx = self.ctx
        session = ctx.session
        decisions: list[dict[str, object]] = []
        if app is not None:
            registry = ctx.agent_loop.tool_register
            registry.unregister([name for name in registry.tool_list() if name in TOOLS])
            tools = await asyncio.to_thread(business_tools, app, turn)
            if tools:
                registry.register(tools)
            self.names = set(registry.tool_list())
            # Pending calls stay immutable in JSONL. Supply local outcomes on later turns.
            recent = await asyncio.to_thread(app.record_actions.recent_decisions, turn)
            readable = (await asyncio.to_thread(Access.load, app)).readable() if recent else []
            for name, result in recent:
                if name in TOOLS and TOOLS[name][1] in readable:
                    decisions.append({"tool": name, **json.loads(result)})
        if decisions:
            values["recent_decisions"] = json.dumps(decisions, ensure_ascii=False)
        prompt = render_prompt(tools=self.names, values=values)
        request.runtime = prompt.runtime
        ctx.system_prompt.clear()
        for section in prompt.sections:
            ctx.system_prompt.register_section(
                PrompSection(section.name, section.order, section.text)
            )
        if prompt.reminder:
            cast(Any, ctx.system_prompt).register_system_reminder(prompt.reminder)
        ctx.agent_loop.agent_config = AgentConfig(
            step_limit=_MAX_AGENT_STEPS, max_retry_count=request.provider.retries
        )
        request.execution.monitor.names = self.names
        self.client.request = request
        try:
            await cast(Any, ctx.agent_loop).turn(
                Message("user", turn.prompt()),
                start_extra=start_extra(turn, retry_of),
                end_extra=request.execution.end_extra,
            )
        finally:
            self.client.request = None
            flush(session)
        end = session.record_list[-1]
        if (
            end.type != "turn/end"
            or not isinstance(end.data, TurnEndData)
            or end.data.reason_type != "success"
        ):
            raise RuntimeError("Incomplete turn")
        final = session.derive_messages()[-1]
        content: object = cast(Any, final).content
        if final.role != "assistant" or not isinstance(content, str) or not content.strip():
            raise StreamError(StreamFailure.EMPTY_RESPONSE)
        return content


class AgentRuntime:
    def __init__(
        self,
        history: ChatHistory,
        models: ModelService,
        chat_settings: ChatSettingsPort | None = None,
        agent_dir: Path | None = None,
        monitor: ChatMonitor | None = None,
        app: AppContainer | None = None,
        clock: ClockPort | None = None,
    ) -> None:
        self.app = app
        self.clock = clock if clock is not None else (app.db.clock if app else SystemClock())
        self.history = history
        self.models = models
        self.chat_settings = chat_settings
        self.agent_dir = agent_dir
        self.monitor = monitor
        self.active: dict[str, Execution] = {}
        self._slots: dict[str, _Slot] = {}

    async def _slot(self, sid: str, turn: Turn) -> _Slot:
        slot = self._slots.get(sid)
        generation = self.history.trace_generation(sid)
        if slot and slot.generation != generation:
            del self._slots[sid]
            await slot.ctx.close()
            slot = None
        folder = Path(self.history.trace_dir) if self.history.trace_dir else None
        if slot is None:
            try:
                session, imported = await asyncio.to_thread(
                    open_session, self.history, sid, turn.seq
                )
                slot = _Slot(session, generation)
                try:
                    slot.register(self.agent_dir)
                    if imported is not None and folder is not None:
                        reserve_trace(folder, session)
                    flush(session)
                    if imported is not None:
                        self.history.bind_trace(sid, session.meta_data.session_id, imported)
                except Exception:
                    await slot.ctx.close()
                    raise
            except Exception as exc:
                raise SessionError from exc
            self._slots[sid] = slot
        elif folder is not None:
            check_trace(folder, slot.ctx.session.meta_data.session_id)
        if folder is not None:
            self.history.index_turn(turn.run_id, slot.ctx.session.turn + 1)
        return slot

    def _load_bot_context(self) -> tuple[dict[str, str], int]:
        settings = self.chat_settings
        values = windows_values(
            settings.bot_name() if settings else DEFAULT_BOT_NAME,
            settings.read_agents_md() if settings else "",
            self.clock.now_utc(),
            "",
        )
        # Conservative preview before claiming the turn. The actual tool register
        # determines the enabled sections after the permission check.
        names = set(TOOLS) if self.app else set[str]()
        if self.agent_dir is not None:
            names.update(tool.name for tool in build_agent_workspace_tools(self.agent_dir))
        preview = render_prompt(tools=names, values=values)
        size = sum(len(s.text.encode()) for s in preview.sections)
        return values, size + len(preview.runtime.encode())

    async def start(
        self,
        sid: str,
        run_id: str,
        question: str,
        reference: str | None,
        retry_of: str | None,
        revision: int,
        images: list[str] | None = None,
    ) -> tuple[Turn, Execution | None]:
        existing = self.history.get(sid, run_id)
        if existing is not None and not images:
            return self.history.begin(sid, run_id, question, reference, retry_of)[0], None
        # Resolve key & local AGENTS.md off the event loop before claiming the turn.
        provider, model, key = await asyncio.to_thread(self.models.chat_model, revision)
        values, system_bytes = await asyncio.to_thread(self._load_bot_context)
        agents_bytes = len(values["agents_md"].strip().encode("utf-8"))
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

        if sid in self.active and self.active[sid].run_id != run_id:
            raise ConflictError("请等待当前回复完成")
        route = chat_images.scope(provider, model.name)
        if self.app and (images or retry_of):
            turn, fresh = await asyncio.to_thread(
                chat_images.begin_with_images,
                self.app,
                sid,
                run_id,
                question,
                reference,
                retry_of,
                route,
                images or [],
            )
        elif images:
            raise ValidationError("图片存储不可用。")
        else:
            turn, fresh = self.history.begin(sid, run_id, question, reference, retry_of)
        if not fresh:
            return turn, None
        execution = Execution(run_id, RunMonitor(self.monitor, run_id, model.name))
        self.active[sid] = execution

        async def run() -> None:
            try:
                async with asyncio.timeout(240):
                    slot = await self._slot(sid, turn)
                    photos = (
                        await asyncio.to_thread(
                            chat_images.recent, self.app, self.history, sid, turn, route
                        )
                        if self.app
                        else []
                    )
                    answer = await slot.turn(
                        _Request(execution, provider, model, key, photos),
                        turn,
                        retry_of,
                        values,
                        self.app,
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
                self.history.finish(
                    sid,
                    run_id,
                    execution.stopped,
                    input_tokens=execution.usage.input_tokens,
                    output_tokens=execution.usage.output_tokens,
                )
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
        # Keep the running row as a write barrier until turn/end has been flushed.
        execution.stopped = "interrupted" if shutdown else "cancelled"
        if execution.task:
            execution.task.cancel()
            await asyncio.gather(execution.task, return_exceptions=True)
        # Also cover cancellation before the task has entered its try/finally.
        turn = self.history.finish(
            sid,
            run_id,
            "interrupted" if shutdown else "cancelled",
            input_tokens=execution.usage.input_tokens,
            output_tokens=execution.usage.output_tokens,
        )
        if self.active.get(sid) is execution:
            self.active.pop(sid)
        execution.monitor.finish(execution.usage)
        execution.chunks.put_nowait("")
        return turn

    async def close(self) -> None:
        for sid, execution in list(self.active.items()):
            await self.stop(sid, execution.run_id, shutdown=True)
        slots, self._slots = self._slots, {}
        await asyncio.gather(*(slot.ctx.close() for slot in slots.values()))
