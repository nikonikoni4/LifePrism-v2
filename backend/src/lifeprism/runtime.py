from __future__ import annotations

import asyncio
import contextlib
import ipaddress
import logging
import os
import secrets
import signal
import socket
import ssl
import threading
from collections.abc import Callable, Generator, Sequence
from dataclasses import dataclass, replace
from typing import Any, override

import uvicorn
from fastapi import FastAPI

from lifeprism.adapters.http import (
    DEFAULT_LOCAL_ALLOWED_HOSTS,
    DEFAULT_LOCAL_CORS_ORIGINS,
    SyncHostRuntimeInfo,
    create_http_app,
)
from lifeprism.adapters.sync import (
    MDNS_SERVICE_TYPE,
    AsyncLanSyncAdvertiser,
    AsyncZeroconfClientPort,
    TlsIdentity,
    create_server_ssl_context,
    create_sync_app,
    ensure_sync_tls_identity,
    rotate_sync_tls_identity,
    select_lan_ipv4_addresses,
)
from lifeprism.adapters.windows_activity import WindowsActivitySource
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.activity.application import DEFAULT_IDLE_SECONDS, ActivityRecorder
from lifeprism.infra.config import Settings
from lifeprism.infra.preferences import CaptureSettings, CaptureState
from lifeprism.shared import ClockPort, DataIntegrityError

_LOGGER = logging.getLogger(__name__)

DEFAULT_SYNC_BIND_HOST = str(ipaddress.IPv4Address(0))
_LOOPBACK_BIND_HOSTS = frozenset({"127.0.0.1", "::1", "localhost"})
_WILDCARD_BIND_HOSTS = frozenset({DEFAULT_SYNC_BIND_HOST, "::", ""})
_STARTUP_TIMEOUT_S = 10.0


def _validate_port(port: int, name: str) -> int:
    if isinstance(port, bool) or not (0 <= port <= 65535):
        raise ValueError(f"{name} must be an integer in [0, 65535], got {port!r}")
    return port


def _format_url_host(host: str) -> str:
    if ":" in host and not host.startswith("["):
        return f"[{host}]"
    return host


def _bind_tcp_socket(host: str, port: int) -> tuple[socket.socket, int]:
    """Pre-bind a TCP listening socket (supports port=0 with zero TOCTOU race).

    For `localhost`, explicitly prefers IPv4 (`127.0.0.1`) so Windows IPV6_V6ONLY does not
    leave IPv4 local clients unable to connect to `http://localhost:<port>`.
    """
    family_hint = socket.AF_INET if host.strip().lower() == "localhost" else socket.AF_UNSPEC
    infos = socket.getaddrinfo(host, port, family=family_hint, type=socket.SOCK_STREAM)
    if not infos:
        raise OSError(f"Unable to resolve bind address {host!r}:{port}")
    family, socktype, proto, _canon, sockaddr = infos[0]
    sock = socket.socket(family, socktype, proto)
    try:
        if os.name == "nt":
            exclusive_opt: int | None = getattr(socket, "SO_EXCLUSIVEADDRUSE", None)
            if exclusive_opt is not None:
                sock.setsockopt(socket.SOL_SOCKET, exclusive_opt, 1)
        else:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.bind(sockaddr)
        sock.listen(128)
        sock.setblocking(False)
        bound_port = int(sock.getsockname()[1])
        return sock, bound_port
    except BaseException:
        sock.close()
        raise


def _is_loopback_host(host: str) -> bool:
    cleaned = host.strip().lower()
    if cleaned in _LOOPBACK_BIND_HOSTS:
        return True
    try:
        return ipaddress.ip_address(cleaned).is_loopback
    except ValueError:
        return False


def _resolve_sync_advertise_addresses(
    sync_host: str,
    explicit: Sequence[str] | None,
) -> tuple[str, ...]:
    if explicit is not None:
        return tuple(explicit)
    cleaned = sync_host.strip().lower()
    if cleaned in _WILDCARD_BIND_HOSTS:
        return select_lan_ipv4_addresses()
    if _is_loopback_host(cleaned):
        return ()
    try:
        addr = ipaddress.IPv4Address(cleaned)
    except ValueError:
        return ()
    return (str(addr),)


