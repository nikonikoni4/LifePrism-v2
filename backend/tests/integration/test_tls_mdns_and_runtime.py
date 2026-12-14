from __future__ import annotations

import asyncio
import contextlib
import json
import os
import shutil
import socket
import ssl
import stat
import subprocess
import sys
import threading
import time
from collections.abc import Generator, Sequence
from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any, cast, override

import httpcore
import httpx
import pytest
import uvicorn
from cryptography import x509
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import ExtendedKeyUsageOID
from starlette.types import Receive, Scope, Send
from zeroconf import ServiceInfo

from lifeprism.adapters.http import create_http_app
from lifeprism.adapters.sync import (
    DEFAULT_CERT_VALIDITY_DAYS,
    MAX_CERT_VALIDITY_DAYS,
    MDNS_SERVICE_TYPE,
    SYNC_TLS_CERT_FILENAME,
    SYNC_TLS_KEY_FILENAME,
    HttpSyncTransport,
    LanInterfaceCandidate,
    LanSyncAdvertiser,
    LanSyncBrowser,
    PinnedTlsStream,
    PinnedTlsTransport,
    build_mdns_service_name,
    build_pinned_sync_client,
    build_sync_service_info,
    claim_pairing_code,
    create_server_ssl_context,
    ensure_sync_tls_identity,
    is_usable_lan_ipv4,
    parse_sync_service_info,
    rank_lan_adapters,
    rotate_sync_tls_identity,
    select_lan_ipv4_addresses,
)
from lifeprism.bootstrap import AppContainer
from lifeprism.cli import LOCAL_API_AUTH_ENV_VAR, parse_runtime_config
from lifeprism.infra.config import AppPaths, Settings, UnsafeDataPathError
from lifeprism.runtime import (
    DEFAULT_SYNC_BIND_HOST,
    BackendRuntime,
    RuntimeConfig,
    running_backend,
)
from lifeprism.shared import (
    DataIntegrityError,
    InstanceId,
    LocalDate,
    Sha256Hex,
    require_ascii_device_prefix,
)


class _MutableClock:
    def __init__(self, start: datetime | None = None) -> None:
        self._now = start or datetime(2026, 12, 10, 12, 0, 0, tzinfo=UTC)

    def now_utc(self) -> datetime:
        return self._now

    def advance_days(self, days: int) -> None:
        self._now += timedelta(days=days)

    def rewind_minutes(self, minutes: int) -> None:
        self._now -= timedelta(minutes=minutes)


class _FakeSyncZeroconf:
    """In-memory ZeroconfClientPort fake for deterministic sync mDNS tests."""

    def __init__(self, *, fail_on_register: bool = False) -> None:
        self.fail_on_register = fail_on_register
        self.registered: list[ServiceInfo] = []
        self.unregistered: list[ServiceInfo] = []
        self.closed = False

    def register_service(self, info: ServiceInfo) -> None:
        if self.fail_on_register:
            raise OSError("Simulated multicast socket bind failure")
        self.registered.append(info)

    def update_service(self, info: ServiceInfo) -> None:
        self.registered.append(info)

    def unregister_service(self, info: ServiceInfo) -> None:
        self.unregistered.append(info)

    def get_service_info(
        self,
        type_: str,
        name: str,
        timeout: int = 3000,
    ) -> ServiceInfo | None:
        for info in reversed(self.registered):
            if info.type == type_ and info.name == name:
                return info
        return None

    def close(self) -> None:
        self.closed = True


class _FakeAsyncZeroconf:
    """In-memory AsyncZeroconfClientPort fake for deterministic BackendRuntime mDNS tests."""

    def __init__(
        self,
        interfaces: Sequence[str],
        *,
        fail_on_register: bool = False,
    ) -> None:
        self.interfaces = tuple(interfaces)
        self.fail_on_register = fail_on_register
        self.registered: list[ServiceInfo] = []
        self.unregistered: list[ServiceInfo] = []
        self.closed = False

    async def async_register_service(self, info: ServiceInfo) -> None:
        if self.fail_on_register:
            raise OSError("Simulated async multicast bind failure")
        self.registered.append(info)

    async def async_update_service(self, info: ServiceInfo) -> None:
        self.registered.append(info)

    async def async_unregister_service(self, info: ServiceInfo) -> None:
        self.unregistered.append(info)

    async def async_close(self) -> None:
        self.closed = True


class _FakeRawStream(httpcore.NetworkStream):
    def __init__(self) -> None:
        self.closed = False

    @override
    def read(self, max_bytes: int, timeout: float | None = None) -> bytes:
        return b""

    @override
    def write(self, buffer: bytes, timeout: float | None = None) -> None:
        return None

    @override
    def close(self) -> None:
        self.closed = True

    @override
    def start_tls(
        self,
        ssl_context: ssl.SSLContext,
        server_hostname: str | None = None,
        timeout: float | None = None,
    ) -> httpcore.NetworkStream:
        return self

    @override
    def get_extra_info(self, info: str) -> Any:
        return None


