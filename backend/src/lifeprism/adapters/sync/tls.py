from __future__ import annotations

import contextlib
import ctypes
import hmac
import ipaddress
import logging
import os
import re
import ssl
import sys
import threading
import time
import uuid
from collections.abc import Generator, Iterable, Iterator, Mapping
from dataclasses import dataclass
from datetime import datetime, timedelta
from pathlib import Path
from typing import Any, cast, override
from urllib.parse import urlparse

import httpcore
import httpx
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

from lifeprism.shared import (
    ClockPort,
    DataIntegrityError,
    InstanceId,
    Sha256Hex,
    SystemClock,
    format_utc_us,
    require_identifier,
    sha256_bytes,
    sha256_text,
    validate_sha256,
)

_LOGGER = logging.getLogger(__name__)

SYNC_TLS_CERT_FILENAME = "sync_host.crt"
SYNC_TLS_KEY_FILENAME = "sync_host.key"
_TLS_LOCK_FILENAME = ".sync_tls.lock"
# Strictly <= Apple HT210176 825-day ceiling even after 5-minute clock-skew backdate.
DEFAULT_CERT_VALIDITY_DAYS = 820
MAX_CERT_VALIDITY_DAYS = 824
_CLOCK_SKEW_BACKDATE = timedelta(minutes=5)
_MAX_CERT_LIFETIME = timedelta(days=825)
_DNS_LABEL_UNSAFE_RE = re.compile(r"[^a-z0-9-]+")
_MAX_CN_LENGTH = 64
_MAX_DNS_LABEL_LENGTH = 63

_PATH_LOCKS_GUARD = threading.Lock()
_PATH_LOCKS: dict[str, threading.Lock] = {}

_SocketOption = (
    tuple[int, int, int] | tuple[int, int, bytes | bytearray] | tuple[int, int, None, int]
)

# SDDL strings (locale-independent across all Windows languages):
# Protected DACL (no inherited ACEs), Full Access ONLY for Owner (OW) and SYSTEM (SY).
_WIN_DIR_SDDL = "D:P(A;OICI;FA;;;OW)(A;OICI;FA;;;SY)"
_WIN_FILE_SDDL = "D:P(A;;FA;;;OW)(A;;FA;;;SY)"
_WIN_SE_FILE_OBJECT = 1
_WIN_DACL_PROTECTED_INFO = 0x00000004 | 0x80000000
_WIN_SDDL_REVISION_1 = 1
_WIN_UNSUPPORTED_ACL_ERRORS = frozenset({1, 50})  # ERROR_INVALID_FUNCTION, ERROR_NOT_SUPPORTED


@dataclass(frozen=True, slots=True)
class TlsIdentity:
    """Persisted self-signed TLS identity for the LifePrism LAN Sync Host."""

    cert_path: Path
    key_path: Path
    fingerprint: Sha256Hex
    not_valid_before: datetime
    not_valid_after: datetime
    host_instance_id: InstanceId


def compute_cert_fingerprint_der(der_bytes: bytes) -> Sha256Hex:
    """Compute canonical lowercase 64-hex SHA-256 fingerprint of an X.509 DER certificate."""
    if not der_bytes:
        raise DataIntegrityError(
            "Peer presented empty X.509 certificate payload",
            code="TLS_PIN_MISMATCH",
        )
    return sha256_bytes(der_bytes)


def build_sync_host_dns_label(host_instance_id: InstanceId) -> str:
    """Derive a deterministic RFC 6763 ASCII DNS label (<= 63 chars), shared by TLS SAN & mDNS.

    Preserves uniqueness via a 12-hex SHA-256 suffix whenever the raw slug exceeds 63 chars.
    """
    cleaned = require_identifier(str(host_instance_id), "host_instance_id")
    slug = _DNS_LABEL_UNSAFE_RE.sub("-", cleaned.lower()).strip("-")
    prefix = "lifeprism-"
    if slug and len(prefix) + len(slug) <= _MAX_DNS_LABEL_LENGTH:
        return f"{prefix}{slug}"
    suffix = str(sha256_text(cleaned))[:12]
    max_head = _MAX_DNS_LABEL_LENGTH - len(prefix) - 1 - len(suffix)
    head = slug[:max_head].strip("-") or "host"
    return f"{prefix}{head}-{suffix}"


def _expected_common_name(host_instance_id: InstanceId) -> str:
    raw = f"lifeprism-{host_instance_id}"
    if len(raw) <= _MAX_CN_LENGTH:
        return raw
    suffix = str(sha256_text(str(host_instance_id)))[:12]
    max_head = _MAX_CN_LENGTH - len("lifeprism-") - 1 - len(suffix)
    return f"lifeprism-{str(host_instance_id)[:max_head]}-{suffix}"