def _compute_sync_url(
    sync_host: str,
    sync_port: int,
    lan_addresses: Sequence[str],
) -> str:
    if _is_loopback_host(sync_host):
        return f"https://{_format_url_host(sync_host)}:{sync_port}"
    if lan_addresses:
        return f"https://{_format_url_host(lan_addresses[0])}:{sync_port}"
    if sync_host.strip() == "::":
        return f"https://[::1]:{sync_port}"
    return f"https://127.0.0.1:{sync_port}"


class _EmbeddedUvicornServer(uvicorn.Server):
    """uvicorn.Server variant that leaves OS signal ownership to BackendRuntime."""

    @override
    @contextlib.contextmanager
    def capture_signals(self) -> Generator[None, None, None]:
        yield


@dataclass(frozen=True, slots=True)
class RuntimeConfig:
    """Configuration for launching the dual-listener LifePrism v2 Windows backend."""

    settings: Settings
    local_host: str = "127.0.0.1"
    local_port: int = 0
    local_api_token: str | None = None
    allowed_origins: tuple[str, ...] = DEFAULT_LOCAL_CORS_ORIGINS
    allowed_hosts: tuple[str, ...] = DEFAULT_LOCAL_ALLOWED_HOSTS
    sync_enabled: bool = True
    sync_host: str = DEFAULT_SYNC_BIND_HOST
    sync_port: int = 0
    mdns_enabled: bool = True
    mdns_addresses: tuple[str, ...] | None = None
    allow_mdns_loopback: bool = False
    enable_diary_mirror: bool = True
    mirror_retry_interval_s: float = 5.0
    sync_network_watch_interval_s: float = 15.0
    graceful_shutdown_timeout_s: int = 5
    monitor_activity: bool = False
    idle_seconds: int = DEFAULT_IDLE_SECONDS

    def __post_init__(self) -> None:
        if self.idle_seconds <= 0:
            raise ValueError("idle_seconds must be positive")
        cleaned_local = self.local_host.strip().lower()
        if cleaned_local not in _LOOPBACK_BIND_HOSTS:
            raise ValueError(
                f"Local Electron API MUST bind strictly to a loopback host "
                f"({sorted(_LOOPBACK_BIND_HOSTS)}), got {self.local_host!r}"
            )
        _validate_port(self.local_port, "local_port")
        _validate_port(self.sync_port, "sync_port")
        if self.local_api_token is not None and (
            not self.local_api_token or self.local_api_token != self.local_api_token.strip()
        ):
            raise ValueError("local_api_token must be a non-empty trimmed string when provided")
        if self.graceful_shutdown_timeout_s < 1:
            raise ValueError("graceful_shutdown_timeout_s must be >= 1")
        if isinstance(self.mirror_retry_interval_s, bool) or self.mirror_retry_interval_s < 0:
            raise ValueError("mirror_retry_interval_s must be >= 0 (not bool)")


@dataclass(frozen=True, slots=True)
class RuntimeEndpoints:
    """Active endpoints & handshake metadata emitted once both listeners are accepting traffic."""

    instance_id: str
    local_url: str
    local_port: int
    local_api_token: str
    sync_enabled: bool
    sync_url: str | None
    sync_port: int | None
    sync_tls_fingerprint: str | None
    mdns_enabled: bool
    mdns_service_type: str
    mdns_service_name: str | None
    lan_addresses: tuple[str, ...]
    sync_error_code: str | None = None
    sync_error_detail: str | None = None

    def to_ready_payload(self) -> dict[str, Any]:
        return {
            "event": "ready",
            "instance_id": self.instance_id,
            "local_url": self.local_url,
            "local_port": self.local_port,
            "local_api_token": self.local_api_token,
            "sync_enabled": self.sync_enabled,
            "sync_url": self.sync_url,
            "sync_port": self.sync_port,
            "sync_tls_fingerprint": self.sync_tls_fingerprint,
            "mdns_enabled": self.mdns_enabled,
            "mdns_service_type": self.mdns_service_type,
            "mdns_service_name": self.mdns_service_name,
            "lan_addresses": list(self.lan_addresses),
            "sync_error_code": self.sync_error_code,
            "sync_error_detail": self.sync_error_detail,
        }


