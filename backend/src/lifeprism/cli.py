from __future__ import annotations

import argparse
import asyncio
import contextlib
import json
import logging
import os
import sys
import threading
from collections.abc import Sequence
from pathlib import Path
from typing import TextIO

from lifeprism.adapters.http import DEFAULT_LOCAL_ALLOWED_HOSTS, DEFAULT_LOCAL_CORS_ORIGINS
from lifeprism.contexts.activity.application import DEFAULT_IDLE_SECONDS
from lifeprism.infra.config import AppPaths, Settings
from lifeprism.runtime import (
    DEFAULT_SYNC_BIND_HOST,
    BackendRuntime,
    RuntimeConfig,
    RuntimeEndpoints,
    rotate_backend_tls_identity,
)
from lifeprism.shared import format_utc_us

LOCAL_API_AUTH_ENV_VAR = "LIFEPRISM_LOCAL_API_TOKEN"


def _configure_stderr_logging(log_level: str) -> None:
    """Route all application and uvicorn logs strictly to stderr so stdout stays pure JSON."""
    level = getattr(logging, log_level.upper(), logging.INFO)
    handler = logging.StreamHandler(sys.stderr)
    handler.setFormatter(logging.Formatter("%(asctime)s [%(levelname)s] %(name)s: %(message)s"))
    root = logging.getLogger()
    root.handlers.clear()
    root.addHandler(handler)
    root.setLevel(level)


def _write_json_line(stream: TextIO, payload: dict[str, object]) -> None:
    line = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
    stream.write(line + "\n")
    stream.flush()


def _start_stdin_shutdown_watcher(
    loop: asyncio.AbstractEventLoop,
    stop_event: asyncio.Event,
    stdin_stream: TextIO,
) -> threading.Thread:
    """Trigger graceful shutdown on stdin EOF or 'shutdown' line (Electron parent death/exit)."""

    def _watch() -> None:
        try:
            for raw_line in stdin_stream:
                if raw_line.strip().lower() == "shutdown":
                    break
        except (OSError, ValueError):
            pass
        finally:
            with contextlib.suppress(RuntimeError):
                loop.call_soon_threadsafe(stop_event.set)

    thread = threading.Thread(target=_watch, name="lifeprism-stdin-watcher", daemon=True)
    thread.start()
    return thread


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="lifeprism-backend",
        description="LifePrism v2 local-first Windows backend (Local Electron API + TLS LAN Sync Host).",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    serve = sub.add_parser("serve", help="Run the dual-listener backend until interrupted.")
    serve.add_argument(
        "--data-dir",
        type=Path,
        required=True,
        help="Backend data directory (must not be real OS user data unless --allow-real-user-data).",
    )
    serve.add_argument(
        "--device-prefix",
        default="win",
        help="ASCII device prefix for instance_id generation (default: win).",
    )
    serve.add_argument(
        "--allow-real-user-data",
        action="store_true",
        default=False,
        help="Explicitly allow pointing at OS real user data directory (production Electron only).",
    )
    serve.add_argument(
        "--local-host",
        default="127.0.0.1",
        help="Loopback bind host for Local Electron API (127.0.0.1, ::1, or localhost).",
    )
    serve.add_argument(
        "--local-port",
        type=int,
        default=0,
        help="Port for Local Electron API (0 = OS ephemeral port).",
    )
    serve.add_argument(
        "--sync-host",
        default=DEFAULT_SYNC_BIND_HOST,
        help=f"Bind host for HTTPS LAN Sync Host (default: {DEFAULT_SYNC_BIND_HOST}).",
    )
    serve.add_argument(
        "--sync-port",
        type=int,
        default=0,
        help="Port for HTTPS LAN Sync Host (0 = OS ephemeral port).",
    )
    serve.add_argument(
        "--disable-sync-host",
        action="store_true",
        default=False,
        help="Disable the LAN HTTPS Sync Host listener.",
    )
    serve.add_argument(
        "--disable-mdns",
        action="store_true",
        default=False,
        help="Disable mDNS/Bonjour LAN discovery advertisement.",
    )
    serve.add_argument(
        "--monitor-activity",
        action="store_true",
        help="Record foreground Windows usage (also LIFEPRISM_MONITOR_ACTIVITY=1).",
    )
    serve.add_argument(
        "--idle-seconds",
        type=int,
        default=DEFAULT_IDLE_SECONDS,
        help="Seconds without session input before idle (default: 180).",
    )
    serve.add_argument(
        "--disable-diary-mirror",
        action="store_true",
        default=False,
        help="Disable local .md diary mirror synchronization.",
    )
    serve.add_argument(
        "--watch-stdin",
        action="store_true",
        default=False,
        help="Gracefully shut down when stdin reaches EOF or receives 'shutdown' (Electron host mode).",
    )
    serve.add_argument(
        "--allowed-origin",
        action="append",
        default=[],
        help="Allowed CORS origin for Local Electron API (repeatable; default: none).",
    )
    serve.add_argument(
        "--log-level",
        default="INFO",
        choices=("DEBUG", "INFO", "WARNING", "ERROR"),
        help="Logging level routed strictly to stderr (default: INFO).",
    )

    rotate = sub.add_parser(
        "rotate-tls-cert",
        help="Explicitly regenerate the self-signed LAN Sync Host TLS identity (requires iOS re-pairing).",
    )
    rotate.add_argument(
        "--data-dir",
        type=Path,
        required=True,
        help="Backend data directory.",
    )
    rotate.add_argument(
        "--device-prefix",
        default="win",
        help="ASCII device prefix (used only if initializing a brand-new DB).",
    )
    rotate.add_argument(
        "--allow-real-user-data",
        action="store_true",
        default=False,
        help="Explicitly allow pointing at OS real user data directory.",
    )
    return parser


