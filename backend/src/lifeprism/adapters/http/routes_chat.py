"""Desktop chat and paired portable conversations."""

from __future__ import annotations

import json
from collections.abc import AsyncIterator
from dataclasses import asdict
from typing import Annotated

from fastapi import APIRouter, Depends, Query, Request
from fastapi.responses import StreamingResponse
from pydantic import Field, StringConstraints

from lifeprism.adapters.agent import AgentRuntime
from lifeprism.adapters.agent.records.schema import Access
from lifeprism.adapters.agent.records.writes import decide
from lifeprism.adapters.http.routes_sync_admin import ContainerDep
from lifeprism.contexts.chat.application import (
    DEFAULT_SESSION,
    MAX_AGENTS_MD_CHARS,
    MAX_BOT_NAME_CHARS,
    Turn,
)
from lifeprism.infra.preferences import LocalModel
from lifeprism.shared import ConflictError

router = APIRouter(prefix="/api/v1/chat", tags=["chat"])


def _runtime(request: Request) -> AgentRuntime:
    runtime: AgentRuntime = request.app.state.agent
    return runtime


RuntimeDep = Annotated[AgentRuntime, Depends(_runtime)]
RunId = Annotated[str, StringConstraints(pattern=r"^[a-zA-Z0-9_-]{1,64}$")]


SessionId = Annotated[
    str,
    StringConstraints(
        pattern=r"^(default|[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12})$"
    ),
]


def _check_session(container: ContainerDep, sid: str) -> None:
    if sid != DEFAULT_SESSION and sid not in container.chat.synced_sessions():
        raise ConflictError("会话已删除或未同步完成。请刷新。")


class ChatTarget(LocalModel):
    name: str
    address: str
    model: str


class ChatPage(LocalModel):
    instance_id: str
    session_generation: int = 0
    sessions: dict[str, str] = Field(default_factory=dict)
    revision: int
    bot_name: str
    target: ChatTarget | None
    turns: list[Turn]
    has_more: bool


class ChatSettingsResponse(LocalModel):
    instance_id: str
    bot_name: str
    agents_md: str
    agent_dir: str
    access: Access = Access()


class ChatSettingsUpdateRequest(LocalModel):
    access: Access | None = None
    instance_id: str
    bot_name: Annotated[
        str,
        StringConstraints(
            strip_whitespace=True,
            min_length=1,
            max_length=MAX_BOT_NAME_CHARS,
            pattern=r"^[^\x00-\x1f\x7f]+$",
        ),
    ]
    agents_md: str = Field(max_length=MAX_AGENTS_MD_CHARS)


class StopRequest(LocalModel):
    session_id: SessionId = DEFAULT_SESSION
    instance_id: str
    run_id: RunId


class ActionDecision(StopRequest):
    action_id: str = Field(min_length=1, max_length=64)
    approve: bool


@router.post("/decision")
def decide_action(body: ActionDecision, container: ContainerDep) -> Turn:
    if body.instance_id != container.instance_id:
        raise ConflictError("数据实例已切换")
    _check_session(container, body.session_id)
    turn = container.chat.get(body.session_id, body.run_id)
    if turn is None or turn.state == "running":
        raise ConflictError("请等待本轮结束后再操作")
    return decide(container, turn, body.action_id, body.approve)


class SendRequest(StopRequest):
    revision: int = Field(ge=0)
    question: Annotated[
        str, StringConstraints(strip_whitespace=True, min_length=1, max_length=49152)
    ]
    reference: str | None = Field(default=None, max_length=2048)
    retry_of: RunId | None = None
    images: list[Annotated[str, Field(min_length=1, max_length=4194304)]] = Field(
        default_factory=list,
        max_length=4,
        repr=False,
    )


@router.get("/history")
def history(
    container: ContainerDep,
    session_id: SessionId = DEFAULT_SESSION,
    before: int | None = Query(None, ge=1, le=9007199254740991),
) -> ChatPage:
    _check_session(container, session_id)
    snapshot = container.models.snapshot()
    ref = snapshot.config.default_model
    target = None
    if ref:
        p = next(p for p in snapshot.config.providers if p.id == ref.provider_id)
        target = ChatTarget(name=p.name, address=p.base_url, model=ref.model)
    generation, turns = container.chat.history_page(session_id, before=before, limit=31)
    return ChatPage(
        instance_id=container.instance_id,
        session_generation=generation,
        sessions=container.chat.synced_sessions(),
        revision=snapshot.revision,
        bot_name=container.chat_settings.bot_name(),
        target=target,
        turns=[container.record_actions.enrich(t) for t in turns[-30:]],
        has_more=len(turns) > 30,
    )


@router.get("/settings")
def get_chat_settings(container: ContainerDep) -> ChatSettingsResponse:
    current = container.chat_settings.get()
    return ChatSettingsResponse(
        instance_id=container.instance_id,
        bot_name=current.bot_name,
        agents_md=current.agents_md,
        agent_dir=current.agent_dir,
        access=Access.load(container),
    )


@router.put("/settings")
def update_chat_settings(
    body: ChatSettingsUpdateRequest,
    container: ContainerDep,
) -> ChatSettingsResponse:
    if body.instance_id != container.instance_id:
        raise ConflictError("数据实例已切换")
    updated = container.chat_settings.save(bot_name=body.bot_name, agents_md=body.agents_md)
    if body.access is not None:
        with container.db.transaction():
            access = Access.load(container).model_copy(
                update=body.access.model_dump(exclude_unset=True)
            )
            container.preferences.write("chat.record_access", access.model_dump_json())
    return ChatSettingsResponse(
        instance_id=container.instance_id,
        bot_name=updated.bot_name,
        agents_md=updated.agents_md,
        agent_dir=updated.agent_dir,
        access=Access.load(container),
    )


@router.post("/stop")
async def stop(body: StopRequest, container: ContainerDep, agent: RuntimeDep) -> Turn:
    if body.instance_id != container.instance_id:
        raise ConflictError("数据实例已切换")
    _check_session(container, body.session_id)
    return container.record_actions.enrich(await agent.stop(body.session_id, body.run_id))


@router.post(
    "/send",
    response_class=StreamingResponse,
    responses={200: {"content": {"text/event-stream": {}}}},
)
async def send(body: SendRequest, container: ContainerDep, agent: RuntimeDep) -> StreamingResponse:
    if body.instance_id != container.instance_id:
        raise ConflictError("数据实例已切换")
    _check_session(container, body.session_id)
    turn, execution = await agent.start(
        body.session_id,
        body.run_id,
        body.question,
        body.reference,
        body.retry_of,
        body.revision,
        body.images,
    )

    async def events() -> AsyncIterator[str]:
        if execution:
            yield "data: " + json.dumps({"started": asdict(turn)}) + "\n\n"
            while text := await execution.chunks.get():
                yield (
                    "data: "
                    + json.dumps(
                        {"delta": text} if isinstance(text, str) else text, ensure_ascii=False
                    )
                    + "\n\n"
                )
        final = container.chat.get(body.session_id, body.run_id)
        if final:
            yield (
                "data: "
                + json.dumps({"result": asdict(container.record_actions.enrich(final))})
                + "\n\n"
            )

    return StreamingResponse(
        events(), media_type="text/event-stream", headers={"Cache-Control": "no-store"}
    )