def rotate_backend_tls_identity(
    settings: Settings,
    *,
    clock: ClockPort | None = None,
) -> TlsIdentity:
    """Explicitly rotate the persisted Sync Host TLS identity for a given backend data dir."""
    with AppContainer.build(settings, clock=clock, enable_diary_mirror=False) as container:
        return rotate_sync_tls_identity(
            settings.paths.tls_dir,
            host_instance_id=container.instance_id,
            clock=clock,
        )


class BackendRuntime:
    """Orchestrates AppContainer + TLS LAN Sync Host + Async mDNS + Local Electron HTTP API."""

    def __init__(
        self,
        config: RuntimeConfig,
        *,
        clock: ClockPort | None = None,
        async_zeroconf_factory: Callable[[Sequence[str]], AsyncZeroconfClientPort] | None = None,
    ) -> None:
        self._config = config
        self._clock = clock
        self._async_zeroconf_factory = async_zeroconf_factory
        self._container: AppContainer | None = None
        self._tls_identity: TlsIdentity | None = None
        self._advertiser: AsyncLanSyncAdvertiser | None = None
        self._local_app: FastAPI | None = None
        self._local_server: _EmbeddedUvicornServer | None = None
        self._sync_server: _EmbeddedUvicornServer | None = None
        self._server_tasks: list[asyncio.Task[None]] = []
        self._mirror_retry_task: asyncio.Task[None] | None = None
        self._mirror_stop_event: asyncio.Event | None = None
        self._network_watch_task: asyncio.Task[None] | None = None
        self._network_watch_stop_event: asyncio.Event | None = None
        self._network_refresh_lock = asyncio.Lock()
        self._activity_thread: threading.Thread | None = None
        self._activity_stop = threading.Event()
        self._activity_wake = threading.Event()
        self._capture_lock = asyncio.Lock()
        self._capture = CaptureState(
            config=CaptureSettings(
                enabled=config.monitor_activity, interval=1, idle_seconds=config.idle_seconds
            ),
            status="paused",
            error=None,
        )
        self._active_mirror_future: asyncio.Future[Any] | None = None
        self._sockets: list[socket.socket] = []
        self._endpoints: RuntimeEndpoints | None = None
        self._sync_host_info: SyncHostRuntimeInfo = SyncHostRuntimeInfo(enabled=False)
        self._sync_port: int | None = None
        self._started = False

    @property
    def container(self) -> AppContainer | None:
        return self._container

    @property
    def endpoints(self) -> RuntimeEndpoints | None:
        return self._endpoints

    async def _start_server(
        self,
        server: _EmbeddedUvicornServer,
        sock: socket.socket,
        label: str,
    ) -> asyncio.Task[None]:
        task = asyncio.create_task(server.serve(sockets=[sock]), name=f"uvicorn-{label}")
        # Track immediately so stop() cancels/awaits even on startup TimeoutError/CancelledError.
        self._server_tasks.append(task)
        loop = asyncio.get_running_loop()
        deadline = loop.time() + _STARTUP_TIMEOUT_S
        while not server.started:
            if task.done():
                await task
                raise RuntimeError(f"Server {label!r} exited before marking started")
            if loop.time() >= deadline:
                server.should_exit = True
                raise TimeoutError(f"Timed out waiting for {label!r} server to start")
            await asyncio.sleep(0.01)
        return task

    async def refresh_sync_network(
        self,
        addresses: Sequence[str] | None = None,
    ) -> SyncHostRuntimeInfo:
        """Re-enumerate physical LAN adapters and refresh mDNS + SyncHostRuntimeInfo."""
        async with self._network_refresh_lock:
            cfg = self._config
            if (
                not self._sync_host_info.enabled
                or self._sync_port is None
                or self._tls_identity is None
            ):
                return self._sync_host_info

            explicit = addresses if addresses is not None else cfg.mdns_addresses
            resolved = _resolve_sync_advertise_addresses(cfg.sync_host, explicit)
            mdns_active = False
            mdns_service_name: str | None = None
            effective_addrs = resolved

            if cfg.mdns_enabled and self._advertiser is not None:
                effective_addrs = await self._advertiser.refresh_addresses(resolved)
                mdns_active = self._advertiser.is_running
                mdns_service_name = self._advertiser.service_name

            updated = SyncHostRuntimeInfo(
                enabled=True,
                port=self._sync_port,
                tls_fingerprint=str(self._tls_identity.fingerprint),
                mdns_service_type=MDNS_SERVICE_TYPE,
                mdns_service_name=mdns_service_name,
                lan_addresses=effective_addrs,
            )
            self._sync_host_info = updated
            if self._local_app is not None:
                self._local_app.state.sync_host_info = updated
            if self._endpoints is not None:
                self._endpoints = replace(
                    self._endpoints,
                    sync_url=_compute_sync_url(cfg.sync_host, self._sync_port, effective_addrs),
                    mdns_enabled=mdns_active,
                    mdns_service_name=mdns_service_name,
                    lan_addresses=effective_addrs,
                )
            return updated

    async def start(self) -> RuntimeEndpoints:
        if self._started and self._endpoints is not None:
            return self._endpoints

        cfg = self._config
        token = cfg.local_api_token or secrets.token_urlsafe(32)
        try:
            container = AppContainer.build(
                cfg.settings,
                clock=self._clock,
                enable_diary_mirror=cfg.enable_diary_mirror,
            )
            self._container = container
            self._capture.config = container.preferences.capture(self._capture.config)
            if self._capture.config.enabled:
                self._start_activity(container)

            # 0. Explicit startup recovery of unfinished mirror outbox tasks & orphan backups.
            if container.diary_mirror is not None:
                recovery_report = await asyncio.to_thread(container.diary_mirror.recover_pending)
                for err_date, msg in recovery_report.errors.items():
                    _LOGGER.warning("Startup mirror recovery deferred for %s: %s", err_date, msg)

            sync_active = False
            sync_port: int | None = None
            tls_identity: TlsIdentity | None = None
            lan_addresses: tuple[str, ...] = ()
            mdns_service_name: str | None = None
            mdns_active = False
            sync_error_code: str | None = None
            sync_error_detail: str | None = None

            # 1. Start LAN HTTPS Sync Host + Async mDNS FIRST so Local API sees final immutable state.
            if cfg.sync_enabled:
                try:
                    tls_identity = ensure_sync_tls_identity(
                        cfg.settings.paths.tls_dir,
                        host_instance_id=container.instance_id,
                        clock=self._clock,
                    )
                except DataIntegrityError as exc:
                    # Degrade ONLY the LAN Sync Host (fail-closed) so local Electron diary access stays up.
                    sync_error_code = exc.code
                    sync_error_detail = str(exc)
                    _LOGGER.error(
                        "LAN Sync Host disabled due to TLS identity error [%s]: %s",
                        exc.code,
                        exc,
                    )
                else:
                    self._tls_identity = tls_identity
                    container.pairing_service.set_default_cert_fingerprint(
                        str(tls_identity.fingerprint)
                    )
                    sync_sock, sync_port = _bind_tcp_socket(cfg.sync_host, cfg.sync_port)
                    self._sockets.append(sync_sock)
                    self._sync_port = sync_port
                    lan_addresses = _resolve_sync_advertise_addresses(
                        cfg.sync_host,
                        cfg.mdns_addresses,
                    )

                    sync_app = create_sync_app(container)
                    captured_identity = tls_identity

                    def _ssl_factory(
                        _uv_cfg: uvicorn.Config,
                        _default_factory: Callable[[], ssl.SSLContext],
                    ) -> ssl.SSLContext:
                        return create_server_ssl_context(captured_identity)

                    sync_uv_cfg = uvicorn.Config(
                        sync_app,
                        host=cfg.sync_host,
                        port=sync_port,
                        log_config=None,
                        access_log=False,
                        server_header=False,
                        proxy_headers=False,
                        ssl_context_factory=_ssl_factory,
                        timeout_graceful_shutdown=cfg.graceful_shutdown_timeout_s,
                    )
                    self._sync_server = _EmbeddedUvicornServer(sync_uv_cfg)
                    await self._start_server(self._sync_server, sync_sock, "lan-sync-https")
                    sync_active = True

                    if cfg.mdns_enabled:
                        advertiser = AsyncLanSyncAdvertiser(
                            host_instance_id=container.instance_id,
                            port=sync_port,
                            cert_fingerprint=tls_identity.fingerprint,
                            addresses=lan_addresses,
                            allow_loopback=cfg.allow_mdns_loopback,
                            async_zeroconf_factory=self._async_zeroconf_factory,
                        )
                        self._advertiser = advertiser
                        mdns_active = await advertiser.start()
                        mdns_service_name = advertiser.service_name
                        if mdns_active:
                            lan_addresses = advertiser.advertised_addresses

            self._sync_host_info = SyncHostRuntimeInfo(
                enabled=sync_active,
                port=sync_port,
                tls_fingerprint=(
                    str(tls_identity.fingerprint) if tls_identity is not None else None
                ),
                mdns_service_type=MDNS_SERVICE_TYPE,
                mdns_service_name=mdns_service_name,
                lan_addresses=lan_addresses,
                error_code=sync_error_code,
                error_detail=sync_error_detail,
            )

            # 2. Start Local Electron HTTP API strictly on loopback AFTER sync state is finalized.
            local_sock, local_port = _bind_tcp_socket(cfg.local_host, cfg.local_port)
            self._sockets.append(local_sock)
            local_app = create_http_app(
                container,
                local_api_token=token,
                allowed_origins=cfg.allowed_origins,
                allowed_hosts=cfg.allowed_hosts,
                sync_host_info=self._sync_host_info,
                sync_network_refresher=self.refresh_sync_network,
                capture_reader=lambda: self._capture,
                capture_writer=self.configure_capture,
            )
            self._local_app = local_app
            local_uv_cfg = uvicorn.Config(
                local_app,
                host=cfg.local_host,
                port=local_port,
                log_config=None,
                access_log=False,
                server_header=False,
                proxy_headers=False,
                timeout_graceful_shutdown=cfg.graceful_shutdown_timeout_s,
            )
            self._local_server = _EmbeddedUvicornServer(local_uv_cfg)
            await self._start_server(self._local_server, local_sock, "local-http")

            local_url = f"http://{_format_url_host(cfg.local_host)}:{local_port}"
            sync_url = (
                _compute_sync_url(cfg.sync_host, sync_port, lan_addresses)
                if (sync_active and sync_port is not None)
                else None
            )

            self._endpoints = RuntimeEndpoints(
                instance_id=str(container.instance_id),
                local_url=local_url,
                local_port=local_port,
                local_api_token=token,
                sync_enabled=sync_active,
                sync_url=sync_url,
                sync_port=sync_port,
                sync_tls_fingerprint=(
                    str(tls_identity.fingerprint) if tls_identity is not None else None
                ),
                mdns_enabled=mdns_active,
                mdns_service_type=MDNS_SERVICE_TYPE,
                mdns_service_name=mdns_service_name,
                lan_addresses=lan_addresses,
                sync_error_code=sync_error_code,
                sync_error_detail=sync_error_detail,
            )
            self._started = True
            container.classification.start()
            if container.diary_mirror is not None and cfg.mirror_retry_interval_s > 0:
                self._mirror_stop_event = asyncio.Event()
                self._mirror_retry_task = asyncio.create_task(
                    self._run_mirror_retry_loop(container, cfg.mirror_retry_interval_s),
                    name="lifeprism-mirror-retry",
                )
            if sync_active and cfg.sync_network_watch_interval_s > 0 and cfg.mdns_addresses is None:
                self._network_watch_stop_event = asyncio.Event()
                self._network_watch_task = asyncio.create_task(
                    self._run_sync_network_watch_loop(cfg.sync_network_watch_interval_s),
                    name="lifeprism-sync-network-watch",
                )
            return self._endpoints
        except BaseException:
            await self.stop()
            raise

    def _start_activity(self, container: AppContainer) -> None:
        self._capture.status = "starting"
        self._capture.error = None
        try:
            source = WindowsActivitySource(container.db.clock)
            recorder = ActivityRecorder(
                container.activity_repository.save,
                self._capture.config.idle_seconds,
                poll_interval=self._capture.config.interval,
            )
            self._activity_stop.clear()
            self._activity_wake.clear()
            worker = threading.Thread(
                target=self._collect_activity,
                args=(source, recorder),
                name="lifeprism-activity",
                daemon=True,
            )
            worker.start()
            self._activity_thread = worker
        except OSError:
            self._capture.status = "error"
            self._capture.error = "当前会话无法启动 Windows 采集"

    async def _stop_activity(self) -> None:
        if self._activity_thread is not None:
            self._activity_stop.set()
            self._activity_wake.set()
            await asyncio.to_thread(self._activity_thread.join)
            self._activity_thread = None
        self._capture.status = "paused"
        self._capture.error = None

    async def configure_capture(self, config: CaptureSettings) -> CaptureState:
        async with self._capture_lock:
            container = self._container
            if container is None or not self._started:
                raise RuntimeError("Runtime is stopping")
            await asyncio.to_thread(
                container.preferences.write, "capture.v1", config.model_dump_json()
            )
            if config.enabled and self._activity_thread and self._activity_thread.is_alive():
                self._capture.config = config
                self._activity_wake.set()
                return self._capture
            await self._stop_activity()
            self._capture.config = config
            if config.enabled:
                self._start_activity(container)
            return self._capture

    def _collect_activity(self, source: WindowsActivitySource, recorder: ActivityRecorder) -> None:
        try:
            self._poll_activity(source, recorder)
        finally:
            source.close()

    def _poll_activity(self, source: WindowsActivitySource, recorder: ActivityRecorder) -> None:
        previous = None
        while True:
            self._activity_wake.clear()
            stopping = self._activity_stop.is_set()
            config = self._capture.config
            try:
                if config != previous:
                    recorder.configure(config.idle_seconds, config.interval)
                    previous = config
                recorder.observe(
                    source.sample(active=recorder.active, timeout_ms=config.idle_seconds * 1000)
                )
                self._capture.status = "active" if recorder.active else "idle"
                self._capture.error = None
            except Exception:
                self._capture.status = "error"
                self._capture.error = "无法采样或写入。请检查 Windows 会话与本地存储"
                _LOGGER.warning("Activity sample failed", exc_info=True)
                try:
                    recorder.close()
                except Exception:
                    _LOGGER.warning("Activity checkpoint failed", exc_info=True)
            if stopping:
                break
            self._activity_wake.wait(config.interval)
        try:
            recorder.close()
        except Exception:
            _LOGGER.warning("Activity shutdown checkpoint failed", exc_info=True)

    async def _run_mirror_retry_loop(
        self,
        container: AppContainer,
        interval_s: float,
    ) -> None:
        mirror = container.diary_mirror
        stop_event = self._mirror_stop_event
        if mirror is None or stop_event is None:
            return
        while not stop_event.is_set():
            try:
                await asyncio.wait_for(stop_event.wait(), timeout=interval_s)
                break
            except TimeoutError:
                pass
            if stop_event.is_set():
                break
            worker_future = asyncio.ensure_future(asyncio.to_thread(mirror.retry_due))
            self._active_mirror_future = worker_future
            try:
                report = await asyncio.shield(worker_future)
                for err_date, msg in report.errors.items():
                    _LOGGER.warning("Background mirror retry deferred for %s: %s", err_date, msg)
            except asyncio.CancelledError:
                await asyncio.gather(worker_future, return_exceptions=True)
                raise
            except Exception:
                _LOGGER.warning("Unexpected error in background mirror retry loop", exc_info=True)
            finally:
                if self._active_mirror_future is worker_future:
                    self._active_mirror_future = None

    async def _run_sync_network_watch_loop(self, interval_s: float) -> None:
        stop_event = self._network_watch_stop_event
        if stop_event is None:
            return
        while not stop_event.is_set():
            try:
                await asyncio.wait_for(stop_event.wait(), timeout=interval_s)
                break
            except TimeoutError:
                pass
            if stop_event.is_set() or not self._started:
                break
            try:
                resolved = await asyncio.to_thread(
                    _resolve_sync_advertise_addresses,
                    self._config.sync_host,
                    None,
                )
                if resolved != self._sync_host_info.lan_addresses:
                    _LOGGER.info(
                        "LAN sync IPv4 adapters changed (%s -> %s); refreshing mDNS",
                        self._sync_host_info.lan_addresses,
                        resolved,
                    )
                    await self.refresh_sync_network(resolved)
            except asyncio.CancelledError:
                raise
            except Exception:
                _LOGGER.warning("Background sync network check failed", exc_info=True)

    async def stop(self) -> None:
        try:
            self._started = False
            net_stop = self._network_watch_stop_event
            self._network_watch_stop_event = None
            if net_stop is not None:
                net_stop.set()
            net_task = self._network_watch_task
            self._network_watch_task = None
            if net_task is not None:
                await asyncio.gather(net_task, return_exceptions=True)
            if self._container is not None:
                self._container.sync_requests.close()
                await asyncio.to_thread(self._container.classification.stop)
            async with self._capture_lock:
                await self._stop_activity()
            stop_event = self._mirror_stop_event
            self._mirror_stop_event = None
            if stop_event is not None:
                stop_event.set()
            retry_task = self._mirror_retry_task
            self._mirror_retry_task = None
            if retry_task is not None:
                # Wait for loop to exit AND any in-flight retry_due worker thread to finish
                # BEFORE closing SQLite or releasing DataDirLock (P1-08 / LC-07).
                await asyncio.gather(retry_task, return_exceptions=True)
            active_mirror = self._active_mirror_future
            self._active_mirror_future = None
            if active_mirror is not None and not active_mirror.done():
                await asyncio.gather(active_mirror, return_exceptions=True)
            advertiser = self._advertiser
            self._advertiser = None
            if advertiser is not None:
                try:
                    await advertiser.close()
                except Exception:
                    _LOGGER.warning(
                        "Error closing async mDNS advertiser during shutdown", exc_info=True
                    )

            for server in (self._sync_server, self._local_server):
                if server is not None:
                    server.should_exit = True
            self._sync_server = None
            self._local_server = None

            tasks = list(self._server_tasks)
            self._server_tasks.clear()
            if tasks:
                try:
                    async with asyncio.timeout(self._config.graceful_shutdown_timeout_s + 2):
                        await asyncio.gather(*tasks, return_exceptions=True)
                except TimeoutError:
                    for task in tasks:
                        task.cancel()
                    await asyncio.gather(*tasks, return_exceptions=True)

            sockets = list(self._sockets)
            self._sockets.clear()
            for sock in sockets:
                with contextlib.suppress(OSError):
                    sock.close()

            container = self._container
            self._container = None
            if container is not None:
                container.close()
        finally:
            self._local_app = None
            self._tls_identity = None
            self._endpoints = None
            self._sync_port = None
            self._sync_host_info = SyncHostRuntimeInfo(enabled=False)
            self._started = False

    async def serve_forever(
        self,
        *,
        on_ready: Callable[[RuntimeEndpoints], None] | None = None,
        stop_event: asyncio.Event | None = None,
    ) -> None:
        """Start listeners, notify `on_ready`, and block until stop_event / OS signal."""
        shutdown_event = stop_event or asyncio.Event()
        loop = asyncio.get_running_loop()

        def _trigger_shutdown(*_args: object) -> None:
            loop.call_soon_threadsafe(shutdown_event.set)

        installed_signals: list[tuple[signal.Signals, Any]] = []
        if threading.current_thread() is threading.main_thread():
            candidates: list[signal.Signals] = [signal.SIGINT, signal.SIGTERM]
            sigbreak: signal.Signals | None = getattr(signal, "SIGBREAK", None)
            if sigbreak is not None:
                candidates.append(sigbreak)
            for sig in candidates:
                with contextlib.suppress(OSError, ValueError):
                    prev = signal.getsignal(sig)
                    signal.signal(sig, _trigger_shutdown)
                    installed_signals.append((sig, prev))

        try:
            endpoints = await self.start()
            if on_ready is not None:
                on_ready(endpoints)

            stop_wait = asyncio.create_task(shutdown_event.wait(), name="runtime-stop-wait")
            wait_set: set[asyncio.Task[Any]] = {stop_wait, *self._server_tasks}
            try:
                done, _pending = await asyncio.wait(
                    wait_set,
                    return_when=asyncio.FIRST_COMPLETED,
                )
                for task in done:
                    if task is not stop_wait:
                        exc = task.exception()
                        if exc is not None:
                            raise exc
                        if not shutdown_event.is_set():
                            raise RuntimeError(
                                f"Server task {task.get_name()!r} exited unexpectedly"
                            )
            finally:
                stop_wait.cancel()
                with contextlib.suppress(asyncio.CancelledError):
                    await stop_wait
        finally:
            await self.stop()
            for sig, prev in installed_signals:
                with contextlib.suppress(OSError, ValueError):
                    signal.signal(sig, prev)


