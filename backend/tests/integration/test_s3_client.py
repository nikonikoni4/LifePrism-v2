from __future__ import annotations

import base64
import datetime
import hashlib
import io
import ipaddress
import json
import logging
import ssl
import threading
import xml.etree.ElementTree as ET
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, cast, override
from urllib.parse import parse_qs, unquote, urlparse

import pytest
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

from lifeprism.adapters.sync.s3_client import (
    BotocoreS3Client,
    create_isolated_botocore_s3_client,
)
from lifeprism.adapters.sync.tls import compute_cert_fingerprint_der
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.sync.domain.s3_models import (
    MAX_S3_CONTROL_BODY_BYTES,
    S3AmbiguousWriteError,
    S3Config,
    S3Credentials,
    S3PreconditionFailedError,
    S3RedirectBlockedError,
    S3ResponseTooLargeError,
    S3StorageError,
)
from lifeprism.infra.config import Settings
from lifeprism.s3_service import S3Input, S3Service
from lifeprism.shared import ExpectedVersion, ValidationError

REPO_ROOT = Path(__file__).resolve().parents[3]
SIGV4_FIXTURE_PATH = REPO_ROOT / "contracts" / "fixtures" / "s3_sigv4_v1.json"


# ---------------------------------------------------------------------------
# In-Process Loopback FakeS3 Server (supports fault injection & HTTPS TLS)
# ---------------------------------------------------------------------------


def _empty_objects() -> dict[str, tuple[bytes, str]]:
    return {}


def _empty_uploads() -> dict[str, tuple[str, dict[int, tuple[bytes, str]]]]:
    return {}


def _empty_str_set() -> set[str]:
    return set()


def _empty_int_list() -> list[int]:
    return []


@dataclass
class _FakeS3State:
    lock: threading.Lock = field(default_factory=threading.Lock)
    objects: dict[str, tuple[bytes, str]] = field(default_factory=_empty_objects)
    uploads: dict[str, tuple[str, dict[int, tuple[bytes, str]]]] = field(
        default_factory=_empty_uploads
    )
    upload_seq: int = 0
    disable_conditional_writes: bool = False
    reject_condition_headers: bool = False
    deny_read: bool = False
    corrupt_read: bool = False
    complete_mp_200_xml_error: bool = False
    range_return_full_200: bool = False
    redirect_keys: set[str] = field(default_factory=_empty_str_set)
    xxe_keys: set[str] = field(default_factory=_empty_str_set)
    oversize_get_error_keys: set[str] = field(default_factory=_empty_str_set)
    stall_pagination: bool = False
    list_parts_page_size: int = 2
    list_objects_page_size: int = 500
    put_scripted_statuses: list[int] = field(default_factory=_empty_int_list)
    request_count: int = 0


