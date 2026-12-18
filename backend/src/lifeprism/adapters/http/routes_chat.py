"""Only the default conversation is accessible from the desktop API."""

from __future__ import annotations

import json
from collections.abc import AsyncIterator
from dataclasses import asdict
from typing import Annotated

from fastapi import APIRouter, Depends, Query, Request
from fastapi.responses import StreamingResponse
from pydantic import Field, StringConstraints

from lifeprism.adapters.agent import AgentRuntime
from lifeprism.adapters.http.routes_sync_admin import ContainerDep
from lifeprism.contexts.chat.application import DEFAULT_SESSION, Turn
from lifeprism.infra.preferences import LocalModel
from lifeprism.shared import ConflictError

router = APIRouter(prefix="/api/v1/chat", tags=["chat"])


def _runtime(request: Request) -> AgentRuntime:
    runtime: AgentRuntime = request.app.state.agent
    return runtime


RuntimeDep = Annotated[AgentRuntime, Depends(_runtime)]
RunId = Annotated[str, StringConstraints(pattern=r"^[a-zA-Z0-9_-]{1,64}$")]


class ChatTarget(LocalModel):
    name: str
    address: str
    model: str


class ChatPage(LocalModel):
    instance_id: str
    revision: int
    target: ChatTarget | None
    turns: list[Turn]
    has_more: bool


class StopRequest(LocalModel):
    instance_id: str
    run_id: RunId


class SendRequest(StopRequest):
    revision: int = Field(ge=0)
    question: Annotated[
        str, StringConstraints(strip_whitespace=True, min_length=1, max_length=49152)
    ]
    reference: str | None = Field(default=None, max_length=2048)
    retry_of: RunId | None = None


@router.get("/history")
def history(
    container: ContainerDep, before: int | None = Query(None, ge=1, le=9007199254740991)
) -> ChatPage:
    snapshot = container.models.snapshot()
    ref = snapshot.config.default_model
    target = None
    if ref:
        p = next(p for p in snapshot.config.providers if p.id == ref.provider_id)
        target = ChatTarget(name=p.name, address=p.base_url, model=ref.model)
    turns = container.chat.history(DEFAULT_SESSION, before=before, limit=31)
    return ChatPage(
        instance_id=container.instance_id,
        revision=snapshot.revision,
        target=target,
        turns=turns[-30:],
        has_more=len(turns) > 30,
    )


@router.post("/stop")
async def stop(body: StopRequest, container: ContainerDep, agent: RuntimeDep) -> Turn:
    if body.instance_id != container.instance_id:
        raise ConflictError("数据实例已切换")
    return await agent.stop(DEFAULT_SESSION, body.run_id)


@router.post(
    "/send",
    response_class=StreamingResponse,
    responses={200: {"content": {"text/event-stream": {}}}},
)
async def send(body: SendRequest, container: ContainerDep, agent: RuntimeDep) -> StreamingResponse:
    if body.instance_id != container.instance_id:
        raise ConflictError("数据实例已切换")
    turn, execution = await agent.start(
        DEFAULT_SESSION, body.run_id, body.question, body.reference, body.retry_of, body.revision
    )

    async def events() -> AsyncIterator[str]:
        if execution:
            yield "data: " + json.dumps({"started": asdict(turn)}) + "\n\n"
            while text := await execution.chunks.get():
                yield "data: " + json.dumps({"delta": text}, ensure_ascii=False) + "\n\n"
        final = container.chat.get(DEFAULT_SESSION, body.run_id)
        if final:
            yield "data: " + json.dumps({"result": asdict(final)}) + "\n\n"

    return StreamingResponse(
        events(), media_type="text/event-stream", headers={"Cache-Control": "no-store"}
    )
