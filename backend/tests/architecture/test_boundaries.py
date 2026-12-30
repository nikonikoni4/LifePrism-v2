from __future__ import annotations

import ast
import os
import re
import sqlite3
import subprocess
import sys
from pathlib import Path

from lifeprism.bootstrap import AppContainer
from lifeprism.infra.config import Settings
from lifeprism.infra.db import Database

SRC_ROOT = Path(__file__).resolve().parents[2] / "src" / "lifeprism"

FORBIDDEN_DOMAIN_PACKAGES = frozenset(
    {
        "fastapi",
        "starlette",
        "pydantic",
        "sqlite3",
        "aiosqlite",
        "sqlalchemy",
        "litellm",
        "openai",
        "httpx",
        "httpcore",
        "uvicorn",
        "cryptography",
        "zeroconf",
        "importlib",
        "botocore",
        "boto3",
    }
)
FORBIDDEN_PURE_LAYER_PACKAGES = frozenset(
    {
        "os",
        "pathlib",
        "shutil",
        "subprocess",
        "socket",
        "io",
        "tempfile",
        "time",
        "http",
        "urllib",
        "asyncio",
        "ssl",
        "aiohttp",
        "requests",
        "websockets",
        "zeroconf",
        "cryptography",
        "httpcore",
        "uvicorn",
        "botocore",
        "boto3",
    }
)
FORBIDDEN_CONTEXT_INFRA_PACKAGES = frozenset(
    {
        "fastapi",
        "starlette",
        "pydantic",
        "httpx",
        "httpcore",
        "uvicorn",
        "http",
        "urllib",
        "socket",
        "ssl",
        "aiohttp",
        "requests",
        "websockets",
        "zeroconf",
        "cryptography",
        "openai",
        "litellm",
        "sqlalchemy",
        "botocore",
        "boto3",
    }
)
FORBIDDEN_ADAPTER_DB_PACKAGES = frozenset({"sqlite3", "aiosqlite", "sqlalchemy"})
ALLOWED_CONTEXT_LAYERS = frozenset({"domain", "application", "infra"})
_FORBIDDEN_WALL_CLOCK_ATTRS = frozenset({"fromtimestamp", "utcfromtimestamp", "utcnow"})
_FORBIDDEN_DATETIME_NOW_ATTRS = frozenset({"now", "today"})
_FORBIDDEN_SYNC_BUSINESS_TOKENS = (
    "diary",
    "media_attachments",
    "mood",
    "habit",
)
LLM_ALLOWED_PREFIXES = (
    "lifeprism.infra.llm",
    "lifeprism.infra.asr",
    "lifeprism.contexts.activity.application",
    "lifeprism.contexts.memory",
    "lifeprism.adapters.agent",
    "lifeprism.bootstrap",
)
BOTOCORE_ALLOWED_PREFIXES = ("lifeprism.adapters.sync",)
# Tables explicitly scoped to a single local device (never synced across Windows <-> iOS).
LOCAL_ONLY_TABLES = frozenset(
    {
        "habit_receipts",
        "schema_migrations",
        "local_meta",
        "sync_peer_cursors",
        "sync_paired_peers",
        "sync_known_devices",
        "sync_inbound_watermarks",
        "mobile_type_creations",
        "accepted_mobile_type_creations",
        "local_placeholder_seeds",
        "sync_deferred_rows",
        "sync_publish_outbox",
        "s3_sync_state",
        "s3_roster_checkpoints",
        "s3_device_cursors",
        "s3_outbox_commits",
        "s3_blob_tasks",
        "s3_blob_pins",
        "s3_uploaded_blobs",
        "s3_backup_verifications",
        "s3_restore_state",
        "s3_snapshot_state",
        "s3_snapshot_publish_intents",
        "s3_handover_intents",
        "diary_file_mirror_state",
        "diary_mirror_outbox",
        "screen_captures",
        "activity_mappings",
        "activity_descriptions",
        "activity_queue",
        "classification_runs",
        "classification_run_items",
        "classification_model_calls",
        "chat_sessions",
        "chat_turns",
        "chat_runs",
        "chat_diagnostics",
        "chat_tool_calls",
        "chat_record_actions",
    }
)
# Mandatory sync columns for every syncable table: col_name -> (sqlite_type, must_be_not_null)
REQUIRED_SYNC_COLUMNS: dict[str, tuple[str, bool]] = {
    "created_at": ("TEXT", True),
    "updated_at": ("TEXT", True),
    "updated_by": ("TEXT", True),
    "deleted_at": ("TEXT", False),
    "received_from_peer": ("TEXT", False),
    "sync_seq": ("INTEGER", True),
}

_AUTOINCREMENT_RE = re.compile(r"\bAUTOINCREMENT\b", re.IGNORECASE)
_FORBIDDEN_SQL_TIME_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    (
        re.compile(r"\bCURRENT_TIMESTAMP\b", re.IGNORECASE),
        "SQL must not use CURRENT_TIMESTAMP (produces space-separated second-precision UTC)",
    ),
    (
        re.compile(r"\b(?:datetime|date|time|strftime)\s*\(\s*['\"]now['\"]", re.IGNORECASE),
        "SQL must not call SQLite 'now' clock functions (inject ClockPort / format_utc_us)",
    ),
    (
        re.compile(r"['\"]localtime['\"]", re.IGNORECASE),
        "SQL must not use SQLite 'localtime' modifier (DB stores canonical UTC only)",
    ),
    (
        re.compile(
            r"\b(?:date|strftime)\s*\(\s*(?:[a-z_][a-z0-9_]*\.)?[a-z_][a-z0-9_]*_at\b",
            re.IGNORECASE,
        ),
        "SQL must not group/truncate UTC *_at columns with date()/strftime() (breaks non-UTC local days)",
    ),
    (
        re.compile(
            r"\bsubstr\s*\(\s*(?:[a-z_][a-z0-9_]*\.)?[a-z_][a-z0-9_]*_at\s*,",
            re.IGNORECASE,
        ),
        "SQL must not slice UTC *_at columns with substr() (breaks non-UTC local days)",
    ),
)
_WALL_CLOCK_ALLOWED_MODULES = frozenset({"lifeprism.shared.time"})
# Frozen list of legacy tables created in migrations 0001..0012 before strict GLOB checks were
# standardized; any NEW table introduced in future migrations must declare a 27-char canonical UTC
# GLOB CHECK constraint on every *_at column.
_LEGACY_TABLES_WITHOUT_STRICT_UTC_GLOB = frozenset(
    {
        "schema_migrations",
        "local_meta",
        "sync_peer_cursors",
        "sync_paired_peers",
        "diary",
        "diary_conflict_copies",
        "diary_file_mirror_state",
        "diary_mirror_outbox",
        "media_attachments",
        "mood_entries",
        "mood_words",
        "mood_factors",
        "core_values",
        "value_scenarios",
        "value_filaments",
        "commitments",
        "custom_record_types",
        "custom_records",
        "window_activity",
        "screen_captures",
        "activity_mappings",
        "activity_descriptions",
        "activity_queue",
        "activity_reviews",
        "chat_sessions",
        "chat_turns",
        "chat_runs",
    }
)
_CANONICAL_UTC_GLOB_SNIPPET = "????-??-??T??:??:??.??????Z"
_SQL_KEYWORDS_HINT_RE = re.compile(
    r"\b(?:SELECT|INSERT|UPDATE|DELETE|CREATE\s+TABLE|ALTER\s+TABLE|WHERE|GROUP\s+BY)\b",
    re.IGNORECASE,
)


def _iter_python_modules() -> list[tuple[str, Path, bool]]:
    modules: list[tuple[str, Path, bool]] = []
    for path in sorted(SRC_ROOT.rglob("*.py")):
        rel = path.relative_to(SRC_ROOT.parent).with_suffix("")
        parts = list(rel.parts)
        is_init = parts[-1] == "__init__"
        if is_init:
            parts.pop()
        modules.append((".".join(parts), path, is_init))
    return modules


