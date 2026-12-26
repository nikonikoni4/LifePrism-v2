from __future__ import annotations

import re
from collections.abc import Iterator
from typing import Annotated, Literal

from fastapi import APIRouter, Depends, Header, Query, Request, Response
from fastapi.concurrency import run_in_threadpool
from fastapi.responses import StreamingResponse

from lifeprism.adapters.http.schemas import (
    MediaAttachmentResponse,
    MediaDeleteResponse,
    UpdateSortOrderRequest,
    UpdateTranscriptRequest,
)
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.media.application import MediaService
from lifeprism.contexts.media.domain import BlobReadStream, MediaAttachment, MediaKind
from lifeprism.shared import NotFoundError, Sha256Hex, ValidationError

_STREAM_CHUNK_BYTES = 256 * 1024
_RANGE_DIGITS_RE = re.compile(r"^[0-9]{1,20}$")
_SAFE_INLINE_MIMES = frozenset(
    {
        "image/jpeg",
        "image/png",
        "image/webp",
        "image/gif",
        "image/avif",
        "video/mp4",
        "video/webm",
        "audio/mp4",
        "audio/mpeg",
        "audio/wav",
        "audio/ogg",
        "audio/aac",
        "application/pdf",
    }
)


def _get_container(request: Request) -> AppContainer:
    container: AppContainer = request.app.state.container
    return container


ContainerDep = Annotated[AppContainer, Depends(_get_container)]

router = APIRouter(prefix="/api/v1/media", tags=["media"])


def parse_single_byte_range(
    header_value: str,
    total_size: int,
) -> tuple[int, int] | Literal["ignore", "unsatisfiable"]:
    """Parse a single RFC 9110 `Range: bytes=...` spec using strict ASCII digits only."""
    stripped = header_value.strip()
    if len(stripped) < 6 or stripped[:6].lower() != "bytes=":
        return "ignore"
    spec = stripped[6:].strip()
    if not spec or "," in spec or spec.count("-") != 1:
        return "ignore"

    raw_start, raw_end = (part.strip() for part in spec.split("-", 1))
    if not raw_start and not raw_end:
        return "ignore"
    if (raw_start and _RANGE_DIGITS_RE.match(raw_start) is None) or (
        raw_end and _RANGE_DIGITS_RE.match(raw_end) is None
    ):
        return "ignore"
    if total_size == 0:
        return "unsatisfiable"

    if not raw_start:
        suffix = int(raw_end)
        if suffix <= 0:
            return "unsatisfiable"
        start = max(0, total_size - suffix)
        return start, total_size - 1

    start = int(raw_start)
    if start >= total_size:
        return "unsatisfiable"
    if not raw_end:
        return start, total_size - 1

    end = int(raw_end)
    if end < start:
        return "unsatisfiable"
    return start, min(end, total_size - 1)


def _iter_stream_and_close(
    stream: BlobReadStream,
    start: int,
    end_inclusive: int,
) -> Iterator[bytes]:
    try:
        yield from stream.iter_range(start, end_inclusive, chunk_size=_STREAM_CHUNK_BYTES)
    finally:
        stream.close()


def _stream_blob_response(
    media_service: MediaService,
    sha256: Sha256Hex,
    *,
    media_type: str,
    range_header: str | None,
    head_only: bool,
    immutable_cache: bool,
) -> Response:
    stream = media_service.open_blob_stream(sha256)
    if stream is None:
        raise NotFoundError(f"Media blob not found locally: {sha256}")

    hand_off = False
    try:
        total_size = stream.size
        normalized_mime = media_type.strip().lower()
        is_safe_inline = normalized_mime in _SAFE_INLINE_MIMES
        served_mime = normalized_mime if is_safe_inline else "application/octet-stream"

        base_headers: dict[str, str] = {
            "Accept-Ranges": "bytes",
            "Cache-Control": (
                "private, max-age=31536000, immutable" if immutable_cache else "private, no-cache"
            ),
            "Content-Security-Policy": "default-src 'none'; sandbox",
            "X-Content-Type-Options": "nosniff",
        }
        if not immutable_cache:
            base_headers["ETag"] = f'"{sha256}"'
        if not is_safe_inline:
            base_headers["Content-Disposition"] = "attachment"

        if range_header is not None:
            parsed = parse_single_byte_range(range_header, total_size)
            if parsed == "unsatisfiable":
                return Response(
                    status_code=416,
                    headers={
                        **base_headers,
                        "Content-Range": f"bytes */{total_size}",
                    },
                )
            if parsed != "ignore":
                start, end = parsed
                content_length = end - start + 1
                range_headers = {
                    **base_headers,
                    "Content-Range": f"bytes {start}-{end}/{total_size}",
                    "Content-Length": str(content_length),
                }
                if head_only:
                    return Response(
                        status_code=206,
                        media_type=served_mime,
                        headers=range_headers,
                    )
                hand_off = True
                return StreamingResponse(
                    _iter_stream_and_close(stream, start, end),
                    status_code=206,
                    media_type=served_mime,
                    headers=range_headers,
                )

        full_headers = {**base_headers, "Content-Length": str(total_size)}
        if head_only or total_size == 0:
            return Response(
                content=b"",
                status_code=200,
                media_type=served_mime,
                headers=full_headers,
            )

        hand_off = True
        return StreamingResponse(
            _iter_stream_and_close(stream, 0, total_size - 1),
            status_code=200,
            media_type=served_mime,
            headers=full_headers,
        )
    finally:
        if not hand_off:
            stream.close()


