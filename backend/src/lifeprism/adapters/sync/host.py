from __future__ import annotations

import logging
import re
import threading
from collections import deque
from collections.abc import Generator
from contextlib import contextmanager
from datetime import datetime, timedelta
from typing import Annotated

from fastapi import Depends, FastAPI, Header, Query, Request, Response
from fastapi.concurrency import run_in_threadpool
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from starlette.exceptions import HTTPException as StarletteHTTPException
from starlette.types import ASGIApp, Message, Receive, Scope, Send

from lifeprism.adapters.sync.wire import (
    BlobChunkAckResponse,
    BlobFinalizeResponse,
    BlobUploadOffsetResponse,
    DeviceProfileExchangeRequest,
    DeviceProfileExchangeResponse,
    LanSessionAcquireRequest,
    LanSessionLeaseResponse,
    LanSessionRefRequest,
    LanSessionReleaseResponse,
    MissingBlobsRequest,
    MissingBlobsResponse,
    PairClaimRequest,
    PairClaimResponse,
    PushAckWire,
    SyncChangesBatchWire,
    SyncHelloWire,
    ack_to_wire,
    encode_page_wire_bytes,
    hello_to_wire,
    wire_to_batch,
)
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.sync.domain import (
    MAX_CHANGES_PAGE_BYTES,
    MAX_CHANGES_PAYLOAD_BYTES,
    MIN_CHANGES_PAGE_BYTES,
    SYNC_LEASE_GEN_HEADER,
    SYNC_PROTOCOL_HEADER,
    SYNC_PROTOCOL_VERSION,
    SYNC_SESSION_HEADER,
    PairedPeer,
)
from lifeprism.contexts.transfer.application.mailbox import TransferError
from lifeprism.infra.provider_transfer import (
    GrantRef,
    ProviderDelivery,
    ProviderOffer,
    TransferStatus,
)
from lifeprism.infra.s3_transfer import MobileProof, S3Delivery, S3Offer, TransferBody
from lifeprism.infra.sync_requests import (
    MAX_WAIT_SECONDS,
    SyncRequestCompleteRequest,
    SyncRequestStatus,
    SyncRequestWaitResponse,
)
from lifeprism.personal_transfer import TransferCommand
from lifeprism.shared import (
    ClockPort,
    ConflictError,
    DataIntegrityError,
    DomainError,
    InstanceId,
    InvalidTransitionError,
    NotFoundError,
    PayloadTooLargeError,
    Sha256Hex,
    ValidationError,
)

_LOGGER = logging.getLogger(__name__)
_CONTENT_LEN_RE = re.compile(r"^[0-9]{1,20}$")

_PAIR_CLAIM_MAX_BYTES = 4 * 1024  # 4 KiB
_MISSING_BLOBS_MAX_BYTES = 1 * 1024 * 1024  # 1 MiB
_CHANGES_PUSH_MAX_BYTES = MAX_CHANGES_PAYLOAD_BYTES  # 16 MiB
_DEFAULT_JSON_MAX_BYTES = 1 * 1024 * 1024  # 1 MiB


class _SyncHttpError(Exception):
    def __init__(
        self,
        status_code: int,
        detail: str,
        *,
        code: str,
        headers: dict[str, str] | None = None,
    ) -> None:
        super().__init__(detail)
        self.status_code = status_code
        self.code = code
        self.headers = headers


class _PairFailureRateLimiter:
    """Sliding-window failed pairing attempt limiter to block LAN brute-force / CPU DoS."""

    def __init__(
        self,
        *,
        clock: ClockPort,
        max_failures: int = 20,
        window_seconds: int = 60,
    ) -> None:
        self._clock = clock
        self._max_failures = max_failures
        self._window = timedelta(seconds=window_seconds)
        self._lock = threading.Lock()
        self._failures: deque[datetime] = deque()

    def _evict_locked(self, now: datetime) -> None:
        cutoff = now - self._window
        while self._failures and self._failures[0] <= cutoff:
            self._failures.popleft()

    def check_allowed(self) -> None:
        now = self._clock.now_utc()
        with self._lock:
            self._evict_locked(now)
            if len(self._failures) >= self._max_failures:
                raise _SyncHttpError(
                    429,
                    "Too many failed pairing attempts; please wait before retrying",
                    code="PAIRING_RATE_LIMITED",
                )

    def record_failure(self) -> None:
        now = self._clock.now_utc()
        with self._lock:
            self._evict_locked(now)
            self._failures.append(now)