def _matches_prefix(mod: str, prefix: str) -> bool:
    return mod == prefix or mod.startswith(prefix + ".")


def _matches_any_prefix(mod: str, prefixes: tuple[str, ...]) -> bool:
    return any(_matches_prefix(mod, p) for p in prefixes)


def _top_package(mod: str) -> str:
    return mod.split(".", 1)[0]


def _resolve_relative_base(
    mod_name: str,
    is_package_init: bool,
    level: int,
    node_module: str | None,
) -> str:
    pkg_parts = mod_name.split(".") if is_package_init else mod_name.split(".")[:-1]
    up = level - 1
    if up > len(pkg_parts):
        return node_module or ""
    anchor = pkg_parts[: len(pkg_parts) - up] if up > 0 else pkg_parts
    if node_module:
        return ".".join([*anchor, node_module])
    return ".".join(anchor)


def _extract_imports_and_dynamic(
    tree: ast.AST,
    mod_name: str,
    is_package_init: bool,
) -> tuple[set[str], list[str]]:
    imported: set[str] = set()
    dynamic_calls: list[str] = []

    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for alias in node.names:
                imported.add(alias.name)
        elif isinstance(node, ast.ImportFrom):
            base = (
                _resolve_relative_base(mod_name, is_package_init, node.level, node.module)
                if node.level > 0
                else (node.module or "")
            )
            if base:
                imported.add(base)
            for alias in node.names:
                if alias.name == "*":
                    continue
                candidate = f"{base}.{alias.name}" if base else alias.name
                imported.add(candidate)
        elif isinstance(node, ast.Call):
            if isinstance(node.func, ast.Name) and node.func.id == "__import__":
                dynamic_calls.append("__import__")
            elif isinstance(node.func, ast.Attribute) and node.func.attr == "import_module":
                dynamic_calls.append("import_module")

    return imported, dynamic_calls


def _check_db_rollback_catches_base_exception(tree: ast.AST, mod_name: str) -> list[str]:
    """Ensure every ROLLBACK error handler in infra/db catches BaseException (e.g. CancelledError)."""
    violations: list[str] = []
    for node in ast.walk(tree):
        if not isinstance(node, ast.Try):
            continue
        for handler in node.handlers:
            has_rollback = any(
                isinstance(sub, ast.Constant)
                and isinstance(sub.value, str)
                and "ROLLBACK" in sub.value.upper()
                for sub in ast.walk(handler)
            )
            if not has_rollback:
                continue
            catches_base = handler.type is None or (
                isinstance(handler.type, ast.Name) and handler.type.id == "BaseException"
            )
            if not catches_base:
                violations.append(
                    f"{mod_name}:{handler.lineno} ROLLBACK handler must catch BaseException "
                    f"(so asyncio.CancelledError cannot wedge SQLite transactions)"
                )
    return violations


def _check_forbidden_wall_clock_calls(tree: ast.AST, mod_name: str) -> list[str]:
    """Forbid direct wall-clock / unsafe fromtimestamp calls in domain/application layers."""
    violations: list[str] = []
    for node in ast.walk(tree):
        if not isinstance(node, ast.Call):
            continue
        func = node.func
        if isinstance(func, ast.Attribute):
            if func.attr in _FORBIDDEN_WALL_CLOCK_ATTRS:
                violations.append(
                    f"{mod_name}:{node.lineno} must not call .{func.attr}() directly "
                    f"(use ClockPort or shared.epoch_ns_to_utc)"
                )
            elif func.attr in _FORBIDDEN_DATETIME_NOW_ATTRS and (
                (isinstance(func.value, ast.Name) and func.value.id in {"datetime", "date"})
                or (
                    isinstance(func.value, ast.Attribute)
                    and func.value.attr in {"datetime", "date"}
                )
            ):
                owner = func.value.id if isinstance(func.value, ast.Name) else func.value.attr
                violations.append(
                    f"{mod_name}:{node.lineno} must not call {owner}.{func.attr}() "
                    f"(inject ClockPort instead)"
                )
    return violations


def _check_sync_is_business_agnostic(tree: ast.AST, mod_name: str) -> list[str]:
    """Enforce OCP: contexts/sync/ must never hardcode concrete business context/table names."""
    violations: list[str] = []

    def _has_forbidden_token(text: str) -> str | None:
        lower = text.lower()
        for token in _FORBIDDEN_SYNC_BUSINESS_TOKENS:
            if token in lower:
                return token
        return None

    docstring_nodes: set[int] = set()
    for node in ast.walk(tree):
        if (
            isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef))
            and node.body
            and isinstance(node.body[0], ast.Expr)
            and isinstance(node.body[0].value, ast.Constant)
            and isinstance(node.body[0].value.value, str)
        ):
            docstring_nodes.add(id(node.body[0].value))

    for node in ast.walk(tree):
        if isinstance(node, (ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)):
            tok = _has_forbidden_token(node.name)
            if tok is not None:
                violations.append(
                    f"{mod_name}:{node.lineno} sync symbol {node.name!r} hardcodes business "
                    f"context token {tok!r} (violates sync OCP)"
                )
        elif isinstance(node, ast.arg):
            tok = _has_forbidden_token(node.arg)
            if tok is not None:
                violations.append(
                    f"{mod_name}:{node.lineno} sync arg {node.arg!r} hardcodes business "
                    f"context token {tok!r} (violates sync OCP)"
                )
        elif isinstance(node, ast.Name):
            tok = _has_forbidden_token(node.id)
            if tok is not None:
                violations.append(
                    f"{mod_name}:{node.lineno} sync identifier {node.id!r} hardcodes business "
                    f"context token {tok!r} (violates sync OCP)"
                )
        elif isinstance(node, ast.Attribute):
            tok = _has_forbidden_token(node.attr)
            if tok is not None:
                violations.append(
                    f"{mod_name}:{node.lineno} sync attribute .{node.attr} hardcodes business "
                    f"context token {tok!r} (violates sync OCP)"
                )
        elif (
            isinstance(node, ast.Constant)
            and isinstance(node.value, str)
            and id(node) not in docstring_nodes
        ):
            tok = _has_forbidden_token(node.value)
            if tok is not None:
                violations.append(
                    f"{mod_name}:{node.lineno} sync string literal {node.value!r} hardcodes "
                    f"business context token {tok!r} (violates sync OCP)"
                )
    return violations


_HTTPX_ALL_CALLS = frozenset(
    {
        "Client",
        "AsyncClient",
        "HTTPTransport",
        "AsyncHTTPTransport",
        "get",
        "post",
        "put",
        "patch",
        "delete",
        "head",
        "options",
        "request",
        "stream",
    }
)
_HTTPX_CLIENT_CALLS = frozenset(
    {
        "Client",
        "AsyncClient",
        "get",
        "post",
        "put",
        "patch",
        "delete",
        "head",
        "options",
        "request",
        "stream",
    }
)
_TLS_PINNING_MODULE = "lifeprism.adapters.sync.tls"


def _extract_alias_maps(tree: ast.AST) -> tuple[dict[str, str], dict[str, tuple[str, str]]]:
    """Map local aliases to (top_module) and (module, symbol) for robust AST security checks."""
    mod_aliases: dict[str, str] = {}
    sym_aliases: dict[str, tuple[str, str]] = {}
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for alias in node.names:
                local = alias.asname or alias.name
                mod_aliases[local] = alias.name
        elif isinstance(node, ast.ImportFrom) and node.level == 0 and node.module:
            for alias in node.names:
                if alias.name == "*":
                    continue
                local = alias.asname or alias.name
                sym_aliases[local] = (node.module, alias.name)
    return mod_aliases, sym_aliases