def _get_process_path_lock(tls_dir: Path) -> threading.Lock:
    key = os.path.normcase(str(tls_dir.resolve()))
    with _PATH_LOCKS_GUARD:
        lock = _PATH_LOCKS.get(key)
        if lock is None:
            lock = threading.Lock()
            _PATH_LOCKS[key] = lock
        return lock


def _reject_symlink(path: Path, label: str) -> None:
    if path.is_symlink():
        raise DataIntegrityError(
            f"Refusing to access symlinked {label}: {path}",
            code="TLS_IDENTITY_CORRUPT",
        )


def _apply_windows_owner_only_dacl(path: Path, *, is_dir: bool) -> None:
    from ctypes import wintypes

    advapi = ctypes.WinDLL("advapi32", use_last_error=True)
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)

    advapi.ConvertStringSecurityDescriptorToSecurityDescriptorW.argtypes = [
        wintypes.LPCWSTR,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.LPVOID),
        ctypes.POINTER(wintypes.DWORD),
    ]
    advapi.ConvertStringSecurityDescriptorToSecurityDescriptorW.restype = wintypes.BOOL
    advapi.GetSecurityDescriptorDacl.argtypes = [
        wintypes.LPVOID,
        ctypes.POINTER(wintypes.BOOL),
        ctypes.POINTER(wintypes.LPVOID),
        ctypes.POINTER(wintypes.BOOL),
    ]
    advapi.GetSecurityDescriptorDacl.restype = wintypes.BOOL
    advapi.SetNamedSecurityInfoW.argtypes = [
        wintypes.LPWSTR,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.LPVOID,
        wintypes.LPVOID,
        wintypes.LPVOID,
        wintypes.LPVOID,
    ]
    advapi.SetNamedSecurityInfoW.restype = wintypes.DWORD
    kernel32.LocalFree.argtypes = [wintypes.LPVOID]
    kernel32.LocalFree.restype = wintypes.LPVOID

    sddl = _WIN_DIR_SDDL if is_dir else _WIN_FILE_SDDL
    p_sd = wintypes.LPVOID()
    if not advapi.ConvertStringSecurityDescriptorToSecurityDescriptorW(
        sddl,
        _WIN_SDDL_REVISION_1,
        ctypes.byref(p_sd),
        None,
    ):
        err = ctypes.get_last_error()
        raise OSError(f"Failed to build Windows owner-only DACL (WinError {err})")

    try:
        present = wintypes.BOOL()
        defaulted = wintypes.BOOL()
        p_dacl = wintypes.LPVOID()
        if not advapi.GetSecurityDescriptorDacl(
            p_sd,
            ctypes.byref(present),
            ctypes.byref(p_dacl),
            ctypes.byref(defaulted),
        ):
            err = ctypes.get_last_error()
            raise OSError(f"Failed to extract Windows DACL (WinError {err})")
        rc = int(
            advapi.SetNamedSecurityInfoW(
                str(path),
                _WIN_SE_FILE_OBJECT,
                _WIN_DACL_PROTECTED_INFO,
                None,
                None,
                p_dacl,
                None,
            )
        )
        if rc != 0:
            if rc in _WIN_UNSUPPORTED_ACL_ERRORS:
                _LOGGER.warning(
                    "Filesystem at %s does not support NTFS DACLs (WinError %d); skipping ACL",
                    path,
                    rc,
                )
                return
            raise OSError(f"SetNamedSecurityInfoW failed on {path} (WinError {rc})")
    finally:
        kernel32.LocalFree(p_sd)


def _restrict_path_permissions(path: Path, *, is_dir: bool) -> None:
    if os.name == "nt":
        _apply_windows_owner_only_dacl(path, is_dir=is_dir)
    else:
        os.chmod(path, 0o700 if is_dir else 0o600)


@contextlib.contextmanager
def _tls_identity_lock(tls_dir: Path) -> Generator[None, None, None]:
    """Serialize TLS identity read/generate across both threads and OS processes."""
    proc_lock = _get_process_path_lock(tls_dir)
    lock_path = tls_dir / _TLS_LOCK_FILENAME
    with proc_lock:
        _reject_symlink(tls_dir, "tls_dir")
        _reject_symlink(lock_path, "tls lockfile")
        fd = os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            if sys.platform == "win32":
                import msvcrt

                os.lseek(fd, 0, os.SEEK_SET)
                # Ensure at least 1 byte exists for Windows byte-range lock.
                if os.fstat(fd).st_size == 0:
                    os.write(fd, b"\0")
                    os.lseek(fd, 0, os.SEEK_SET)
                for attempt in range(20):
                    try:
                        msvcrt.locking(fd, msvcrt.LK_NBLCK, 1)
                        break
                    except OSError:
                        if attempt == 19:
                            raise
                        time.sleep(0.05)
                try:
                    yield
                finally:
                    os.lseek(fd, 0, os.SEEK_SET)
                    with contextlib.suppress(OSError):
                        msvcrt.locking(fd, msvcrt.LK_UNLCK, 1)
            else:
                import fcntl

                fcntl.flock(fd, fcntl.LOCK_EX)
                try:
                    yield
                finally:
                    fcntl.flock(fd, fcntl.LOCK_UN)
        finally:
            os.close(fd)


