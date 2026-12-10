from __future__ import annotations

from fastapi import FastAPI, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from starlette.exceptions import HTTPException as StarletteHTTPException

from lifeprism.shared import (
    ConflictError,
    DataIntegrityError,
    DomainError,
    InvalidTransitionError,
    NotFoundError,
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


def register_domain_error_handlers(app: FastAPI) -> None:
    """Install uniform `{code, detail}` JSON error responses across all HTTP error classes."""

    @app.exception_handler(DomainError)
    async def _handle_domain_error(_request: Request, exc: DomainError) -> JSONResponse:
        return JSONResponse(
            status_code=domain_error_status(exc),
            content={"code": exc.code, "detail": str(exc)},
        )

    @app.exception_handler(RequestValidationError)
    async def _handle_request_validation(
        _request: Request,
        exc: RequestValidationError,
    ) -> JSONResponse:
        return JSONResponse(
            status_code=422,
            content={
                "code": "REQUEST_VALIDATION_ERROR",
                "detail": exc.errors(),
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