def _resolve_call_target(
    func: ast.expr,
    mod_aliases: dict[str, str],
    sym_aliases: dict[str, tuple[str, str]],
) -> tuple[str, str] | None:
    if isinstance(func, ast.Attribute) and isinstance(func.value, ast.Name):
        resolved_mod = mod_aliases.get(func.value.id, func.value.id)
        return (resolved_mod, func.attr)
    if isinstance(func, ast.Name) and func.id in sym_aliases:
        return sym_aliases[func.id]
    return None


def _check_adapter_security_ast(tree: ast.AST, mod_name: str) -> list[str]:
    """Enforce adapter security invariants: no BaseHTTPMiddleware and explicit trust_env=False."""
    violations: list[str] = []
    mod_aliases, sym_aliases = _extract_alias_maps(tree)
    for node in ast.walk(tree):
        if (
            (isinstance(node, ast.Name) and node.id == "BaseHTTPMiddleware")
            or (isinstance(node, ast.Attribute) and node.attr == "BaseHTTPMiddleware")
            or (isinstance(node, ast.alias) and node.name == "BaseHTTPMiddleware")
        ):
            line = getattr(node, "lineno", 0)
            violations.append(
                f"{mod_name}:{line} must not use BaseHTTPMiddleware "
                f"(use pure ASGI middleware to avoid streaming overhead)"
            )
        elif isinstance(node, ast.Call):
            func = node.func
            if (
                isinstance(func, ast.Attribute)
                and func.attr == "middleware"
                and node.args
                and isinstance(node.args[0], ast.Constant)
                and node.args[0].value == "http"
            ):
                violations.append(
                    f"{mod_name}:{node.lineno} must not use @app.middleware('http') "
                    f"(use pure ASGI middleware instead)"
                )
            target = _resolve_call_target(func, mod_aliases, sym_aliases)
            if (
                _matches_prefix(mod_name, "lifeprism.adapters.sync")
                and target is not None
                and target[0] == "httpx"
                and target[1] in _HTTPX_CLIENT_CALLS
            ):
                if any(kw.arg is None for kw in node.keywords):
                    violations.append(
                        f"{mod_name}:{node.lineno} httpx.{target[1]}() in adapters.sync must not "
                        f"unpack **kwargs (obscures trust_env / verify guards)"
                    )
                trust_env_kw = next(
                    (kw for kw in node.keywords if kw.arg == "trust_env"),
                    None,
                )
                is_false = (
                    trust_env_kw is not None
                    and isinstance(trust_env_kw.value, ast.Constant)
                    and trust_env_kw.value.value is False
                )
                if not is_false:
                    violations.append(
                        f"{mod_name}:{node.lineno} httpx.{target[1]}() in adapters.sync MUST pass "
                        f"trust_env=False so Windows system proxies cannot hijack LAN sync"
                    )
    return violations


def _check_tls_and_httpx_security_ast(tree: ast.AST, mod_name: str) -> list[str]:
    """Enforce global TLS safety: no non-True httpx verify= and no CERT_NONE outside tls.py."""
    violations: list[str] = []
    mod_aliases, sym_aliases = _extract_alias_maps(tree)

    for node in ast.walk(tree):
        if isinstance(node, ast.Call):
            target = _resolve_call_target(node.func, mod_aliases, sym_aliases)
            if target is not None and target[0] == "httpx" and target[1] in _HTTPX_ALL_CALLS:
                verify_kw = next((kw for kw in node.keywords if kw.arg == "verify"), None)
                if verify_kw is not None and not (
                    isinstance(verify_kw.value, ast.Constant) and verify_kw.value.value is True
                ):
                    violations.append(
                        f"{mod_name}:{node.lineno} must not pass non-True verify= to "
                        f"httpx.{target[1]}(); use PinnedTlsTransport for self-signed pinning"
                    )
            if mod_name != _TLS_PINNING_MODULE and (
                (target is not None and target == ("ssl", "_create_unverified_context"))
                or (
                    isinstance(node.func, ast.Attribute)
                    and node.func.attr == "_create_unverified_context"
                )
            ):
                violations.append(
                    f"{mod_name}:{node.lineno} must not call _create_unverified_context outside "
                    f"{_TLS_PINNING_MODULE}"
                )

        if mod_name != _TLS_PINNING_MODULE:
            if (
                (isinstance(node, ast.Attribute) and node.attr == "CERT_NONE")
                or (isinstance(node, ast.Name) and node.id == "CERT_NONE")
                or (isinstance(node, ast.alias) and node.name == "CERT_NONE")
            ):
                line = getattr(node, "lineno", 0)
                violations.append(
                    f"{mod_name}:{line} must not use ssl.CERT_NONE outside {_TLS_PINNING_MODULE}"
                )
            if isinstance(node, ast.Assign):
                for assign_target in node.targets:
                    if (
                        isinstance(assign_target, ast.Attribute)
                        and assign_target.attr == "check_hostname"
                        and not (isinstance(node.value, ast.Constant) and node.value.value is True)
                    ):
                        violations.append(
                            f"{mod_name}:{node.lineno} must not disable check_hostname outside "
                            f"{_TLS_PINNING_MODULE}"
                        )
    return violations


def _check_forbidden_sql_time_literals(tree: ast.AST, mod_name: str) -> list[str]:
    """Scan Python string literals that look like SQL for dangerous SQLite time traps."""
    violations: list[str] = []
    for node in ast.walk(tree):
        if not (isinstance(node, ast.Constant) and isinstance(node.value, str)):
            continue
        text = node.value
        if not _SQL_KEYWORDS_HINT_RE.search(text):
            continue
        for pattern, msg in _FORBIDDEN_SQL_TIME_PATTERNS:
            if pattern.search(text):
                violations.append(f"{mod_name}:{node.lineno} {msg}")
    return violations


def _check_sql_file_time_traps(sql_path: Path) -> list[str]:
    """Scan raw .sql migration files (excluding comments) for forbidden SQLite time constructs."""
    raw = sql_path.read_text(encoding="utf-8")
    # Strip SQL line/block comments while preserving string literals (so 'now'/'localtime' stay visible).
    no_block = re.sub(r"/\*.*?\*/", " ", raw, flags=re.DOTALL)
    no_comments = re.sub(r"--[^\n]*", " ", no_block)
    violations: list[str] = []
    for pattern, msg in _FORBIDDEN_SQL_TIME_PATTERNS:
        if pattern.search(no_comments):
            violations.append(f"{sql_path.name}: {msg}")
    return violations


