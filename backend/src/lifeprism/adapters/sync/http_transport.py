from __future__ import annotations

import json
from collections.abc import Sequence
from types import TracebackType
from typing import Self, cast

import httpx
from pydantic import ValidationError as PydanticValidationError

from lifeprism.adapters.sync.tls import build_pinned_sync_client
from lifeprism.adapters.sync.wire import (
    BlobChunkAckResponse,
    BlobFinalizeResponse,
    BlobUploadOffsetResponse,
    DeviceProfileExchangeRequest,
    DeviceProfileExchangeResponse,
    LanSessionAcquireRequest,
    LanSessionLeaseResponse,
    LanSessionRefRequest,
    MissingBlobsRequest,
    MissingBlobsResponse,
    PairClaimRequest,
    PairClaimResponse,
    PushAckWire,
    SyncChangesPageWire,
    SyncHelloWire,
    encode_push_batch_wire_bytes,
    wire_to_ack,
    wire_to_hello,
    wire_to_page,
)
from lifeprism.contexts.sync.domain import (
    DEFAULT_LAN_SESSION_TTL_SECONDS,
    MAX_BLOB_CHUNK_BYTES,
    MAX_CHANGES_PAYLOAD_BYTES,
    SYNC_LEASE_GEN_HEADER,
    SYNC_PROTOCOL_HEADER,
    SYNC_PROTOCOL_VERSION,
    SYNC_SESSION_HEADER,
    BlobChunk,
    DevicePlatform,
    LocalDeviceProfile,
    PushAck,
    SyncChangesBatch,
    SyncChangesPage,
    SyncHello,
)
from lifeprism.shared import (
    ConflictError,
    DataIntegrityError,
    InstanceId,
    NotFoundError,
    PayloadTooLargeError,
    Sha256Hex,
    ValidationError,
    validate_sha256,
)

_HELLO_MAX_BYTES = 64 * 1024
_ACK_MAX_BYTES = 64 * 1024
_MISSING_RESP_MAX_BYTES = 2 * 1024 * 1024
_ERROR_RESP_MAX_BYTES = 64 * 1024


def _extract_error_envelope(status_code: int, raw: bytes) -> dict[str, object]:
    text = raw.decode("utf-8", errors="replace")
    try:
        parsed: object = json.loads(text)
    except ValueError:
        return {"code": None, "detail": text or f"HTTP {status_code}"}
    if isinstance(parsed, dict):
        mapping = cast(dict[object, object], parsed)
        out: dict[str, object] = {}
        for k, v in mapping.items():
            if isinstance(k, str):
                out[k] = v
        if "detail" not in out or out["detail"] is None:
            out["detail"] = text or f"HTTP {status_code}"
        return out
    return {"code": None, "detail": str(parsed)}


def _raise_for_sync_status(status_code: int, raw: bytes) -> None:
    if 200 <= status_code < 300:
        return
    env = _extract_error_envelope(status_code, raw)
    code_raw = env.get("code")
    code = str(code_raw) if isinstance(code_raw, str) else None
    detail = str(env.get("detail", f"HTTP {status_code}"))
    if status_code == 401:
        raise ValidationError(detail, code=code or "SYNC_UNAUTHORIZED")
    if status_code == 403:
        raise ValidationError(detail, code=code or "SYNC_FORBIDDEN")
    if status_code == 413:
        table_raw = env.get("table")
        pk_raw = env.get("pk")
        seq_raw = env.get("sync_seq")
        lim_raw = env.get("limit_bytes")
        raise PayloadTooLargeError(
            detail,
            code=code or "PAYLOAD_TOO_LARGE",
            table=str(table_raw) if isinstance(table_raw, str) else None,
            pk=str(pk_raw) if isinstance(pk_raw, str) else None,
            sync_seq=seq_raw
            if isinstance(seq_raw, int) and not isinstance(seq_raw, bool)
            else None,
            limit_bytes=(
                lim_raw if isinstance(lim_raw, int) and not isinstance(lim_raw, bool) else None
            ),
        )
    if status_code in {400, 422, 429}:
        raise ValidationError(detail, code=code or "SYNC_BAD_REQUEST")
    if status_code == 404:
        raise NotFoundError(detail, code=code or "NOT_FOUND")
    if status_code == 409:
        raise ConflictError(detail, code=code or "SYNC_CONFLICT")
    if (
        status_code >= 500
        and code is not None
        and (code.startswith("BLOB_") or code == "DATA_INTEGRITY_ERROR")
    ):
        raise DataIntegrityError(detail, code=code)
    raise RuntimeError(f"Sync host returned HTTP {status_code} ({code or 'ERROR'}): {detail}")


