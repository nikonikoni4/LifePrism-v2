from __future__ import annotations

from fastapi import FastAPI, Request
from fastapi.encoders import jsonable_encoder
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from starlette.exceptions import HTTPException as StarletteHTTPException

from lifeprism.adapters.http.routes_records import (
    serialize_custom_record_row,
    serialize_custom_type_row,
)
from lifeprism.adapters.http.routes_time_blocks import to_time_block_dto
from lifeprism.adapters.http.schemas import DiaryResponse
from lifeprism.contexts.diary.domain import DiaryEntry
from lifeprism.contexts.time_blocks.domain import TimeBlock
from lifeprism.shared import (
    ConflictError,
    DataIntegrityError,
    DomainError,
    InstanceId,
    InvalidTransitionError,
    NotFoundError,
    ResourceNotFoundError,
    StaleVersionError,
    SyncRow,
    ValidationError,
)


def domain_error_status(exc: DomainError) -> int:
    """Map pure DomainError hierarchy to stable HTTP status codes."""
    if isinstance(exc, ValidationError):
        if exc.code in {"BLOB_TOO_LARGE", "PAYLOAD_TOO_LARGE"}:
            return 413
        if exc.code == "UNSUPPORTED_MEDIA_TYPE":
            return 415
        return 400
    if isinstance(exc, NotFoundError):
        return 404
    if isinstance(exc, (ConflictError, InvalidTransitionError)):
        return 409
    if isinstance(exc, DataIntegrityError):
        return 500
    return 400


def _serialize_latest_entity(entity: object, *, instance_id: InstanceId) -> dict[str, object]:
    if isinstance(entity, DiaryEntry):
        return DiaryResponse.from_entity(entity, instance_id=instance_id).model_dump()
    if isinstance(entity, TimeBlock):
        return to_time_block_dto(entity, instance_id=instance_id).model_dump()
    if isinstance(entity, SyncRow):
        if entity.table == "custom_record_types":
            return serialize_custom_type_row(entity).model_dump()
        if entity.table == "custom_records":
            return serialize_custom_record_row(entity).model_dump()
    raise TypeError(f"Unsupported OCC latest entity type for HTTP serialization: {type(entity)!r}")


def register_domain_error_handlers(app: FastAPI) -> None:
    """Install uniform `{code, detail}` JSON error responses across all HTTP error classes."""

    @app.exception_handler(DomainError)
    async def _handle_domain_error(_request: Request, exc: DomainError) -> JSONResponse:
        if isinstance(exc, StaleVersionError):
            actual = exc.actual
            expected = exc.expected
            latest_payload = (
                _serialize_latest_entity(actual.latest, instance_id=actual.instance_id)
                if actual.latest is not None
                else None
            )
            return JSONResponse(
                status_code=409,
                content={
                    "code": exc.code,
                    "detail": str(exc),
                    "conflict": {
                        "resource_type": actual.resource_type,
                        "resource_id": actual.resource_id,
                        "instance_id": str(actual.instance_id),
                        "expected_state": expected.state,
                        "expected_sync_seq": expected.sync_seq,
                        "expected_instance_id": str(expected.instance_id),
                        "current_state": actual.state,
                        "current_sync_seq": actual.sync_seq,
                        "deleted_at": (
                            str(actual.deleted_at) if actual.deleted_at is not None else None
                        ),
                        "latest": latest_payload,
                    },
                },
            )
        if isinstance(exc, ResourceNotFoundError):
            snap = exc.snapshot
            return JSONResponse(
                status_code=404,
                content={
                    "code": exc.code,
                    "detail": str(exc),
                    "resource_type": snap.resource_type,
                    "resource_id": snap.resource_id,
                    "instance_id": str(snap.instance_id),
                    "resource_state": snap.state,
                    "sync_seq": snap.sync_seq,
                    "deleted_at": str(snap.deleted_at) if snap.deleted_at is not None else None,
                },
            )
        return JSONResponse(
            status_code=domain_error_status(exc),
            content={"code": exc.code, "detail": str(exc)},
        )

    @app.exception_handler(RequestValidationError)
    async def _handle_request_validation(
        _request: Request,
        exc: RequestValidationError,
    ) -> JSONResponse:
        if _request.url.path == "/api/v1/personal-transfer":
            return JSONResponse(
                status_code=422,
                content={"code": "REQUEST_VALIDATION_ERROR", "detail": "传输参数无效。"},
            )
        if _request.url.path == "/api/v1/chat/send":
            return JSONResponse(
                status_code=422,
                content={
                    "code": "REQUEST_VALIDATION_ERROR",
                    "detail": "请检查消息与图片的数量和大小。",
                },
            )
        return JSONResponse(
            status_code=422,
            content={
                "code": "REQUEST_VALIDATION_ERROR",
                "detail": (
                    "设置格式无效。请检查接口地址、参数范围、重复名称和模型分配"
                    if _request.url.path.startswith(
                        ("/api/v1/settings/", "/api/v1/sync/provider-transfers", "/api/v1/sync/s3/")
                    )
                    else jsonable_encoder(exc.errors())
                ),
            },
        )

    @app.exception_handler(StarletteHTTPException)
    async def _handle_http_exception(
        _request: Request,
        exc: StarletteHTTPException,
    ) -> JSONResponse:
        return JSONResponse(
            status_code=exc.status_code,
            content={
                "code": f"HTTP_{exc.status_code}",
                "detail": str(exc.detail),
            },
            headers=dict(exc.headers) if exc.headers else None,
        )