def _check_module_source(
    mod_name: str,
    source: str,
    *,
    is_package_init: bool = False,
) -> list[str]:
    tree = ast.parse(source, filename=mod_name)
    imports, dynamic_calls = _extract_imports_and_dynamic(tree, mod_name, is_package_init)
    parts = mod_name.split(".")
    violations: list[str] = []
    violations.extend(_check_tls_and_httpx_security_ast(tree, mod_name))
    violations.extend(_check_forbidden_sql_time_literals(tree, mod_name))
    if mod_name not in _WALL_CLOCK_ALLOWED_MODULES:
        violations.extend(_check_forbidden_wall_clock_calls(tree, mod_name))

    # 1. shared/ must stay completely free of outer layers, frameworks, and dynamic imports.
    if _matches_prefix(mod_name, "lifeprism.shared"):
        for dyn in dynamic_calls:
            violations.append(f"{mod_name} must not use dynamic import {dyn!r}")
        for imp in imports:
            if _top_package(imp) in FORBIDDEN_DOMAIN_PACKAGES:
                violations.append(f"{mod_name} must not import framework {imp!r}")
            if _matches_any_prefix(
                imp,
                (
                    "lifeprism.infra",
                    "lifeprism.adapters",
                    "lifeprism.contexts",
                    "lifeprism.workflows",
                    "lifeprism.bootstrap",
                    "lifeprism.runtime",
                    "lifeprism.cli",
                ),
            ):
                violations.append(f"{mod_name} must not import outer layer {imp!r}")

    # 2. infra/ must never depend upward on contexts, adapters, workflows, or top-level runners.
    if _matches_prefix(mod_name, "lifeprism.infra"):
        for dyn in dynamic_calls:
            violations.append(f"{mod_name} (infra) must not use dynamic import {dyn!r}")
        for imp in imports:
            if _matches_any_prefix(
                imp,
                (
                    "lifeprism.contexts",
                    "lifeprism.adapters",
                    "lifeprism.workflows",
                    "lifeprism.bootstrap",
                    "lifeprism.runtime",
                    "lifeprism.cli",
                ),
            ):
                violations.append(f"{mod_name} (infra) must not import upper layer {imp!r}")
        if _matches_prefix(mod_name, "lifeprism.infra.db"):
            violations.extend(_check_db_rollback_catches_base_exception(tree, mod_name))

    # 3. contexts/<ctx>/... (including contexts/<ctx>/__init__.py)
    if len(parts) >= 3 and parts[1] == "contexts":
        ctx_name = parts[2]
        layer = (
            parts[3] if len(parts) >= 4 else ("__init__" if is_package_init else "__root_file__")
        )

        if layer not in ALLOWED_CONTEXT_LAYERS and layer != "__init__":
            violations.append(
                f"{mod_name} sits in disallowed context sublayer {layer!r}; "
                f"place modules inside domain/, application/, or infra/"
            )

        if ctx_name == "sync":
            violations.extend(_check_sync_is_business_agnostic(tree, mod_name))

        if layer in {"domain", "application", "__init__"}:
            for dyn in dynamic_calls:
                violations.append(f"{mod_name} ({layer}) must not use dynamic import {dyn!r}")

        for imp in imports:
            if _matches_any_prefix(
                imp,
                (
                    "lifeprism.workflows",
                    "lifeprism.bootstrap",
                    "lifeprism.adapters",
                    "lifeprism.runtime",
                    "lifeprism.cli",
                ),
            ):
                violations.append(f"{mod_name} must not import {imp!r}")

            if layer == "__init__":
                if (
                    _top_package(imp) in FORBIDDEN_DOMAIN_PACKAGES
                    or _top_package(imp) in FORBIDDEN_PURE_LAYER_PACKAGES
                ):
                    violations.append(f"{mod_name} (__init__) must not import {imp!r}")
                if _matches_any_prefix(imp, ("lifeprism.infra",)):
                    violations.append(f"{mod_name} (__init__) must not import {imp!r}")

            if layer == "domain":
                if _top_package(imp) in FORBIDDEN_DOMAIN_PACKAGES:
                    violations.append(f"{mod_name} (domain) must not import {imp!r}")
                if _top_package(imp) in FORBIDDEN_PURE_LAYER_PACKAGES:
                    violations.append(f"{mod_name} (domain) must not import OS/IO/time {imp!r}")
                if _matches_any_prefix(
                    imp,
                    (
                        "lifeprism.infra",
                        f"lifeprism.contexts.{ctx_name}.application",
                        f"lifeprism.contexts.{ctx_name}.infra",
                    ),
                ):
                    violations.append(f"{mod_name} (domain) must not import {imp!r}")

            if layer == "application":
                if _top_package(imp) in FORBIDDEN_DOMAIN_PACKAGES:
                    violations.append(f"{mod_name} (application) must not import {imp!r}")
                if _top_package(imp) in FORBIDDEN_PURE_LAYER_PACKAGES:
                    violations.append(
                        f"{mod_name} (application) must not import OS/IO/time {imp!r}"
                    )
                if _matches_any_prefix(
                    imp,
                    (
                        "lifeprism.infra",
                        f"lifeprism.contexts.{ctx_name}.infra",
                    ),
                ):
                    violations.append(f"{mod_name} (application) must not import {imp!r}")
                # DIP: application modules must not directly import concrete sibling
                # *Service / *Engine classes; depend on a narrow Protocol port instead.
                app_prefix = f"lifeprism.contexts.{ctx_name}.application."
                leaf = imp.rsplit(".", 1)[-1]
                if (
                    not is_package_init
                    and imp.startswith(app_prefix)
                    and leaf.endswith(("Service", "Engine"))
                ):
                    violations.append(
                        f"{mod_name} (application) must not import concrete sibling service "
                        f"{imp!r}; depend on a Protocol port instead"
                    )

            if layer == "infra" and _top_package(imp) in FORBIDDEN_CONTEXT_INFRA_PACKAGES:
                violations.append(
                    f"{mod_name} (infra) must not import web/network/LLM package {imp!r} "
                    f"(network adapters belong in top-layer adapters/)"
                )

            # Cross-context isolation: block 3-segment package imports, domain/infra internals,
            # and ALL cross-context imports into/from contexts.sync.
            if _matches_prefix(imp, "lifeprism.contexts"):
                imp_parts = imp.split(".")
                if len(imp_parts) >= 3 and imp_parts[2] != ctx_name:
                    other_layer = imp_parts[3] if len(imp_parts) >= 4 else "__init__"
                    is_report_read_infra = ctx_name == "report" and layer == "infra"
                    if ctx_name == "sync" or layer in {"domain", "infra", "__init__"}:
                        if not is_report_read_infra:
                            violations.append(f"{mod_name} must not cross-import context {imp!r}")
                    elif other_layer != "application":
                        violations.append(f"{mod_name} must not cross-import internal {imp!r}")

    # 4. workflows/ (including workflows/__init__.py)
    if _matches_prefix(mod_name, "lifeprism.workflows"):
        for dyn in dynamic_calls:
            violations.append(f"{mod_name} (workflow) must not use dynamic import {dyn!r}")
        for imp in imports:
            if (
                _matches_prefix(imp, "lifeprism.workflows")
                and imp != mod_name
                and not is_package_init
            ):
                violations.append(f"{mod_name} must not import sibling workflow {imp!r}")
            if _matches_any_prefix(
                imp,
                (
                    "lifeprism.adapters",
                    "lifeprism.infra",
                    "lifeprism.runtime",
                    "lifeprism.cli",
                ),
            ):
                violations.append(f"{mod_name} must not import {imp!r}")

    # 5. infra.llm and botocore isolation (segment-aware prefix matching)
    for imp in imports:
        if _matches_prefix(imp, "myagent") and not _matches_prefix(
            mod_name, "lifeprism.adapters.agent"
        ):
            violations.append(f"{mod_name} must not import Agent kernel {imp!r}")
        if _matches_prefix(imp, "lifeprism.infra.llm") and not _matches_any_prefix(
            mod_name, LLM_ALLOWED_PREFIXES
        ):
            violations.append(f"{mod_name} is not allowed to import {imp!r}")
        if _top_package(imp) in {"botocore", "boto3"} and not _matches_any_prefix(
            mod_name, BOTOCORE_ALLOWED_PREFIXES
        ):
            violations.append(
                f"{mod_name} is not allowed to import AWS/S3 SDK package {imp!r} "
                f"(only lifeprism.adapters.sync.* may import botocore)"
            )

    # 6. Top-layer adapters/ must stay thin: zero direct SQLite/ORM, zero context infra,
    # strict peer independence between adapters.http and adapters.sync, and security AST guards.
    if _matches_prefix(mod_name, "lifeprism.adapters"):
        for dyn in dynamic_calls:
            violations.append(f"{mod_name} (adapter) must not use dynamic import {dyn!r}")
        violations.extend(_check_adapter_security_ast(tree, mod_name))
        for imp in imports:
            if _top_package(imp) in FORBIDDEN_ADAPTER_DB_PACKAGES:
                violations.append(
                    f"{mod_name} (adapter) must not import DB driver {imp!r} directly"
                )
            if _matches_prefix(imp, "lifeprism.contexts"):
                imp_parts = imp.split(".")
                if len(imp_parts) >= 4 and imp_parts[3] == "infra":
                    violations.append(
                        f"{mod_name} (adapter) must not import context infra {imp!r}; "
                        f"call application services via AppContainer instead"
                    )
            if _matches_prefix(mod_name, "lifeprism.adapters.http") and _matches_prefix(
                imp, "lifeprism.adapters.sync"
            ):
                violations.append(
                    f"{mod_name} (adapters.http) must not import peer adapter {imp!r}"
                )
            if _matches_prefix(mod_name, "lifeprism.adapters.sync") and _matches_prefix(
                imp, "lifeprism.adapters.http"
            ):
                violations.append(
                    f"{mod_name} (adapters.sync) must not import peer adapter {imp!r}"
                )
            if _matches_any_prefix(imp, ("lifeprism.runtime", "lifeprism.cli")):
                violations.append(f"{mod_name} (adapter) must not import top-level runner {imp!r}")

    # 7. Top-level composition roots must stay strictly top-down (bootstrap < runtime < cli).
    if _matches_prefix(mod_name, "lifeprism.bootstrap"):
        for imp in imports:
            if _matches_any_prefix(
                imp,
                ("lifeprism.adapters", "lifeprism.workflows", "lifeprism.runtime", "lifeprism.cli"),
            ):
                violations.append(f"{mod_name} (bootstrap) must not import upper layer {imp!r}")

    if _matches_prefix(mod_name, "lifeprism.runtime"):
        for imp in imports:
            if _top_package(imp) in FORBIDDEN_ADAPTER_DB_PACKAGES:
                violations.append(f"{mod_name} (runtime) must not import DB driver {imp!r}")
            if _matches_prefix(imp, "lifeprism.cli"):
                violations.append(f"{mod_name} (runtime) must not import CLI layer {imp!r}")
            if _matches_prefix(imp, "lifeprism.contexts"):
                imp_parts = imp.split(".")
                if len(imp_parts) >= 4 and imp_parts[3] == "infra":
                    violations.append(f"{mod_name} (runtime) must not import context infra {imp!r}")

    return violations