def _raise_for_sync_response(resp: httpx.Response) -> None:
    if 200 <= resp.status_code < 300:
        return
    _raise_for_sync_status(resp.status_code, resp.content)


def _read_bounded_bytes(resp: httpx.Response, *, max_bytes: int) -> bytes:
    limit = max_bytes if 200 <= resp.status_code < 300 else _ERROR_RESP_MAX_BYTES
    buf = bytearray()
    for piece in resp.iter_bytes():
        buf.extend(piece)
        if len(buf) > limit:
            raise PayloadTooLargeError(
                f"Sync response exceeds ceiling of {limit} bytes",
                code="PAYLOAD_TOO_LARGE",
                limit_bytes=limit,
            )
    return bytes(buf)


def claim_pairing_code(
    *,
    pair_code: str,
    display_name: str,
    client_instance_id: InstanceId,
    base_url: str | None = None,
    pinned_cert_fingerprint: str | None = None,
    allow_insecure_http: bool = False,
    client: httpx.Client | None = None,
    timeout_s: float = 15.0,
) -> PairClaimResponse:
    """Exchange a one-time QR pairing code for a per-device Bearer token bound to instance_id."""
    req_body = PairClaimRequest(
        pair_code=pair_code,
        display_name=display_name,
        client_instance_id=str(client_instance_id),
    ).model_dump()
    if client is not None:
        if base_url is not None or pinned_cert_fingerprint is not None:
            raise ValueError("Provide either client or base_url (+ pinned_cert_fingerprint)")
        resp = client.post("/sync/v1/pair/claim", json=req_body)
    else:
        if base_url is None:
            raise ValueError("Provide exactly one of base_url or client")
        with build_pinned_sync_client(
            base_url=base_url,
            pinned_cert_fingerprint=pinned_cert_fingerprint,
            allow_insecure_http=allow_insecure_http,
            timeout_s=timeout_s,
        ) as owned:
            resp = owned.post("/sync/v1/pair/claim", json=req_body)
    _raise_for_sync_response(resp)
    try:
        return PairClaimResponse.model_validate(resp.json())
    except (ValueError, PydanticValidationError) as exc:
        raise ValidationError(f"Invalid pair claim response: {exc}", code="INVALID_WIRE") from exc