@router.post("", response_model=MediaAttachmentResponse, status_code=201)
async def upload_media(
    request: Request,
    container: ContainerDep,
    owner_type: Annotated[str, Query()],
    owner_id: Annotated[str, Query()],
    media_kind: Annotated[MediaKind, Query()],
    ext: Annotated[str, Query()],
    mime_type: Annotated[str, Query()],
    sort_order: Annotated[int, Query()] = 0,
    transcript_text: Annotated[str | None, Query()] = None,
    attachment_id: Annotated[str | None, Query()] = None,
    staged: Annotated[
        bool, Query(description="Keep custom-record media local until the record is saved.")
    ] = False,
    content_type: Annotated[str | None, Header(alias="content-type")] = None,
    content_length: Annotated[str | None, Header(alias="content-length")] = None,
) -> MediaAttachmentResponse:
    """Stream raw binary media (`application/octet-stream`) directly to LocalBlobStore.

    Avoids multipart `%TEMP%` spooling, prevents browser Simple-Request CORS CSRF, validates
    metadata + `Content-Length` BEFORE touching disk, and enforces `max_blob_bytes` live.
    """
    ct_base = (content_type or "").split(";", 1)[0].strip().lower()
    if ct_base != "application/octet-stream":
        raise ValidationError(
            "Media upload requires Content-Type: application/octet-stream",
            code="UNSUPPORTED_MEDIA_TYPE",
        )

    if content_length is not None:
        raw_cl = content_length.strip()
        if _RANGE_DIGITS_RE.match(raw_cl) is None:
            raise ValidationError("Invalid Content-Length header", code="INVALID_CONTENT_LENGTH")
        if int(raw_cl) > container.media_service.max_blob_bytes:
            raise ValidationError(
                f"Upload size {raw_cl} exceeds limit {container.media_service.max_blob_bytes} bytes",
                code="BLOB_TOO_LARGE",
            )

    session = await run_in_threadpool(
        container.media_service.begin_stream_upload,
        owner_type=owner_type,
        owner_id=owner_id,
        media_kind=media_kind,
        ext=ext,
        mime_type=mime_type,
        sort_order=sort_order,
        transcript_text=transcript_text,
        attachment_id=attachment_id,
        staged=staged,
    )
    try:
        async for chunk in request.stream():
            if chunk:
                await run_in_threadpool(session.write, chunk)
        created = await run_in_threadpool(session.commit)
    except BaseException:
        await run_in_threadpool(session.abort)
        raise
    return MediaAttachmentResponse.from_entity(created)


@router.get("", response_model=list[MediaAttachmentResponse])
def list_media(
    container: ContainerDep,
    owner_type: Annotated[str, Query()],
    owner_id: Annotated[str | None, Query()] = None,
    owner_ids: Annotated[list[str] | None, Query()] = None,
    include_deleted: Annotated[bool, Query()] = False,
) -> list[MediaAttachmentResponse]:
    if owner_ids is not None:
        # The records list is loaded in bounded date windows. Resolve only the
        # owners in that window instead of scanning every attachment.
        items: list[MediaAttachment] = []
        seen: set[str] = set()
        for current_id in owner_ids[:500]:
            if current_id in seen:
                continue
            seen.add(current_id)
            items.extend(
                container.media_service.list_for_owner(
                    owner_type,
                    current_id,
                    include_deleted=include_deleted,
                )
            )
    elif owner_id is None:
        items = container.media_service.list_for_owner_type(
            owner_type,
            include_deleted=include_deleted,
        )
    else:
        items = container.media_service.list_for_owner(
            owner_type,
            owner_id,
            include_deleted=include_deleted,
        )
    return [MediaAttachmentResponse.from_entity(item) for item in items]


