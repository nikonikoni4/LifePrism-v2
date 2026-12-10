from __future__ import annotations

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
    MissingBlobsRequest,
    MissingBlobsResponse,
    PairClaimRequest,
    PairClaimResponse,
    PushAckWire,
    SyncChangesBatchWire,
    SyncHelloWire,
    batch_to_wire,
    wire_to_ack,
    wire_to_batch,
    wire_to_hello,
)
from lifeprism.contexts.sync.domain import (
    MAX_BLOB_CHUNK_BYTES,
    BlobChunk,
    PushAck,
    SyncChangesBatch,
    SyncHello,
)
from lifeprism.shared import (
    ConflictError,
    DataIntegrityError,
    InstanceId,
    NotFoundError,
    Sha256Hex,
    ValidationError,
    validate_sha256,
)


def _extract_error_fields(resp: httpx.Response) -> tuple[str | None, str]:
    try:
        body: object = resp.json()
    except ValueError:
        return None, resp.text or f"HTTP {resp.status_code}"
    if isinstance(body, dict):
        mapping = cast(dict[object, object], body)
        code_raw = mapping.get("code")
        detail_raw = mapping.get("detail")
        code = str(code_raw) if isinstance(code_raw, str) else None
        detail = str(detail_raw) if detail_raw is not None else resp.text
        return code, detail
    return None, str(body)


def _raise_for_sync_response(resp: httpx.Response) -> None:
    if 200 <= resp.status_code < 300:
        return
    code, detail = _extract_error_fields(resp)
    if resp.status_code == 401:
        raise ValidationError(detail, code=code or "SYNC_UNAUTHORIZED")
    if resp.status_code == 403:
        raise ValidationError(detail, code=code or "SYNC_FORBIDDEN")
    if resp.status_code in {400, 413, 422, 429}:
        raise ValidationError(detail, code=code or "SYNC_BAD_REQUEST")
    if resp.status_code == 404:
        raise NotFoundError(detail, code=code or "NOT_FOUND")
    if resp.status_code == 409:
        raise ConflictError(detail, code=code or "SYNC_CONFLICT")
    if (
        resp.status_code >= 500
        and code is not None
        and (code.startswith("BLOB_") or code == "DATA_INTEGRITY_ERROR")
    ):
        raise DataIntegrityError(detail, code=code)
    raise RuntimeError(f"Sync host returned HTTP {resp.status_code} ({code or 'ERROR'}): {detail}")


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

    def hello(self) -> SyncHello:
        resp = self._client.get("/sync/v1/hello", headers=self._headers)
        _raise_for_sync_response(resp)
        try:
            wire = SyncHelloWire.model_validate(resp.json())
        except (ValueError, PydanticValidationError) as exc:
            raise ValidationError(
                f"Invalid SyncHello wire payload: {exc}", code="INVALID_WIRE"
            ) from exc
        return wire_to_hello(wire)

    def pull_changes(
        self,
        client_instance_id: InstanceId,
        since_seq: int,
    ) -> SyncChangesBatch:
        resp = self._client.get(
            "/sync/v1/changes",
            params={
                "client_instance_id": str(client_instance_id),
                "since_seq": since_seq,
            },
            headers=self._headers,
        )
        _raise_for_sync_response(resp)
        try:
            wire = SyncChangesBatchWire.model_validate(resp.json())
        except (ValueError, PydanticValidationError) as exc:
            raise ValidationError(
                f"Invalid pull batch wire payload: {exc}", code="INVALID_WIRE"
            ) from exc
        return wire_to_batch(wire)

    def push_changes(self, batch: SyncChangesBatch) -> PushAck:
        resp = self._client.post(
            "/sync/v1/changes",
            json=batch_to_wire(batch).model_dump(),
            headers=self._headers,
        )
        _raise_for_sync_response(resp)
        try:
            wire = PushAckWire.model_validate(resp.json())
        except (ValueError, PydanticValidationError) as exc:
            raise ValidationError(
                f"Invalid push ack wire payload: {exc}", code="INVALID_WIRE"
            ) from exc
        return wire_to_ack(wire)

    def missing_blobs(self, sha256_list: Sequence[Sha256Hex]) -> list[Sha256Hex]:
        payload = MissingBlobsRequest(sha256_list=[str(s) for s in sha256_list]).model_dump()
        resp = self._client.post(
            "/sync/v1/blobs/missing",
            json=payload,
            headers=self._headers,
        )
        _raise_for_sync_response(resp)
        try:
            wire = MissingBlobsResponse.model_validate(resp.json())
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
            headers=self._headers,
        ) as resp:
            if resp.status_code == 404:
                resp.read()
                code, _detail = _extract_error_fields(resp)
                if code == "BLOB_NOT_FOUND":
                    return None
                _raise_for_sync_response(resp)
            if not (200 <= resp.status_code < 300):
                resp.read()
                _raise_for_sync_response(resp)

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
            headers=self._headers,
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
            headers={**self._headers, "Content-Type": "application/octet-stream"},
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

    def finalize_blob_upload(self, sha256: Sha256Hex) -> None:
        checked = validate_sha256(str(sha256))
        resp = self._client.post(
            f"/sync/v1/blobs/{checked}/finalize",
            headers=self._headers,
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
