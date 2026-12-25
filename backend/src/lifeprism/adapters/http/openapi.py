from __future__ import annotations

import copy
import json
from typing import Any, cast

from fastapi import FastAPI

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
    ("SyncRequestStatus", "requested_at"): {
        "format": "date-time",
        "x-timezone": "UTC",
        "description": "Canonical 27-char UTC timestamp (YYYY-MM-DDTHH:MM:SS.ffffffZ).",
    },
    ("SyncRequestStatus", "expires_at"): {
        "format": "date-time",
        "x-timezone": "UTC",
        "description": "Canonical 27-char UTC timestamp (YYYY-MM-DDTHH:MM:SS.ffffffZ).",
    },
    ("SyncRequestStatus", "completed_at"): {
        "format": "date-time",
        "x-timezone": "UTC",
        "description": "Nullable canonical 27-char UTC timestamp (YYYY-MM-DDTHH:MM:SS.ffffffZ).",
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
                    f"Duplicate operationId {op_id!r} on {seen[op_id]} and {(path, method_lower)}"
                )
            seen[op_id] = (path, method_lower)

    return raw_schema


def export_canonical_local_openapi_json(app: FastAPI) -> str:
    """Serialize the canonical Local API OpenAPI schema as deterministic sorted JSON (LF)."""
    schema = build_canonical_local_openapi(app)
    return json.dumps(schema, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