def parse_runtime_config(
    argv: Sequence[str] | None = None,
    *,
    env: dict[str, str] | None = None,
) -> tuple[RuntimeConfig, str, bool]:
    """Parse `serve` CLI args + environment into `(RuntimeConfig, log_level, watch_stdin)`.

    Never accepts `local_api_token` as a CLI argument (avoids OS process-table credential leaks).
    """
    parser = build_arg_parser()
    args = parser.parse_args(list(argv) if argv is not None else None)
    if args.command != "serve":
        raise ValueError(f"Unsupported command for parse_runtime_config: {args.command!r}")

    env_map = env if env is not None else dict(os.environ)
    raw_token = env_map.get(LOCAL_API_AUTH_ENV_VAR)
    token: str | None = raw_token.strip() if raw_token and raw_token.strip() else None

    settings = Settings(
        paths=AppPaths(data_dir=args.data_dir),
        device_prefix=args.device_prefix,
        allow_real_user_data=bool(args.allow_real_user_data),
    )
    origins = tuple(args.allowed_origin) if args.allowed_origin else DEFAULT_LOCAL_CORS_ORIGINS
    config = RuntimeConfig(
        settings=settings,
        local_host=str(args.local_host),
        local_port=int(args.local_port),
        local_api_token=token,
        allowed_origins=origins,
        allowed_hosts=DEFAULT_LOCAL_ALLOWED_HOSTS,
        sync_enabled=not bool(args.disable_sync_host),
        sync_host=str(args.sync_host),
        sync_port=int(args.sync_port),
        mdns_enabled=not bool(args.disable_mdns),
        enable_diary_mirror=not bool(args.disable_diary_mirror),
        monitor_activity=args.monitor_activity or env_map.get("LIFEPRISM_MONITOR_ACTIVITY") == "1",
        idle_seconds=args.idle_seconds,
    )
    return config, str(args.log_level), bool(args.watch_stdin)


async def _run_serve(
    config: RuntimeConfig,
    *,
    handshake_stream: TextIO,
    watch_stdin: bool,
) -> None:
    runtime = BackendRuntime(config)
    stop_event = asyncio.Event()
    if watch_stdin:
        _start_stdin_shutdown_watcher(asyncio.get_running_loop(), stop_event, sys.stdin)

    def _emit_ready(endpoints: RuntimeEndpoints) -> None:
        _write_json_line(handshake_stream, endpoints.to_ready_payload())

    await runtime.serve_forever(on_ready=_emit_ready, stop_event=stop_event)


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_arg_parser()
    try:
        args = parser.parse_args(list(argv) if argv is not None else None)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 2

    handshake_stream = sys.stdout
    try:
        if args.command == "rotate-tls-cert":
            settings = Settings(
                paths=AppPaths(data_dir=args.data_dir),
                device_prefix=str(args.device_prefix),
                allow_real_user_data=bool(args.allow_real_user_data),
            )
            identity = rotate_backend_tls_identity(settings)
            _write_json_line(
                handshake_stream,
                {
                    "event": "rotated",
                    "instance_id": str(identity.host_instance_id),
                    "sync_tls_fingerprint": str(identity.fingerprint),
                    "not_valid_after": format_utc_us(identity.not_valid_after),
                },
            )
            return 0

        config, log_level, watch_stdin = parse_runtime_config(argv)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 2
    except Exception as exc:
        sys.stderr.write(f"lifeprism-backend configuration error: {exc}\n")
        sys.stderr.flush()
        return 2

    # Scrub token from process environment so spawned child utilities (e.g. ffmpeg) never inherit it.
    os.environ.pop(LOCAL_API_AUTH_ENV_VAR, None)
    _configure_stderr_logging(log_level)

    # Isolate stdout strictly for the single-line JSON ready handshake; redirect accidental print() to stderr.
    orig_stdout = sys.stdout
    sys.stdout = sys.stderr
    try:
        asyncio.run(
            _run_serve(
                config,
                handshake_stream=handshake_stream,
                watch_stdin=watch_stdin,
            )
        )
    except KeyboardInterrupt:
        return 0
    except Exception as exc:
        logging.getLogger(__name__).exception("Fatal backend runtime error: %s", exc)
        return 1
    finally:
        sys.stdout = orig_stdout
    return 0
