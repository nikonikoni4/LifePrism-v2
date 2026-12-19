from __future__ import annotations

import copy
import json
from typing import Any, cast

from fastapi import FastAPI

# Known media routes where FastAPI shares a single handler across GET & HEAD, causing duplicate
# default operationIds. We normalize ONLY this exact known set deterministically and fail loudly
# if any new duplicate operationId appears anywhere in the Local API.
_KNOWN_MEDIA_OPERATION_IDS: dict[tuple[str, str], str] = {
    ("/api/v1/media/blobs/{sha256}", "get"): "get_blob_by_hash",
    ("/api/v1/media/blobs/{sha256}", "head"): "head_blob_by_hash",
    ("/api/v1/media/{attachment_id}/content", "get"): "get_media_content",
    ("/api/v1/media/{attachment_id}/content", "head"): "head_media_content",
}

_KNOWN_MEDIA_DUPLICATE_GROUPS: frozenset[frozenset[tuple[str, str]]] = frozenset(
    {
        frozenset(
            {
                ("/api/v1/media/blobs/{sha256}", "get"),
                ("/api/v1/media/blobs/{sha256}", "head"),
            }
        ),
        frozenset(
            {
                ("/api/v1/media/{attachment_id}/content", "get"),
                ("/api/v1/media/{attachment_id}/content", "head"),
            }
        ),
    }
)

_HTTP_METHODS = frozenset({"get", "put", "post", "delete", "options", "head", "patch", "trace"})


def _as_str_dict(value: object) -> dict[str, object] | None:
    if not isinstance(value, dict):
        return None
    raw = cast(dict[object, object], value)
    return {str(k): v for k, v in raw.items()}


_UTC_FIELD_OVERRIDES: dict[tuple[str, str], dict[str, str]] = {
    ("ClassificationItem", "started_at"): {"format": "date-time", "x-timezone": "UTC"},
    ("ClassificationItem", "retry_at"): {"format": "date-time", "x-timezone": "UTC"},
    ("ClassificationRun", "started_at"): {"format": "date-time", "x-timezone": "UTC"},
    ("ClassificationState", "last_checked"): {"format": "date-time", "x-timezone": "UTC"},
    ("ActivityEntry", "started_at"): {
        "format": "date-time",
        "x-timezone": "UTC",
        "description": "Canonical 27-char UTC timestamp (YYYY-MM-DDTHH:MM:SS.ffffffZ).",
    },
    ("ActivityEntry", "ended_at"): {
        "format": "date-time",
        "x-timezone": "UTC",
        "description": "Canonical 27-char UTC timestamp (YYYY-MM-DDTHH:MM:SS.ffffffZ).",
    },
    ("Turn", "created_at"): {
        "format": "date-time",
        "x-timezone": "UTC",
        "description": "Canonical 27-char UTC timestamp (YYYY-MM-DDTHH:MM:SS.ffffffZ).",
    },
    ("SyncEvent", "at"): {
        "format": "date-time",
        "x-timezone": "UTC",
        "description": "Canonical 27-char UTC timestamp (YYYY-MM-DDTHH:MM:SS.ffffffZ).",
    },
    ("PairingImage", "expires_at"): {
        "format": "date-time",
        "x-timezone": "UTC",
        "description": "Canonical 27-char UTC timestamp (YYYY-MM-DDTHH:MM:SS.ffffffZ).",
    },
}


def _apply_domain_time_schema_metadata(schema: dict[str, Any]) -> None:
    """Attach canonical UTC OpenAPI metadata onto pure-domain dataclass schemas."""
    components = _as_str_dict(schema.get("components"))
    if components is None:
        return
    schemas = _as_str_dict(components.get("schemas"))
    if schemas is None:
        return
    for (model_name, field_name), meta in _UTC_FIELD_OVERRIDES.items():
        model = schemas.get(model_name)
        if not isinstance(model, dict):
            continue
        model_dict = cast(dict[str, object], model)
        props = model_dict.get("properties")
        if not isinstance(props, dict):
            continue
        props_dict = cast(dict[str, object], props)
        prop = props_dict.get(field_name)
        if isinstance(prop, dict):
            cast(dict[str, object], prop).update(meta)


def build_canonical_local_openapi(app: FastAPI) -> dict[str, Any]:
    """Export a deterministic Local API OpenAPI dict with strictly unique operationIds."""
    raw_schema: dict[str, Any] = copy.deepcopy(app.openapi())
    _apply_domain_time_schema_metadata(raw_schema)
    raw_paths = raw_schema.get("paths")
    if not isinstance(raw_paths, dict):
        raise ValueError("Generated OpenAPI schema is missing a valid 'paths' object")
    paths = cast(dict[str, object], raw_paths)

    raw_duplicates: dict[str, list[tuple[str, str]]] = {}
    seen_raw: dict[str, list[tuple[str, str]]] = {}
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
            if isinstance(op_id, str):
                seen_raw.setdefault(op_id, []).append((path, method_lower))
    for op_id, locations in seen_raw.items():
        if len(locations) > 1:
            raw_duplicates[op_id] = sorted(locations)

    actual_dup_groups = frozenset(frozenset(locs) for locs in raw_duplicates.values())
    if actual_dup_groups != _KNOWN_MEDIA_DUPLICATE_GROUPS:
        unexpected = {loc for locs in raw_duplicates.values() for loc in locs} - set(
            _KNOWN_MEDIA_OPERATION_IDS.keys()
        )
        missing_groups = _KNOWN_MEDIA_DUPLICATE_GROUPS - actual_dup_groups
        raise ValueError(
            "OpenAPI duplicate operationId set drifted from expected known media duplicate groups: "
            f"unexpected={sorted(unexpected)}, missing_groups={sorted(sorted(g) for g in missing_groups)}"
        )

    for (path, method), stable_id in _KNOWN_MEDIA_OPERATION_IDS.items():
        raw_path_item = paths.get(path)
        if not isinstance(raw_path_item, dict):
            raise ValueError(
                f"Expected known media route {method.upper()} {path} missing from OpenAPI schema"
            )
        mutable_path_item = cast(dict[str, object], raw_path_item)
        raw_op = mutable_path_item.get(method)
        if not isinstance(raw_op, dict):
            raise ValueError(
                f"Expected known media route {method.upper()} {path} missing from OpenAPI schema"
            )
        mutable_op = cast(dict[str, object], raw_op)
        mutable_op["operationId"] = stable_id

    final_seen: dict[str, tuple[str, str]] = {}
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
            if op_id in final_seen:
                raise ValueError(
                    f"Duplicate final operationId {op_id!r} on {final_seen[op_id]} and "
                    f"{(path, method_lower)}"
                )
            final_seen[op_id] = (path, method_lower)

    return raw_schema


def export_canonical_local_openapi_json(app: FastAPI) -> str:
    """Serialize the canonical Local API OpenAPI schema as deterministic sorted JSON (LF)."""
    schema = build_canonical_local_openapi(app)
    return json.dumps(schema, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