@contextlib.contextmanager
def _run_rogue_https_spy_server(
    tls_dir: Path,
    *,
    redirect_location: str | None = None,
) -> Generator[tuple[str, Sha256Hex, list[str]], None, None]:
    """Spin up a real HTTPS server with an independent rogue cert and record HTTP hits."""
    rogue_identity = ensure_sync_tls_identity(
        tls_dir,
        host_instance_id=InstanceId("rogue-mitm-host"),
    )
    received_paths: list[str] = []

    async def _spy_asgi(scope: Scope, _receive: Receive, send: Send) -> None:
        if scope["type"] == "http":
            received_paths.append(str(scope.get("path", "")))
            if redirect_location is not None:
                await send(
                    {
                        "type": "http.response.start",
                        "status": 302,
                        "headers": [(b"location", redirect_location.encode("ascii"))],
                    }
                )
                await send({"type": "http.response.body", "body": b""})
                return
            await send(
                {
                    "type": "http.response.start",
                    "status": 200,
                    "headers": [(b"content-type", b"application/json")],
                }
            )
            await send({"type": "http.response.body", "body": b"{}"})

    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.bind(("127.0.0.1", 0))
    sock.listen(16)
    sock.setblocking(False)
    port = int(sock.getsockname()[1])

    class _NoSigServer(uvicorn.Server):
        @override
        @contextlib.contextmanager
        def capture_signals(self) -> Generator[None, None, None]:
            yield

    uv_cfg = uvicorn.Config(
        _spy_asgi,
        host="127.0.0.1",
        port=port,
        log_config=None,
        access_log=False,
        server_header=False,
        ssl_context_factory=lambda _c, _d: create_server_ssl_context(rogue_identity),
        timeout_graceful_shutdown=2,
    )
    server = _NoSigServer(uv_cfg)
    ready = threading.Event()
    errors: list[BaseException] = []

    def _thread_main() -> None:
        loop = asyncio.new_event_loop()
        asyncio.set_event_loop(loop)

        async def _serve() -> None:
            task = asyncio.create_task(server.serve(sockets=[sock]))
            while not server.started and not task.done():
                await asyncio.sleep(0.01)
            ready.set()
            await task

        try:
            loop.run_until_complete(_serve())
        except BaseException as exc:
            errors.append(exc)
            ready.set()
        finally:
            loop.close()

    t = threading.Thread(target=_thread_main, daemon=True)
    t.start()
    assert ready.wait(timeout=10.0), "Rogue HTTPS spy server failed to start"
    try:
        yield f"https://127.0.0.1:{port}", rogue_identity.fingerprint, received_paths
    finally:
        server.should_exit = True
        t.join(timeout=5.0)
        with contextlib.suppress(OSError):
            sock.close()
        if errors:
            raise errors[0]