def test_import_layer_boundaries() -> None:
    """Enforce DDD / Hexagonal dependency direction across src/lifeprism/ via AST scan."""
    violations: list[str] = []
    for mod_name, path, is_init in _iter_python_modules():
        source = path.read_text(encoding="utf-8")
        violations.extend(_check_module_source(mod_name, source, is_package_init=is_init))
    assert not violations, "Architecture boundary violations:\n" + "\n".join(violations)


def test_import_boundary_scanner_catches_all_bypass_patterns() -> None:
    """Negative self-test guaranteeing AST boundary rules cannot be trivially bypassed."""
    assert _check_module_source(
        "lifeprism.contexts.activity.application.classification", "import myagent"
    )
    assert _check_module_source("lifeprism.infra.llm", "from myagent import text")
    assert not _check_module_source("lifeprism.adapters.agent", "from myagent import text")
    # 1. Relative imports (including `from .. import infra` where node.module is None)
    assert _check_module_source("lifeprism.shared.x", "from ..infra.db import Database")
    assert _check_module_source("lifeprism.shared.x", "from .. import infra")
    assert _check_module_source("lifeprism.contexts.diary.domain.entry", "from ..infra import repo")
    # 2. Parent-package submodule imports via alias.name
    assert _check_module_source("lifeprism.shared.x", "from lifeprism import infra")
    assert _check_module_source(
        "lifeprism.contexts.diary.application.svc", "from lifeprism.contexts.diary import infra"
    )
    assert _check_module_source(
        "lifeprism.contexts.diary.application.svc",
        "from lifeprism.contexts.habits import domain",
    )
    # 3. Dynamic imports in domain/shared/application
    assert _check_module_source(
        "lifeprism.contexts.diary.domain.entry",
        "import importlib\nimportlib.import_module('sqlite3')",
    )
    assert _check_module_source("lifeprism.shared.x", "__import__('fastapi')")
    # 4. Upward dependency from infra -> contexts/adapters
    assert _check_module_source(
        "lifeprism.infra.db.database", "from lifeprism.contexts.diary import domain"
    )
    # 5. Segment-aware LLM prefix check (agent_extra must NOT match agent)
    assert _check_module_source(
        "lifeprism.adapters.agent_extra.runner",
        "from lifeprism.infra.llm import port",
    )
    assert not _check_module_source(
        "lifeprism.adapters.agent.runner",
        "from lifeprism.infra.llm import port",
    )
    # 6. infra/db ROLLBACK handler catching Exception instead of BaseException
    bad_tx = "try:\n    conn.execute('BEGIN')\nexcept Exception:\n    conn.execute('ROLLBACK')\n"
    assert _check_module_source("lifeprism.infra.db.database", bad_tx)
    good_tx = (
        "try:\n    conn.execute('BEGIN')\nexcept BaseException:\n    conn.execute('ROLLBACK')\n"
    )
    assert not _check_module_source("lifeprism.infra.db.database", good_tx)
    # 7. OS/IO/time imports and direct wall-clock calls banned in domain/application
    assert _check_module_source("lifeprism.contexts.diary.domain.x", "import os")
    assert _check_module_source(
        "lifeprism.contexts.diary.application.x", "from pathlib import Path"
    )
    assert _check_module_source(
        "lifeprism.contexts.diary.domain.x",
        "from datetime import UTC, datetime\ndt = datetime.fromtimestamp(0, tz=UTC)",
    )
    assert _check_module_source(
        "lifeprism.contexts.diary.application.x",
        "from datetime import UTC, datetime\ndt = datetime.now(UTC)",
    )
    # 8. Concrete sibling *Service import banned inside application/ modules (except __init__.py)
    assert _check_module_source(
        "lifeprism.contexts.diary.application.service",
        "from lifeprism.contexts.diary.application.mirror_service import DiaryMirrorService",
    )
    assert not _check_module_source(
        "lifeprism.contexts.diary.application",
        "from lifeprism.contexts.diary.application.mirror_service import DiaryMirrorService",
        is_package_init=True,
    )
    assert _check_module_source(
        "lifeprism.contexts.sync.application.other",
        "from lifeprism.contexts.sync.application.engine import SyncEngine",
    )
    # 9. Aliased module wall-clock call (dt.datetime.now) caught
    assert _check_module_source(
        "lifeprism.contexts.diary.domain.x",
        "import datetime as dt\nnow = dt.datetime.now(dt.UTC)",
    )
    # 10. Web/network/LLM packages forbidden in contexts/*/infra (adapters belong in adapters/)
    assert _check_module_source("lifeprism.contexts.sync.infra.http_client", "import httpx")
    assert _check_module_source("lifeprism.contexts.sync.infra.router", "import fastapi")
    # 11. Stray top-level context file / disallowed sublayer caught
    assert _check_module_source("lifeprism.contexts.diary.stray", "x = 1")
    # 12. 3-segment cross-context import and sync cross-context import caught
    assert _check_module_source(
        "lifeprism.contexts.diary.application.svc",
        "from lifeprism.contexts import media",
    )
    assert _check_module_source(
        "lifeprism.contexts.sync.application.engine",
        "from lifeprism.contexts.diary.application import DiaryService",
    )
    # 13. Sync OCP guard catches hardcoded business table/hook names inside contexts/sync/
    assert _check_module_source(
        "lifeprism.contexts.sync.domain.ports",
        "class Hook:\n    def on_diary_dates_changed(self, dates: set[str]) -> None: ...\n",
    )
    assert _check_module_source(
        "lifeprism.contexts.sync.infra.sqlite_sync_store",
        "TABLE = 'media_attachments'\n",
    )
    # 14. Top-layer adapters/ rules: no sqlite3, no context infra, no http <-> sync coupling
    assert _check_module_source("lifeprism.adapters.http.routes_diary", "import sqlite3")
    assert _check_module_source(
        "lifeprism.adapters.sync.host",
        "from lifeprism.contexts.sync.infra import SqliteSyncStore",
    )
    assert _check_module_source(
        "lifeprism.adapters.http.app",
        "from lifeprism.adapters.sync import create_sync_app",
    )
    assert _check_module_source(
        "lifeprism.adapters.sync.host",
        "from lifeprism.adapters.http import create_http_app",
    )
    # 15. Pydantic banned in domain/application/context-infra; BaseHTTPMiddleware & trust_env guards
    assert _check_module_source("lifeprism.contexts.diary.domain.x", "import pydantic")
    assert _check_module_source(
        "lifeprism.contexts.media.infra.x", "from pydantic import BaseModel"
    )
    assert _check_module_source(
        "lifeprism.adapters.http.app",
        "@app.middleware('http')\nasync def mw(r, c): return await c(r)\n",
    )
    assert _check_module_source(
        "lifeprism.adapters.http.app",
        "from starlette.middleware.base import BaseHTTPMiddleware\n",
    )
    assert _check_module_source(
        "lifeprism.adapters.sync.http_transport",
        "import httpx\nc = httpx.Client(base_url='http://127.0.0.1:8000')\n",
    )
    assert not _check_module_source(
        "lifeprism.adapters.sync.http_transport",
        "import httpx\nc = httpx.Client(base_url='http://127.0.0.1:8000', trust_env=False)\n",
    )
    # 16. Stage 4b guards: no cryptography/zeroconf in pure/context-infra, no adapter->runtime,
    # no aliased/variable httpx verify bypass, no CERT_NONE outside tls.py, and top-down runners.
    assert _check_module_source("lifeprism.contexts.sync.domain.x", "import cryptography")
    assert _check_module_source("lifeprism.contexts.sync.infra.x", "import zeroconf")
    assert _check_module_source("lifeprism.shared.x", "import cryptography")
    assert _check_module_source("lifeprism.adapters.http.app", "from lifeprism import runtime")
    assert _check_module_source("lifeprism.adapters.sync.host", "from lifeprism.cli import main")
    assert _check_module_source(
        "lifeprism.adapters.sync.tls",
        "import httpx\nc = httpx.Client(base_url='https://127.0.0.1:8443', verify=False, trust_env=False)\n",
    )
    assert _check_module_source(
        "lifeprism.adapters.sync.http_transport",
        "import httpx as hx\nc = hx.Client(base_url='https://h', verify=False, trust_env=False)\n",
    )
    assert _check_module_source(
        "lifeprism.adapters.sync.http_transport",
        "from httpx import Client as C\nflag = False\nc = C(base_url='https://h', verify=flag, trust_env=False)\n",
    )
    assert _check_module_source(
        "lifeprism.adapters.sync.http_transport",
        "import httpx\nr = httpx.get('https://h', verify=False, trust_env=False)\n",
    )
    assert _check_module_source(
        "lifeprism.adapters.sync.http_transport",
        "import httpx\nopts = {'verify': False}\nc = httpx.Client(trust_env=False, **opts)\n",
    )
    assert _check_module_source(
        "lifeprism.adapters.sync.http_transport",
        "import ssl\nctx = ssl.create_default_context()\nctx.verify_mode = ssl.CERT_NONE\n",
    )
    assert _check_module_source(
        "lifeprism.runtime",
        "import ssl\nctx = ssl.create_default_context()\nctx.check_hostname = False\n",
    )
    assert _check_module_source("lifeprism.adapters.sync.host", "__import__('sqlite3')")
    assert _check_module_source("lifeprism.bootstrap", "from lifeprism import runtime")
    assert _check_module_source("lifeprism.runtime", "from lifeprism import cli")