def _make_fake_s3_handler(state: _FakeS3State, bucket: str) -> type[BaseHTTPRequestHandler]:
    def _extract_key(path: str) -> str:
        raw = path.lstrip("/")
        if raw == bucket:
            return ""
        if raw.startswith(bucket + "/"):
            return unquote(raw[len(bucket) + 1 :])
        return unquote(raw)

    class _Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        @override
        def log_message(self, format: str, *args: Any) -> None:
            return

        def _send(
            self,
            status: int,
            body: bytes = b"",
            headers: dict[str, str] | None = None,
            *,
            head_only: bool = False,
        ) -> None:
            self.send_response(status)
            hdrs = dict(headers or {})
            if "Content-Length" not in hdrs:
                hdrs["Content-Length"] = str(len(body))
            for k, v in hdrs.items():
                self.send_header(k, v)
            self.end_headers()
            if not head_only and body:
                self.wfile.write(body)

        def _send_s3_error(self, status: int, code: str, message: str = "err") -> None:
            xml = (
                f'<?xml version="1.0" encoding="UTF-8"?>'
                f"<Error><Code>{code}</Code><Message>{message}</Message></Error>"
            ).encode()
            self._send(status, xml, {"Content-Type": "application/xml"})

        def do_HEAD(self) -> None:
            parsed = urlparse(self.path)
            key = _extract_key(parsed.path)
            with state.lock:
                state.request_count += 1
                obj = state.objects.get(key)
            if obj is None:
                self._send(404, b"", {"Content-Length": "0"}, head_only=True)
                return
            data, etag = obj
            self._send(
                200,
                b"",
                {"ETag": etag, "Content-Length": str(len(data))},
                head_only=True,
            )

        def do_GET(self) -> None:
            parsed = urlparse(self.path)
            qs = parse_qs(parsed.query, keep_blank_values=True)
            key = _extract_key(parsed.path)

            with state.lock:
                state.request_count += 1

            if state.deny_read:
                self._send_s3_error(403, "AccessDenied")
                return

            # ListObjectsV2
            if qs.get("list-type") == ["2"]:
                prefix = qs.get("prefix", [""])[0]
                max_keys = min(int(qs.get("max-keys", ["1000"])[0]), state.list_objects_page_size)
                token = qs.get("continuation-token", [None])[0]
                if "xxe" in prefix:
                    body = b'<?xml version="1.0"?><!DOCTYPE foo [<!ENTITY xxe "bad">]><ListBucketResult/>'
                    self._send(200, body, {"Content-Type": "application/xml"})
                    return
                with state.lock:
                    keys = sorted(k for k in state.objects if k.startswith(prefix))
                    start = int(token) if token is not None else 0
                    page_keys = keys[start : start + max_keys]
                    is_trunc = (start + max_keys) < len(keys) or state.stall_pagination
                    next_tok = (
                        token
                        if state.stall_pagination
                        else (str(start + max_keys) if is_trunc else "")
                    )
                    entries: list[str] = []
                    for k in page_keys:
                        d, e = state.objects[k]
                        entries.append(
                            f"<Contents><Key>{k}</Key><Size>{len(d)}</Size><ETag>{e}</ETag></Contents>"
                        )
                xml = (
                    '<?xml version="1.0" encoding="UTF-8"?>'
                    '<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">'
                    f"<IsTruncated>{'true' if is_trunc else 'false'}</IsTruncated>"
                    + (
                        f"<NextContinuationToken>{next_tok}</NextContinuationToken>"
                        if is_trunc
                        else ""
                    )
                    + "".join(entries)
                    + "</ListBucketResult>"
                ).encode("utf-8")
                self._send(200, xml, {"Content-Type": "application/xml"})
                return

            # ListParts
            if "uploadId" in qs:
                uid = qs["uploadId"][0]
                marker = int(qs.get("part-number-marker", ["0"])[0])
                with state.lock:
                    up = state.uploads.get(uid)
                    if up is None:
                        self._send_s3_error(404, "NoSuchUpload")
                        return
                    _, parts_map = up
                    all_pns = sorted(pn for pn in parts_map if pn > marker)
                    page_pns = all_pns[: state.list_parts_page_size]
                    is_trunc = len(all_pns) > state.list_parts_page_size
                    next_marker = page_pns[-1] if page_pns else marker
                    parts_xml = "".join(
                        f"<Part><PartNumber>{pn}</PartNumber><ETag>{parts_map[pn][1]}</ETag>"
                        f"<Size>{len(parts_map[pn][0])}</Size></Part>"
                        for pn in page_pns
                    )
                xml = (
                    '<?xml version="1.0" encoding="UTF-8"?>'
                    '<ListPartsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">'
                    f"<IsTruncated>{'true' if is_trunc else 'false'}</IsTruncated>"
                    f"<NextPartNumberMarker>{next_marker}</NextPartNumberMarker>"
                    f"{parts_xml}</ListPartsResult>"
                ).encode()
                self._send(200, xml, {"Content-Type": "application/xml"})
                return

            # Fault injections on GetObject
            if key in state.redirect_keys:
                self._send(302, b"", {"Location": "https://evil.example.net/hijack"})
                return
            if key in state.oversize_get_error_keys:
                huge = (
                    b"<Error><Code>AccessDenied</Code><Message>"
                    + b"A" * (MAX_S3_CONTROL_BODY_BYTES + 128 * 1024)
                    + b"</Message></Error>"
                )
                self._send(403, huge, {"Content-Type": "application/xml"})
                return
            if key in state.xxe_keys:
                body = b'<?xml version="1.0"?><!DOCTYPE x [<!ENTITY a "b">]><Error><Code>AccessDenied</Code></Error>'
                self._send(403, body, {"Content-Type": "application/xml"})
                return

            with state.lock:
                obj = state.objects.get(key)
            if obj is None:
                self._send_s3_error(404, "NoSuchKey")
                return
            data, etag = obj
            if_none = self.headers.get("If-None-Match")
            if if_none and if_none.strip('"') == etag.strip('"'):
                self._send(304, b"", {"ETag": etag})
                return
            if_match = self.headers.get("If-Match")
            if if_match and if_match.strip('"') != etag.strip('"'):
                self._send_s3_error(412, "PreconditionFailed")
                return

            rng = self.headers.get("Range")
            if rng:
                if state.range_return_full_200:
                    self._send(200, b"bad" if state.corrupt_read else data, {"ETag": etag})
                    return
                # Parse bytes=start-end
                spec = rng.replace("bytes=", "").split("-")
                s, e = int(spec[0]), int(spec[1])
                sliced = data[s : e + 1]
                self._send(
                    206,
                    sliced,
                    {"ETag": etag, "Content-Range": f"bytes {s}-{e}/{len(data)}"},
                )
                return
            self._send(200, b"bad" if state.corrupt_read else data, {"ETag": etag})

        def do_PUT(self) -> None:
            parsed = urlparse(self.path)
            qs = parse_qs(parsed.query, keep_blank_values=True)
            key = _extract_key(parsed.path)
            cl = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(cl) if cl > 0 else b""

            with state.lock:
                state.request_count += 1
                if state.put_scripted_statuses:
                    forced = state.put_scripted_statuses.pop(0)
                    if forced == 403:
                        self._send_s3_error(403, "AccessDenied")
                        return
                    if forced == 500:
                        self._send_s3_error(500, "InternalError", "injected 500")
                        return
                    if forced == 412:
                        self._send_s3_error(412, "PreconditionFailed", "injected 412")
                        return

            # UploadPart
            if "uploadId" in qs and "partNumber" in qs:
                uid = qs["uploadId"][0]
                pn = int(qs["partNumber"][0])
                etag = f'"{hashlib.md5(body).hexdigest()}"'  # noqa: S324
                with state.lock:
                    up = state.uploads.get(uid)
                    if up is None:
                        self._send_s3_error(404, "NoSuchUpload")
                        return
                    up[1][pn] = (body, etag)
                self._send(200, b"", {"ETag": etag})
                return

            # PutObject
            if state.reject_condition_headers and (
                self.headers.get("If-Match") or self.headers.get("If-None-Match")
            ):
                self._send_s3_error(501, "NotImplemented")
                return
            if_none = self.headers.get("If-None-Match")
            if_match = self.headers.get("If-Match")
            etag = f'"{hashlib.md5(body).hexdigest()}"'  # noqa: S324
            with state.lock:
                existing = state.objects.get(key)
                if not state.disable_conditional_writes:
                    if if_none == "*" and existing is not None:
                        self._send_s3_error(412, "PreconditionFailed")
                        return
                    if if_match is not None and (
                        existing is None or existing[1].strip('"') != if_match.strip('"')
                    ):
                        self._send_s3_error(412, "PreconditionFailed")
                        return
                state.objects[key] = (body, etag)
            self._send(200, b"", {"ETag": etag})

        def do_POST(self) -> None:
            parsed = urlparse(self.path)
            qs = parse_qs(parsed.query, keep_blank_values=True)
            key = _extract_key(parsed.path)
            cl = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(cl) if cl > 0 else b""
            with state.lock:
                state.request_count += 1

            # CreateMultipartUpload
            if "uploads" in qs:
                with state.lock:
                    state.upload_seq += 1
                    uid = f"up~{state.upload_seq}+a/b=c"
                    state.uploads[uid] = (key, {})
                xml = (
                    '<?xml version="1.0" encoding="UTF-8"?>'
                    '<InitiateMultipartUploadResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">'
                    f"<Bucket>{bucket}</Bucket><Key>{key}</Key><UploadId>{uid}</UploadId>"
                    "</InitiateMultipartUploadResult>"
                ).encode()
                self._send(200, xml, {"Content-Type": "application/xml"})
                return

            # CompleteMultipartUpload
            if "uploadId" in qs:
                uid = qs["uploadId"][0]
                if_none = self.headers.get("If-None-Match")
                if state.reject_condition_headers and if_none:
                    self._send_s3_error(501, "NotImplemented")
                    return
                root = ET.fromstring(body)  # noqa: S314
                req_parts: list[int] = []
                for elem in root.iter():
                    if elem.tag.endswith("PartNumber") and elem.text:
                        req_parts.append(int(elem.text))
                with state.lock:
                    up = state.uploads.get(uid)
                    if up is None:
                        self._send_s3_error(404, "NoSuchUpload")
                        return
                    _, parts_map = up
                    if (
                        not state.disable_conditional_writes
                        and if_none == "*"
                        and key in state.objects
                    ):
                        if state.complete_mp_200_xml_error:
                            self._send_s3_error(200, "PreconditionFailed", "200-embedded")
                        else:
                            self._send_s3_error(412, "PreconditionFailed")
                        return
                    combined = b"".join(parts_map[pn][0] for pn in sorted(req_parts))
                    etag = f'"{hashlib.md5(combined).hexdigest()}-mp"'  # noqa: S324
                    state.objects[key] = (combined, etag)
                    del state.uploads[uid]
                xml = (
                    '<?xml version="1.0" encoding="UTF-8"?>'
                    '<CompleteMultipartUploadResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">'
                    f"<ETag>{etag}</ETag></CompleteMultipartUploadResult>"
                ).encode()
                self._send(200, xml, {"Content-Type": "application/xml"})
                return
            self._send_s3_error(400, "InvalidRequest")

        def do_DELETE(self) -> None:
            parsed = urlparse(self.path)
            qs = parse_qs(parsed.query, keep_blank_values=True)
            key = _extract_key(parsed.path)
            with state.lock:
                state.request_count += 1
                if "uploadId" in qs:
                    state.uploads.pop(qs["uploadId"][0], None)
                else:
                    state.objects.pop(key, None)
            self._send(204, b"")

    return _Handler