def _extract_content_length(scope: Scope) -> str | None:
    raw_headers: list[tuple[bytes, bytes]] = scope.get("headers", [])
    for key, val in raw_headers:
        if key.lower() == b"content-length":
            try:
                return val.decode("latin-1").strip()
            except UnicodeDecodeError:
                return ""
    return None


class _SyncBodyLimitMiddleware:
    """Pure ASGI body size ceiling enforced BEFORE FastAPI buffers untrusted LAN payloads."""

    def __init__(self, app: ASGIApp, *, max_chunk_bytes: int) -> None:
        self._app = app
        self._max_chunk_bytes = max_chunk_bytes

    def _limit_for(self, method: str, path: str) -> int | None:
        if method not in {"POST", "PUT", "PATCH"}:
            return None
        if (
            path == "/sync/v1/pair/claim"
            or path == "/sync/v1/device-profile"
            or path.startswith("/sync/v1/sessions/")
            or path.startswith(("/sync/v1/provider-transfers/", "/sync/v1/s3-config-transfers/"))
            or path.startswith("/sync/v1/sync-requests/")
        ):
            return _PAIR_CLAIM_MAX_BYTES
        if path == "/sync/v1/blobs/missing":
            return _MISSING_BLOBS_MAX_BYTES
        if path == "/sync/v1/changes":
            return _CHANGES_PUSH_MAX_BYTES
        if path.startswith("/sync/v1/blobs/") and path.endswith("/chunks") and method == "PUT":
            return self._max_chunk_bytes
        return _DEFAULT_JSON_MAX_BYTES

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self._app(scope, receive, send)
            return

        method = str(scope.get("method", "GET")).upper()
        path = str(scope.get("path", ""))
        limit = self._limit_for(method, path)
        if limit is None:
            await self._app(scope, receive, send)
            return

        raw_cl = _extract_content_length(scope)
        if raw_cl is not None:
            if _CONTENT_LEN_RE.match(raw_cl) is None:
                resp = JSONResponse(
                    status_code=400,
                    content={
                        "code": "INVALID_CONTENT_LENGTH",
                        "detail": "Malformed Content-Length header",
                    },
                )
                await resp(scope, receive, send)
                return
            if int(raw_cl) > limit:
                resp = JSONResponse(
                    status_code=413,
                    content={
                        "code": "PAYLOAD_TOO_LARGE",
                        "detail": f"Request body exceeds ceiling of {limit} bytes",
                    },
                )
                await resp(scope, receive, send)
                return

        seen = 0

        async def _bounded_receive() -> Message:
            nonlocal seen
            message = await receive()
            if message["type"] == "http.request":
                body: bytes = message.get("body", b"")
                seen += len(body)
                if seen > limit:
                    raise ValidationError(
                        f"Request body exceeds ceiling of {limit} bytes",
                        code="PAYLOAD_TOO_LARGE",
                    )
            return message

        await self._app(scope, _bounded_receive, send)


def _sync_error_status(exc: DomainError) -> int:
    if isinstance(exc, ValidationError):
        if exc.code == "INVALID_PAIRING_CODE":
            return 401
        if exc.code in {"PAYLOAD_TOO_LARGE", "BLOB_TOO_LARGE", "BLOB_CHUNK_TOO_LARGE"}:
            return 413
        return 400
    if isinstance(exc, NotFoundError):
        return 404
    if isinstance(exc, (ConflictError, InvalidTransitionError)):
        return 409
    if isinstance(exc, DataIntegrityError):
        return 500
    return 400


def _get_container(request: Request) -> AppContainer:
    container: AppContainer = request.app.state.container
    return container


ContainerDep = Annotated[AppContainer, Depends(_get_container)]