def _atomic_write_bytes(path: Path, data: bytes, *, restrict_mode: bool) -> None:
    _reject_symlink(path, path.name)
    tmp_path = path.parent / f".{path.name}.{uuid.uuid4().hex}.tmp"
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
    if hasattr(os, "O_BINARY"):
        flags |= os.O_BINARY
    mode = 0o600 if restrict_mode else 0o644
    try:
        fd = os.open(tmp_path, flags, mode)
        try:
            with os.fdopen(fd, "wb") as handle:
                handle.write(data)
                handle.flush()
                os.fsync(handle.fileno())
        except BaseException:
            tmp_path.unlink(missing_ok=True)
            raise
        if restrict_mode:
            _restrict_path_permissions(tmp_path, is_dir=False)
        for attempt in range(8):
            try:
                os.replace(tmp_path, path)
                break
            except PermissionError:
                if attempt == 7:
                    raise
                time.sleep(0.02 * (attempt + 1))
        if restrict_mode:
            _restrict_path_permissions(path, is_dir=False)
    except BaseException:
        tmp_path.unlink(missing_ok=True)
        raise


def _load_and_verify_tls_identity(
    cert_path: Path,
    key_path: Path,
    *,
    host_instance_id: InstanceId,
    now: datetime,
) -> TlsIdentity:
    _reject_symlink(cert_path, "sync TLS certificate")
    _reject_symlink(key_path, "sync TLS private key")
    try:
        cert_pem = cert_path.read_bytes()
        key_pem = key_path.read_bytes()
        cert = x509.load_pem_x509_certificate(cert_pem)
        private_key = serialization.load_pem_private_key(key_pem, password=None)
    except (OSError, ValueError, TypeError) as exc:
        raise DataIntegrityError(
            f"Corrupted sync TLS certificate or private key: {exc}",
            code="TLS_IDENTITY_CORRUPT",
        ) from exc

    try:
        cert_pub_der = cert.public_key().public_bytes(
            serialization.Encoding.DER,
            serialization.PublicFormat.SubjectPublicKeyInfo,
        )
        key_pub_der = private_key.public_key().public_bytes(
            serialization.Encoding.DER,
            serialization.PublicFormat.SubjectPublicKeyInfo,
        )
    except (ValueError, TypeError) as exc:
        raise DataIntegrityError(
            f"Unsupported sync TLS key type: {exc}",
            code="TLS_IDENTITY_CORRUPT",
        ) from exc

    if not hmac.compare_digest(cert_pub_der, key_pub_der):
        raise DataIntegrityError(
            "Sync TLS private key does not match certificate public key",
            code="TLS_IDENTITY_CORRUPT",
        )

    cn_attrs = cert.subject.get_attributes_for_oid(NameOID.COMMON_NAME)
    expected_cn = _expected_common_name(host_instance_id)
    if not cn_attrs or cn_attrs[0].value != expected_cn:
        raise DataIntegrityError(
            f"Sync TLS certificate CN mismatch: expected {expected_cn!r}",
            code="TLS_IDENTITY_CORRUPT",
        )

    not_before = cert.not_valid_before_utc
    not_after = cert.not_valid_after_utc
    if now < not_before:
        raise DataIntegrityError(
            f"Sync TLS certificate is not valid before {format_utc_us(not_before)}",
            code="TLS_CERT_NOT_YET_VALID",
        )
    if now >= not_after:
        raise DataIntegrityError(
            f"Sync TLS certificate expired at {format_utc_us(not_after)}",
            code="TLS_CERT_EXPIRED",
        )

    fingerprint = compute_cert_fingerprint_der(cert.public_bytes(serialization.Encoding.DER))
    return TlsIdentity(
        cert_path=cert_path,
        key_path=key_path,
        fingerprint=fingerprint,
        not_valid_before=not_before,
        not_valid_after=not_after,
        host_instance_id=host_instance_id,
    )