@contextlib.contextmanager
def running_backend(
    config: RuntimeConfig,
    *,
    clock: ClockPort | None = None,
    async_zeroconf_factory: Callable[[Sequence[str]], AsyncZeroconfClientPort] | None = None,
) -> Generator[tuple[BackendRuntime, RuntimeEndpoints], None, None]:
    """Synchronous context manager running a real dual-listener BackendRuntime on a daemon thread."""
    runtime = BackendRuntime(
        config,
        clock=clock,
        async_zeroconf_factory=async_zeroconf_factory,
    )
    ready_event = threading.Event()
    ready_box: list[RuntimeEndpoints] = []
    error_box: list[BaseException] = []
    loop_box: list[asyncio.AbstractEventLoop] = []
    stop_event_box: list[asyncio.Event] = []

    def _signal_stop() -> None:
        if loop_box and stop_event_box:
            with contextlib.suppress(RuntimeError):
                loop_box[0].call_soon_threadsafe(stop_event_box[0].set)

    def _runner() -> None:
        loop = asyncio.new_event_loop()
        asyncio.set_event_loop(loop)
        stop_ev = asyncio.Event()
        loop_box.append(loop)
        stop_event_box.append(stop_ev)

        def _on_ready(endpoints: RuntimeEndpoints) -> None:
            ready_box.append(endpoints)
            ready_event.set()

        try:
            loop.run_until_complete(runtime.serve_forever(on_ready=_on_ready, stop_event=stop_ev))
        except BaseException as exc:
            error_box.append(exc)
            ready_event.set()
        finally:
            loop.close()

    thread = threading.Thread(target=_runner, name="lifeprism-backend-runtime", daemon=True)
    thread.start()
    if not ready_event.wait(timeout=_STARTUP_TIMEOUT_S + 2.0):
        _signal_stop()
        thread.join(timeout=5.0)
        raise TimeoutError("Timed out waiting for BackendRuntime startup thread")
    if error_box:
        thread.join(timeout=5.0)
        raise error_box[0]
    if not ready_box:
        thread.join(timeout=5.0)
        raise RuntimeError("BackendRuntime exited without emitting ready endpoints")

    try:
        yield runtime, ready_box[0]
    finally:
        _signal_stop()
        thread.join(timeout=float(config.graceful_shutdown_timeout_s) + 5.0)
        if error_box:
            raise error_box[0]