def _handle_blob_by_hash(
    sha256: str,
    *,
    head_only: bool,
    container: AppContainer,
    range_header: str | None,
) -> Response:
    return _stream_blob_response(
        container.media_service,
        Sha256Hex(sha256),
        media_type="application/octet-stream",
        range_header=range_header,
        head_only=head_only,
        immutable_cache=True,
    )


@router.get("/blobs/{sha256}", operation_id="get_blob_by_hash", summary="Stream Blob By Hash")
def stream_blob_by_hash(
    sha256: str,
    container: ContainerDep,
    range_header: Annotated[str | None, Header(alias="range")] = None,
) -> Response:
    return _handle_blob_by_hash(
        sha256, head_only=False, container=container, range_header=range_header
    )


@router.head("/blobs/{sha256}", operation_id="head_blob_by_hash", summary="Stream Blob By Hash")
def head_blob_by_hash(
    sha256: str,
    container: ContainerDep,
    range_header: Annotated[str | None, Header(alias="range")] = None,
) -> Response:
    return _handle_blob_by_hash(
        sha256, head_only=True, container=container, range_header=range_header
    )


@router.get("/{attachment_id}", response_model=MediaAttachmentResponse)
def get_media(attachment_id: str, container: ContainerDep) -> MediaAttachmentResponse:
    item = container.media_service.get_attachment(attachment_id, include_staged=True)
    if item is None:
        raise NotFoundError(f"Media attachment not found: {attachment_id}")
    return MediaAttachmentResponse.from_entity(item)


def _handle_media_content(
    attachment_id: str,
    *,
    head_only: bool,
    container: AppContainer,
    range_header: str | None,
) -> Response:
    item = container.media_service.get_attachment(attachment_id, include_staged=True)
    if item is None:
        raise NotFoundError(f"Media attachment not found: {attachment_id}")
    return _stream_blob_response(
        container.media_service,
        item.sha256,
        media_type=item.mime_type,
        range_header=range_header,
        head_only=head_only,
        immutable_cache=False,
    )


@router.get(
    "/{attachment_id}/content",
    operation_id="get_media_content",
    summary="Stream Media Content",
)
def stream_media_content(
    attachment_id: str,
    container: ContainerDep,
    range_header: Annotated[str | None, Header(alias="range")] = None,
) -> Response:
    return _handle_media_content(
        attachment_id, head_only=False, container=container, range_header=range_header
    )


@router.head(
    "/{attachment_id}/content",
    operation_id="head_media_content",
    summary="Stream Media Content",
)
def head_media_content(
    attachment_id: str,
    container: ContainerDep,
    range_header: Annotated[str | None, Header(alias="range")] = None,
) -> Response:
    return _handle_media_content(
        attachment_id, head_only=True, container=container, range_header=range_header
    )


@router.patch("/{attachment_id}/transcript", response_model=MediaAttachmentResponse)
def update_media_transcript(
    attachment_id: str,
    body: UpdateTranscriptRequest,
    container: ContainerDep,
) -> MediaAttachmentResponse:
    updated = container.media_service.update_transcript(attachment_id, body.transcript_text)
    return MediaAttachmentResponse.from_entity(updated)


@router.patch("/{attachment_id}/sort-order", response_model=MediaAttachmentResponse)
def update_media_sort_order(
    attachment_id: str,
    body: UpdateSortOrderRequest,
    container: ContainerDep,
) -> MediaAttachmentResponse:
    updated = container.media_service.update_sort_order(attachment_id, body.sort_order)
    return MediaAttachmentResponse.from_entity(updated)


@router.delete("/{attachment_id}", response_model=MediaDeleteResponse)
def delete_media(
    attachment_id: str,
    container: ContainerDep,
    staged_only: Annotated[
        bool, Query(description="Never delete a published attachment on draft cancellation.")
    ] = False,
) -> MediaDeleteResponse:
    deleted = container.media_service.delete_attachment(attachment_id, staged_only=staged_only)
    return MediaDeleteResponse(id=attachment_id, deleted=deleted)
