from __future__ import annotations

import ipaddress
import logging
import socket
import threading
import time
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from types import TracebackType
from typing import Protocol, Self, cast, override

import ifaddr
from zeroconf import ServiceBrowser, ServiceInfo, ServiceListener, Zeroconf
from zeroconf.asyncio import AsyncZeroconf

from lifeprism.adapters.sync.tls import build_sync_host_dns_label
from lifeprism.contexts.sync.domain import MDNS_SERVICE_TYPE, SYNC_PROTOCOL_VERSION
from lifeprism.shared import InstanceId, Sha256Hex, require_identifier, validate_sha256

_LOGGER = logging.getLogger(__name__)

# RFC 2544 benchmarking block commonly assigned to local VPN TUN adapters on Windows.
_VPN_TUN_BENCHMARK_NET = ipaddress.IPv4Network("198.18.0.0/15")
_RFC1918_NETS: tuple[ipaddress.IPv4Network, ...] = (
    ipaddress.IPv4Network("192.168.0.0/16"),
    ipaddress.IPv4Network("10.0.0.0/8"),
    ipaddress.IPv4Network("172.16.0.0/12"),
)
_VIRTUAL_OR_TUNNEL_NAME_TOKENS: tuple[str, ...] = (
    "hyper-v",
    "vethernet",
    "wsl",
    "docker",
    "vmware",
    "virtualbox",
    "vbox",
    "wi-fi direct",
    "wifi direct",
    "bluetooth",
    "loopback",
    "tunnel",
    "wintun",
    "wireguard",
    "openvpn",
    "zerotier",
    "tailscale",
    "clash",
    "sing-box",
    "mihomo",
    "hamachi",
    "radmin",
    "teredo",
    "isatap",
    "npcap",
    "vpn",
    "virtual",
)


@dataclass(frozen=True, slots=True)
class LanInterfaceCandidate:
    """An OS network adapter name paired with one IPv4 address."""

    adapter_name: str
    ip: str


def is_usable_lan_ipv4(raw: str) -> bool:
    """Return True if `raw` is a routable non-loopback, non-APIPA, non-TUN LAN IPv4 address."""
    try:
        addr = ipaddress.IPv4Address(raw.strip())
    except ValueError:
        return False
    if (
        addr.is_loopback
        or addr.is_link_local
        or addr.is_multicast
        or addr.is_unspecified
        or addr.is_reserved
    ):
        return False
    return addr not in _VPN_TUN_BENCHMARK_NET


def is_virtual_or_tunnel_adapter_name(name: str) -> bool:
    """Identify virtual switches, VPN TUN adapters, and Wi-Fi Direct/Bluetooth PAN NICs."""
    lower = name.strip().lower()
    if not lower:
        return False
    if any(tok in lower for tok in _VIRTUAL_OR_TUNNEL_NAME_TOKENS):
        return True
    # Linux/macOS style short virtual interface prefixes (`utun0`, `tun0`, `tap0`, `docker0`, `veth*`, `br-*`, `vmnet*`).
    return lower.startswith(("tun", "tap", "utun", "veth", "br-", "vmnet", "virbr", "wg"))


def _probe_default_route_ipv4() -> str | None:
    """Query local OS routing table for default outbound IPv4 (sends zero packets on wire)."""
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
            probe.connect(("192.0.2.1", 80))
            ip = str(probe.getsockname()[0])
            return ip if is_usable_lan_ipv4(ip) else None
    except OSError:
        return None


def _enumerate_os_ipv4_adapters() -> list[LanInterfaceCandidate]:
    found: list[LanInterfaceCandidate] = []
    try:
        for adapter in ifaddr.get_adapters():
            nice = str(adapter.nice_name or adapter.name or "")
            for ip_info in adapter.ips:
                if isinstance(ip_info.ip, str):
                    found.append(LanInterfaceCandidate(adapter_name=nice, ip=ip_info.ip))
    except OSError:
        pass
    return found


def _ipv4_numeric_sort_key(raw: str, *, default_route_ip: str | None) -> tuple[int, int, int]:
    addr = ipaddress.IPv4Address(raw)
    is_default = 0 if (default_route_ip is not None and raw == default_route_ip) else 1
    rfc_tier = len(_RFC1918_NETS)
    for idx, net in enumerate(_RFC1918_NETS):
        if addr in net:
            rfc_tier = idx
            break
    return (is_default, rfc_tier, int(addr))