def _validate_tls_inputs(
    host_instance_id: InstanceId,
    validity_days: int,
) -> tuple[InstanceId, int]:
    cleaned_id = InstanceId(require_identifier(str(host_instance_id), "host_instance_id"))
    if any(ord(ch) < 33 or ord(ch) > 126 for ch in str(cleaned_id)):
        raise ValueError("host_instance_id must be printable non-whitespace ASCII")
    if isinstance(validity_days, bool) or not (1 <= validity_days <= MAX_CERT_VALIDITY_DAYS):
        raise ValueError(
            f"validity_days must be in [1, {MAX_CERT_VALIDITY_DAYS}] "
            f"(Apple HT210176 825-day ceiling), got {validity_days!r}"
        )
    return cleaned_id, validity_days


def _generate_and_persist_tls_identity_locked(
    cert_path: Path,
    key_path: Path,
    *,
    host_instance_id: InstanceId,
    now: datetime,
    validity_days: int,
) -> TlsIdentity:
    private_key = ec.generate_private_key(ec.SECP256R1())
    common_name = _expected_common_name(host_instance_id)
    subject = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, common_name)])
    not_before = now - _CLOCK_SKEW_BACKDATE
    not_after = now + timedelta(days=validity_days)
    if (not_after - not_before) > _MAX_CERT_LIFETIME:
        raise ValueError("Certificate lifetime exceeds Apple HT210176 825-day ceiling")
    san_dns = f"{build_sync_host_dns_label(host_instance_id)}.local"

    cert = (
        x509.CertificateBuilder()
        .subject_name(subject)
        .issuer_name(subject)
        .public_key(private_key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(not_before)
        .not_valid_after(not_after)
        .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
        .add_extension(
            x509.KeyUsage(
                digital_signature=True,
                content_commitment=False,
                key_encipherment=False,
                data_encipherment=False,
                key_agreement=False,
                key_cert_sign=False,
                crl_sign=False,
                encipher_only=False,
                decipher_only=False,
            ),
            critical=True,
        )
        .add_extension(
            x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]),
            critical=False,
        )
        .add_extension(
            x509.SubjectAlternativeName(
                [
                    x509.DNSName("localhost"),
                    x509.DNSName(san_dns),
                    x509.IPAddress(ipaddress.IPv4Address("127.0.0.1")),
                    x509.IPAddress(ipaddress.IPv6Address("::1")),
                ]
            ),
            critical=False,
        )
        .sign(private_key=private_key, algorithm=hashes.SHA256())
    )

    key_pem = private_key.private_bytes(
        encoding=serialization.Encoding.PEM,
        format=serialization.PrivateFormat.PKCS8,
        encryption_algorithm=serialization.NoEncryption(),
    )
    cert_pem = cert.public_bytes(serialization.Encoding.PEM)

    _atomic_write_bytes(key_path, key_pem, restrict_mode=True)
    _atomic_write_bytes(cert_path, cert_pem, restrict_mode=False)

    return _load_and_verify_tls_identity(
        cert_path,
        key_path,
        host_instance_id=host_instance_id,
        now=now,
    )


def ensure_sync_tls_identity(
    tls_dir: Path,
    *,
    host_instance_id: InstanceId,
    clock: ClockPort | None = None,
    validity_days: int = DEFAULT_CERT_VALIDITY_DAYS,
) -> TlsIdentity:
    """Load and validate an existing self-signed TLS identity, or generate one atomically.

    - Serialized across threads & OS processes via exclusive lockfile (zero 2-file write race).
    - Enforces owner-only NTFS DACL (Windows) / 0o700+0o600 (POSIX) and rejects symlinks.
    - Fail-closed: partial files, corrupted PEM, mismatched key/cert, wrong CN, or expired/future
      certs raise DataIntegrityError instead of silently breaking paired iOS pins.
    - Certificate validity strictly obeys Apple HT210176 (<= 825 days); leaf DER SHA-256
      fingerprint matches iOS `SecCertificateCopyData` + `CryptoKit.SHA256` 1:1.
    """
    cleaned_id, checked_days = _validate_tls_inputs(host_instance_id, validity_days)
    _reject_symlink(tls_dir, "tls_dir")
    tls_dir.mkdir(parents=True, exist_ok=True)
    _restrict_path_permissions(tls_dir, is_dir=True)

    cert_path = tls_dir / SYNC_TLS_CERT_FILENAME
    key_path = tls_dir / SYNC_TLS_KEY_FILENAME
    now = clock.now_utc() if clock is not None else SystemClock().now_utc()

    with _tls_identity_lock(tls_dir):
        _reject_symlink(cert_path, "sync TLS certificate")
        _reject_symlink(key_path, "sync TLS private key")
        cert_exists = cert_path.exists()
        key_exists = key_path.exists()
        if cert_exists != key_exists:
            raise DataIntegrityError(
                f"Incomplete sync TLS identity in {tls_dir}: "
                f"both certificate and key must exist together",
                code="TLS_IDENTITY_CORRUPT",
            )
        if cert_exists and key_exists:
            return _load_and_verify_tls_identity(
                cert_path,
                key_path,
                host_instance_id=cleaned_id,
                now=now,
            )
        return _generate_and_persist_tls_identity_locked(
            cert_path,
            key_path,
            host_instance_id=cleaned_id,
            now=now,
            validity_days=checked_days,
        )