def test_tls_identity_apple_ht210176_acl_concurrency_rotation_and_guards(tmp_path: Path) -> None:
    """Verify Apple <=825d compliance, Windows NTFS DACL, lockfile race safety, and fail-closed guards."""
    clock = _MutableClock()
    tls_dir = tmp_path / "tls"
    host_id = InstanceId("win-test#0123456789ab")

    # 1. Concurrent fresh startup race: 8 threads get the exact same valid fingerprint (zero Key_B+Cert_A)
    with ThreadPoolExecutor(max_workers=8) as pool:
        futs = [
            pool.submit(
                ensure_sync_tls_identity,
                tls_dir,
                host_instance_id=host_id,
                clock=clock,
            )
            for _ in range(8)
        ]
        identities = [f.result() for f in futs]
    created = identities[0]
    assert all(item.fingerprint == created.fingerprint for item in identities)
    assert created.cert_path == tls_dir / SYNC_TLS_CERT_FILENAME
    assert created.key_path == tls_dir / SYNC_TLS_KEY_FILENAME
    assert len(str(created.fingerprint)) == 64

    # 2. X.509 Apple HT210176 compliance & SAN <-> mDNS server alignment
    cert = x509.load_pem_x509_certificate(created.cert_path.read_bytes())
    pub_key = cert.public_key()
    assert isinstance(pub_key, ec.EllipticCurvePublicKey)
    assert isinstance(pub_key.curve, ec.SECP256R1)
    assert (cert.not_valid_after_utc - cert.not_valid_before_utc) <= timedelta(days=825)
    bc = cert.extensions.get_extension_for_class(x509.BasicConstraints).value
    assert bc.ca is False
    ku = cert.extensions.get_extension_for_class(x509.KeyUsage).value
    assert ku.digital_signature is True
    eku = cert.extensions.get_extension_for_class(x509.ExtendedKeyUsage).value
    assert ExtendedKeyUsageOID.SERVER_AUTH in list(eku)
    san_dns = cert.extensions.get_extension_for_class(
        x509.SubjectAlternativeName
    ).value.get_values_for_type(x509.DNSName)
    svc_info = build_sync_service_info(
        host_instance_id=host_id,
        port=45678,
        cert_fingerprint=created.fingerprint,
        addresses=("192.168.1.42",),
    )
    assert svc_info.server is not None
    assert svc_info.server.rstrip(".") in san_dns

    # 3. Private key permissions: Windows owner-only NTFS DACL or POSIX 0o600
    if os.name == "nt":
        icacls_exe = shutil.which("icacls")
        assert icacls_exe is not None
        acl_out = subprocess.check_output(
            [icacls_exe, str(created.key_path)],
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        assert "OWNER RIGHTS:(F)" in acl_out
        assert "Users:" not in acl_out
        assert "Everyone:" not in acl_out
    else:
        assert stat.S_IMODE(created.key_path.stat().st_mode) == 0o600
        assert stat.S_IMODE(tls_dir.stat().st_mode) == 0o700

    # 4. Reject validity > MAX_CERT_VALIDITY_DAYS (Apple 825-day ceiling)
    with pytest.raises(ValueError, match="825-day"):
        ensure_sync_tls_identity(
            tmp_path / "tls_too_long",
            host_instance_id=host_id,
            clock=clock,
            validity_days=MAX_CERT_VALIDITY_DAYS + 1,
        )

    # 5. Long synthetic host_instance_id (>54 chars) never crashes CN and stays unique
    long_id_a = InstanceId("x" * 60 + "#aaaaaaaaaaaa")
    long_id_b = InstanceId("x" * 60 + "#bbbbbbbbbbbb")
    id_a = ensure_sync_tls_identity(
        tmp_path / "tls_long_a", host_instance_id=long_id_a, clock=clock
    )
    id_b = ensure_sync_tls_identity(
        tmp_path / "tls_long_b", host_instance_id=long_id_b, clock=clock
    )
    assert id_a.fingerprint != id_b.fingerprint
    assert build_mdns_service_name(long_id_a) != build_mdns_service_name(long_id_b)

    # Device prefix hard length cap (<= 32)
    with pytest.raises(ValueError, match="exceeds maximum"):
        require_ascii_device_prefix("a" * 33)

    # 6. Clock-rollback not_valid_before check & expiry check
    clock_past = _MutableClock(clock.now_utc() - timedelta(minutes=30))
    with pytest.raises(DataIntegrityError) as future_exc:
        ensure_sync_tls_identity(tls_dir, host_instance_id=host_id, clock=clock_past)
    assert future_exc.value.code == "TLS_CERT_NOT_YET_VALID"

    clock_expired = _MutableClock(clock.now_utc() + timedelta(days=DEFAULT_CERT_VALIDITY_DAYS + 1))
    with pytest.raises(DataIntegrityError) as exp_exc:
        ensure_sync_tls_identity(tls_dir, host_instance_id=host_id, clock=clock_expired)
    assert exp_exc.value.code == "TLS_CERT_EXPIRED"

    # 7. Explicit rotation generates a brand-new valid identity
    rotated = rotate_sync_tls_identity(tls_dir, host_instance_id=host_id, clock=clock)
    assert rotated.fingerprint != created.fingerprint
    assert (
        ensure_sync_tls_identity(tls_dir, host_instance_id=host_id, clock=clock).fingerprint
        == rotated.fingerprint
    )

    # 8. Wrong CN, swapped key, corrupted PEM, and missing key all fail closed
    with pytest.raises(DataIntegrityError) as cn_exc:
        ensure_sync_tls_identity(tls_dir, host_instance_id=InstanceId("win-other"), clock=clock)
    assert cn_exc.value.code == "TLS_IDENTITY_CORRUPT"

    other = ensure_sync_tls_identity(tmp_path / "tls_other", host_instance_id=host_id, clock=clock)
    (tls_dir / SYNC_TLS_KEY_FILENAME).write_bytes(other.key_path.read_bytes())
    with pytest.raises(DataIntegrityError) as mismatch_exc:
        ensure_sync_tls_identity(tls_dir, host_instance_id=host_id, clock=clock)
    assert mismatch_exc.value.code == "TLS_IDENTITY_CORRUPT"

    (tls_dir / SYNC_TLS_CERT_FILENAME).write_bytes(b"not a valid pem")
    with pytest.raises(DataIntegrityError) as corrupt_exc:
        ensure_sync_tls_identity(tls_dir, host_instance_id=host_id, clock=clock)
    assert corrupt_exc.value.code == "TLS_IDENTITY_CORRUPT"

    (tls_dir / SYNC_TLS_KEY_FILENAME).unlink()
    with pytest.raises(DataIntegrityError) as partial_exc:
        ensure_sync_tls_identity(tls_dir, host_instance_id=host_id, clock=clock)
    assert partial_exc.value.code == "TLS_IDENTITY_CORRUPT"

    # 9. Symlink guard (skip cleanly if OS blocks unprivileged symlink creation)
    sym_dir = tmp_path / "tls_symlink_test"
    sym_dir.mkdir()
    target_key = tmp_path / "real.key"
    target_key.write_bytes(b"dummy")
    try:
        (sym_dir / SYNC_TLS_KEY_FILENAME).symlink_to(target_key)
    except OSError:
        pass
    else:
        with pytest.raises(DataIntegrityError) as sym_exc:
            ensure_sync_tls_identity(sym_dir, host_instance_id=host_id, clock=clock)
        assert sym_exc.value.code == "TLS_IDENTITY_CORRUPT"


def test_real_https_pinned_tls_e2e_sync_mitm_zero_leak_and_network_refresh(
    tmp_path: Path,
) -> None:
    """Real dual-listener HTTPS sync succeeds with valid pin, blocks MITM, and supports live refresh."""
    win_dir = tmp_path / "win"
    ios_dir = tmp_path / "ios"
    rogue_dir = tmp_path / "rogue_tls"
    fake_azc_box: list[_FakeAsyncZeroconf] = []

    def _azc_factory(interfaces: Sequence[str]) -> _FakeAsyncZeroconf:
        azc = _FakeAsyncZeroconf(interfaces)
        fake_azc_box.append(azc)
        return azc

    cfg = RuntimeConfig(
        settings=Settings.for_testing(win_dir, device_prefix="win-e2e"),
        local_host="127.0.0.1",
        local_port=0,
        sync_enabled=True,
        sync_host="127.0.0.1",
        sync_port=0,
        mdns_enabled=True,
        mdns_addresses=("192.168.50.10",),
    )

    with running_backend(cfg, async_zeroconf_factory=_azc_factory) as (runtime, endpoints):
        assert endpoints.sync_enabled is True
        assert endpoints.sync_url is not None
        assert endpoints.sync_url.startswith("https://127.0.0.1:")
        assert endpoints.sync_port is not None
        assert endpoints.sync_port > 0
        assert endpoints.sync_tls_fingerprint is not None
        assert len(endpoints.sync_tls_fingerprint) == 64
        assert endpoints.mdns_enabled is True
        assert endpoints.mdns_service_name is not None
        assert len(fake_azc_box) == 1
        assert fake_azc_box[0].interfaces == ("192.168.50.10",)
        assert len(fake_azc_box[0].registered) == 1

        # Verify ALPN negotiation on live HTTPS Sync Host listener ("http/1.1")
        probe_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        probe_ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        probe_ctx.check_hostname = False
        probe_ctx.verify_mode = ssl.CERT_NONE
        probe_ctx.set_alpn_protocols(["http/1.1"])
        with (
            socket.create_connection(("127.0.0.1", endpoints.sync_port), timeout=5.0) as raw_s,
            probe_ctx.wrap_socket(raw_s, server_hostname="127.0.0.1") as tls_s,
        ):
            assert tls_s.selected_alpn_protocol() == "http/1.1"

        # 1. Local API enforces auth, exposes live host-info, and supports refresh-network
        with httpx.Client(base_url=endpoints.local_url, trust_env=False) as local:
            assert local.get("/api/v1/health").status_code == 401
            assert (
                local.get(
                    "/api/v1/health",
                    headers={"Host": "evil.attacker.example"},
                ).status_code
                == 403
            )

            auth_headers = {"X-LifePrism-Token": endpoints.local_api_token}
            health = local.get("/api/v1/health", headers=auth_headers)
            assert health.status_code == 200
            assert health.json()["instance_id"] == endpoints.instance_id

            host_info_resp = local.get("/api/v1/sync/host-info", headers=auth_headers)
            assert host_info_resp.status_code == 200
            host_info = cast(dict[str, Any], host_info_resp.json())
            assert host_info["enabled"] is True
            assert host_info["port"] == endpoints.sync_port
            assert host_info["tls_fingerprint"] == endpoints.sync_tls_fingerprint
            assert host_info["mdns_service_type"] == MDNS_SERVICE_TYPE
            assert host_info["mdns_service_name"] == endpoints.mdns_service_name
            assert host_info["lan_addresses"] == ["192.168.50.10"]

            refresh_resp = local.post("/api/v1/sync/refresh-network", headers=auth_headers)
            assert refresh_resp.status_code == 200
            assert refresh_resp.json()["lan_addresses"] == ["192.168.50.10"]

            # Save a diary + media attachment on Windows via Local API
            save_resp = local.put(
                "/api/v1/diaries/2026-12-10",
                json={
                    "content_md": "Hello over real TLS 1.2+!",
                    "expected_state": "absent",
                    "expected_sync_seq": 0,
                    "expected_instance_id": str(endpoints.instance_id),
                },
                headers=auth_headers,
            )
            assert save_resp.status_code == 200
            blob_payload = b"TLS-PINNED-BINARY-PAYLOAD-" * 1500
            media_resp = local.post(
                "/api/v1/media",
                params={
                    "owner_type": "diary",
                    "owner_id": "2026-12-10",
                    "media_kind": "image",
                    "ext": "png",
                    "mime_type": "image/png",
                },
                content=blob_payload,
                headers={**auth_headers, "Content-Type": "application/octet-stream"},
            )
            assert media_resp.status_code == 201
            uploaded_sha = cast(dict[str, Any], media_resp.json())["sha256"]

            # Challenge auto-populates cert_fingerprint & rejects spoofed override
            bad_fp_resp = local.post(
                "/api/v1/sync/pairing/challenge",
                json={"cert_fingerprint": "0" * 64},
                headers=auth_headers,
            )
            assert bad_fp_resp.status_code == 400
            assert bad_fp_resp.json()["code"] == "CERT_FINGERPRINT_MISMATCH"

            chal_resp = local.post(
                "/api/v1/sync/pairing/challenge",
                json={},
                headers=auth_headers,
            )
            assert chal_resp.status_code == 201
            chal = cast(dict[str, Any], chal_resp.json())
            assert chal["cert_fingerprint"] == endpoints.sync_tls_fingerprint
            pair_code = str(chal["pair_code"])

        # 2. iOS client pairs and performs full diary + blob sync over REAL pinned HTTPS
        with AppContainer.build(
            Settings.for_testing(ios_dir, device_prefix="ios-e2e"),
            enable_diary_mirror=False,
        ) as ios:
            ios.diary_service.save_diary(
                LocalDate("2026-12-09"),
                "Written offline on iOS",
                expected=ios.diary_service.get_diary_snapshot("2026-12-09").to_expected_version(),
            )

            claimed = claim_pairing_code(
                pair_code=pair_code,
                display_name="iPhone 16 Pro",
                client_instance_id=ios.instance_id,
                base_url=endpoints.sync_url,
                pinned_cert_fingerprint=endpoints.sync_tls_fingerprint,
            )
            assert claimed.host_instance_id == endpoints.instance_id

            with HttpSyncTransport(
                bearer_token=claimed.bearer_token,
                base_url=endpoints.sync_url,
                pinned_cert_fingerprint=endpoints.sync_tls_fingerprint,
            ) as transport:
                summary = ios.sync_engine.sync_with(transport, sync_blobs=True)
                assert summary.pulled_rows >= 2
                assert summary.pushed_rows >= 1
                assert summary.blobs_downloaded == 1

            pulled_diary = ios.diary_service.get_diary(LocalDate("2026-12-10"))
            assert pulled_diary is not None
            assert pulled_diary.content_md == "Hello over real TLS 1.2+!"
            assert ios.blob_store.get(Sha256Hex(uploaded_sha)) == blob_payload

            assert runtime.container is not None
            pushed_diary = runtime.container.diary_service.get_diary(LocalDate("2026-12-09"))
            assert pushed_diary is not None
            assert pushed_diary.content_md == "Written offline on iOS"

            # 3. MITM attack proof: rogue HTTPS server with different cert receives ZERO HTTP hits
            mitm_probe_credential = claimed.bearer_token
            with _run_rogue_https_spy_server(rogue_dir) as (rogue_url, rogue_fp, spy_hits):
                assert rogue_fp != endpoints.sync_tls_fingerprint
                with pytest.raises(DataIntegrityError) as claim_mitm:
                    claim_pairing_code(
                        pair_code="unit-probe-pair-code",
                        display_name="iPhone",
                        client_instance_id=ios.instance_id,
                        base_url=rogue_url,
                        pinned_cert_fingerprint=endpoints.sync_tls_fingerprint,
                    )
                assert claim_mitm.value.code == "TLS_PIN_MISMATCH"
                assert spy_hits == [], "MITM server MUST NOT receive pair_code over the wire"

                with (
                    HttpSyncTransport(
                        bearer_token=mitm_probe_credential,
                        base_url=rogue_url,
                        pinned_cert_fingerprint=endpoints.sync_tls_fingerprint,
                    ) as mitm_transport,
                    pytest.raises(DataIntegrityError) as sync_mitm,
                ):
                    mitm_transport.hello()
                assert sync_mitm.value.code == "TLS_PIN_MISMATCH"
                assert spy_hits == [], "MITM server MUST NOT receive Bearer token over the wire"

                # Sanity check: connecting to rogue server WITH rogue_fp reaches the spy
                with build_pinned_sync_client(
                    base_url=rogue_url,
                    pinned_cert_fingerprint=str(rogue_fp),
                ) as legit_to_rogue:
                    ok_resp = legit_to_rogue.get("/ping")
                    assert ok_resp.status_code == 200
                    assert spy_hits == ["/ping"]

            # 4. Redirect refusal: 302 -> http:// is NEVER followed
            with (
                _run_rogue_https_spy_server(
                    tmp_path / "redir_tls",
                    redirect_location="http://127.0.0.1:1/steal",
                ) as (redir_url, redir_fp, _hits),
                build_pinned_sync_client(
                    base_url=redir_url,
                    pinned_cert_fingerprint=str(redir_fp),
                ) as c_redir,
            ):
                r302 = c_redir.get("/sync/v1/hello")
                assert r302.status_code == 302

    # 5. After context exit: async mDNS unregistered/closed & both listeners stopped cleanly
    assert fake_azc_box[0].closed is True
    assert len(fake_azc_box[0].unregistered) == 1
    with pytest.raises((httpx.ConnectError, httpx.ConnectTimeout)):
        httpx.get(f"{endpoints.local_url}/api/v1/health", timeout=3.0, trust_env=False)
    assert endpoints.sync_url is not None
    with (
        pytest.raises((httpx.ConnectError, httpx.ConnectTimeout)),
        build_pinned_sync_client(
            base_url=endpoints.sync_url,
            pinned_cert_fingerprint=endpoints.sync_tls_fingerprint,
            timeout_s=3.0,
        ) as closed_sync,
    ):
        closed_sync.get("/sync/v1/hello")


def test_real_non_mocked_async_zeroconf_inside_backend_runtime_no_deadlock(tmp_path: Path) -> None:
    """Regression test for P0-1: real AsyncZeroconf inside BackendRuntime never hits EventLoopBlocked."""
    cfg = RuntimeConfig(
        settings=Settings.for_testing(tmp_path / "real_mdns", device_prefix="win-mdns"),
        local_host="127.0.0.1",
        local_port=0,
        sync_enabled=True,
        sync_host="127.0.0.1",
        sync_port=0,
        mdns_enabled=True,
        mdns_addresses=("127.0.0.1",),
        allow_mdns_loopback=True,
    )
    t0 = time.monotonic()
    with running_backend(cfg) as (_runtime, endpoints):
        elapsed = time.monotonic() - t0
        assert elapsed < 8.0, f"Startup took {elapsed:.2f}s (possible event-loop deadlock)"
        assert endpoints.mdns_enabled is True
        assert endpoints.mdns_service_name is not None


def test_degraded_tls_startup_disabled_sync_host_failure_cleanup_and_localhost_ipv6(
    tmp_path: Path,
) -> None:
    """Verify TLS degradation keeps Local API up, 409 when disabled, failure cleanup, and localhost/::1."""
    # 1. Corrupted TLS cert degrades ONLY Sync Host (Local Electron diary API stays healthy!)
    bad_tls_dir = tmp_path / "degraded"
    settings_bad = Settings.for_testing(bad_tls_dir, device_prefix="win-deg")
    settings_bad.paths.ensure_dirs()
    settings_bad.paths.tls_cert_path.write_bytes(b"corrupt-pem")
    settings_bad.paths.tls_key_path.write_bytes(b"corrupt-key")

    cfg_deg = RuntimeConfig(
        settings=settings_bad,
        local_host="localhost",
        local_port=0,
        sync_enabled=True,
        sync_host="127.0.0.1",
        sync_port=0,
        mdns_enabled=False,
    )
    with running_backend(cfg_deg) as (_rt, ep):
        assert ep.sync_enabled is False
        assert ep.sync_error_code == "TLS_IDENTITY_CORRUPT"
        assert ep.local_url.startswith("http://localhost:")
        auth = {"X-LifePrism-Token": ep.local_api_token}
        # Proves `--local-host localhost` is reachable over IPv4 127.0.0.1 as well!
        with httpx.Client(base_url=f"http://127.0.0.1:{ep.local_port}", trust_env=False) as c:
            assert c.get("/api/v1/health", headers=auth).status_code == 200
            hi = cast(dict[str, Any], c.get("/api/v1/sync/host-info", headers=auth).json())
            assert hi["enabled"] is False
            assert hi["error_code"] == "TLS_IDENTITY_CORRUPT"
            r_chal = c.post("/api/v1/sync/pairing/challenge", json={}, headers=auth)
            assert r_chal.status_code == 409
            assert r_chal.json()["code"] == "TLS_IDENTITY_CORRUPT"

    # 2. Explicitly disabled sync host returns 409 SYNC_HOST_DISABLED & ::1 local bind works
    cfg_dis = RuntimeConfig(
        settings=Settings.for_testing(tmp_path / "disabled_sync", device_prefix="win-dis"),
        local_host="::1",
        local_port=0,
        sync_enabled=False,
        mdns_enabled=False,
    )
    with running_backend(cfg_dis) as (_rt, ep_dis):
        assert ep_dis.local_url.startswith("http://[::1]:")
        auth_dis = {"X-LifePrism-Token": ep_dis.local_api_token}
        with httpx.Client(base_url=ep_dis.local_url, trust_env=False) as c6:
            assert c6.get("/api/v1/health", headers=auth_dis).status_code == 200
            r_dis = c6.post("/api/v1/sync/pairing/challenge", json={}, headers=auth_dis)
            assert r_dis.status_code == 409
            assert r_dis.json()["code"] == "SYNC_HOST_DISABLED"

    # 3. Failing AsyncZeroconf during startup cleans up sockets & closes container cleanly
    failed_azc: list[_FakeAsyncZeroconf] = []

    def _fail_azc(ifaces: Sequence[str]) -> _FakeAsyncZeroconf:
        z = _FakeAsyncZeroconf(ifaces, fail_on_register=True)
        failed_azc.append(z)
        return z

    cfg_fail = RuntimeConfig(
        settings=Settings.for_testing(tmp_path / "fail_mdns", device_prefix="win-fail"),
        local_host="127.0.0.1",
        local_port=0,
        sync_enabled=True,
        sync_host="127.0.0.1",
        sync_port=0,
        mdns_enabled=True,
        mdns_addresses=("192.168.50.11",),
    )
    rt_fail = BackendRuntime(cfg_fail, async_zeroconf_factory=_fail_azc)
    with pytest.raises(OSError, match="Simulated async multicast"):
        asyncio.run(rt_fail.start())
    assert rt_fail.container is None
    assert rt_fail.endpoints is None
    assert len(failed_azc) == 1
    assert failed_azc[0].closed is True

    # 4. _LocalSecurityMiddleware guards WebSocket scope & normalizes bracketed IPv6 allowed_hosts
    with AppContainer.build(
        Settings.for_testing(tmp_path / "ws_sec", device_prefix="win-ws"),
        enable_diary_mirror=False,
    ) as app_c:
        ws_auth_val = "ws-guard-val-" + "1"
        ws_app = create_http_app(
            app_c,
            local_api_token=ws_auth_val,
            allowed_hosts=("[::1]", "127.0.0.1"),
        )
        sent_bad_host: list[dict[str, Any]] = []
        sent_bad_tok: list[dict[str, Any]] = []

        async def _recv() -> dict[str, Any]:
            return {"type": "websocket.connect"}

        async def _send_h(msg: dict[str, Any]) -> None:
            sent_bad_host.append(msg)

        async def _send_t(msg: dict[str, Any]) -> None:
            sent_bad_tok.append(msg)

        asyncio.run(
            ws_app(
                {
                    "type": "websocket",
                    "path": "/ws",
                    "headers": [(b"host", b"evil.example")],
                },
                cast(Receive, _recv),
                cast(Send, _send_h),
            )
        )
        asyncio.run(
            ws_app(
                {
                    "type": "websocket",
                    "path": "/ws",
                    "headers": [(b"host", b"[::1]:8000")],
                },
                cast(Receive, _recv),
                cast(Send, _send_t),
            )
        )
        assert sent_bad_host == [{"type": "websocket.close", "code": 4403}]
        assert sent_bad_tok == [{"type": "websocket.close", "code": 4401}]


def test_pinned_tls_transport_stream_guards_and_invalid_configs() -> None:
    """Fail-closed URL, pre-TLS stream write/read, double start_tls, and exception mapping guards."""
    valid_fp = Sha256Hex("a" * 64)

    # Pre-TLS read/write refused before pin verification
    raw_unverified = _FakeRawStream()
    unverified_stream = PinnedTlsStream(
        raw_unverified,
        expected_fingerprint=valid_fp,
        tls_verified=False,
    )
    with pytest.raises(DataIntegrityError) as wr_exc:
        unverified_stream.write(b"Authorization: Bearer leaked")
    assert wr_exc.value.code == "TLS_REQUIRED"
    assert raw_unverified.closed is True

    raw_unverified_r = _FakeRawStream()
    unverified_stream_r = PinnedTlsStream(
        raw_unverified_r,
        expected_fingerprint=valid_fp,
        tls_verified=False,
    )
    with pytest.raises(DataIntegrityError) as rd_exc:
        unverified_stream_r.read(16)
    assert rd_exc.value.code == "TLS_REQUIRED"
    assert raw_unverified_r.closed is True

    # Double start_tls() refused on already-pinned stream
    raw_verified = _FakeRawStream()
    verified_stream = PinnedTlsStream(
        raw_verified,
        expected_fingerprint=valid_fp,
        tls_verified=True,
    )
    with pytest.raises(DataIntegrityError) as dbl_exc:
        verified_stream.start_tls(ssl.create_default_context())
    assert dbl_exc.value.code == "TLS_PROTOCOL_ERROR"
    assert raw_verified.closed is True

    with PinnedTlsTransport(pinned_cert_fingerprint=str(valid_fp)) as transport:
        req = httpx.Request("GET", "http://127.0.0.1:9999/sync/v1/hello")
        with pytest.raises(DataIntegrityError) as exc_info:
            transport.handle_request(req)
        assert exc_info.value.code == "TLS_REQUIRED"

    with pytest.raises(ValueError, match="pinned_cert_fingerprint"):
        build_pinned_sync_client(base_url="https://127.0.0.1:8443")

    with pytest.raises(ValueError, match="Plaintext http://"):
        build_pinned_sync_client(base_url="http://127.0.0.1:8443")

    with pytest.raises(ValueError, match="cannot be used with plaintext"):
        build_pinned_sync_client(
            base_url="http://127.0.0.1:8443",
            pinned_cert_fingerprint=str(valid_fp),
            allow_insecure_http=True,
        )

    with build_pinned_sync_client(
        base_url="http://127.0.0.1:8443",
        allow_insecure_http=True,
    ) as test_client:
        assert str(test_client.base_url) == "http://127.0.0.1:8443"


def test_mdns_windows_adapter_ranking_txt_hardening_and_browser_lifecycle() -> None:
    """Real Windows NIC ranking (Wi-Fi beats Hyper-V/VPN), RFC 6763 TXT hardening, and LanSyncBrowser."""
    # 1. Realistic Windows host adapters: real Wi-Fi wins over Hyper-V & VPN TUN; numeric IPv4 sort
    ranked = rank_lan_adapters(
        [
            LanInterfaceCandidate("iKuuuVPN Tunnel", "198.18.0.1"),
            LanInterfaceCandidate("Microsoft Wi-Fi Direct Virtual Adapter", "169.254.22.205"),
            LanInterfaceCandidate("Hyper-V Virtual Ethernet Adapter", "192.168.144.1"),
            LanInterfaceCandidate("vEthernet (WSL)", "172.24.0.1"),
            LanInterfaceCandidate("DockerNAT", "10.0.75.1"),
            LanInterfaceCandidate("Intel(R) Wi-Fi 6E AX211 160MHz", "172.29.55.123"),
            LanInterfaceCandidate("Realtek PCIe GbE Family Controller", "192.168.100.1"),
            LanInterfaceCandidate("Realtek PCIe GbE Family Controller #2", "192.168.2.5"),
        ],
        default_route_ip="172.29.55.123",
    )
    assert ranked == ("172.29.55.123", "192.168.2.5", "192.168.100.1")

    # Even when VPN hijacks default_route_ip (198.18.0.1), Hyper-V is still excluded & Wi-Fi kept
    ranked_vpn = rank_lan_adapters(
        [
            LanInterfaceCandidate("iKuuuVPN Tunnel", "198.18.0.1"),
            LanInterfaceCandidate("Hyper-V Virtual Ethernet Adapter", "192.168.144.1"),
            LanInterfaceCandidate("Intel(R) Wi-Fi 6E AX211 160MHz", "172.29.55.123"),
        ],
        default_route_ip="198.18.0.1",
    )
    assert ranked_vpn == ("172.29.55.123",)

    # IPv4 usability filter & numeric sorting
    assert is_usable_lan_ipv4("192.168.1.42") is True
    assert is_usable_lan_ipv4("127.0.0.1") is False
    assert is_usable_lan_ipv4("169.254.22.205") is False
    assert is_usable_lan_ipv4("198.18.0.1") is False
    assert is_usable_lan_ipv4(DEFAULT_SYNC_BIND_HOST) is False
    assert is_usable_lan_ipv4("224.0.0.251") is False
    assert select_lan_ipv4_addresses(["192.168.100.1", "192.168.2.5", "127.0.0.1"]) == (
        "192.168.2.5",
        "192.168.100.1",
    )

    # 2. ServiceInfo round-trip + RFC 6763 case-insensitive / first-wins TXT & Unicode digit guard
    host_id = InstanceId("win-desk#0123456789cd")
    fp = Sha256Hex("b" * 64)
    info = build_sync_service_info(
        host_instance_id=host_id,
        port=45678,
        cert_fingerprint=fp,
        addresses=("192.168.1.42", "10.0.0.5"),
    )
    assert info.name == build_mdns_service_name(host_id)
    assert info.type == MDNS_SERVICE_TYPE
    assert set(info.properties.keys()) == {b"v", b"id", b"fp", b"tls"}

    parsed = parse_sync_service_info(info)
    assert parsed is not None
    assert parsed.host_instance_id == host_id
    assert parsed.cert_fingerprint == fp
    assert parsed.addresses == ("192.168.1.42", "10.0.0.5")

    # Reject loopback in build_sync_service_info unless allow_loopback=True
    with pytest.raises(ValueError, match="unusable mDNS IPv4"):
        build_sync_service_info(
            host_instance_id=host_id,
            port=45678,
            cert_fingerprint=fp,
            addresses=("127.0.0.1",),
        )

    # RFC 6763 uppercase TXT keys succeed, and Unicode digit `v=²` returns None (no crash!)
    upper_info = ServiceInfo(
        type_=MDNS_SERVICE_TYPE.upper(),
        name="upper._lifeprism-sync._tcp.local.",
        addresses=[socket.inet_aton("192.168.1.10")],
        port=8443,
        properties={"V": "1", "ID": "win-1", "FP": "b" * 64, "TLS": "1"},
    )
    parsed_upper = parse_sync_service_info(upper_info)
    assert parsed_upper is not None
    assert parsed_upper.host_instance_id == InstanceId("win-1")

    unicode_digit_info = ServiceInfo(
        type_=MDNS_SERVICE_TYPE,
        name="bad._lifeprism-sync._tcp.local.",
        addresses=[socket.inet_aton("192.168.1.10")],
        port=8443,
        properties={"v": "\u00b2", "id": "win-1", "fp": "b" * 64, "tls": "1"},
    )
    assert parse_sync_service_info(unicode_digit_info) is None

    # Spoofed loopback / APIPA IP in mDNS advertisement is ignored
    spoof_loopback = ServiceInfo(
        type_=MDNS_SERVICE_TYPE,
        name="spoof._lifeprism-sync._tcp.local.",
        addresses=[socket.inet_aton("127.0.0.1"), socket.inet_aton("169.254.1.2")],
        port=8443,
        properties={"v": "1", "id": "win-1", "fp": "b" * 64, "tls": "1"},
    )
    assert parse_sync_service_info(spoof_loopback) is None

    # 3. LanSyncBrowser add / remove / close / error fault isolation
    fake_zc = _FakeSyncZeroconf()
    fake_zc.register_service(info)
    browser = LanSyncBrowser()
    browser.handle_service_event(fake_zc, MDNS_SERVICE_TYPE, info.name, True)
    snap = browser.snapshot()
    assert len(snap) == 1
    assert snap[0].host_instance_id == host_id
    browser.handle_service_event(fake_zc, MDNS_SERVICE_TYPE, info.name, False)
    assert browser.snapshot() == []
    browser.handle_service_event(fake_zc, MDNS_SERVICE_TYPE, info.name, True)
    browser.close()
    assert browser.snapshot() == []
    # Events arriving after close() are ignored cleanly
    browser.handle_service_event(fake_zc, MDNS_SERVICE_TYPE, info.name, True)
    assert browser.snapshot() == []

    # 4. Sync advertiser offline skip & error cleanup
    offline_zc = _FakeSyncZeroconf()
    offline_adv = LanSyncAdvertiser(
        host_instance_id=host_id,
        port=45678,
        cert_fingerprint=fp,
        addresses=(),
        zeroconf_factory=lambda _ifaces: offline_zc,
    )
    assert offline_adv.start() is False
    assert offline_adv.is_running is False
    offline_adv.close()

    failing_zc = _FakeSyncZeroconf(fail_on_register=True)
    failing_adv = LanSyncAdvertiser(
        host_instance_id=host_id,
        port=45678,
        cert_fingerprint=fp,
        addresses=("192.168.1.42",),
        zeroconf_factory=lambda _ifaces: failing_zc,
    )
    with pytest.raises(OSError, match="Simulated multicast"):
        failing_adv.start()
    assert failing_zc.closed is True


def test_cli_guardrails_watch_stdin_graceful_exit_and_rotate_subcommand(tmp_path: Path) -> None:
    """CLI enforces PYTEST/real-data/loopback/argv guards, clean stdin-EOF shutdown, and cert rotation."""
    # 1. PYTEST_CURRENT_TEST backstop rejects allow_real_user_data=True inside tests
    with pytest.raises(UnsafeDataPathError, match="pytest"):
        Settings(paths=AppPaths(data_dir=tmp_path / "any"), allow_real_user_data=True)

    # 2. Real user data guard enforced via parse_runtime_config
    protected_path = Path.home() / "AppData" / "Roaming" / "LifePrism"
    with pytest.raises(UnsafeDataPathError):
        parse_runtime_config(["serve", "--data-dir", str(protected_path)], env={})

    # 3. Non-loopback local bind rejected
    with pytest.raises(ValueError, match="loopback host"):
        parse_runtime_config(
            [
                "serve",
                "--data-dir",
                str(tmp_path / "bad_host"),
                "--local-host",
                DEFAULT_SYNC_BIND_HOST,
            ],
            env={},
        )

    # 4. Token cannot be passed via CLI flags
    with pytest.raises(SystemExit) as arg_exit:
        parse_runtime_config(
            [
                "serve",
                "--data-dir",
                str(tmp_path / "bad_flag"),
                "--local-api-token",
                "leaked-in-argv",
            ],
            env={},
        )
    assert arg_exit.value.code == 2

    # 5. Real subprocess with --watch-stdin: auto-generated token, 1 clean JSON line, graceful exit=0 on stdin EOF
    sub_data_dir = tmp_path / "cli_sub_data"
    env = dict(os.environ)
    env.pop(LOCAL_API_AUTH_ENV_VAR, None)
    env.pop("PYTEST_CURRENT_TEST", None)
    src_root = Path(__file__).resolve().parents[2] / "src"
    env["PYTHONPATH"] = str(src_root)

    proc = subprocess.Popen(
        [
            sys.executable,
            "-m",
            "lifeprism",
            "serve",
            "--data-dir",
            str(sub_data_dir),
            "--device-prefix",
            "win-cli",
            "--local-host",
            "127.0.0.1",
            "--local-port",
            "0",
            "--sync-host",
            "127.0.0.1",
            "--sync-port",
            "0",
            "--disable-mdns",
            "--watch-stdin",
        ],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        env=env,
    )
    try:
        assert proc.stdout is not None
        assert proc.stdin is not None
        ready_line = ""
        deadline = time.monotonic() + 15.0
        while time.monotonic() < deadline:
            line = proc.stdout.readline()
            if line:
                ready_line = line.strip()
                break
            if proc.poll() is not None:
                break
            time.sleep(0.05)

        assert ready_line, (
            f"Subprocess failed to emit ready JSON (rc={proc.poll()}, "
            f"stderr={proc.stderr.read() if proc.stderr else ''})"
        )
        payload = cast(dict[str, Any], json.loads(ready_line))
        assert payload["event"] == "ready"
        auto_token = str(payload["local_api_token"])
        assert len(auto_token) >= 32
        initial_fp = str(payload["sync_tls_fingerprint"])
        assert len(initial_fp) == 64

        with httpx.Client(base_url=str(payload["local_url"]), trust_env=False) as local:
            h = local.get("/api/v1/health", headers={"X-LifePrism-Token": auto_token})
            assert h.status_code == 200
            assert h.json()["instance_id"] == payload["instance_id"]

        # Closing stdin (same OS signal Electron parent crash/quit produces on Windows) exits cleanly with code 0
        proc.stdin.close()
        rc = proc.wait(timeout=10.0)
        remaining_stdout = proc.stdout.read()
        assert rc == 0, f"Expected graceful exit 0 on stdin EOF, got {rc}"
        assert remaining_stdout == "", f"Unexpected extra stdout pollution: {remaining_stdout!r}"
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5.0)

    # 6. Explicit `rotate-tls-cert` CLI subcommand rotates fingerprint cleanly
    rot_res = subprocess.run(
        [
            sys.executable,
            "-m",
            "lifeprism",
            "rotate-tls-cert",
            "--data-dir",
            str(sub_data_dir),
        ],
        capture_output=True,
        text=True,
        encoding="utf-8",
        env=env,
        check=True,
    )
    rot_payload = cast(dict[str, Any], json.loads(rot_res.stdout.strip()))
    assert rot_payload["event"] == "rotated"
    assert rot_payload["instance_id"] == payload["instance_id"]
    assert rot_payload["sync_tls_fingerprint"] != initial_fp
    assert len(str(rot_payload["sync_tls_fingerprint"])) == 64