def rank_lan_adapters(
    adapters: Sequence[LanInterfaceCandidate],
    *,
    default_route_ip: str | None = None,
) -> tuple[str, ...]:
    """Select and rank real physical LAN IPv4 addresses, excluding virtual/VPN/Hyper-V NICs.

    Priority: default-route physical NIC > physical RFC 1918 NIC > other physical IPv4,
    with deterministic numerical IPv4 tie-breaking (e.g. `192.168.2.5 < 192.168.100.1`).
    """
    physical_ips: set[str] = set()
    for item in adapters:
        ip = item.ip.strip()
        if not is_usable_lan_ipv4(ip):
            continue
        if is_virtual_or_tunnel_adapter_name(item.adapter_name):
            continue
        physical_ips.add(ip)

    effective_default = default_route_ip if default_route_ip in physical_ips else None
    return tuple(
        sorted(
            physical_ips,
            key=lambda ip: _ipv4_numeric_sort_key(ip, default_route_ip=effective_default),
        )
    )


def select_lan_ipv4_addresses(candidates: Sequence[str] | None = None) -> tuple[str, ...]:
    """Return prioritized LAN IPv4 addresses (uses OS adapter metadata when `candidates` is None)."""
    if candidates is not None:
        usable = {ip.strip() for ip in candidates if is_usable_lan_ipv4(ip)}
        return tuple(
            sorted(usable, key=lambda ip: _ipv4_numeric_sort_key(ip, default_route_ip=None))
        )
    return rank_lan_adapters(
        _enumerate_os_ipv4_adapters(),
        default_route_ip=_probe_default_route_ipv4(),
    )


def build_mdns_instance_label(host_instance_id: InstanceId) -> str:
    """Derive RFC 6763 ASCII DNS label (<= 63 chars), aligned 1:1 with TLS cert SAN."""
    return build_sync_host_dns_label(host_instance_id)


def build_mdns_service_name(host_instance_id: InstanceId) -> str:
    return f"{build_mdns_instance_label(host_instance_id)}.{MDNS_SERVICE_TYPE}"


@dataclass(frozen=True, slots=True)
class DiscoveredSyncHost:
    """Parsed public mDNS advertisement of a LifePrism LAN Sync Host."""

    service_name: str
    host_instance_id: InstanceId
    protocol_version: int
    cert_fingerprint: Sha256Hex
    port: int
    addresses: tuple[str, ...]

    def base_url(self, *, address_index: int = 0) -> str:
        return f"https://{self.addresses[address_index]}:{self.port}"


def build_sync_service_info(
    *,
    host_instance_id: InstanceId,
    port: int,
    cert_fingerprint: Sha256Hex,
    addresses: Sequence[str],
    protocol_version: int = SYNC_PROTOCOL_VERSION,
    allow_loopback: bool = False,
) -> ServiceInfo:
    """Build a zeroconf ServiceInfo advertising strictly public sync discovery metadata."""
    cleaned_id = InstanceId(require_identifier(str(host_instance_id), "host_instance_id"))
    if any(ord(ch) < 33 or ord(ch) > 126 for ch in str(cleaned_id)):
        raise ValueError("host_instance_id must be printable non-whitespace ASCII")
    if isinstance(port, bool) or not (1 <= port <= 65535):
        raise ValueError(f"port must be in [1, 65535], got {port!r}")
    if isinstance(protocol_version, bool) or protocol_version < 1:
        raise ValueError(f"protocol_version must be >= 1, got {protocol_version!r}")
    checked_fp = validate_sha256(str(cert_fingerprint))

    packed_ips: list[bytes] = []
    seen: set[str] = set()
    for raw in addresses:
        addr = ipaddress.IPv4Address(raw.strip())
        canonical = str(addr)
        if not is_usable_lan_ipv4(canonical) and not (allow_loopback and addr.is_loopback):
            raise ValueError(f"Refusing to advertise unusable mDNS IPv4 address: {canonical!r}")
        if canonical not in seen:
            seen.add(canonical)
            packed_ips.append(addr.packed)
    if not packed_ips:
        raise ValueError("At least one valid IPv4 address is required for mDNS ServiceInfo")

    label = build_mdns_instance_label(cleaned_id)
    service_name = f"{label}.{MDNS_SERVICE_TYPE}"
    properties: dict[str, str] = {
        "v": str(protocol_version),
        "id": str(cleaned_id),
        "fp": str(checked_fp),
        "tls": "1",
    }
    return ServiceInfo(
        type_=MDNS_SERVICE_TYPE,
        name=service_name,
        addresses=packed_ips,
        port=port,
        properties=properties,
        server=f"{label}.local.",
    )