def _require_paired_peer(
    request: Request,
    container: ContainerDep,
    authorization: Annotated[str | None, Header()] = None,
) -> PairedPeer:
    auth_headers = {"WWW-Authenticate": "Bearer"}
    if not authorization or not authorization.lower().startswith("bearer "):
        raise _SyncHttpError(
            401,
            "Missing Bearer sync token",
            code="SYNC_UNAUTHORIZED",
            headers=auth_headers,
        )
    raw_token = authorization[7:].strip()
    if not raw_token:
        raise _SyncHttpError(
            401,
            "Empty Bearer sync token",
            code="SYNC_UNAUTHORIZED",
            headers=auth_headers,
        )
    peer = container.pairing_service.authenticate_token(raw_token)
    if peer is None:
        raise _SyncHttpError(
            401,
            "Invalid or revoked sync token",
            code="SYNC_UNAUTHORIZED",
            headers=auth_headers,
        )
    request.state.sync_device = peer.display_name
    request.state.sync_device_id = str(peer.peer_instance_id)
    remote_ip = request.client.host if request.client is not None else None
    activity_kind = (
        "hello"
        if request.url.path in {"/sync/v1/hello", "/sync/v1/sync-requests/wait"}
        else "other"
    )
    container.pairing_service.record_peer_activity(
        peer.peer_id,
        kind=activity_kind,
        remote_ip=remote_ip,
    )
    return peer


AuthPeerDep = Annotated[PairedPeer, Depends(_require_paired_peer)]


def _transfer_peer(request: Request, response: Response, peer: AuthPeerDep) -> str:
    if request.scope["scheme"] != "https":
        raise _SyncHttpError(403, "HTTPS required", code="HTTPS_REQUIRED")
    response.headers["Cache-Control"] = "no-store"
    return peer.peer_id


TransferPeerDep = Annotated[str, Depends(_transfer_peer)]


def _require_sync_protocol_header(
    x_lifeprism_sync_protocol: Annotated[str | None, Header(alias=SYNC_PROTOCOL_HEADER)] = None,
) -> None:
    expected = str(SYNC_PROTOCOL_VERSION)
    if x_lifeprism_sync_protocol is None or x_lifeprism_sync_protocol.strip() != expected:
        raise _SyncHttpError(
            409,
            f"Unsupported or missing {SYNC_PROTOCOL_HEADER} header "
            f"(expected {expected!r}, got {x_lifeprism_sync_protocol!r}); "
            "please upgrade both Windows and iOS clients",
            code="UNSUPPORTED_SYNC_PROTOCOL",
        )


ProtocolHeaderDep = Annotated[None, Depends(_require_sync_protocol_header)]


def _parse_lan_session_headers(
    session_id_hdr: str | None,
    lease_gen_hdr: str | None,
) -> tuple[str, int] | None:
    if session_id_hdr is None and lease_gen_hdr is None:
        return None
    if not session_id_hdr or not lease_gen_hdr:
        raise _SyncHttpError(
            400,
            f"Both {SYNC_SESSION_HEADER} and {SYNC_LEASE_GEN_HEADER} headers must be provided together",
            code="INVALID_LAN_SESSION_HEADER",
        )
    sid = session_id_hdr.strip()
    raw_gen = lease_gen_hdr.strip()
    if not sid or not raw_gen.isdigit() or int(raw_gen) < 1:
        raise _SyncHttpError(
            400,
            f"Malformed {SYNC_SESSION_HEADER} or {SYNC_LEASE_GEN_HEADER} header",
            code="INVALID_LAN_SESSION_HEADER",
        )
    return sid, int(raw_gen)


@contextmanager
def _lan_route_guard(
    container: AppContainer,
    peer: PairedPeer,
    session_id_hdr: str | None,
    lease_gen_hdr: str | None,
) -> Generator[tuple[str, int] | None]:
    parsed = _parse_lan_session_headers(session_id_hdr, lease_gen_hdr)
    if parsed is not None:
        sid, gen = parsed
        with container.sync_coordinator.lan_operation(sid, peer.peer_instance_id, gen):
            yield parsed
    else:
        with container.sync_coordinator.legacy_lan_operation():
            yield None


class _SyncHistoryMiddleware:
    """Track authenticated change requests, never tokens, query strings or payloads."""

    def __init__(self, app: ASGIApp, container: AppContainer):
        self.app = app
        self.container = container

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http" or scope["path"] != "/sync/v1/changes":
            await self.app(scope, receive, send)
            return
        status = 500

        async def observe(message: Message) -> None:
            nonlocal status
            if message["type"] == "http.response.start":
                status = message["status"]
            await send(message)

        try:
            await self.app(scope, receive, observe)
        finally:
            state = scope.get("state", {})
            device = state.get("sync_device")
            device_id = state.get("sync_device_id")
            if device:
                try:
                    await run_in_threadpool(
                        self.container.preferences.record,
                        device,
                        "pull" if scope["method"] == "GET" else "push",
                        status,
                        device_id=str(device_id) if isinstance(device_id, str) else None,
                        channel="lan",
                    )
                except Exception:
                    logging.getLogger(__name__).warning("Unable to update sync history")