def _strip_sql_comments_and_strings(sql: str) -> str:
    """Remove comments and quoted literals before token-level DDL inspections."""
    out: list[str] = []
    i = 0
    n = len(sql)
    while i < n:
        ch = sql[i]
        if ch == "-" and i + 1 < n and sql[i + 1] == "-":
            i += 2
            while i < n and sql[i] != "\n":
                i += 1
            out.append(" ")
            continue
        if ch == "/" and i + 1 < n and sql[i + 1] == "*":
            end = sql.find("*/", i + 2)
            i = n if end == -1 else end + 2
            out.append(" ")
            continue
        if ch in {"'", '"', "`"}:
            quote = ch
            i += 1
            while i < n:
                if sql[i] == quote:
                    if i + 1 < n and sql[i + 1] == quote:
                        i += 2
                        continue
                    i += 1
                    break
                i += 1
            out.append(" ")
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def _check_syncable_schema_contract(conn: sqlite3.Connection) -> list[str]:
    """Validate SQLite metadata for all non-local tables against LifePrism v2 sync invariants."""
    errors: list[str] = []
    rows = conn.execute(
        "SELECT name, sql FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"
    ).fetchall()
    for row in rows:
        name = str(row["name"])
        ddl_clean = _strip_sql_comments_and_strings(str(row["sql"] or ""))
        if _AUTOINCREMENT_RE.search(ddl_clean):
            errors.append(f"Table {name!r} uses forbidden AUTOINCREMENT primary key")
        raw_ddl = str(row["sql"] or "")
        quoted_any = name.replace('"', '""')
        any_cols = [
            str(c["name"]) for c in conn.execute(f'PRAGMA table_info("{quoted_any}")').fetchall()
        ]
        if name not in _LEGACY_TABLES_WITHOUT_STRICT_UTC_GLOB:
            for col_name in any_cols:
                if col_name.endswith("_at") and not (
                    _CANONICAL_UTC_GLOB_SNIPPET in raw_ddl and col_name in raw_ddl
                ):
                    errors.append(
                        f"New table {name!r} column {col_name!r} must declare a canonical 27-char "
                        f"UTC GLOB CHECK constraint ({_CANONICAL_UTC_GLOB_SNIPPET!r})"
                    )
        if name in LOCAL_ONLY_TABLES:
            continue

        quoted = name.replace('"', '""')
        col_rows = conn.execute(f'PRAGMA table_info("{quoted}")').fetchall()
        cols = {
            str(c["name"]): (str(c["type"]).upper(), bool(c["notnull"]), int(c["pk"]))
            for c in col_rows
        }
        pk_cols = [cname for cname, (_, _, pk) in cols.items() if pk > 0]
        if not pk_cols:
            errors.append(f"Syncable table {name!r} has no PRIMARY KEY")
        for pk_col in pk_cols:
            pk_type, pk_notnull, _ = cols[pk_col]
            if pk_type != "TEXT":
                errors.append(
                    f"Syncable table {name!r} PK column {pk_col!r} must be TEXT, got {pk_type}"
                )
            if not pk_notnull:
                errors.append(
                    f"Syncable table {name!r} TEXT PK column {pk_col!r} must declare NOT NULL "
                    f"(SQLite allows NULL in TEXT PRIMARY KEY otherwise)"
                )

        for req_col, (req_type, must_not_null) in REQUIRED_SYNC_COLUMNS.items():
            if req_col not in cols:
                errors.append(f"Syncable table {name!r} is missing required column {req_col!r}")
                continue
            col_type, col_notnull, _ = cols[req_col]
            if col_type != req_type:
                errors.append(
                    f"Syncable table {name!r} column {req_col!r} must be {req_type}, got {col_type}"
                )
            if must_not_null and not col_notnull:
                errors.append(f"Syncable table {name!r} column {req_col!r} must declare NOT NULL")

        # Sync v2 paginates strictly by global sync_seq across all tables; cross-table or
        # self-referential FOREIGN KEY constraints deadlock pull when parents update after children.
        fk_rows = conn.execute(f'PRAGMA foreign_key_list("{quoted}")').fetchall()
        if fk_rows:
            errors.append(
                f"Syncable table {name!r} must not declare FOREIGN KEY constraints "
                f"(Sync v2 paginates by global sync_seq; use soft references instead)"
            )

        # Every syncable table must expose an index led by sync_seq for incremental pull scans.
        idx_rows = conn.execute(f'PRAGMA index_list("{quoted}")').fetchall()
        has_sync_seq_index = False
        for idx in idx_rows:
            idx_name = str(idx["name"]).replace('"', '""')
            idx_cols = conn.execute(f'PRAGMA index_info("{idx_name}")').fetchall()
            if (
                idx_cols
                and int(idx_cols[0]["seqno"]) == 0
                and str(idx_cols[0]["name"]) == "sync_seq"
            ):
                has_sync_seq_index = True
                break
        if not has_sync_seq_index:
            errors.append(
                f"Syncable table {name!r} must declare an index led by 'sync_seq' "
                f"for incremental sync pulls"
            )
    return errors