def _decode_txt_properties(raw_props: dict[bytes, bytes | None]) -> dict[str, str]:
    """Decode RFC 6763 TXT records: case-insensitive ASCII keys, first occurrence wins."""
    decoded: dict[str, str] = {}
    for raw_k, raw_v in raw_props.items():
        if raw_v is None:
            continue
        try:
            k = raw_k.decode("ascii").lower()
            v = raw_v.decode("utf-8")
        except UnicodeDecodeError:
            continue
        if k not in decoded:
            decoded[k] = v
    return decoded


def parse_sync_service_info(
    info: ServiceInfo,
    *,
    allow_loopback: bool = False,
) -> DiscoveredSyncHost | None:
    """Parse and strictly validate a zeroconf ServiceInfo; return None for malformed records."""
    if info.type.lower() != MDNS_SERVICE_TYPE:
        return None
    if info.port is None or not (1 <= info.port <= 65535):
        return None

    props = _decode_txt_properties(info.properties)
    if props.get("tls") != "1":
        return None

    raw_ver = props.get("v", "")
    if not (raw_ver.isascii() and raw_ver.isdigit()):
        return None
    protocol_version = int(raw_ver)
    if protocol_version < 1:
        return None

    raw_id = props.get("id", "")
    try:
        host_instance_id = InstanceId(require_identifier(raw_id, "id"))
    except ValueError:
        return None
    if any(ord(ch) < 33 or ord(ch) > 126 for ch in str(host_instance_id)):
        return None

    raw_fp = props.get("fp", "")
    try:
        cert_fingerprint = validate_sha256(raw_fp)
    except ValueError:
        return None

    parsed_addrs: list[str] = []
    seen: set[str] = set()
    for raw_addr in info.parsed_addresses():
        try:
            addr = ipaddress.IPv4Address(raw_addr)
        except ValueError:
            continue
        text = str(addr)
        if not is_usable_lan_ipv4(text) and not (allow_loopback and addr.is_loopback):
            continue
        if text not in seen:
            seen.add(text)
            parsed_addrs.append(text)
    if not parsed_addrs:
        return None

    return DiscoveredSyncHost(
        service_name=info.name,
        host_instance_id=host_instance_id,
        protocol_version=protocol_version,
        cert_fingerprint=cert_fingerprint,
        port=info.port,
        addresses=tuple(parsed_addrs),
    )


class ZeroconfClientPort(Protocol):
    """Minimal sync Zeroconf lifecycle port for unit testing without real multicast sockets."""

    def register_service(self, info: ServiceInfo) -> None: ...

    def update_service(self, info: ServiceInfo) -> None: ...

    def unregister_service(self, info: ServiceInfo) -> None: ...

    def get_service_info(
        self,
        type_: str,
        name: str,
        timeout: int = 3000,
    ) -> ServiceInfo | None: ...

    def close(self) -> None: ...


class AsyncZeroconfClientPort(Protocol):
    """Minimal native async Zeroconf lifecycle port used inside asyncio BackendRuntime."""

    async def async_register_service(self, info: ServiceInfo) -> None: ...

    async def async_update_service(self, info: ServiceInfo) -> None: ...

    async def async_unregister_service(self, info: ServiceInfo) -> None: ...

    async def async_close(self) -> None: ...


def _default_sync_zeroconf(interfaces: Sequence[str]) -> ZeroconfClientPort:
    # Explicitly disable asyncio loop attachment so sync callers never hit EventLoopBlocked.
    return cast(ZeroconfClientPort, Zeroconf(interfaces=list(interfaces), use_asyncio=False))


def _default_async_zeroconf(interfaces: Sequence[str]) -> AsyncZeroconfClientPort:
    return cast(AsyncZeroconfClientPort, AsyncZeroconf(interfaces=list(interfaces)))