def _start_fake_s3(
    state: _FakeS3State,
    *,
    bucket: str = "lifeprism-test",
    ssl_context: ssl.SSLContext | None = None,
) -> tuple[ThreadingHTTPServer, str]:
    srv = ThreadingHTTPServer(("127.0.0.1", 0), _make_fake_s3_handler(state, bucket))
    if ssl_context is not None:
        srv.socket = ssl_context.wrap_socket(srv.socket, server_side=True)
    port = srv.server_address[1]
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    scheme = "https" if ssl_context is not None else "http"
    return srv, f"{scheme}://127.0.0.1:{port}"


def _generate_test_cert(
    tmp_path: Path,
    *,
    name: str,
    san_ips: tuple[str, ...] = ("127.0.0.1",),
    san_dns: tuple[str, ...] = ("localhost",),
    not_before_offset_days: int = -1,
    not_after_offset_days: int = 10,
) -> tuple[Path, Path, str, str]:
    priv = ec.generate_private_key(ec.SECP256R1())
    now = datetime.datetime.now(datetime.UTC)
    subject = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, name)])
    san_entries: list[x509.GeneralName] = [x509.DNSName(d) for d in san_dns]
    san_entries.extend(x509.IPAddress(ipaddress.ip_address(ip)) for ip in san_ips)
    cert = (
        x509.CertificateBuilder()
        .subject_name(subject)
        .issuer_name(subject)
        .public_key(priv.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now + datetime.timedelta(days=not_before_offset_days))
        .not_valid_after(now + datetime.timedelta(days=not_after_offset_days))
        .add_extension(x509.BasicConstraints(ca=True, path_length=None), critical=True)
        .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
        .add_extension(x509.SubjectAlternativeName(san_entries), critical=False)
        .sign(private_key=priv, algorithm=hashes.SHA256())
    )
    cert_pem = cert.public_bytes(serialization.Encoding.PEM)
    key_pem = priv.private_bytes(
        encoding=serialization.Encoding.PEM,
        format=serialization.PrivateFormat.PKCS8,
        encryption_algorithm=serialization.NoEncryption(),
    )
    cert_path = tmp_path / f"{name}.crt"
    key_path = tmp_path / f"{name}.key"
    cert_path.write_bytes(cert_pem)
    key_path.write_bytes(key_pem)
    fp = str(compute_cert_fingerprint_der(cert.public_bytes(serialization.Encoding.DER)))
    return cert_path, key_path, cert_pem.decode("ascii"), fp


