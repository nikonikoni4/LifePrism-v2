from __future__ import annotations

import copy
import json
from typing import Any, cast

from fastapi import FastAPI

from lifeprism.adapters.sync.wire import SyncChangesPageWire
from lifeprism.contexts.sync.domain import (
    DEFAULT_BLOB_CHUNK_BYTES,
    DEFAULT_CHANGES_PAGE_BYTES,
    DEFAULT_MAX_BLOB_BYTES,
    DEFAULT_MAX_CLOCK_SKEW_SECONDS,
    MAX_BLOB_CHUNK_BYTES,
    MAX_CHANGES_PAGE_BYTES,
    MAX_CHANGES_PAYLOAD_BYTES,
    MAX_MISSING_BLOBS_BATCH,
    MAX_PULL_PAGES_PER_ROUND,
    MAX_PUSH_PAGES_PER_ROUND,
    MAX_SYNC_ROUNDS,
    MDNS_SERVICE_TYPE,
    MIN_CHANGES_PAGE_BYTES,
    SYNC_PROTOCOL_HEADER,
    SYNC_PROTOCOL_VERSION,
)

_HTTP_METHODS = frozenset({"get", "put", "post", "delete", "options", "head", "patch", "trace"})

_UTC_FIELD_METADATA: dict[tuple[str, str], dict[str, str]] = {
    ("PairClaimResponse", "created_at"): {
        "format": "date-time",
        "x-timezone": "UTC",
        "description": "Canonical 27-char UTC timestamp (YYYY-MM-DDTHH:MM:SS.ffffffZ).",
    },
    ("SyncHelloWire", "server_time_utc"): {
        "format": "date-time",
        "x-timezone": "UTC",
        "description": "Host wall clock in canonical 27-char UTC format for skew guard.",
    },
    ("SyncRowWire", "created_at"): {
        "format": "date-time",
        "x-timezone": "UTC",
        "description": "Canonical 27-char UTC timestamp (YYYY-MM-DDTHH:MM:SS.ffffffZ).",
    },
    ("SyncRowWire", "updated_at"): {
        "format": "date-time",
        "x-timezone": "UTC",
        "description": "Canonical 27-char HLC UTC timestamp (YYYY-MM-DDTHH:MM:SS.ffffffZ).",
    },
    ("SyncRowWire", "deleted_at"): {
        "format": "date-time",
        "x-timezone": "UTC",
        "description": "Nullable canonical 27-char HLC UTC tombstone timestamp.",
    },
    ("RecordTypeDependencyHintWire", "type_updated_at"): {
        "format": "date-time",
        "x-timezone": "UTC",
        "description": "Canonical 27-char UTC updated_at of the sender's parent record type.",
    },
    ("RecordTypeDependencyHintWire", "type_deleted_at"): {
        "format": "date-time",
        "x-timezone": "UTC",
        "description": "Nullable canonical 27-char UTC deleted_at of the sender's parent record type.",
    },
    ("SyncRequestOffer", "requested_at"): {
        "format": "date-time",
        "x-timezone": "UTC",
        "description": "Canonical 27-char UTC timestamp when Windows requested sync.",
    },
    ("SyncRequestOffer", "expires_at"): {
        "format": "date-time",
        "x-timezone": "UTC",
        "description": "Canonical 27-char UTC deadline for picking up the sync request.",
    },
    ("SyncRequestStatus", "requested_at"): {
        "format": "date-time",
        "x-timezone": "UTC",
        "description": "Canonical 27-char UTC timestamp when Windows requested sync.",
    },
    ("SyncRequestStatus", "expires_at"): {
        "format": "date-time",
        "x-timezone": "UTC",
        "description": "Canonical 27-char UTC deadline for picking up the sync request.",
    },
    ("SyncRequestStatus", "completed_at"): {
        "format": "date-time",
        "x-timezone": "UTC",
        "description": "Nullable canonical 27-char UTC timestamp when the sync request finished.",
    },
}


def _as_str_dict(value: object) -> dict[str, object] | None:
    if not isinstance(value, dict):
        return None
    raw = cast(dict[object, object], value)
    return {str(k): v for k, v in raw.items()}