def create_sync_app(
    container: AppContainer,
    *,
    max_failed_pair_attempts: int = 20,
    pair_rate_window_seconds: int = 60,
) -> FastAPI:
    """Create the thin LAN Sync Host FastAPI app (peer to adapters/http, zero merge rules).

    - Disables OpenAPI/Swagger endpoints (`/docs`, `/redoc`, `/openapi.json`) on LAN.
    - Enforces strict per-route ASGI body limits and sliding-window pairing rate limiting.
    - Enforces strong per-token `peer_instance_id` binding on all change pull/push routes.
    - Scrubs 500 error details so host filesystem paths are never leaked to LAN clients.
    """
    app = FastAPI(
        title="LifePrism LAN Sync Host",
        version="2.0.0",
        docs_url=None,
        redoc_url=None,
        openapi_url=None,
    )
    app.state.container = container
    app.add_middleware(_SyncHistoryMiddleware, container=container)
    pair_limiter = _PairFailureRateLimiter(
        clock=container.db.clock,
        max_failures=max_failed_pair_attempts,
        window_seconds=pair_rate_window_seconds,
    )
    app.add_middleware(
        _SyncBodyLimitMiddleware,
        max_chunk_bytes=container.sync_engine.max_chunk_bytes,
    )

    @app.exception_handler(_SyncHttpError)
    async def _handle_sync_http_error(
        _request: Request,
        exc: _SyncHttpError,
    ) -> JSONResponse:
        return JSONResponse(
            status_code=exc.status_code,
            content={"code": exc.code, "detail": str(exc)},
            headers=exc.headers,
        )

    @app.exception_handler(DomainError)
    async def _handle_domain_error(_request: Request, exc: DomainError) -> JSONResponse:
        status = _sync_error_status(exc)
        headers = {"WWW-Authenticate": "Bearer"} if status == 401 else None
        if status >= 500:
            _LOGGER.error("Sync host integrity error [%s]: %s", exc.code, exc)
            detail = "Internal storage integrity error"
        else:
            detail = str(exc)
        content: dict[str, object] = {"code": exc.code, "detail": detail}
        if isinstance(exc, PayloadTooLargeError):
            if exc.table is not None:
                content["table"] = exc.table
            if exc.pk is not None:
                content["pk"] = exc.pk
            if exc.sync_seq is not None:
                content["sync_seq"] = exc.sync_seq
            if exc.limit_bytes is not None:
                content["limit_bytes"] = exc.limit_bytes
        return JSONResponse(
            status_code=status,
            content=content,
            headers=headers,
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
                "detail": "Invalid transfer request"
                if _request.url.path.startswith(
                    (
                        "/sync/v1/provider-transfers/",
                        "/sync/v1/s3-config-transfers/",
                        "/sync/v1/personal-transfer",
                    )
                )
                else exc.errors(),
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

    @app.post("/sync/v1/pair/claim", response_model=PairClaimResponse, status_code=201)
    def claim_pairing(
        body: PairClaimRequest,
        app_container: ContainerDep,
    ) -> PairClaimResponse:
        pair_limiter.check_allowed()
        try:
            claimed = app_container.pairing_service.claim_challenge(
                pair_code=body.pair_code,
                display_name=body.display_name,
                peer_instance_id=InstanceId(body.client_instance_id),
            )
        except ValidationError as exc:
            if exc.code == "INVALID_PAIRING_CODE":
                pair_limiter.record_failure()
            raise
        app_container.device_identity.record_paired_peer(
            claimed.peer,
            platform="ios" if str(claimed.peer.peer_instance_id).startswith("ios#") else "unknown",
        )
        return PairClaimResponse.from_domain(claimed)

    @app.post("/sync/v1/device-profile", response_model=DeviceProfileExchangeResponse)
    def exchange_device_profile(
        body: DeviceProfileExchangeRequest,
        response: Response,
        peer: AuthPeerDep,
        app_container: ContainerDep,
    ) -> DeviceProfileExchangeResponse:
        response.headers["Cache-Control"] = "no-store"
        if body.instance_id != str(peer.peer_instance_id):
            raise _SyncHttpError(
                403,
                "instance_id does not match the paired device bound to this token",
                code="PEER_INSTANCE_MISMATCH",
            )
        profile = app_container.device_identity.record_lan_peer_profile(
            peer,
            reported_instance_id=body.instance_id,
            device_name=body.device_name,
            platform=body.platform,
        )
        return DeviceProfileExchangeResponse.from_domain(profile)

    # A remote create can only request a locally authorized challenge.
    @app.post("/sync/v1/s3-config-transfers/create")
    @app.get("/sync/v1/s3-config-transfers/pending")
    def pending_s3_transfer(peer: TransferPeerDep, app_container: ContainerDep) -> S3Offer | None:
        return app_container.s3_transfers.pending(peer)

    @app.post("/sync/v1/s3-config-transfers/claim")
    def claim_s3_transfer(
        peer: TransferPeerDep, body: MobileProof, app_container: ContainerDep
    ) -> S3Delivery:
        try:
            return app_container.s3_transfers.claim(peer, body)
        except Exception:
            raise _SyncHttpError(400, "Invalid transfer", code="INVALID_S3_TRANSFER") from None

    @app.post("/sync/v1/s3-config-transfers/decline")
    def decline_s3_transfer(
        peer: TransferPeerDep, body: TransferBody, app_container: ContainerDep
    ) -> None:
        app_container.s3_transfers.finish(peer, body, "decline")

    @app.post("/sync/v1/s3-config-transfers/confirm")
    def confirm_s3_transfer(
        peer: TransferPeerDep, body: TransferBody, app_container: ContainerDep
    ) -> None:
        app_container.s3_transfers.finish(peer, body, "confirm")

    @app.get("/sync/v1/provider-transfers/pending")
    def pending_provider_transfer(
        peer: TransferPeerDep, app_container: ContainerDep
    ) -> ProviderOffer | None:
        return app_container.provider_transfers.pending(peer)

    @app.post("/sync/v1/provider-transfers/claim")
    def claim_provider_transfer(
        body: GrantRef, peer: TransferPeerDep, app_container: ContainerDep
    ) -> ProviderDelivery:
        return app_container.provider_transfers.claim(peer, body)

    @app.post("/sync/v1/provider-transfers/decline")
    def decline_provider_transfer(
        body: GrantRef, peer: TransferPeerDep, app_container: ContainerDep
    ) -> TransferStatus:
        return app_container.provider_transfers.finish(peer, body, "declined")

    @app.post("/sync/v1/provider-transfers/confirm")
    def confirm_provider_transfer(
        body: GrantRef, peer: TransferPeerDep, app_container: ContainerDep
    ) -> TransferStatus:
        return app_container.provider_transfers.finish(peer, body, "imported")

    @app.post("/sync/v1/personal-transfer")
    def exchange_personal(
        body: TransferCommand, peer: TransferPeerDep, app_container: ContainerDep
    ) -> dict[str, object]:
        paired = next(
            (p for p in app_container.pairing_service.list_peers() if p.peer_id == peer), None
        )
        if not paired:
            raise _SyncHttpError(403, "Unauthorized", code="TRANSFER_DENIED")
        try:
            return app_container.personal_transfers.execute(
                app_container, body, remote=str(paired.peer_instance_id)
            )
        except TransferError:
            raise _SyncHttpError(409, "Transfer unavailable", code="TRANSFER_UNAVAILABLE") from None

    @app.get("/sync/v1/hello", response_model=SyncHelloWire)
    def sync_hello(
        _peer: AuthPeerDep,
        app_container: ContainerDep,
    ) -> SyncHelloWire:
        return hello_to_wire(app_container.sync_engine.hello())

    @app.post("/sync/v1/sessions/acquire", response_model=LanSessionLeaseResponse)
    def acquire_lan_session(
        response: Response,
        peer: AuthPeerDep,
        app_container: ContainerDep,
        body: LanSessionAcquireRequest | None = None,
    ) -> LanSessionLeaseResponse:
        response.headers["Cache-Control"] = "no-store"
        ttl = float(body.ttl_seconds) if body is not None else 60.0
        lease = app_container.sync_coordinator.acquire_lan_session(
            peer.peer_instance_id,
            ttl_seconds=ttl,
        )
        return LanSessionLeaseResponse.from_domain(lease)

    @app.post("/sync/v1/sessions/heartbeat", response_model=LanSessionLeaseResponse)
    def heartbeat_lan_session(
        response: Response,
        peer: AuthPeerDep,
        body: LanSessionRefRequest,
        app_container: ContainerDep,
    ) -> LanSessionLeaseResponse:
        response.headers["Cache-Control"] = "no-store"
        lease = app_container.sync_coordinator.heartbeat_lan_session(
            body.session_id,
            peer.peer_instance_id,
            body.lease_generation,
            ttl_seconds=float(body.ttl_seconds) if body.ttl_seconds is not None else None,
        )
        return LanSessionLeaseResponse.from_domain(lease)

    @app.post("/sync/v1/sessions/release", response_model=LanSessionReleaseResponse)
    def release_lan_session(
        response: Response,
        peer: AuthPeerDep,
        body: LanSessionRefRequest,
        app_container: ContainerDep,
    ) -> LanSessionReleaseResponse:
        response.headers["Cache-Control"] = "no-store"
        app_container.sync_coordinator.release_lan_session(
            body.session_id,
            peer.peer_instance_id,
            body.lease_generation,
        )
        return LanSessionReleaseResponse(released=True)

    @app.get("/sync/v1/sync-requests/wait", response_model=SyncRequestWaitResponse)
    async def wait_sync_request(
        request: Request,
        response: Response,
        peer: AuthPeerDep,
        app_container: ContainerDep,
        timeout: Annotated[float, Query(ge=0.0, le=MAX_WAIT_SECONDS)] = 20.0,
    ) -> SyncRequestWaitResponse:
        response.headers["Cache-Control"] = "no-store"
        remote_ip = request.client.host if request.client is not None else None
        offer = await app_container.sync_requests.wait_for_request(
            peer_id=peer.peer_id,
            peer_name=peer.display_name,
            remote_ip=remote_ip,
            timeout_seconds=timeout,
        )
        app_container.pairing_service.record_peer_activity(
            peer.peer_id,
            kind="hello",
            remote_ip=remote_ip,
        )
        return SyncRequestWaitResponse(request=offer)

    @app.post("/sync/v1/sync-requests/complete", response_model=SyncRequestStatus)
    def complete_sync_request(
        request: Request,
        response: Response,
        peer: AuthPeerDep,
        body: SyncRequestCompleteRequest,
        app_container: ContainerDep,
    ) -> SyncRequestStatus:
        response.headers["Cache-Control"] = "no-store"
        remote_ip = request.client.host if request.client is not None else None
        status = app_container.sync_requests.complete_request(
            peer_id=peer.peer_id,
            peer_name=peer.display_name,
            remote_ip=remote_ip,
            payload=body,
        )
        app_container.pairing_service.record_peer_activity(
            peer.peer_id,
            kind="sync" if status.state == "completed" else "other",
            remote_ip=remote_ip,
        )
        return status

    @app.get("/sync/v1/changes")
    def pull_changes(
        request: Request,
        peer: AuthPeerDep,
        _proto: ProtocolHeaderDep,
        app_container: ContainerDep,
        client_instance_id: Annotated[str, Query()],
        since_seq: Annotated[int, Query()],
        upper_seq: Annotated[int | None, Query()] = None,
        max_bytes: Annotated[int | None, Query()] = None,
        x_lifeprism_sync_session: Annotated[str | None, Header(alias=SYNC_SESSION_HEADER)] = None,
        x_lifeprism_sync_lease_gen: Annotated[
            str | None, Header(alias=SYNC_LEASE_GEN_HEADER)
        ] = None,
    ) -> Response:
        if client_instance_id != str(peer.peer_instance_id):
            raise _SyncHttpError(
                403,
                "client_instance_id does not match the paired device bound to this token",
                code="PEER_INSTANCE_MISMATCH",
            )
        clamped_max_bytes: int | None = None
        if max_bytes is not None:
            if max_bytes < 1:
                raise ValidationError(
                    f"max_bytes must be a positive integer, got {max_bytes}",
                    code="INVALID_PAGE_LIMIT",
                )
            clamped_max_bytes = max(
                MIN_CHANGES_PAGE_BYTES,
                min(max_bytes, MAX_CHANGES_PAGE_BYTES),
            )
        with _lan_route_guard(
            app_container, peer, x_lifeprism_sync_session, x_lifeprism_sync_lease_gen
        ):
            page = app_container.sync_engine.handle_pull(
                InstanceId(client_instance_id),
                since_seq,
                upper_seq=upper_seq,
                max_bytes=clamped_max_bytes,
            )
        remote_ip = request.client.host if request.client is not None else None
        app_container.pairing_service.record_peer_activity(
            peer.peer_id,
            kind="sync",
            remote_ip=remote_ip,
        )
        app_container.sync_requests.observe_sync_traffic(
            peer_id=peer.peer_id,
            peer_name=peer.display_name,
            remote_ip=remote_ip,
            operation="pull",
        )
        raw_bytes = encode_page_wire_bytes(page)
        return Response(
            content=raw_bytes,
            media_type="application/json",
            headers={"Cache-Control": "no-store"},
        )

    @app.post("/sync/v1/changes", response_model=PushAckWire)
    def push_changes(
        request: Request,
        peer: AuthPeerDep,
        _proto: ProtocolHeaderDep,
        body: SyncChangesBatchWire,
        app_container: ContainerDep,
        x_lifeprism_sync_session: Annotated[str | None, Header(alias=SYNC_SESSION_HEADER)] = None,
        x_lifeprism_sync_lease_gen: Annotated[
            str | None, Header(alias=SYNC_LEASE_GEN_HEADER)
        ] = None,
    ) -> PushAckWire:
        if body.from_instance_id != str(peer.peer_instance_id):
            raise _SyncHttpError(
                403,
                "from_instance_id does not match the paired device bound to this token",
                code="PEER_INSTANCE_MISMATCH",
            )
        batch = wire_to_batch(body)
        with _lan_route_guard(
            app_container, peer, x_lifeprism_sync_session, x_lifeprism_sync_lease_gen
        ) as lease:
            before_commit = (
                (
                    lambda sid=lease[0], gen=lease[1]: (
                        app_container.sync_coordinator.lan_commit_permit(
                            sid, peer.peer_instance_id, gen
                        )
                    )
                )
                if lease is not None
                else None
            )
            ack = app_container.sync_engine.handle_push(batch, before_commit=before_commit)
        remote_ip = request.client.host if request.client is not None else None
        app_container.pairing_service.record_peer_activity(
            peer.peer_id,
            kind="sync",
            remote_ip=remote_ip,
        )
        app_container.sync_requests.observe_sync_traffic(
            peer_id=peer.peer_id,
            peer_name=peer.display_name,
            remote_ip=remote_ip,
            operation="push",
        )
        return ack_to_wire(ack)

    @app.post("/sync/v1/blobs/missing", response_model=MissingBlobsResponse)
    def missing_blobs(
        peer: AuthPeerDep,
        body: MissingBlobsRequest,
        app_container: ContainerDep,
        x_lifeprism_sync_session: Annotated[str | None, Header(alias=SYNC_SESSION_HEADER)] = None,
        x_lifeprism_sync_lease_gen: Annotated[
            str | None, Header(alias=SYNC_LEASE_GEN_HEADER)
        ] = None,
    ) -> MissingBlobsResponse:
        with _lan_route_guard(
            app_container, peer, x_lifeprism_sync_session, x_lifeprism_sync_lease_gen
        ):
            missing = app_container.sync_engine.missing_blobs(
                [Sha256Hex(s) for s in body.sha256_list]
            )
        app_container.sync_requests.observe_blob_activity(peer.peer_id)
        return MissingBlobsResponse(missing=[str(s) for s in missing])

    @app.get("/sync/v1/blobs/{sha256}/chunks")
    def download_blob_chunk(
        sha256: str,
        peer: AuthPeerDep,
        app_container: ContainerDep,
        offset: Annotated[int, Query()],
        length: Annotated[int, Query()],
        x_lifeprism_sync_session: Annotated[str | None, Header(alias=SYNC_SESSION_HEADER)] = None,
        x_lifeprism_sync_lease_gen: Annotated[
            str | None, Header(alias=SYNC_LEASE_GEN_HEADER)
        ] = None,
    ) -> Response:
        with _lan_route_guard(
            app_container, peer, x_lifeprism_sync_session, x_lifeprism_sync_lease_gen
        ):
            chunk = app_container.sync_engine.read_blob_chunk(
                Sha256Hex(sha256),
                offset=offset,
                length=length,
            )
        if chunk is None:
            raise NotFoundError(f"Sync blob not found or inactive: {sha256}", code="BLOB_NOT_FOUND")
        app_container.sync_requests.observe_blob_activity(peer.peer_id)
        return Response(
            content=chunk.data,
            media_type="application/octet-stream",
            headers={
                "X-Blob-Sha256": str(chunk.sha256),
                "X-Blob-Offset": str(chunk.offset),
                "X-Blob-Total-Size": str(chunk.total_size),
                "X-Blob-EOF": "true" if chunk.eof else "false",
                "Cache-Control": "no-store",
            },
        )

    @app.get("/sync/v1/blobs/{sha256}/upload-offset", response_model=BlobUploadOffsetResponse)
    def blob_upload_offset(
        sha256: str,
        peer: AuthPeerDep,
        app_container: ContainerDep,
        x_lifeprism_sync_session: Annotated[str | None, Header(alias=SYNC_SESSION_HEADER)] = None,
        x_lifeprism_sync_lease_gen: Annotated[
            str | None, Header(alias=SYNC_LEASE_GEN_HEADER)
        ] = None,
    ) -> BlobUploadOffsetResponse:
        with _lan_route_guard(
            app_container, peer, x_lifeprism_sync_session, x_lifeprism_sync_lease_gen
        ):
            offset = app_container.sync_engine.blob_upload_offset(Sha256Hex(sha256))
        app_container.sync_requests.observe_blob_activity(peer.peer_id)
        return BlobUploadOffsetResponse(sha256=sha256, offset=offset)

    @app.put("/sync/v1/blobs/{sha256}/chunks", response_model=BlobChunkAckResponse)
    async def upload_blob_chunk(
        sha256: str,
        request: Request,
        peer: AuthPeerDep,
        app_container: ContainerDep,
        offset: Annotated[int, Query()],
        content_length: Annotated[str | None, Header(alias="content-length")] = None,
        x_lifeprism_sync_session: Annotated[str | None, Header(alias=SYNC_SESSION_HEADER)] = None,
        x_lifeprism_sync_lease_gen: Annotated[
            str | None, Header(alias=SYNC_LEASE_GEN_HEADER)
        ] = None,
    ) -> BlobChunkAckResponse:
        parsed_cl: int | None = None
        if content_length is not None:
            raw_cl = content_length.strip()
            if _CONTENT_LEN_RE.match(raw_cl) is None:
                raise ValidationError(
                    "Invalid Content-Length header",
                    code="INVALID_CONTENT_LENGTH",
                )
            parsed_cl = int(raw_cl)

        with _lan_route_guard(
            app_container, peer, x_lifeprism_sync_session, x_lifeprism_sync_lease_gen
        ):
            # Pre-validate sha256, active blob reference, offset, and Content-Length BEFORE reading.
            await run_in_threadpool(
                app_container.sync_engine.prepare_blob_chunk_upload,
                Sha256Hex(sha256),
                offset=offset,
                content_length=parsed_cl,
            )

            max_chunk = app_container.sync_engine.max_chunk_bytes
            buf = bytearray()
            async for part in request.stream():
                if not part:
                    continue
                buf.extend(part)
                if len(buf) > max_chunk:
                    raise ValidationError(
                        f"Uploaded chunk exceeds limit {max_chunk} bytes",
                        code="BLOB_CHUNK_TOO_LARGE",
                    )
            next_offset = await run_in_threadpool(
                app_container.sync_engine.store_blob_chunk,
                Sha256Hex(sha256),
                offset=offset,
                data=buf,
            )
        app_container.sync_requests.observe_blob_activity(peer.peer_id)
        return BlobChunkAckResponse(sha256=sha256, next_offset=next_offset)

    @app.post("/sync/v1/blobs/{sha256}/finalize", response_model=BlobFinalizeResponse)
    def finalize_blob_upload(
        sha256: str,
        peer: AuthPeerDep,
        app_container: ContainerDep,
        x_lifeprism_sync_session: Annotated[str | None, Header(alias=SYNC_SESSION_HEADER)] = None,
        x_lifeprism_sync_lease_gen: Annotated[
            str | None, Header(alias=SYNC_LEASE_GEN_HEADER)
        ] = None,
    ) -> BlobFinalizeResponse:
        with _lan_route_guard(
            app_container, peer, x_lifeprism_sync_session, x_lifeprism_sync_lease_gen
        ) as lease:
            commit_permit_factory = (
                (
                    lambda sid=lease[0], gen=lease[1]: (
                        app_container.sync_coordinator.lan_commit_permit(
                            sid, peer.peer_instance_id, gen
                        )
                    )
                )
                if lease is not None
                else None
            )
            committed = app_container.sync_engine.finalize_blob_upload(
                Sha256Hex(sha256),
                commit_permit_factory=commit_permit_factory,
            )
        app_container.sync_requests.observe_blob_activity(peer.peer_id)
        return BlobFinalizeResponse(sha256=str(committed), committed=True)

    return app