class AsyncLanSyncAdvertiser:
    """Native asyncio mDNS/Bonjour advertiser for BackendRuntime (zero EventLoopBlocked)."""

    def __init__(
        self,
        *,
        host_instance_id: InstanceId,
        port: int,
        cert_fingerprint: Sha256Hex,
        protocol_version: int = SYNC_PROTOCOL_VERSION,
        addresses: Sequence[str] | None = None,
        allow_loopback: bool = False,
        async_zeroconf_factory: Callable[[Sequence[str]], AsyncZeroconfClientPort] | None = None,
    ) -> None:
        self._host_instance_id = host_instance_id
        self._port = port
        self._cert_fingerprint = validate_sha256(str(cert_fingerprint))
        self._protocol_version = protocol_version
        self._explicit_addresses = tuple(addresses) if addresses is not None else None
        self._allow_loopback = allow_loopback
        self._factory = async_zeroconf_factory or _default_async_zeroconf
        self._azc: AsyncZeroconfClientPort | None = None
        self._info: ServiceInfo | None = None
        self._advertised_addresses: tuple[str, ...] = ()

    @property
    def is_running(self) -> bool:
        return self._azc is not None and self._info is not None

    @property
    def service_name(self) -> str | None:
        return self._info.name if self._info is not None else None

    @property
    def advertised_addresses(self) -> tuple[str, ...]:
        return self._advertised_addresses

    async def start(self) -> bool:
        if self._azc is not None:
            return True
        resolved = (
            self._explicit_addresses
            if self._explicit_addresses is not None
            else select_lan_ipv4_addresses()
        )
        if not resolved:
            _LOGGER.warning(
                "Skipping mDNS sync advertisement: no usable physical LAN IPv4 addresses detected"
            )
            return False

        info = build_sync_service_info(
            host_instance_id=self._host_instance_id,
            port=self._port,
            cert_fingerprint=self._cert_fingerprint,
            addresses=resolved,
            protocol_version=self._protocol_version,
            allow_loopback=self._allow_loopback,
        )
        azc = self._factory(resolved)
        try:
            await azc.async_register_service(info)
        except BaseException:
            await azc.async_close()
            raise
        self._azc = azc
        self._info = info
        self._advertised_addresses = tuple(info.parsed_addresses())
        return True

    async def refresh_addresses(self, addresses: Sequence[str] | None = None) -> tuple[str, ...]:
        """Re-enumerate LAN NICs and update/start/stop mDNS advertisement cleanly."""
        if addresses is not None:
            self._explicit_addresses = tuple(addresses)
        resolved = (
            self._explicit_addresses
            if self._explicit_addresses is not None
            else select_lan_ipv4_addresses()
        )
        if not resolved:
            await self.close()
            return ()

        if resolved == self._advertised_addresses and self.is_running:
            return self._advertised_addresses

        # Recreating the interface-scoped AsyncZeroconf binds the newly active NICs cleanly.
        await self.close()
        await self.start()
        return self._advertised_addresses

    async def close(self) -> None:
        azc = self._azc
        info = self._info
        self._azc = None
        self._info = None
        self._advertised_addresses = ()

        if azc is None:
            return
        try:
            if info is not None:
                try:
                    await azc.async_unregister_service(info)
                except Exception:
                    _LOGGER.warning(
                        "Failed to unregister async mDNS service cleanly", exc_info=True
                    )
        finally:
            await azc.async_close()


class LanSyncAdvertiser:
    """Synchronous mDNS/Bonjour advertiser (`use_asyncio=False` so it never deadlocks loops)."""

    def __init__(
        self,
        *,
        host_instance_id: InstanceId,
        port: int,
        cert_fingerprint: Sha256Hex,
        protocol_version: int = SYNC_PROTOCOL_VERSION,
        addresses: Sequence[str] | None = None,
        allow_loopback: bool = False,
        zeroconf_factory: Callable[[Sequence[str]], ZeroconfClientPort] | None = None,
    ) -> None:
        self._host_instance_id = host_instance_id
        self._port = port
        self._cert_fingerprint = validate_sha256(str(cert_fingerprint))
        self._protocol_version = protocol_version
        self._explicit_addresses = tuple(addresses) if addresses is not None else None
        self._allow_loopback = allow_loopback
        self._zeroconf_factory = zeroconf_factory or _default_sync_zeroconf
        self._lock = threading.Lock()
        self._zc: ZeroconfClientPort | None = None
        self._info: ServiceInfo | None = None
        self._advertised_addresses: tuple[str, ...] = ()

    @property
    def is_running(self) -> bool:
        with self._lock:
            return self._zc is not None and self._info is not None

    @property
    def service_name(self) -> str | None:
        with self._lock:
            return self._info.name if self._info is not None else None

    @property
    def advertised_addresses(self) -> tuple[str, ...]:
        with self._lock:
            return self._advertised_addresses

    def start(self) -> bool:
        """Start mDNS advertisement. Returns False cleanly if host is offline (no LAN IPv4)."""
        with self._lock:
            if self._zc is not None:
                return True
            resolved_addrs = (
                self._explicit_addresses
                if self._explicit_addresses is not None
                else select_lan_ipv4_addresses()
            )
            if not resolved_addrs:
                _LOGGER.warning(
                    "Skipping mDNS sync advertisement: no usable physical LAN IPv4 addresses detected"
                )
                return False

            info = build_sync_service_info(
                host_instance_id=self._host_instance_id,
                port=self._port,
                cert_fingerprint=self._cert_fingerprint,
                addresses=resolved_addrs,
                protocol_version=self._protocol_version,
                allow_loopback=self._allow_loopback,
            )
            zc = self._zeroconf_factory(resolved_addrs)
            try:
                zc.register_service(info)
            except BaseException:
                zc.close()
                raise
            self._zc = zc
            self._info = info
            self._advertised_addresses = tuple(info.parsed_addresses())
            return True

    def close(self) -> None:
        with self._lock:
            zc = self._zc
            info = self._info
            self._zc = None
            self._info = None
            self._advertised_addresses = ()

        if zc is None:
            return
        try:
            if info is not None:
                try:
                    zc.unregister_service(info)
                except Exception:
                    _LOGGER.warning("Failed to unregister mDNS service cleanly", exc_info=True)
        finally:
            zc.close()

    def __enter__(self) -> Self:
        self.start()
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc: BaseException | None,
        tb: TracebackType | None,
    ) -> None:
        self.close()