def rotate_sync_tls_identity(
    tls_dir: Path,
    *,
    host_instance_id: InstanceId,
    clock: ClockPort | None = None,
    validity_days: int = DEFAULT_CERT_VALIDITY_DAYS,
) -> TlsIdentity:
    """Explicitly regenerate the self-signed Sync Host TLS identity (never called silently).

    Paired iOS devices pin the old fingerprint and will need to re-pair after rotation.
    """
    cleaned_id, checked_days = _validate_tls_inputs(host_instance_id, validity_days)
    _reject_symlink(tls_dir, "tls_dir")
    tls_dir.mkdir(parents=True, exist_ok=True)
    _restrict_path_permissions(tls_dir, is_dir=True)

    cert_path = tls_dir / SYNC_TLS_CERT_FILENAME
    key_path = tls_dir / SYNC_TLS_KEY_FILENAME
    now = clock.now_utc() if clock is not None else SystemClock().now_utc()

    with _tls_identity_lock(tls_dir):
        _reject_symlink(cert_path, "sync TLS certificate")
        _reject_symlink(key_path, "sync TLS private key")
        return _generate_and_persist_tls_identity_locked(
            cert_path,
            key_path,
            host_instance_id=cleaned_id,
            now=now,
            validity_days=checked_days,
        )


def create_server_ssl_context(identity: TlsIdentity) -> ssl.SSLContext:
    """Create a hardened TLS 1.2+ server SSLContext with HTTP/1.1 ALPN for the LAN Sync Host."""
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.set_alpn_protocols(["http/1.1"])
    ctx.load_cert_chain(certfile=str(identity.cert_path), keyfile=str(identity.key_path))
    return ctx


def _create_pinned_client_ssl_context() -> ssl.SSLContext:
    """Create a TLS 1.2+ client context paired with strict pre-write DER SHA-256 pinning.

    CA chain & hostname checks are replaced by exact leaf DER SHA-256 fingerprint verification
    performed inside `PinnedTlsStream.start_tls` BEFORE any HTTP byte can be written.
    """
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    return ctx


class PinnedTlsStream(httpcore.NetworkStream):
    """Stream guard enforcing leaf DER SHA-256 fingerprint verification BEFORE any write()."""

    def __init__(
        self,
        inner: httpcore.NetworkStream,
        *,
        expected_fingerprint: Sha256Hex,
        tls_verified: bool,
    ) -> None:
        self._inner = inner
        self._expected_fingerprint = expected_fingerprint
        self._tls_verified = tls_verified

    @override
    def read(self, max_bytes: int, timeout: float | None = None) -> bytes:
        if not self._tls_verified:
            self._inner.close()
            raise DataIntegrityError(
                "Refusing to read bytes before TLS certificate pin is verified",
                code="TLS_REQUIRED",
            )
        return self._inner.read(max_bytes, timeout=timeout)

    @override
    def write(self, buffer: bytes, timeout: float | None = None) -> None:
        if not self._tls_verified:
            self._inner.close()
            raise DataIntegrityError(
                "Refusing to transmit bytes before TLS certificate pin is verified",
                code="TLS_REQUIRED",
            )
        self._inner.write(buffer, timeout=timeout)

    @override
    def close(self) -> None:
        self._inner.close()

    @override
    def start_tls(
        self,
        ssl_context: ssl.SSLContext,
        server_hostname: str | None = None,
        timeout: float | None = None,
    ) -> httpcore.NetworkStream:
        if self._tls_verified:
            self._inner.close()
            raise DataIntegrityError(
                "Nested start_tls() on an already pinned TLS stream is forbidden",
                code="TLS_PROTOCOL_ERROR",
            )
        tls_stream = self._inner.start_tls(
            ssl_context,
            server_hostname=server_hostname,
            timeout=timeout,
        )
        try:
            raw_sock: object = tls_stream.get_extra_info("socket")
            if not isinstance(raw_sock, ssl.SSLSocket):
                raise DataIntegrityError(
                    "TLS handshake did not yield an SSLSocket for pin verification",
                    code="TLS_PIN_MISMATCH",
                )
            peer_der = raw_sock.getpeercert(binary_form=True)
            if not isinstance(peer_der, bytes) or not peer_der:
                raise DataIntegrityError(
                    "Sync host presented no leaf certificate during TLS handshake",
                    code="TLS_PIN_MISMATCH",
                )
            actual = compute_cert_fingerprint_der(peer_der)
            if not hmac.compare_digest(str(actual), str(self._expected_fingerprint)):
                raise DataIntegrityError(
                    f"Sync host TLS certificate fingerprint mismatch: "
                    f"expected {self._expected_fingerprint}, got {actual}",
                    code="TLS_PIN_MISMATCH",
                )
        except BaseException:
            tls_stream.close()
            raise
        return PinnedTlsStream(
            tls_stream,
            expected_fingerprint=self._expected_fingerprint,
            tls_verified=True,
        )

    @override
    def get_extra_info(self, info: str) -> Any:
        return self._inner.get_extra_info(info)