def _build_transport_extension() -> dict[str, object]:
    """Build machine-readable LAN transport, QR pairing, mDNS, and error envelope contract."""
    return {
        "protocol_version": SYNC_PROTOCOL_VERSION,
        "protocol_header": SYNC_PROTOCOL_HEADER,
        "tls": {
            "required": True,
            "pinning": "leaf_der_sha256_lowercase_hex",
            "host_verification": "pinned_leaf_fingerprint",
        },
        "auth": {
            "scheme": "Bearer",
            "header": "Authorization",
            "token_binding": "strict_per_peer_instance_id",
            "unauthenticated_routes": ["POST /sync/v1/pair/claim"],
        },
        "mdns": {
            "service_type": MDNS_SERVICE_TYPE,
            "bonjour_info_plist_service": "_lifeprism-sync._tcp",
            "txt_record": {
                "v": f"ASCII decimal protocol version (must equal '{SYNC_PROTOCOL_VERSION}')",
                "id": "Host instance_id (printable ASCII, e.g. win#0123456789ab)",
                "fp": "64-char lowercase hex SHA-256 of leaf TLS cert DER",
                "tls": "Must be '1'",
            },
        },
        "qr_pairing_payload": {
            "type": "object",
            "required": ["pair_code"],
            "properties": {
                "url": {"type": ["string", "null"], "format": "uri", "scheme": "https"},
                "pair_code": {"type": "string", "minLength": 1, "maxLength": 256},
                "cert_fingerprint": {"type": ["string", "null"], "pattern": "^[0-9a-f]{64}$"},
                "host_instance_id": {"type": ["string", "null"], "minLength": 1, "maxLength": 128},
            },
        },
        "limits": {
            "max_sync_rounds": MAX_SYNC_ROUNDS,
            "max_clock_skew_seconds": DEFAULT_MAX_CLOCK_SKEW_SECONDS,
            "default_changes_page_bytes": DEFAULT_CHANGES_PAGE_BYTES,
            "min_changes_page_bytes": MIN_CHANGES_PAGE_BYTES,
            "max_changes_page_bytes": MAX_CHANGES_PAGE_BYTES,
            "max_changes_payload_bytes": MAX_CHANGES_PAYLOAD_BYTES,
            "max_pull_pages_per_round": MAX_PULL_PAGES_PER_ROUND,
            "max_push_pages_per_round": MAX_PUSH_PAGES_PER_ROUND,
            "default_blob_chunk_bytes": DEFAULT_BLOB_CHUNK_BYTES,
            "max_blob_chunk_bytes": MAX_BLOB_CHUNK_BYTES,
            "default_max_blob_bytes": DEFAULT_MAX_BLOB_BYTES,
            "max_missing_blobs_batch": MAX_MISSING_BLOBS_BATCH,
            "route_body_limits_bytes": {
                "POST /sync/v1/pair/claim": 4 * 1024,
                "POST /sync/v1/device-profile": 4 * 1024,
                **{
                    f"POST /sync/v1/s3-config-transfers/{action}": 4096
                    for action in ("create", "claim", "decline", "confirm")
                },
                "POST /sync/v1/provider-transfers/claim": 4 * 1024,
                "POST /sync/v1/provider-transfers/decline": 4 * 1024,
                "POST /sync/v1/provider-transfers/confirm": 4 * 1024,
                "POST /sync/v1/sync-requests/complete": 4 * 1024,
                "POST /sync/v1/blobs/missing": 1 * 1024 * 1024,
                "POST /sync/v1/changes": MAX_CHANGES_PAYLOAD_BYTES,
                "PUT /sync/v1/blobs/{sha256}/chunks": MAX_BLOB_CHUNK_BYTES,
            },
            "pair_claim_rate_limit": {"max_failures": 20, "window_seconds": 60},
        },
        "error_envelope": {
            "type": "object",
            "required": ["code", "detail"],
            "properties": {
                "code": {"type": "string"},
                "detail": {"description": "Human-readable error message or validation list"},
                "table": {"type": "string", "description": "Present on PAYLOAD_TOO_LARGE"},
                "pk": {"type": "string", "description": "Present on PAYLOAD_TOO_LARGE"},
                "sync_seq": {"type": "integer", "description": "Present on PAYLOAD_TOO_LARGE"},
                "limit_bytes": {"type": "integer", "description": "Present on PAYLOAD_TOO_LARGE"},
            },
        },
        "error_codes": {
            "400": [
                "INVALID_CONTENT_LENGTH",
                "INVALID_PAGE_LIMIT",
                "INVALID_SHA256",
                "INVALID_SYNC_ROW",
                "UNREFERENCED_BLOB",
                "BLOB_OFFSET_OUT_OF_RANGE",
                "BLOB_CHUNK_EMPTY",
                "IMMUTABLE_FIELD_VIOLATION",
                "WINDOWS_ONLY_TABLE",
                "VALIDATION_ERROR",
            ],
            "401": ["SYNC_UNAUTHORIZED", "INVALID_PAIRING_CODE"],
            "403": ["PEER_INSTANCE_MISMATCH"],
            "404": ["BLOB_NOT_FOUND", "NOT_FOUND"],
            "409": [
                "UNSUPPORTED_SYNC_PROTOCOL",
                "SYNC_TABLES_MISMATCH",
                "CLOCK_SKEW_TOO_LARGE",
                "PEER_SEQ_REGRESSED",
                "SYNC_IN_PROGRESS",
                "CONFLICT",
            ],
            "413": ["PAYLOAD_TOO_LARGE", "BLOB_TOO_LARGE", "BLOB_CHUNK_TOO_LARGE"],
            "422": ["REQUEST_VALIDATION_ERROR"],
            "429": ["PAIRING_RATE_LIMITED"],
            "500": ["DATA_INTEGRITY_ERROR"],
        },
    }