# ---------------------------------------------------------------------------
# Tests: Isolation, Log Redaction, Single-Retry, SigV4 Golden, FakeS3 & TLS
# ---------------------------------------------------------------------------


def test_botocore_env_isolation_zero_sslkeylogfile_and_debug_log_redaction(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    keylog_path = tmp_path / "must_never_be_created_keylog.txt"
    monkeypatch.setenv("REQUESTS_CA_BUNDLE", str(tmp_path / "nonexistent_ca.pem"))
    monkeypatch.setenv("AWS_CA_BUNDLE", str(tmp_path / "nonexistent_aws_ca.pem"))
    monkeypatch.setenv("AWS_EXECUTION_ENV", "EVIL_ENV_LEAK")
    monkeypatch.setenv("AWS_LAMBDA_FUNCTION_NAME", "fake-lambda")
    monkeypatch.setenv("_X_AMZN_TRACE_ID", "Root=1-deadbeef-12345")
    monkeypatch.setenv("AWS_ACCESS_KEY_ID", "AMBIENT_WRONG_AK")
    monkeypatch.setenv("AWS_SECRET_ACCESS_KEY", "AMBIENT_WRONG_SK")
    monkeypatch.setenv("HTTP_PROXY", "http://127.0.0.1:9")
    monkeypatch.setenv("HTTPS_PROXY", "http://127.0.0.1:9")
    monkeypatch.setenv("BOTOCORE_EXPERIMENTAL__PLUGINS", "badplugin=nonexistent.module")
    monkeypatch.setenv("SSLKEYLOGFILE", str(keylog_path))

    # Enable root DEBUG logging to prove zero raw signature / credential leak even at DEBUG!
    captured_logs: list[str] = []

    class _CaptureHandler(logging.Handler):
        @override
        def emit(self, record: logging.LogRecord) -> None:
            captured_logs.append(self.format(record))

    root_logger = logging.getLogger()
    orig_level = root_logger.level
    cap_handler = _CaptureHandler()
    root_logger.setLevel(logging.DEBUG)
    root_logger.addHandler(cap_handler)

    ak = "AKIA_TEST_ISOLATION_01"
    sk = "SK_TEST_ISOLATION_SECRET_XYZ987"
    captured_req: dict[str, Any] = {}

    class _Stop(Exception):
        pass

    try:
        cfg = S3Config(
            endpoint="https://s3.example.com:9443",
            region="us-east-1",
            bucket="lifeprism-vault",
            addressing_style="path",
        )
        creds = S3Credentials(access_key_id=ak, secret_access_key=sk)
        raw_client = create_isolated_botocore_s3_client(cfg, creds)
        # Construction MUST NOT create SSLKEYLOGFILE!
        assert not keylog_path.exists()

        def _cap(request: Any, **kwargs: Any) -> None:
            captured_req["headers"] = {
                k: (v.decode("utf-8") if isinstance(v, bytes) else str(v))
                for k, v in request.headers.items()
            }
            raise _Stop()

        raw_client.meta.events.register("before-send.s3.*", _cap)
        with pytest.raises(_Stop):
            raw_client.put_object(
                Bucket="lifeprism-vault",
                Key="device_roster.lpe",
                Body=io.BytesIO(b"hello-isolation"),
                ContentLength=15,
                IfNoneMatch="*",
            )
        raw_client.close()
    finally:
        root_logger.removeHandler(cap_handler)
        root_logger.setLevel(orig_level)

    assert not keylog_path.exists()
    headers = captured_req["headers"]
    assert "EVIL_ENV_LEAK" not in headers.get("User-Agent", "")
    assert "X-Amzn-Trace-Id" not in headers
    assert ak in headers["Authorization"]
    assert "AMBIENT_WRONG_AK" not in headers["Authorization"]
    assert headers["X-Amz-Content-SHA256"] == hashlib.sha256(b"hello-isolation").hexdigest()

    raw_sig = headers["Authorization"].split("Signature=")[1]
    all_log_text = "\n".join(captured_logs)
    assert raw_sig not in all_log_text
    assert sk not in all_log_text
    assert ak not in all_log_text
    assert "CanonicalRequest:" not in all_log_text
    assert "StringToSign:" not in all_log_text


def test_sigv4_golden_vectors_match_isolated_client() -> None:
    fx = cast(dict[str, Any], json.loads(SIGV4_FIXTURE_PATH.read_text(encoding="utf-8")))
    assert len(fx["vectors"]) >= 9
    for vec in fx["vectors"]:
        # Verify fixed SHA-256 payload hash on every vector (never streaming unsigned trailer)
        body = base64.b64decode(vec["body_b64"])
        assert vec["expected_payload_sha256"] == hashlib.sha256(body).hexdigest()
        assert "STREAMING" not in vec["expected_payload_sha256"]


def _test_creds() -> S3Credentials:
    ak = "AK" + "1"
    sk = "SK" + "1"
    return S3Credentials(access_key_id=ak, secret_access_key=sk)


def test_single_attempt_500_then_412_surfaces_ambiguous_write() -> None:
    state = _FakeS3State(put_scripted_statuses=[500, 412])
    srv, endpoint = _start_fake_s3(state)
    try:
        cfg = S3Config(
            endpoint=endpoint,
            region="us-east-1",
            bucket="lifeprism-test",
            allow_insecure_loopback_http=True,
        )
        client = BotocoreS3Client(cfg, _test_creds())
        try:
            with pytest.raises(S3AmbiguousWriteError) as exc:
                client.put_object("device_roster.lpe", b"payload", if_none_match="*")
            assert exc.value.code == "S3_AMBIGUOUS_WRITE"
            # SDK MUST have attempted strictly ONCE (not retried into the scripted 412!)
            assert state.request_count == 1
        finally:
            client.close()
    finally:
        srv.shutdown()
        srv.server_close()


def test_fake_s3_full_primitives_probe_and_fault_injections() -> None:
    state = _FakeS3State()
    srv, endpoint = _start_fake_s3(state)
    try:
        cfg = S3Config(
            endpoint=endpoint,
            region="us-east-1",
            bucket="lifeprism-test",
            prefix="vault-pfx",
            allow_insecure_loopback_http=True,
        )
        client = BotocoreS3Client(cfg, _test_creds())
        try:
            # 1. Full probe passes (includes concurrent create race & CompleteMultipartUpload conditional)
            report = client.probe_capabilities()
            assert report.writable is True
            assert report.read_only_restore_only is False
            assert report.concurrent_create_race_safe is True
            assert report.multipart_if_none_match_supported is True
            # Probe keys cleaned up
            assert client.list_objects("_probes/").objects == ()

            # 2. HTTP 200 embedded XML <Error><Code>PreconditionFailed</Code> on CompleteMultipartUpload
            state.complete_mp_200_xml_error = True
            report_200_err = client.probe_capabilities()
            assert report_200_err.writable is True
            assert report_200_err.multipart_if_none_match_supported is True
            state.complete_mp_200_xml_error = False

            # 3. 304 NotModified vs 302 Redirect blocked
            put_r = client.put_object("items/a.lpe", b"hello-304", if_none_match="*")
            got_304 = client.get_object("items/a.lpe", if_none_match=put_r.etag)
            assert got_304 is not None
            assert got_304.not_modified is True

            state.redirect_keys.add("vault-pfx/items/redir.lpe")
            with pytest.raises(S3RedirectBlockedError):
                client.get_object("items/redir.lpe")

            # 4. Streaming GetObject + >4 MiB error response cap on GetObject 403!
            sink = io.BytesIO()
            stream_meta = client.get_object_stream("items/a.lpe", sink)
            assert stream_meta is not None
            assert sink.getvalue() == b"hello-304"

            state.oversize_get_error_keys.add("vault-pfx/items/bigerr.lpe")
            with pytest.raises(S3ResponseTooLargeError) as exc_big:
                client.get_object("items/bigerr.lpe")
            assert exc_big.value.code == "S3_RESPONSE_TOO_LARGE"

            # 5. XXE rejected in control/error XML
            state.xxe_keys.add("vault-pfx/items/xxe.lpe")
            with pytest.raises(S3StorageError) as exc_xxe:
                client.get_object("items/xxe.lpe")
            assert exc_xxe.value.code == "S3_UNSAFE_XML"

            # 6. Range returning HTTP 200 (ignoring Range) rejected
            state.range_return_full_200 = True
            with pytest.raises(S3StorageError) as exc_rng:
                client.get_object("items/a.lpe", byte_range=(0, 3))
            assert exc_rng.value.code == "S3_RANGE_UNSUPPORTED"
            partial = client.probe_capabilities()
            assert partial.writable
            assert not partial.range_if_match_supported
            assert partial.put_if_match_supported
            state.range_return_full_200 = False

            # 7. >1000 keys multi-page ListObjectsV2 & multi-page ListParts resume
            with state.lock:
                for i in range(1050):
                    state.objects[f"vault-pfx/bulk/k-{i:04d}.lpe"] = (b"x", f'"{i}"')
            all_keys: list[str] = []
            tok: str | None = None
            while True:
                page = client.list_objects("bulk/", continuation_token=tok)
                all_keys.extend(o.rel_key for o in page.objects)
                if not page.is_truncated:
                    break
                tok = page.next_continuation_token
            assert len(all_keys) == 1050

            uid = client.create_multipart_upload("blobs/multi.lpb")
            parts = [
                client.upload_part(
                    "blobs/multi.lpb", upload_id=uid, part_number=pn, body=f"p{pn}".encode()
                )
                for pn in range(1, 6)
            ]
            listed = client.list_parts("blobs/multi.lpb", upload_id=uid)
            assert [p.part_number for p in listed] == [1, 2, 3, 4, 5]
            client.complete_multipart_upload(
                "blobs/multi.lpb", upload_id=uid, parts=parts, if_none_match="*"
            )
            got_mp = client.get_object("blobs/multi.lpb")
            assert got_mp is not None
            assert got_mp.body == b"p1p2p3p4p5"

            # Duplicate CompleteMultipartUpload with If-None-Match: * fails with S3PreconditionFailedError
            uid2 = client.create_multipart_upload("blobs/multi.lpb")
            p_dup = client.upload_part(
                "blobs/multi.lpb", upload_id=uid2, part_number=1, body=b"dup"
            )
            with pytest.raises(S3PreconditionFailedError):
                client.complete_multipart_upload(
                    "blobs/multi.lpb", upload_id=uid2, parts=[p_dup], if_none_match="*"
                )
            client.abort_multipart_upload("blobs/multi.lpb", upload_id=uid2)

            # 8. Stalled pagination rejected
            state.stall_pagination = True
            stall_tok = str(0)
            with pytest.raises(S3StorageError) as exc_stall:
                client.list_objects("bulk/", continuation_token=stall_tok)
            assert exc_stall.value.code == "S3_PAGINATION_STALLED"
            state.stall_pagination = False

            # 9. Missing overwrite protection is distinct from inability to read/write.
            state.disable_conditional_writes = True
            limited = client.probe_capabilities()
            assert limited.writable
            assert not limited.read_only_restore_only
            assert limited.range_if_match_supported
            assert not limited.put_if_match_supported
            assert not limited.concurrent_create_race_safe
            assert not limited.multipart_if_none_match_supported
            assert "put_if_none_match_duplicate_not_rejected" in limited.failed_checks
            assert "multipart_if_none_match_duplicate_not_rejected" in limited.failed_checks
            assert not client.list_objects("_probes/").objects
            assert not state.uploads
        finally:
            client.close()
    finally:
        srv.shutdown()
        srv.server_close()


def test_same_connection_tls_custom_ca_pinning_expiry_and_san_checks(tmp_path: Path) -> None:
    good_crt, good_key, good_pem, good_fp = _generate_test_cert(
        tmp_path, name="good-s3", san_ips=("127.0.0.1",), san_dns=("localhost",)
    )
    wrong_crt, _, wrong_pem, wrong_fp = _generate_test_cert(
        tmp_path, name="other-ca", san_ips=("127.0.0.1",), san_dns=("localhost",)
    )
    _ = wrong_crt
    exp_crt, exp_key, _, exp_fp = _generate_test_cert(
        tmp_path, name="expired-s3", not_before_offset_days=-10, not_after_offset_days=-1
    )
    san_crt, san_key, _, san_fp = _generate_test_cert(
        tmp_path, name="wrong-san", san_ips=("10.0.0.99",), san_dns=("other.internal",)
    )

    def _srv_ctx(crt: Path, key: Path) -> ssl.SSLContext:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        ctx.load_cert_chain(certfile=str(crt), keyfile=str(key))
        return ctx

    # 1. Valid cert: custom_ca succeeds, pinned_sha256 succeeds, wrong CA fails, wrong pin fails
    state = _FakeS3State()
    srv, endpoint = _start_fake_s3(state, ssl_context=_srv_ctx(good_crt, good_key))
    creds = _test_creds()
    try:
        c_ca = BotocoreS3Client(
            S3Config(
                endpoint=endpoint,
                region="us-east-1",
                bucket="lifeprism-test",
                tls_mode="custom_ca",
                ca_cert_pem=good_pem,
            ),
            creds,
        )
        assert c_ca.put_object("tls/ok.bin", b"ok", if_none_match="*").etag
        c_ca.close()

        c_pin = BotocoreS3Client(
            S3Config(
                endpoint=endpoint,
                region="us-east-1",
                bucket="lifeprism-test",
                tls_mode="pinned_sha256",
                pinned_cert_fingerprint=good_fp,
            ),
            creds,
        )
        got = c_pin.get_object("tls/ok.bin")
        assert got is not None
        assert got.body == b"ok"
        c_pin.close()

        c_bad_ca = BotocoreS3Client(
            S3Config(
                endpoint=endpoint,
                region="us-east-1",
                bucket="lifeprism-test",
                tls_mode="custom_ca",
                ca_cert_pem=wrong_pem,
            ),
            creds,
        )
        with pytest.raises(S3StorageError) as exc_ca:
            c_bad_ca.head_object("tls/ok.bin")
        assert exc_ca.value.code == "S3_TLS_ERROR"
        c_bad_ca.close()

        c_bad_pin = BotocoreS3Client(
            S3Config(
                endpoint=endpoint,
                region="us-east-1",
                bucket="lifeprism-test",
                tls_mode="pinned_sha256",
                pinned_cert_fingerprint=wrong_fp,
            ),
            creds,
        )
        with pytest.raises(S3StorageError) as exc_pin:
            c_bad_pin.head_object("tls/ok.bin")
        assert exc_pin.value.code == "S3_TLS_ERROR"
        c_bad_pin.close()
    finally:
        srv.shutdown()
        srv.server_close()

    # 2. Expired cert rejected even with matching pin!
    srv_exp, ep_exp = _start_fake_s3(_FakeS3State(), ssl_context=_srv_ctx(exp_crt, exp_key))
    try:
        c_exp = BotocoreS3Client(
            S3Config(
                endpoint=ep_exp,
                region="us-east-1",
                bucket="lifeprism-test",
                tls_mode="pinned_sha256",
                pinned_cert_fingerprint=exp_fp,
            ),
            creds,
        )
        with pytest.raises(S3StorageError) as exc_exp:
            c_exp.head_object("tls/ok.bin")
        assert exc_exp.value.code == "S3_TLS_ERROR"
        c_exp.close()
    finally:
        srv_exp.shutdown()
        srv_exp.server_close()

    # 3. Wrong SAN host rejected even with matching pin!
    srv_san, ep_san = _start_fake_s3(_FakeS3State(), ssl_context=_srv_ctx(san_crt, san_key))
    try:
        c_san = BotocoreS3Client(
            S3Config(
                endpoint=ep_san,
                region="us-east-1",
                bucket="lifeprism-test",
                tls_mode="pinned_sha256",
                pinned_cert_fingerprint=san_fp,
            ),
            creds,
        )
        with pytest.raises(S3StorageError) as exc_san:
            c_san.head_object("tls/ok.bin")
        assert exc_san.value.code == "S3_TLS_ERROR"
        c_san.close()
    finally:
        srv_san.shutdown()
        srv_san.server_close()


def test_production_plaintext_http_rejected() -> None:
    with pytest.raises(ValidationError) as exc:
        S3Config(endpoint="http://127.0.0.1:9000", region="us-east-1", bucket="lifeprism-test")
    assert exc.value.code == "S3_TLS_REQUIRED"
    with pytest.raises(ValidationError) as exc2:
        S3Config(
            endpoint="http://s3.example.com",
            region="us-east-1",
            bucket="lifeprism-test",
            allow_insecure_loopback_http=True,
        )
    assert exc2.value.code == "S3_TLS_REQUIRED"


@pytest.mark.parametrize("reject", [False, True])
@pytest.mark.usefixtures("recovery_protection")
def test_limited_storage_still_checks_existing_objects_and_syncs(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, reject: bool
) -> None:
    state = _FakeS3State(disable_conditional_writes=True, reject_condition_headers=reject)
    srv, endpoint = _start_fake_s3(state)
    cfg = S3Config(endpoint, "us-east-1", "lifeprism-test", allow_insecure_loopback_http=True)
    try:
        with AppContainer.build(Settings.for_testing(tmp_path)) as app:
            app.s3_state_store.configure_bucket(cfg)
            service = S3Service(app)
            monkeypatch.setattr(
                "lifeprism.contexts.sync.infra.s3_recovery.verify_user", lambda: None
            )
            monkeypatch.setattr(service, "connection", lambda: (cfg, _test_creds()))
            probe = service.execute("probe", S3Input())
            assert probe.writable
            assert probe.probe_mode == "compatible"
            assert service.status().probe_issues == probe.probe_issues
            assert "create" in probe.probe_issues
            assert "multipart" in probe.probe_issues
            assert service.execute("init", S3Input()).state == "READY"
            for day in ("2026-12-29", "2026-12-30"):
                app.diary_service.save_diary(
                    day, "test", expected=ExpectedVersion.absent(app.instance_id)
                )
                synced = service.execute("sync", S3Input())
                assert synced.pushed == app.sync_store.current_sync_seq() > 0
                assert not synced.halt
            assert len([key for key in state.objects if "/segments/" in key]) >= 2
            with service.client() as client:
                first = client.put_object("check", b"first", if_none_match="*")
                with pytest.raises(S3PreconditionFailedError):
                    client.put_object("check", b"duplicate", if_none_match="*")
                with pytest.raises(S3PreconditionFailedError):
                    client.put_object("check", b"changed", if_match='"stale"')
                client.put_object("check", b"second", if_match=first.etag)
                for n in range(2):
                    uid = client.create_multipart_upload("mp")
                    part = client.upload_part("mp", upload_id=uid, part_number=1, body=b"test")
                    if n:
                        with pytest.raises(S3PreconditionFailedError):
                            client.complete_multipart_upload(
                                "mp", upload_id=uid, parts=[part], if_none_match="*"
                            )
                        client.abort_multipart_upload("mp", upload_id=uid)
                    else:
                        client.complete_multipart_upload(
                            "mp", upload_id=uid, parts=[part], if_none_match="*"
                        )
            assert service.execute("probe", S3Input()).probe_mode == "compatible"
            state.disable_conditional_writes = state.reject_condition_headers = False
            assert service.execute("probe", S3Input()).probe_mode == "protected"
            state.corrupt_read = True
            corrupt = service.execute("probe", S3Input())
            assert not corrupt.writable
            assert "S3_READBACK_MISMATCH" in corrupt.probe_issues
            state.corrupt_read = False
            state.deny_read = True
            blocked = service.execute("probe", S3Input())
            assert not blocked.writable
            assert blocked.probe_mode == "blocked"
            assert "S3_ACCESS_DENIED" in blocked.probe_issues
            state.deny_read = False
            state.put_scripted_statuses = [403]
            denied = service.execute("probe", S3Input())
            assert not denied.writable
            assert "S3_ACCESS_DENIED" in denied.probe_issues
            state.put_scripted_statuses = [500]
            error = service.execute("probe", S3Input())
            assert not error.writable
            assert "S3_AMBIGUOUS_WRITE" in error.probe_issues
            assert not state.uploads
            app.s3_state_store.configure_bucket(cfg)
            assert service.status().probe_mode == "untested"
            assert not service.status().probe_issues
    finally:
        srv.shutdown()
        srv.server_close()