class _PinnedTlsNetworkBackend(httpcore.NetworkBackend):
    """httpcore sync backend that wraps every TCP socket with strict TLS fingerprint pinning."""

    def __init__(self, *, expected_fingerprint: Sha256Hex) -> None:
        self._inner = httpcore.SyncBackend()
        self._expected_fingerprint = expected_fingerprint

    @override
    def connect_tcp(
        self,
        host: str,
        port: int,
        timeout: float | None = None,
        local_address: str | None = None,
        socket_options: Iterable[_SocketOption] | None = None,
    ) -> httpcore.NetworkStream:
        raw_stream = self._inner.connect_tcp(
            host,
            port,
            timeout=timeout,
            local_address=local_address,
            socket_options=socket_options,
        )
        return PinnedTlsStream(
            raw_stream,
            expected_fingerprint=self._expected_fingerprint,
            tls_verified=False,
        )

    @override
    def connect_unix_socket(
        self,
        path: str,
        timeout: float | None = None,
        socket_options: Iterable[_SocketOption] | None = None,
    ) -> httpcore.NetworkStream:
        raise NotImplementedError("Pinned LAN TLS transport requires TCP sockets")

    @override
    def sleep(self, seconds: float) -> None:
        self._inner.sleep(seconds)


class _HttpCoreResponseStream(httpx.SyncByteStream):
    def __init__(self, raw_stream: Iterable[bytes]) -> None:
        self._raw_stream = raw_stream

    @override
    def __iter__(self) -> Iterator[bytes]:
        try:
            yield from self._raw_stream
        except httpcore.TimeoutException as exc:
            raise httpx.ReadTimeout(str(exc)) from exc
        except httpcore.NetworkError as exc:
            raise httpx.ReadError(str(exc)) from exc
        except httpcore.LocalProtocolError as exc:
            raise httpx.LocalProtocolError(str(exc)) from exc
        except httpcore.ProtocolError as exc:
            raise httpx.RemoteProtocolError(str(exc)) from exc

    @override
    def close(self) -> None:
        close_fn = getattr(self._raw_stream, "close", None)
        if callable(close_fn):
            close_fn()


