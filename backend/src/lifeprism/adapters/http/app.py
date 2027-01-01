from __future__ import annotations

import hmac
from collections.abc import AsyncGenerator, Awaitable, Callable, Sequence
from contextlib import asynccontextmanager

from fastapi import FastAPI, HTTPException, Request, Response
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse
from starlette.types import ASGIApp, Receive, Scope, Send

from lifeprism.adapters.agent import AgentRuntime
from lifeprism.adapters.http.errors import register_domain_error_handlers
from lifeprism.adapters.http.routes_activity import router as activity_router
from lifeprism.adapters.http.routes_chat import router as chat_router
from lifeprism.adapters.http.routes_commitments import router as commitments_router
from lifeprism.adapters.http.routes_diary import router as diary_router
from lifeprism.adapters.http.routes_habits import router as habits_router
from lifeprism.adapters.http.routes_media import router as media_router
from lifeprism.adapters.http.routes_mood import router as mood_router
from lifeprism.adapters.http.routes_records import router as records_router
from lifeprism.adapters.http.routes_s3 import router as s3_router
from lifeprism.adapters.http.routes_settings import router as settings_router
from lifeprism.adapters.http.routes_sync_admin import router as sync_admin_router
from lifeprism.adapters.http.routes_time_blocks import router as time_blocks_router
from lifeprism.adapters.http.routes_values import router as values_router
from lifeprism.adapters.http.schemas import HealthResponse, SyncHostRuntimeInfo
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.transfer.application.mailbox import TransferError
from lifeprism.infra.preferences import CaptureSettings, CaptureState
from lifeprism.personal_transfer import LocalTransferSync, TransferCommand
from lifeprism.s3_service import S3Service

DEFAULT_LOCAL_ALLOWED_HOSTS: tuple[str, ...] = ("127.0.0.1", "localhost", "::1")
DEFAULT_LOCAL_CORS_ORIGINS: tuple[str, ...] = ()


def _parse_host_without_port(raw_host: str) -> str | None:
    cleaned = raw_host.strip().lower()
    if not cleaned or any(ch in cleaned for ch in ("/", "\\", "@", " ")):
        return None
    if cleaned.startswith("["):
        end_bracket = cleaned.find("]")
        if end_bracket == -1:
            return None
        host = cleaned[1:end_bracket]
        rest = cleaned[end_bracket + 1 :]
        if rest and (not rest.startswith(":") or not (rest[1:].isascii() and rest[1:].isdigit())):
            return None
        return host
    if cleaned.count(":") > 1:
        return None
    if ":" in cleaned:
        host, port = cleaned.rsplit(":", 1)
        if not (port.isascii() and port.isdigit()):
            return None
        return host
    return cleaned


def _normalize_allowed_host(raw: str) -> str:
    cleaned = raw.strip().lower()
    if cleaned.startswith("[") and cleaned.endswith("]"):
        return cleaned[1:-1]
    return cleaned


def _extract_scope_header(scope: Scope, target_name: bytes) -> str | None:
    raw_headers: list[tuple[bytes, bytes]] = scope.get("headers", [])
    for key, val in raw_headers:
        if key.lower() == target_name:
            try:
                return val.decode("latin-1")
            except UnicodeDecodeError:
                return None
    return None


class _LocalSecurityMiddleware:
    """Pure ASGI Host allowlist (anti-DNS-rebinding) and constant-time local token guard.

    Avoids Starlette BaseHTTPMiddleware overhead on large StreamingResponse video playback.
    """

    def __init__(
        self,
        app: ASGIApp,
        *,
        allowed_hosts: frozenset[str],
        token_bytes: bytes | None,
    ) -> None:
        self._app = app
        self._allowed_hosts = allowed_hosts
        self._token_bytes = token_bytes

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        scope_type = scope["type"]
        if scope_type not in {"http", "websocket"}:
            await self._app(scope, receive, send)
            return

        raw_host = _extract_scope_header(scope, b"host")
        parsed_host = _parse_host_without_port(raw_host) if raw_host is not None else None
        if parsed_host is None or parsed_host not in self._allowed_hosts:
            if scope_type == "websocket":
                await send({"type": "websocket.close", "code": 4403})
                return
            resp = JSONResponse(
                status_code=403,
                content={
                    "code": "INVALID_HOST",
                    "detail": "Untrusted Host header rejected by local API guard",
                },
            )
            await resp(scope, receive, send)
            return

        method: str = str(scope.get("method", "GET")).upper()
        if self._token_bytes is not None and (scope_type == "websocket" or method != "OPTIONS"):
            provided = _extract_scope_header(scope, b"x-lifeprism-token")
            if provided is not None:
                provided = provided.strip()
            else:
                auth = _extract_scope_header(scope, b"authorization")
                if auth is not None and auth.lower().startswith("bearer "):
                    provided = auth[7:].strip()

            if provided is None or not hmac.compare_digest(
                provided.encode("utf-8"),
                self._token_bytes,
            ):
                if scope_type == "websocket":
                    await send({"type": "websocket.close", "code": 4401})
                    return
                resp = JSONResponse(
                    status_code=401,
                    content={
                        "code": "UNAUTHORIZED_LOCAL_API",
                        "detail": "Missing or invalid local API token",
                    },
                    headers={"WWW-Authenticate": "Bearer"},
                )
                await resp(scope, receive, send)
                return

        await self._app(scope, receive, send)


