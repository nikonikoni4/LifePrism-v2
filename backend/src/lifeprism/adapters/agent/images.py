"""Only materialize selected chat photos inside a model request, never in agent events."""

from __future__ import annotations

from base64 import b64decode, b64encode
from dataclasses import dataclass, field
from typing import Any

from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.chat.application import ChatHistory, Turn
from lifeprism.infra.llm import provider_api_base
from lifeprism.infra.preferences import ProviderConfig
from lifeprism.shared import ConflictError, ValidationError, sha256_text

MAX_IMAGES = 4
MAX_IMAGE_BYTES = 3 * 1024 * 1024
RECENT_TURNS = 12


def scope(provider: ProviderConfig, model: str) -> str:
    protocol = "anthropic" if provider.adapter == "anthropic" else "openai"
    return sha256_text("\n".join((protocol, provider_api_base(provider).rstrip("/"), model)))


def decode(value: str) -> bytes:
    try:
        data = b64decode(value, validate=True)
    except ValueError:
        raise ValidationError("图片编码无效。请重新选择。") from None
    if (
        not data.startswith(b"\xff\xd8\xff")
        or not data.endswith(b"\xff\xd9")
        or len(data) > MAX_IMAGE_BYTES
    ):
        raise ValidationError("请使用不超过 3 MiB 的 JPEG 图片。")
    return data


def load(app: AppContainer, session: str, item_id: str) -> bytes | None:
    media = app.media_service
    item = media.get_attachment(item_id)
    if (
        not item
        or (item.owner_type, item.owner_id, item.mime_type, item.media_kind)
        != ("chat", session, "image/jpeg", "image")
        or item.size_bytes > MAX_IMAGE_BYTES
        or media.stat_blob(item.sha256) != item.size_bytes
    ):
        return None
    return media.read_blob(item.sha256)


def begin_with_images(
    app: AppContainer,
    session: str,
    run: str,
    question: str,
    reference: str | None,
    retry: str | None,
    route: str,
    images: list[str],
) -> tuple[Turn, bool]:
    if (retry and images) or len(images) > MAX_IMAGES:
        raise ValidationError("重试沿用原图。每条消息最多 4 张图片。")
    data = [decode(image) for image in images]
    with app.db.transaction():
        previous = app.chat.get(session, run)
        if previous is not None:
            if not retry and [load(app, session, item) for item in previous.image_ids] != data:
                raise ConflictError("消息的图片已变化。请重新发送。")
            ids = tuple(previous.image_ids) if not retry else ()
        else:
            if retry:
                original = app.chat.get(session, retry)
                if original and original.image_ids:
                    if original.image_scope != route:
                        raise ConflictError("模型已更换。请重新选择要发送的图片。")
                    if any(load(app, session, item) is None for item in original.image_ids):
                        raise ConflictError("图片尚未同步完成。请稍后重试。")
            ids = tuple(
                app.media_service.attach_bytes(
                    owner_type="chat",
                    owner_id=session,
                    data=image,
                    sort_order=i,
                    media_kind="image",
                    mime_type="image/jpeg",
                    ext="jpg",
                ).id
                for i, image in enumerate(data)
            )
        return app.chat.begin(
            session,
            run,
            question,
            reference,
            retry,
            image_ids=ids,
            image_scope=route if ids else "",
        )


@dataclass(frozen=True)
class InlineTurn:
    text: str
    images: list[str] = field(repr=False)
    omitted: bool = False


def recent(
    app: AppContainer, history: ChatHistory, session: str, turn: Turn, route: str
) -> list[InlineTurn]:
    prior = history.history(session, before=turn.seq, limit=RECENT_TURNS)
    result: list[InlineTurn] = []
    remaining = MAX_IMAGES
    for original in [turn, *(t for t in reversed(prior) if t.state == "completed")]:
        photos: list[str] = []
        if original.image_scope == route and len(original.image_ids) <= remaining:
            for item in original.image_ids:
                data = load(app, session, item)
                if data is None:
                    if original is turn:
                        raise ValidationError("当前图片不可用。请重新选择。")
                    photos = []
                    break
                photos.append(b64encode(data).decode("ascii"))
        remaining -= len(photos)
        result.append(
            InlineTurn(original.prompt(), photos, bool(original.image_ids and not photos))
        )
    return result


def apply_images(messages: list[dict[str, Any]], turns: list[InlineTurn]) -> None:
    """Walk visible user turns newest first. Never guess a match after history compaction."""
    inputs = (m for m in reversed(messages) if m.get("role") == "user")
    for i, (message, turn) in enumerate(zip(inputs, turns, strict=False)):
        text = message.get("content")
        if not isinstance(text, str):
            if i == 0 and turn.images:
                raise ValidationError("无法为消息附加图片。")
            break
        if i and text != turn.text:
            break
        if turn.images:
            message["content"] = [
                *(
                    {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64," + b}}
                    for b in turn.images
                ),
                {"type": "text", "text": text},
            ]
        elif turn.omitted:
            message["content"] = text + "\n[本轮未附带这条历史消息的图片。]"