class _SyncServiceListener(ServiceListener):
    def __init__(self, on_change: Callable[[Zeroconf, str, str, bool], None]) -> None:
        self._on_change = on_change

    @override
    def add_service(self, zc: Zeroconf, type_: str, name: str) -> None:
        self._on_change(zc, type_, name, True)

    @override
    def update_service(self, zc: Zeroconf, type_: str, name: str) -> None:
        self._on_change(zc, type_, name, True)

    @override
    def remove_service(self, zc: Zeroconf, type_: str, name: str) -> None:
        self._on_change(zc, type_, name, False)


class LanSyncBrowser:
    """Discovers LifePrism LAN Sync Hosts broadcasting `_lifeprism-sync._tcp.local.`."""

    def __init__(
        self,
        *,
        resolve_timeout_ms: int = 1500,
        allow_loopback: bool = False,
        zeroconf_factory: Callable[[], Zeroconf] | None = None,
    ) -> None:
        if resolve_timeout_ms <= 0:
            raise ValueError("resolve_timeout_ms must be positive")
        self._resolve_timeout_ms = resolve_timeout_ms
        self._allow_loopback = allow_loopback
        self._zeroconf_factory = zeroconf_factory or (lambda: Zeroconf(use_asyncio=False))
        self._lock = threading.Lock()
        self._hosts: dict[str, DiscoveredSyncHost] = {}
        self._zc: Zeroconf | None = None
        self._browser: ServiceBrowser | None = None
        self._closed = False

    def handle_service_event(
        self, zc: ZeroconfClientPort, type_: str, name: str, present: bool
    ) -> None:
        """Process one add/update/remove discovery event safely (fault-isolated & close-aware)."""
        with self._lock:
            if self._closed:
                return
            if not present:
                self._hosts.pop(name, None)
                return

        try:
            info = zc.get_service_info(type_, name, timeout=self._resolve_timeout_ms)
        except Exception:
            _LOGGER.debug("Ignoring mDNS resolve failure for %s", name, exc_info=True)
            return

        if info is None:
            return
        parsed = parse_sync_service_info(info, allow_loopback=self._allow_loopback)
        with self._lock:
            if self._closed:
                return
            if parsed is None:
                self._hosts.pop(name, None)
            else:
                self._hosts[name] = parsed

    def _on_zeroconf_event(self, zc: Zeroconf, type_: str, name: str, present: bool) -> None:
        self.handle_service_event(cast(ZeroconfClientPort, zc), type_, name, present)

    def start(self) -> None:
        with self._lock:
            if self._zc is not None:
                return
            self._closed = False
            zc = self._zeroconf_factory()
            try:
                listener = _SyncServiceListener(self._on_zeroconf_event)
                browser = ServiceBrowser(zc, MDNS_SERVICE_TYPE, listener=listener)
            except BaseException:
                zc.close()
                raise
            self._zc = zc
            self._browser = browser

    def snapshot(self) -> list[DiscoveredSyncHost]:
        with self._lock:
            return sorted(self._hosts.values(), key=lambda h: h.service_name)

    def discover_once(self, *, timeout_s: float = 1.5) -> list[DiscoveredSyncHost]:
        if timeout_s < 0:
            raise ValueError("timeout_s must be non-negative")
        self.start()
        if timeout_s > 0:
            time.sleep(timeout_s)
        return self.snapshot()

    def close(self) -> None:
        with self._lock:
            self._closed = True
            self._hosts.clear()
            browser = self._browser
            zc = self._zc
            self._browser = None
            self._zc = None
        try:
            if browser is not None:
                browser.cancel()
        finally:
            if zc is not None:
                zc.close()

    def __enter__(self) -> Self:
        self.start()
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc: BaseException | None,
        tb: TracebackType | None,
    ) -> None:
        self.close()