def test_real_migrations_satisfy_schema_contract(tmp_path: Path) -> None:
    with Database(":memory:", device_prefix="schema-check") as db, db.read() as conn:
        errors = _check_syncable_schema_contract(conn)
        assert not errors, "Schema contract violations:\n" + "\n".join(errors)

        rows = conn.execute(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"
        ).fetchall()
        discovered_syncable = {
            str(r["name"]) for r in rows if str(r["name"]) not in LOCAL_ONLY_TABLES
        }

    with AppContainer.build(Settings.for_testing(tmp_path, device_prefix="schema")) as app:
        registered = app.sync_store.registered_tables
        assert discovered_syncable == registered, (
            f"Every syncable SQLite table must be registered as a SqliteSyncTableAdapter in "
            f"bootstrap.py! db={sorted(discovered_syncable)} vs registered={sorted(registered)}"
        )


def test_schema_contract_checker_catches_non_compliant_tables() -> None:
    """Negative self-test guaranteeing the schema meta-test catches all key SQLite traps."""
    conn = sqlite3.connect(":memory:")
    conn.row_factory = sqlite3.Row
    try:
        conn.execute("CREATE TABLE bad_auto (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT)")
        conn.execute(
            """
            CREATE TABLE bad_nullable_pk_and_types (
                id TEXT PRIMARY KEY,
                created_at INTEGER NOT NULL,
                updated_at TEXT NOT NULL,
                updated_by TEXT NOT NULL,
                deleted_at TEXT,
                received_from_peer TEXT,
                sync_seq TEXT NOT NULL
            )
            """
        )
        conn.execute(
            """
            CREATE TABLE bad_missing_sync_seq_index (
                id TEXT PRIMARY KEY NOT NULL,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                updated_by TEXT NOT NULL,
                deleted_at TEXT,
                received_from_peer TEXT,
                sync_seq INTEGER NOT NULL
            )
            """
        )
        conn.execute(
            """
            CREATE TABLE bad_sync_fk (
                id TEXT PRIMARY KEY NOT NULL,
                parent_id TEXT REFERENCES bad_sync_fk(id),
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                updated_by TEXT NOT NULL,
                deleted_at TEXT,
                received_from_peer TEXT,
                sync_seq INTEGER NOT NULL
            )
            """
        )
        conn.execute("CREATE INDEX idx_bad_sync_fk_seq ON bad_sync_fk(sync_seq)")
        errors = _check_syncable_schema_contract(conn)
        assert any("bad_auto" in e and "AUTOINCREMENT" in e for e in errors)
        assert any(
            "bad_nullable_pk_and_types" in e and "must declare NOT NULL" in e for e in errors
        )
        assert any("created_at" in e and "must be TEXT" in e for e in errors)
        assert any("sync_seq" in e and "must be INTEGER" in e for e in errors)
        assert any(
            "bad_missing_sync_seq_index" in e and "index led by 'sync_seq'" in e for e in errors
        )
        assert any("bad_sync_fk" in e and "FOREIGN KEY" in e for e in errors)
    finally:
        conn.close()


def test_cold_importing_all_modules_in_subprocess_has_no_disk_side_effects(
    tmp_path: Path,
) -> None:
    """Run a clean Python subprocess (no sys.modules cache) importing every package module."""
    module_names = [mod_name for mod_name, _, _ in _iter_python_modules()]
    assert len(module_names) >= 5
    script = (
        "import importlib, json, sys\n"
        f"mods = {module_names!r}\n"
        "for m in mods:\n"
        "    importlib.import_module(m)\n"
        "print(json.dumps({'imported': len(mods)}))\n"
    )
    env = dict(os.environ)
    env["PYTHONPATH"] = str(SRC_ROOT.parent)
    result = subprocess.run(
        [sys.executable, "-c", script],
        cwd=tmp_path,
        env=env,
        check=True,
        capture_output=True,
        text=True,
    )
    assert f'"imported": {len(module_names)}' in result.stdout
    assert list(tmp_path.iterdir()) == []


def test_adapter_security_baseline_defaults_enforced(tmp_path: Path) -> None:
    """Lock non-negotiable runtime security defaults for top-layer adapters & runtime."""
    import pytest

    from lifeprism.adapters.http import create_http_app
    from lifeprism.adapters.sync import build_pinned_sync_client, create_sync_app
    from lifeprism.runtime import DEFAULT_SYNC_BIND_HOST, RuntimeConfig

    settings = Settings.for_testing(tmp_path, device_prefix="sec")
    with AppContainer.build(settings) as app:
        with pytest.raises(ValueError, match="local_api_token is required"):
            create_http_app(app)

        sync_app = create_sync_app(app)
        assert sync_app.docs_url is None
        assert sync_app.redoc_url is None
        assert sync_app.openapi_url is None

    with pytest.raises(ValueError, match="pinned_cert_fingerprint"):
        build_pinned_sync_client(base_url="https://127.0.0.1:8443")

    with pytest.raises(ValueError, match="Plaintext http://"):
        build_pinned_sync_client(base_url="http://127.0.0.1:8443")

    with pytest.raises(ValueError, match="loopback host"):
        RuntimeConfig(settings=settings, local_host=DEFAULT_SYNC_BIND_HOST)


def test_sql_migrations_and_time_guards_catch_all_bypass_patterns() -> None:
    """Enforce zero SQLite time traps in real migrations and verify AST/SQL guard negative cases."""
    migrations_dir = SRC_ROOT / "infra" / "db" / "migrations"
    sql_violations: list[str] = []
    for sql_file in sorted(migrations_dir.glob("*.sql")):
        sql_violations.extend(_check_sql_file_time_traps(sql_file))
    assert not sql_violations, "SQL migration time violations:\n" + "\n".join(sql_violations)

    # Negative self-tests for global wall-clock guard (covers adapters/ & infra/ too)
    assert _check_module_source(
        "lifeprism.adapters.sync.tls",
        "from datetime import UTC, datetime\nnow = datetime.now(UTC)\n",
    )
    assert _check_module_source(
        "lifeprism.contexts.diary.infra.repo",
        "from datetime import date\ntoday = date.today()\n",
    )
    assert not _check_module_source(
        "lifeprism.shared.time",
        "from datetime import UTC, datetime\nnow = datetime.now(UTC)\n",
    )

    # Negative self-tests for SQLite UTC truncation / localtime / CURRENT_TIMESTAMP traps
    assert _check_module_source(
        "lifeprism.contexts.mood.infra.repo",
        'SQL = "SELECT * FROM mood_entries WHERE date(occurred_at) = ?"\n',
    )
    assert _check_module_source(
        "lifeprism.contexts.mood.infra.repo",
        'SQL = "SELECT substr(m.created_at, 1, 10) FROM mood_entries m"\n',
    )
    assert _check_module_source(
        "lifeprism.contexts.diary.infra.repo",
        "SQL = \"UPDATE diary SET updated_at = datetime('now', 'localtime')\"\n",
    )
    assert _check_module_source(
        "lifeprism.contexts.diary.infra.repo",
        'SQL = "CREATE TABLE x (created_at TEXT DEFAULT CURRENT_TIMESTAMP)"\n',
    )

    # Negative self-test: new tables without strict canonical UTC GLOB CHECK must fail schema check
    conn = sqlite3.connect(":memory:")
    conn.row_factory = sqlite3.Row
    try:
        conn.execute(
            """
            CREATE TABLE future_events (
                id TEXT PRIMARY KEY NOT NULL,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                updated_by TEXT NOT NULL,
                deleted_at TEXT,
                received_from_peer TEXT,
                sync_seq INTEGER NOT NULL
            )
            """
        )
        conn.execute("CREATE INDEX idx_future_events_seq ON future_events(sync_seq)")
        schema_errors = _check_syncable_schema_contract(conn)
        assert any("future_events" in e and "GLOB CHECK" in e for e in schema_errors)
    finally:
        conn.close()