def _enrich_sync_openapi(schema: dict[str, Any]) -> None:
    """Attach explicit schemas for raw-Response routes, headers, and UTC metadata."""
    components = cast(dict[str, Any], schema.setdefault("components", {}))
    schemas = cast(dict[str, Any], components.setdefault("schemas", {}))

    # Include SyncChangesPageWire (returned via raw JSON Response to avoid re-parsing 8 MiB pages).
    page_schema = SyncChangesPageWire.model_json_schema(ref_template="#/components/schemas/{model}")
    defs = page_schema.pop("$defs", None)
    if isinstance(defs, dict):
        for name, sub in cast(dict[str, object], defs).items():
            schemas.setdefault(name, sub)
    schemas["SyncChangesPageWire"] = page_schema

    for (model_name, field_name), meta in _UTC_FIELD_METADATA.items():
        model = schemas.get(model_name)
        if not isinstance(model, dict):
            continue
        props = cast(dict[str, Any], model).get("properties")
        if not isinstance(props, dict):
            continue
        prop = cast(dict[str, Any], props).get(field_name)
        if isinstance(prop, dict):
            cast(dict[str, Any], prop).update(meta)

    paths = cast(dict[str, Any], schema.get("paths", {}))
    pull_op = cast(dict[str, Any], paths.get("/sync/v1/changes", {}).get("get", {}))
    if pull_op:
        responses = cast(dict[str, Any], pull_op.setdefault("responses", {}))
        responses["200"] = {
            "description": "Bounded k-way Sync v3 changes page ordered by global sync_seq ASC.",
            "headers": {
                "Cache-Control": {"schema": {"type": "string", "const": "no-store"}},
            },
            "content": {
                "application/json": {"schema": {"$ref": "#/components/schemas/SyncChangesPageWire"}}
            },
        }

    dl_op = cast(dict[str, Any], paths.get("/sync/v1/blobs/{sha256}/chunks", {}).get("get", {}))
    if dl_op:
        responses = cast(dict[str, Any], dl_op.setdefault("responses", {}))
        responses["200"] = {
            "description": "Raw immutable verified blob byte slice.",
            "headers": {
                "X-Blob-Sha256": {"schema": {"type": "string", "pattern": "^[0-9a-f]{64}$"}},
                "X-Blob-Offset": {"schema": {"type": "integer", "minimum": 0}},
                "X-Blob-Total-Size": {"schema": {"type": "integer", "minimum": 1}},
                "X-Blob-EOF": {"schema": {"type": "string", "enum": ["true", "false"]}},
                "Cache-Control": {"schema": {"type": "string", "const": "no-store"}},
            },
            "content": {
                "application/octet-stream": {
                    "schema": {"type": "string", "format": "binary"},
                }
            },
        }

    ul_op = cast(dict[str, Any], paths.get("/sync/v1/blobs/{sha256}/chunks", {}).get("put", {}))
    if ul_op:
        ul_op["requestBody"] = {
            "required": True,
            "description": "Contiguous binary chunk bytes (1 .. max_blob_chunk_bytes).",
            "content": {
                "application/octet-stream": {
                    "schema": {"type": "string", "format": "binary"},
                }
            },
        }

    schema["x-lifeprism-sync-transport"] = _build_transport_extension()


def build_canonical_sync_openapi(app: FastAPI) -> dict[str, Any]:
    """Export a deterministic LAN Sync Host OpenAPI dict without enabling LAN /openapi.json."""
    raw_schema: dict[str, Any] = copy.deepcopy(app.openapi())
    _enrich_sync_openapi(raw_schema)

    raw_paths = raw_schema.get("paths")
    if not isinstance(raw_paths, dict):
        raise ValueError("Generated Sync OpenAPI schema is missing a valid 'paths' object")
    paths = cast(dict[str, object], raw_paths)

    seen: dict[str, tuple[str, str]] = {}
    for path, raw_path_item in paths.items():
        path_item = _as_str_dict(raw_path_item)
        if path_item is None:
            continue
        for method, raw_operation in path_item.items():
            method_lower = method.lower()
            operation = _as_str_dict(raw_operation)
            if method_lower not in _HTTP_METHODS or operation is None:
                continue
            op_id = operation.get("operationId")
            if not isinstance(op_id, str) or not op_id.strip():
                raise ValueError(f"Missing operationId for {method_lower.upper()} {path}")
            if op_id in seen:
                raise ValueError(
                    f"Duplicate Sync OpenAPI operationId {op_id!r} on {seen[op_id]} and "
                    f"{(path, method_lower)}"
                )
            seen[op_id] = (path, method_lower)

    return raw_schema


def export_canonical_sync_openapi_json(app: FastAPI) -> str:
    """Serialize the canonical LAN Sync OpenAPI schema as deterministic sorted JSON (LF)."""
    schema = build_canonical_sync_openapi(app)
    return json.dumps(schema, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