class PinnedTlsTransport(httpx.BaseTransport):
    """Fail-closed HTTPS httpx transport enforcing pre-transmission leaf DER SHA-256 pinning."""

    def __init__(self, *, pinned_cert_fingerprint: str) -> None:
        checked_fp = validate_sha256(pinned_cert_fingerprint)
        self._expected_fingerprint = checked_fp
        self._pool = httpcore.ConnectionPool(
            ssl_context=_create_pinned_client_ssl_context(),
            network_backend=_PinnedTlsNetworkBackend(expected_fingerprint=checked_fp),
            max_connections=20,
            max_keepalive_connections=10,
            keepalive_expiry=5.0,
            http1=True,
            http2=False,
        )

    @property
    def pinned_cert_fingerprint(self) -> Sha256Hex:
        return self._expected_fingerprint

    @override
    def handle_request(self, request: httpx.Request) -> httpx.Response:
        if request.url.scheme != "https":
            raise DataIntegrityError(
                f"PinnedTlsTransport refuses non-HTTPS URL scheme: {request.url.scheme!r}",
                code="TLS_REQUIRED",
            )
        if not isinstance(request.stream, httpx.SyncByteStream):
            raise TypeError("PinnedTlsTransport requires a synchronous request stream")

        core_req = httpcore.Request(
            method=request.method,
            url=httpcore.URL(
                scheme=request.url.raw_scheme,
                host=request.url.raw_host,
                port=request.url.port,
                target=request.url.raw_path,
            ),
            headers=request.headers.raw,
            content=request.stream,
            extensions=request.extensions,
        )
        try:
            core_resp = self._pool.handle_request(core_req)
        except DataIntegrityError:
            raise
        except httpcore.ConnectTimeout as exc:
            raise httpx.ConnectTimeout(str(exc)) from exc
        except httpcore.ReadTimeout as exc:
            raise httpx.ReadTimeout(str(exc)) from exc
        except httpcore.WriteTimeout as exc:
            raise httpx.WriteTimeout(str(exc)) from exc
        except httpcore.PoolTimeout as exc:
            raise httpx.PoolTimeout(str(exc)) from exc
        except httpcore.TimeoutException as exc:
            raise httpx.TimeoutException(str(exc)) from exc
        except httpcore.ConnectError as exc:
            raise httpx.ConnectError(str(exc)) from exc
        except httpcore.ReadError as exc:
            raise httpx.ReadError(str(exc)) from exc
        except httpcore.WriteError as exc:
            raise httpx.WriteError(str(exc)) from exc
        except httpcore.NetworkError as exc:
            raise httpx.NetworkError(str(exc)) from exc
        except httpcore.LocalProtocolError as exc:
            raise httpx.LocalProtocolError(str(exc)) from exc
        except httpcore.UnsupportedProtocol as exc:
            raise httpx.UnsupportedProtocol(str(exc)) from exc
        except httpcore.ProtocolError as exc:
            raise httpx.RemoteProtocolError(str(exc)) from exc

        if not isinstance(core_resp.stream, Iterable):
            raise TypeError("httpcore response stream must be iterable")

        raw_ext: object = getattr(core_resp, "extensions", None)
        extensions = dict(cast(Mapping[str, Any], raw_ext)) if isinstance(raw_ext, Mapping) else {}
        return httpx.Response(
            status_code=core_resp.status,
            headers=core_resp.headers,
            stream=_HttpCoreResponseStream(core_resp.stream),
            extensions=extensions,
        )

    @override
    def close(self) -> None:
        self._pool.close()


def build_pinned_sync_client(
    *,
    base_url: str,
    pinned_cert_fingerprint: str | None = None,
    allow_insecure_http: bool = False,
    timeout_s: float = 30.0,
) -> httpx.Client:
    """Create a fail-closed httpx.Client for LAN sync (`trust_env=False`, no redirects).

    - `https://` URLs require a valid 64-hex `pinned_cert_fingerprint`.
    - `http://` URLs are rejected unless `allow_insecure_http=True` is explicitly passed for tests.
    """
    clean_url = base_url.strip().rstrip("/")
    parsed = urlparse(clean_url)
    scheme = parsed.scheme.lower()
    if not parsed.netloc or scheme not in {"https", "http"}:
        raise ValueError(f"Sync base_url must be a valid https:// or http:// URL, got {base_url!r}")

    if scheme == "https":
        if pinned_cert_fingerprint is None:
            raise ValueError(
                "HTTPS sync connections require pinned_cert_fingerprint for certificate pinning"
            )
        transport = PinnedTlsTransport(pinned_cert_fingerprint=pinned_cert_fingerprint)
        return httpx.Client(
            base_url=clean_url,
            transport=transport,
            timeout=timeout_s,
            trust_env=False,
            follow_redirects=False,
        )

    if pinned_cert_fingerprint is not None:
        raise ValueError("pinned_cert_fingerprint cannot be used with plaintext http:// base_url")
    if not allow_insecure_http:
        raise ValueError(
            "Plaintext http:// sync is forbidden by default; use https:// with "
            "pinned_cert_fingerprint (pass allow_insecure_http=True only in tests)"
        )
    return httpx.Client(
        base_url=clean_url,
        timeout=timeout_s,
        trust_env=False,
        follow_redirects=False,
    )


def _match_dns_wildcard(pattern: str, host: str) -> bool:
    """RFC 6125 single-leftmost-label wildcard matching for X.509 SAN DNSName entries."""
    pat = pattern.lower().rstrip(".")
    target = host.lower().rstrip(".")
    if "*" not in pat:
        return pat == target
    if not pat.startswith("*.") or pat.count("*") != 1:
        return False
    suffix = pat[1:]  # ".example.com"
    if suffix.count(".") < 2:
        # Reject overly broad wildcards like "*.com"
        return False
    if not target.endswith(suffix):
        return False
    leftmost = target[: -len(suffix)]
    return bool(leftmost) and "." not in leftmost