def create_http_app(
    container: AppContainer,
    *,
    local_api_token: str | None = None,
    allow_insecure_no_auth: bool = False,
    allowed_origins: Sequence[str] = DEFAULT_LOCAL_CORS_ORIGINS,
    allowed_hosts: Sequence[str] = DEFAULT_LOCAL_ALLOWED_HOSTS,
    sync_host_info: SyncHostRuntimeInfo | None = None,
    sync_network_refresher: Callable[[], Awaitable[SyncHostRuntimeInfo]] | None = None,
    capture_reader: Callable[[], CaptureState] | None = None,
    capture_writer: Callable[[CaptureSettings], Awaitable[CaptureState]] | None = None,
) -> FastAPI:
    """Create the Electron-facing local REST API FastAPI application (Fail-Closed by default).

    - Requires `local_api_token` unless `allow_insecure_no_auth=True` is explicitly passed.
    - Enforces `Host` header allowlist against DNS Rebinding on both HTTP and WebSocket scopes.
    - Pure ASGI middleware avoids buffering overhead on large Range video streams.
    - Electron renders media tags by injecting `X-LifePrism-Token` in its main process.
    """
    if local_api_token is None:
        if not allow_insecure_no_auth:
            raise ValueError(
                "local_api_token is required (pass allow_insecure_no_auth=True only in tests)"
            )
        token_bytes: bytes | None = None
    else:
        if not local_api_token or local_api_token != local_api_token.strip():
            raise ValueError("local_api_token must be a non-empty trimmed string")
        token_bytes = local_api_token.encode("utf-8")

    normalized_hosts = frozenset(_normalize_allowed_host(h) for h in allowed_hosts if h.strip())
    if not normalized_hosts:
        raise ValueError("allowed_hosts must contain at least one host")

    agent = AgentRuntime(
        container.chat,
        container.models,
        container.chat_settings,
        container.settings.paths.agent_dir,
        monitor=container.chat_monitor,
        app=container,
    )

    s3 = S3Service(container)

    @asynccontextmanager
    async def lifespan(_: FastAPI) -> AsyncGenerator[None]:
        container.auto_sync.start(s3.poll)
        try:
            yield
        finally:
            container.auto_sync.stop()
            container.personal_transfers.stop()
            await agent.close()

    app = FastAPI(title="LifePrism Local API", version="2.0.0", lifespan=lifespan)
    app.state.s3 = s3
    app.state.agent = agent
    app.state.container = container
    app.state.capture_reader = capture_reader
    app.state.capture_writer = capture_writer
    app.state.sync_host_info = sync_host_info
    app.state.sync_network_refresher = sync_network_refresher
    register_domain_error_handlers(app)

    app.add_middleware(
        _LocalSecurityMiddleware,
        allowed_hosts=normalized_hosts,
        token_bytes=token_bytes,
    )
    app.add_middleware(
        CORSMiddleware,
        allow_origins=list(allowed_origins),
        allow_credentials=False,
        allow_methods=["GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"],
        allow_headers=["Authorization", "Content-Type", "Range", "X-LifePrism-Token"],
        expose_headers=["Accept-Ranges", "Content-Length", "Content-Range", "ETag"],
    )

    @app.get("/api/v1/health", response_model=HealthResponse, tags=["system"])
    def health(request: Request) -> HealthResponse:
        app_container: AppContainer = request.app.state.container
        mirror_health = app_container.mirror_health_snapshot
        return HealthResponse(
            status="ok",
            instance_id=str(app_container.instance_id),
            current_sync_seq=app_container.sync_engine.hello().current_sync_seq,
            sync_revisions=app_container.sync_revisions.snapshot(),
            registered_tables=sorted(app_container.sync_store.registered_tables),
            mirror_enabled=app_container.diary_mirror is not None,
            mirror_pending_count=mirror_health.pending_count,
            mirror_review_count=mirror_health.review_count,
            mirror_errors={str(d): msg for d, msg in mirror_health.errors.items()},
        )

    @app.post("/api/v1/personal-transfer")
    def personal_transfer(
        body: TransferCommand | LocalTransferSync, response: Response
    ) -> dict[str, object]:
        response.headers["Cache-Control"] = "no-store"
        service = container.personal_transfers
        if body.op == "enable":
            service.enable(container, s3)
            return {}
        if body.op == "disable":
            service.stop()
            return {}
        try:
            if isinstance(body, LocalTransferSync):
                return service.sync_now(container, s3, body.thread)
            return service.execute(container, body)
        except TransferError as exc:
            raise HTTPException(409, detail=str(exc)) from None

    app.include_router(diary_router)
    app.include_router(media_router)
    app.include_router(mood_router)
    app.include_router(values_router)
    app.include_router(commitments_router)
    app.include_router(records_router)
    app.include_router(sync_admin_router)
    app.include_router(s3_router)
    app.include_router(activity_router)
    app.include_router(habits_router)
    app.include_router(time_blocks_router)
    app.include_router(settings_router)
    app.include_router(chat_router)
    return app