def test_openapi_time_fields_declare_explicit_format_or_unit(tmp_path: Path) -> None:
    """Every date/timestamp field and query/path parameter in Local OpenAPI must carry format/unit."""
    from typing import cast

    from lifeprism.adapters.http import create_http_app
    from lifeprism.adapters.http.openapi import build_canonical_local_openapi

    settings = Settings.for_testing(tmp_path, device_prefix="oa")
    with AppContainer.build(settings, enable_diary_mirror=False) as app_container:
        app = create_http_app(app_container, allow_insecure_no_auth=True)
        spec = build_canonical_local_openapi(app)

    def _has_time_metadata(schema_obj: dict[str, object]) -> bool:
        if schema_obj.get("format") in {"date", "date-time"} or "x-unit" in schema_obj:
            return True
        any_of = schema_obj.get("anyOf")
        if isinstance(any_of, list):
            branches = cast(list[object], any_of)
            for branch in branches:
                if isinstance(branch, dict):
                    branch_dict = cast(dict[str, object], branch)
                    if (
                        branch_dict.get("format") in {"date", "date-time"}
                        or "x-unit" in branch_dict
                    ):
                        return True
        return False

    def _is_time_field_name(name: str) -> bool:
        return name in {"date", "at"} or name.endswith(("_at", "_date", "_time"))

    missing: list[str] = []
    components = cast(dict[str, object], spec.get("components", {}))
    schemas = cast(dict[str, object], components.get("schemas", {}))
    for model_name, model_def in schemas.items():
        if not isinstance(model_def, dict):
            continue
        model_dict = cast(dict[str, object], model_def)
        raw_props = model_dict.get("properties", {})
        if not isinstance(raw_props, dict):
            continue
        props = cast(dict[str, object], raw_props)
        for prop_name, prop_schema in props.items():
            if not _is_time_field_name(prop_name):
                continue
            if isinstance(prop_schema, dict):
                prop_dict = cast(dict[str, object], prop_schema)
                if not _has_time_metadata(prop_dict):
                    missing.append(f"schema {model_name}.{prop_name}")

    paths = cast(dict[str, object], spec.get("paths", {}))
    for path_key, path_item in paths.items():
        if not isinstance(path_item, dict):
            continue
        path_dict = cast(dict[str, object], path_item)
        for method, operation in path_dict.items():
            if not isinstance(operation, dict):
                continue
            op_dict = cast(dict[str, object], operation)
            raw_params = op_dict.get("parameters", [])
            if not isinstance(raw_params, list):
                continue
            for param in cast(list[object], raw_params):
                if not isinstance(param, dict):
                    continue
                param_dict = cast(dict[str, object], param)
                pname = str(param_dict.get("name", ""))
                pschema = param_dict.get("schema", {})
                if _is_time_field_name(pname) and isinstance(pschema, dict):
                    pschema_dict = cast(dict[str, object], pschema)
                    if not _has_time_metadata(pschema_dict):
                        missing.append(f"param {method.upper()} {path_key} ({pname})")

    assert not missing, "OpenAPI time/date fields missing format/x-unit metadata:\n" + "\n".join(
        missing
    )


def test_botocore_global_allowlist_and_negative_samples() -> None:
    """Only lifeprism.adapters.sync.* may import botocore/boto3 anywhere in the backend."""
    forbidden_modules = (
        "lifeprism.infra.storage",
        "lifeprism.contexts.sync.domain.s3_trust",
        "lifeprism.contexts.sync.infra.store",
        "lifeprism.bootstrap.container",
        "lifeprism.adapters.http.sync_routes",
        "lifeprism.shared.util",
        "lifeprism.runtime.runner",
    )
    for mod in forbidden_modules:
        v1 = _check_module_source(mod, "import botocore.session\n")
        assert any("botocore" in err for err in v1), f"Expected botocore rejection for {mod}"
        v2 = _check_module_source(mod, "from boto3 import client\n")
        assert any("boto3" in err for err in v2), f"Expected boto3 rejection for {mod}"

    # Positive control: adapters.sync is explicitly allowed to import botocore.
    allowed = _check_module_source("lifeprism.adapters.sync.s3_client", "import botocore.session\n")
    assert not any("botocore" in err for err in allowed), f"Unexpected violation: {allowed}"


def test_s3_credentials_redacted_and_packaging_resources_present() -> None:
    """Verify S3 credential redaction, HTTPS-only baseline, and bundled botocore S3 model + CA."""
    import ssl
    from typing import Any, cast

    import botocore.loaders  # type: ignore[import-untyped]
    import pytest

    from lifeprism.contexts.sync.domain.s3_models import S3Config, S3Credentials
    from lifeprism.shared import ValidationError

    sample_ak = "AKIA_" + "SAMPLE_ID"
    sample_sk = "SK_" + "SAMPLE_VALUE_999"
    creds = S3Credentials(access_key_id=sample_ak, secret_access_key=sample_sk)
    assert sample_ak not in repr(creds)
    assert sample_sk not in repr(creds)
    assert sample_ak not in str(creds)
    assert sample_sk not in str(creds)

    with pytest.raises(ValidationError) as exc_info:
        S3Config(endpoint="http://s3.example.com", region="us-east-1", bucket="lifeprism-test")
    assert exc_info.value.code == "S3_TLS_REQUIRED"

    # Bundled botocore S3 service-2 model must load strictly from BUILTIN_DATA_PATH.
    loader_cls: Any = botocore.loaders.Loader
    loader: Any = loader_cls(
        extra_search_paths=[loader_cls.BUILTIN_DATA_PATH],
        include_default_search_paths=False,
    )
    model = cast(dict[str, Any], loader.load_service_model("s3", "service-2"))
    assert model["metadata"]["serviceId"] == "S3"
    assert "PutObject" in model["operations"]
    assert "CompleteMultipartUpload" in model["operations"]

    # System CA trust store must load non-empty roots cleanly.
    ctx = ssl.create_default_context(ssl.Purpose.SERVER_AUTH)
    stats = ctx.cert_store_stats()
    assert stats["x509_ca"] > 0 or stats["x509"] > 0


def test_object_sync_engine_never_calls_delete_object() -> None:
    """Phase 3-5 zero-history-delete boundary: ObjectSyncEngine & state store must never invoke delete_object."""
    targets = (
        SRC_ROOT / "contexts" / "sync" / "application" / "object_engine.py",
        SRC_ROOT / "contexts" / "sync" / "infra" / "s3_state_store.py",
    )
    violations: list[str] = []
    for path in targets:
        tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
        for node in ast.walk(tree):
            if isinstance(node, ast.Attribute) and node.attr == "delete_object":
                violations.append(f"{path.name}:{node.lineno} references forbidden .delete_object")
    assert not violations, "Zero-history-delete boundary violated:\n" + "\n".join(violations)