def _match_x509_san_host(cert: x509.Certificate, expected_host: str) -> bool:
    """Verify expected_host matches an explicit SAN IPAddress or DNSName entry."""
    clean_host = expected_host.strip().strip("[]").lower()
    try:
        san = cert.extensions.get_extension_for_class(x509.SubjectAlternativeName).value
    except x509.ExtensionNotFound:
        return False

    try:
        ip_obj = ipaddress.ip_address(clean_host)
    except ValueError:
        ip_obj = None

    if ip_obj is not None:
        return any(san_ip == ip_obj for san_ip in san.get_values_for_type(x509.IPAddress))

    return any(
        _match_dns_wildcard(dns_name, clean_host)
        for dns_name in san.get_values_for_type(x509.DNSName)
    )


def verify_s3_peer_certificate_der(
    der_bytes: bytes,
    *,
    expected_host: str,
    pinned_fingerprint: str,
    clock: ClockPort | None = None,
) -> None:
    """Verify an S3 peer leaf certificate DER against SHA-256 pin, validity dates, and SAN host.

    Called inside the exact TLS socket `connect()` BEFORE any signed HTTP request bytes are sent.
    """
    expected_fp = validate_sha256(pinned_fingerprint)
    actual_fp = compute_cert_fingerprint_der(der_bytes)
    if not hmac.compare_digest(str(actual_fp), str(expected_fp)):
        raise DataIntegrityError(
            f"S3 TLS certificate fingerprint mismatch: expected {expected_fp}, got {actual_fp}",
            code="S3_TLS_PIN_MISMATCH",
        )
    try:
        cert = x509.load_der_x509_certificate(der_bytes)
    except ValueError as exc:
        raise DataIntegrityError(
            f"S3 peer presented malformed X.509 certificate: {exc}",
            code="S3_TLS_CERT_INVALID",
        ) from exc

    now = clock.now_utc() if clock is not None else SystemClock().now_utc()
    if now < cert.not_valid_before_utc:
        raise DataIntegrityError(
            f"S3 TLS certificate is not valid before {format_utc_us(cert.not_valid_before_utc)}",
            code="S3_TLS_CERT_NOT_YET_VALID",
        )
    if now >= cert.not_valid_after_utc:
        raise DataIntegrityError(
            f"S3 TLS certificate expired at {format_utc_us(cert.not_valid_after_utc)}",
            code="S3_TLS_CERT_EXPIRED",
        )
    if not _match_x509_san_host(cert, expected_host):
        raise DataIntegrityError(
            f"S3 TLS certificate SAN does not match expected host {expected_host!r}",
            code="S3_TLS_HOSTNAME_MISMATCH",
        )


def create_s3_client_ssl_context(
    *,
    tls_mode: str,
    ca_cert_pem: str | None = None,
) -> tuple[ssl.SSLContext, int]:
    """Create a hardened TLS 1.2+ SSLContext for S3 with SSLKEYLOGFILE explicitly disabled.

    Returns (ssl_context, cert_reqs_int). All audited CERT_NONE / check_hostname handling for
    self-signed pinned_sha256 stays strictly inside this module (`adapters/sync/tls.py`).
    """
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.options |= ssl.OP_NO_COMPRESSION
    # Explicitly ensure TLS session keys are NEVER written even if SSLKEYLOGFILE is set in env.
    if hasattr(ctx, "keylog_filename"):
        cast(Any, ctx).keylog_filename = None

    if tls_mode == "system":
        ctx.verify_mode = ssl.CERT_REQUIRED
        ctx.check_hostname = True
        ctx.load_default_certs(ssl.Purpose.SERVER_AUTH)
        return ctx, ssl.CERT_REQUIRED

    if tls_mode == "custom_ca":
        if not ca_cert_pem or "BEGIN CERTIFICATE" not in ca_cert_pem:
            raise ValueError("custom_ca tls_mode requires valid PEM certificate data")
        ctx.verify_mode = ssl.CERT_REQUIRED
        ctx.check_hostname = True
        ctx.load_verify_locations(cadata=ca_cert_pem)
        return ctx, ssl.CERT_REQUIRED

    if tls_mode == "pinned_sha256":
        if ca_cert_pem is not None:
            if "BEGIN CERTIFICATE" not in ca_cert_pem:
                raise ValueError("ca_cert_pem must contain valid PEM certificate data")
            ctx.verify_mode = ssl.CERT_REQUIRED
            ctx.check_hostname = True
            ctx.load_verify_locations(cadata=ca_cert_pem)
            return ctx, ssl.CERT_REQUIRED
        # Self-signed leaf pinning: CA chain check is replaced by pre-write DER SHA-256 +
        # expiry + SAN host verification inside `verify_s3_peer_certificate_der`.
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        return ctx, ssl.CERT_NONE

    raise ValueError(f"Unsupported S3 tls_mode: {tls_mode!r}")