class HttpSyncTransport:
    """HTTPS/HTTP implementation of SyncTransportPort talking to a LifePrism LAN Sync Host.

    - Always disables `trust_env` and redirects so Windows system proxies cannot hijack LAN sync.
    - Fail-closed TLS pinning: `https://` requires `pinned_cert_fingerprint`; `http://` is
      refused unless `allow_insecure_http=True` is explicitly set in tests.
    """

    def __init__(
        self,
        *,
        bearer_token: str,
        base_url: str | None = None,
        pinned_cert_fingerprint: str | None = None,
        allow_insecure_http: bool = False,
        client: httpx.Client | None = None,
        timeout_s: float = 30.0,
    ) -> None:
        if not bearer_token or bearer_token != bearer_token.strip():
            raise ValueError("bearer_token must be a non-empty trimmed string")
        self._headers = {"Authorization": f"Bearer {bearer_token}"}
        self._active_session: tuple[str, int] | None = None
        self._owns_client = client is None
        if client is not None:
            if base_url is not None or pinned_cert_fingerprint is not None:
                raise ValueError("Provide either client or base_url (+ pinned_cert_fingerprint)")
            self._client = client
        else:
            if base_url is None:
                raise ValueError("Provide exactly one of base_url or client")
            self._client = build_pinned_sync_client(
                base_url=base_url,
                pinned_cert_fingerprint=pinned_cert_fingerprint,
                allow_insecure_http=allow_insecure_http,
                timeout_s=timeout_s,
            )

    def close(self) -> None:
        if self._owns_client:
            self._client.close()

    def __enter__(self) -> Self:
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc: BaseException | None,
        tb: TracebackType | None,
    ) -> None:
        self.close()

    def _session_headers(self, extra: dict[str, str] | None = None) -> dict[str, str]:
        hdrs = dict(self._headers)
        if self._active_session is not None:
            hdrs[SYNC_SESSION_HEADER] = self._active_session[0]
            hdrs[SYNC_LEASE_GEN_HEADER] = str(self._active_session[1])
        if extra:
            hdrs.update(extra)
        return hdrs

    def acquire_session(
        self,
        *,
        ttl_seconds: float = DEFAULT_LAN_SESSION_TTL_SECONDS,
    ) -> LanSessionLeaseResponse | None:
        """Acquire an explicit generation-fenced LAN session; returns None on 404 legacy hosts."""
        req = LanSessionAcquireRequest(ttl_seconds=ttl_seconds)
        resp = self._client.post(
            "/sync/v1/sessions/acquire",
            json=req.model_dump(),
            headers=self._headers,
        )
        if resp.status_code == 404:
            self._active_session = None
            return None
        _raise_for_sync_response(resp)
        try:
            lease = LanSessionLeaseResponse.model_validate(resp.json())
        except (ValueError, PydanticValidationError) as exc:
            raise ValidationError(
                f"Invalid session acquire response: {exc}", code="INVALID_WIRE"
            ) from exc
        self._active_session = (lease.session_id, lease.lease_generation)
        return lease

    def heartbeat_session(
        self,
        *,
        ttl_seconds: float | None = None,
    ) -> LanSessionLeaseResponse | None:
        if self._active_session is None:
            return None
        req = LanSessionRefRequest(
            session_id=self._active_session[0],
            lease_generation=self._active_session[1],
            ttl_seconds=ttl_seconds,
        )
        resp = self._client.post(
            "/sync/v1/sessions/heartbeat",
            json=req.model_dump(),
            headers=self._headers,
        )
        _raise_for_sync_response(resp)
        try:
            return LanSessionLeaseResponse.model_validate(resp.json())
        except (ValueError, PydanticValidationError) as exc:
            raise ValidationError(
                f"Invalid session heartbeat response: {exc}", code="INVALID_WIRE"
            ) from exc

    def release_session(self) -> None:
        active = self._active_session
        self._active_session = None
        if active is None:
            return
        req = LanSessionRefRequest(session_id=active[0], lease_generation=active[1])
        resp = self._client.post(
            "/sync/v1/sessions/release",
            json=req.model_dump(),
            headers=self._headers,
        )
        if resp.status_code == 404:
            return
        _raise_for_sync_response(resp)

    def hello(self) -> SyncHello:
        with self._client.stream("GET", "/sync/v1/hello", headers=self._headers) as resp:
            raw = _read_bounded_bytes(resp, max_bytes=_HELLO_MAX_BYTES)
            _raise_for_sync_status(resp.status_code, raw)
        try:
            wire = SyncHelloWire.model_validate_json(raw)
        except (ValueError, PydanticValidationError) as exc:
            raise ValidationError(
                f"Invalid SyncHello wire payload: {exc}", code="INVALID_WIRE"
            ) from exc
        return wire_to_hello(wire)

    def pull_changes(
        self,
        client_instance_id: InstanceId,
        since_seq: int,
        *,
        upper_seq: int | None = None,
        max_bytes: int | None = None,
    ) -> SyncChangesPage:
        params: dict[str, str | int] = {
            "client_instance_id": str(client_instance_id),
            "since_seq": since_seq,
        }
        if upper_seq is not None:
            params["upper_seq"] = upper_seq
        if max_bytes is not None:
            params["max_bytes"] = max_bytes
        headers = self._session_headers({SYNC_PROTOCOL_HEADER: str(SYNC_PROTOCOL_VERSION)})
        with self._client.stream("GET", "/sync/v1/changes", params=params, headers=headers) as resp:
            raw = _read_bounded_bytes(resp, max_bytes=MAX_CHANGES_PAYLOAD_BYTES)
            _raise_for_sync_status(resp.status_code, raw)
        try:
            wire = SyncChangesPageWire.model_validate_json(raw)
        except (ValueError, PydanticValidationError) as exc:
            raise ValidationError(
                f"Invalid pull page wire payload: {exc}", code="INVALID_WIRE"
            ) from exc
        return wire_to_page(wire)

    def push_changes(self, batch: SyncChangesBatch) -> PushAck:
        wire_bytes = (
            batch.encoded_wire_bytes
            if batch.encoded_wire_bytes is not None
            else encode_push_batch_wire_bytes(batch)
        )
        if len(wire_bytes) > MAX_CHANGES_PAYLOAD_BYTES:
            raise PayloadTooLargeError(
                f"Push batch encodes to {len(wire_bytes)} bytes, exceeding "
                f"{MAX_CHANGES_PAYLOAD_BYTES}-byte ceiling",
                limit_bytes=MAX_CHANGES_PAYLOAD_BYTES,
            )
        headers = self._session_headers(
            {
                SYNC_PROTOCOL_HEADER: str(SYNC_PROTOCOL_VERSION),
                "Content-Type": "application/json",
            }
        )
        with self._client.stream(
            "POST",
            "/sync/v1/changes",
            content=wire_bytes,
            headers=headers,
        ) as resp:
            raw = _read_bounded_bytes(resp, max_bytes=_ACK_MAX_BYTES)
            _raise_for_sync_status(resp.status_code, raw)
        try:
            wire = PushAckWire.model_validate_json(raw)
        except (ValueError, PydanticValidationError) as exc:
            raise ValidationError(
                f"Invalid push ack wire payload: {exc}", code="INVALID_WIRE"
            ) from exc
        return wire_to_ack(wire)

    def missing_blobs(self, sha256_list: Sequence[Sha256Hex]) -> list[Sha256Hex]:
        payload = MissingBlobsRequest(sha256_list=[str(s) for s in sha256_list]).model_dump()
        with self._client.stream(
            "POST",
            "/sync/v1/blobs/missing",
            json=payload,
            headers=self._session_headers(),
        ) as resp:
            raw = _read_bounded_bytes(resp, max_bytes=_MISSING_RESP_MAX_BYTES)
            _raise_for_sync_status(resp.status_code, raw)
        try:
            wire = MissingBlobsResponse.model_validate_json(raw)
            return [validate_sha256(s) for s in wire.missing]
        except (ValueError, PydanticValidationError) as exc:
            raise ValidationError(
                f"Invalid missing_blobs wire payload: {exc}",
                code="INVALID_WIRE",
            ) from exc

    def download_blob_chunk(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        length: int,
    ) -> BlobChunk | None:
        checked = validate_sha256(str(sha256))
        max_allowed = min(max(length, 0), MAX_BLOB_CHUNK_BYTES)
        with self._client.stream(
            "GET",
            f"/sync/v1/blobs/{checked}/chunks",
            params={"offset": offset, "length": length},
            headers=self._session_headers(),
        ) as resp:
            if resp.status_code == 404:
                err_raw = _read_bounded_bytes(resp, max_bytes=_ERROR_RESP_MAX_BYTES)
                env = _extract_error_envelope(404, err_raw)
                if env.get("code") == "BLOB_NOT_FOUND":
                    return None
                _raise_for_sync_status(404, err_raw)
            if not (200 <= resp.status_code < 300):
                err_raw = _read_bounded_bytes(resp, max_bytes=_ERROR_RESP_MAX_BYTES)
                _raise_for_sync_status(resp.status_code, err_raw)

            raw_cl = resp.headers.get("content-length")
            if raw_cl is not None:
                try:
                    cl_val = int(raw_cl.strip())
                except ValueError as exc:
                    raise DataIntegrityError(
                        f"Malformed Content-Length on blob chunk response: {raw_cl!r}",
                        code="BLOB_CHUNK_INVALID",
                    ) from exc
                if cl_val > max_allowed:
                    raise DataIntegrityError(
                        f"Blob chunk Content-Length {cl_val} exceeds allowed {max_allowed}",
                        code="BLOB_CHUNK_INVALID",
                    )

            buf = bytearray()
            for part in resp.iter_bytes():
                if not part:
                    continue
                buf.extend(part)
                if len(buf) > max_allowed:
                    raise DataIntegrityError(
                        f"Blob chunk response stream exceeded allowed {max_allowed} bytes",
                        code="BLOB_CHUNK_INVALID",
                    )

            try:
                hdr_sha = validate_sha256(resp.headers["x-blob-sha256"])
                hdr_offset = int(resp.headers["x-blob-offset"])
                hdr_total = int(resp.headers["x-blob-total-size"])
                hdr_eof_raw = resp.headers["x-blob-eof"].strip().lower()
                if hdr_eof_raw not in {"true", "false"}:
                    raise ValueError(f"Invalid X-Blob-EOF header: {hdr_eof_raw!r}")
                return BlobChunk(
                    sha256=hdr_sha,
                    offset=hdr_offset,
                    total_size=hdr_total,
                    data=bytes(buf),
                    eof=(hdr_eof_raw == "true"),
                )
            except (KeyError, ValueError) as exc:
                raise DataIntegrityError(
                    f"Malformed blob chunk response headers for {checked}: {exc}",
                    code="BLOB_CHUNK_INVALID",
                ) from exc

    def blob_upload_offset(self, sha256: Sha256Hex) -> int:
        checked = validate_sha256(str(sha256))
        resp = self._client.get(
            f"/sync/v1/blobs/{checked}/upload-offset",
            headers=self._session_headers(),
        )
        _raise_for_sync_response(resp)
        try:
            wire = BlobUploadOffsetResponse.model_validate(resp.json())
        except (ValueError, PydanticValidationError) as exc:
            raise DataIntegrityError(
                f"Invalid upload-offset response: {exc}",
                code="BLOB_OFFSET_INVALID",
            ) from exc
        if wire.sha256 != str(checked):
            raise DataIntegrityError(
                f"Upload offset sha256 mismatch: expected {checked}, got {wire.sha256}",
                code="BLOB_OFFSET_INVALID",
            )
        return wire.offset

    def upload_blob_chunk(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        data: bytes,
    ) -> int:
        checked = validate_sha256(str(sha256))
        resp = self._client.put(
            f"/sync/v1/blobs/{checked}/chunks",
            params={"offset": offset},
            content=data,
            headers=self._session_headers({"Content-Type": "application/octet-stream"}),
        )
        _raise_for_sync_response(resp)
        try:
            wire = BlobChunkAckResponse.model_validate(resp.json())
        except (ValueError, PydanticValidationError) as exc:
            raise DataIntegrityError(
                f"Invalid chunk upload ack response: {exc}",
                code="BLOB_OFFSET_INVALID",
            ) from exc
        if wire.sha256 != str(checked):
            raise DataIntegrityError(
                f"Upload ack sha256 mismatch: expected {checked}, got {wire.sha256}",
                code="BLOB_OFFSET_INVALID",
            )
        return wire.next_offset

    def exchange_device_profile(
        self,
        *,
        instance_id: InstanceId,
        device_name: str,
        platform: DevicePlatform = "ios",
    ) -> LocalDeviceProfile | None:
        """Bidirectionally exchange display names over LAN; returns None if legacy host returns 404."""
        req = DeviceProfileExchangeRequest(
            instance_id=str(instance_id),
            device_name=device_name,
            platform=platform,
        )
        resp = self._client.post(
            "/sync/v1/device-profile",
            json=req.model_dump(),
            headers=self._headers,
        )
        if resp.status_code == 404:
            return None
        _raise_for_sync_response(resp)
        try:
            wire = DeviceProfileExchangeResponse.model_validate(resp.json())
        except (ValueError, PydanticValidationError) as exc:
            raise ValidationError(
                f"Invalid device-profile response: {exc}",
                code="INVALID_DEVICE_PROFILE",
            ) from exc
        return LocalDeviceProfile(
            instance_id=InstanceId(wire.instance_id),
            device_name=wire.device_name,
            platform=wire.platform,
        )

    def finalize_blob_upload(self, sha256: Sha256Hex) -> None:
        checked = validate_sha256(str(sha256))
        resp = self._client.post(
            f"/sync/v1/blobs/{checked}/finalize",
            headers=self._session_headers(),
        )
        _raise_for_sync_response(resp)
        try:
            wire = BlobFinalizeResponse.model_validate(resp.json())
        except (ValueError, PydanticValidationError) as exc:
            raise DataIntegrityError(
                f"Invalid finalize response: {exc}",
                code="BLOB_FINALIZE_INVALID",
            ) from exc
        if not wire.committed or wire.sha256 != str(checked):
            raise DataIntegrityError(
                f"Unexpected finalize response for {checked}: {wire}",
                code="BLOB_FINALIZE_INVALID",
            )
