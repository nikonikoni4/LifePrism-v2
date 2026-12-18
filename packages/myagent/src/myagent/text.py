"""Run a single text turn without storing model requests or tool traces on disk."""

from collections.abc import AsyncIterator, Callable, Sequence

from myagent.agent.agent_context import AgentContext
from myagent.agent.core.agent.types import AgentConfig
from myagent.agent.core.provider import LLMResponse, Message, StreamChunk
from myagent.agent.core.session import (
    AssistantMessageData,
    Session,
    SessionMetaData,
    UserMessageData,
)
from myagent.agent.core.systemprompt import PrompSection

TextStream = Callable[[list[dict[str, str]]], AsyncIterator[str]]


class _TextClient:
    params = None

    def __init__(self, model: str, stream: TextStream, emit: Callable[[str], None]):
        self.model = model
        self.stream = stream
        self.emit = emit

    async def stream_chat(self, messages: list[Message], tools=None):
        if tools:
            raise ValueError("Text client does not accept tools")
        result = []
        async for part in self.stream([m.to_dict() for m in messages]):
            if part:
                result.append(part)
                yield StreamChunk(content=part)
                self.emit(part)
        answer = "".join(result)
        if not answer.strip():
            raise ValueError("Empty model response")
        yield LLMResponse(content=answer)


async def run_text_turn(
    *,
    model: str,
    system: str,
    history: Sequence[tuple[str, str]],
    prompt: str,
    stream: TextStream,
    emit: Callable[[str], None],
) -> str:
    session = Session(SessionMetaData(cwd="."))
    for question, answer in history:
        session.append(
            "user/message", UserMessageData(Message("user", question)), surface_op="append"
        )
        session.append(
            "assistant/message",
            AssistantMessageData(Message("assistant", answer)),
            surface_op="append",
        )
    ctx = AgentContext(
        "chat",
        session,
        AgentConfig(step_limit=1, max_retry_count=0),
        _TextClient(model, stream, emit),
        {},
    )
    try:
        ctx.system_prompt.clear()
        ctx.system_prompt.register_section(PrompSection("identity", 0, system))
        await ctx.agent_loop.turn(Message("user", prompt))
        end = session.record_list[-1]
        if end.type != "turn/end" or end.data.reason_type != "success":
            raise RuntimeError("Incomplete turn")
        final = session.derive_messages()[-1]
        if final.role != "assistant" or not isinstance(final.content, str):
            raise RuntimeError("Missing final response")
        return final.content
    finally:
        await ctx.close()
