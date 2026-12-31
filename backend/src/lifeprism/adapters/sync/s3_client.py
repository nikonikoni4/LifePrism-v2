# pyright: reportMissingTypeStubs=false, reportUnknownMemberType=false, reportUnknownVariableType=false, reportUnknownArgumentType=false, reportUnknownParameterType=false
from __future__ import annotations

import concurrent.futures
import contextlib
import copy
import io
import logging
import re
import ssl
import threading
import uuid
from collections.abc import Callable, Mapping, Sequence
from typing import Any, cast, override
from urllib.parse import urlparse

import botocore.args
import botocore.awsrequest
import botocore.client
import botocore.config
import botocore.configprovider
import botocore.credentials
import botocore.endpoint
import botocore.exceptions
import botocore.handlers
import botocore.history
import botocore.httpsession
import botocore.loaders
import botocore.parsers
import botocore.plugin
import botocore.retryhandler
import botocore.serialize
import botocore.session
import botocore.signers
import botocore.tokens
import botocore.translate
import botocore.useragent
import urllib3
import urllib3.connection
import urllib3.connectionpool
import urllib3.exceptions
import urllib3.util.retry

from lifeprism.adapters.sync.tls import (
    create_s3_client_ssl_context,
    verify_s3_peer_certificate_der,
)
from lifeprism.contexts.sync.domain.s3_models import (
    MAX_S3_CONTROL_BODY_BYTES,
    S3AccessDeniedError,
    S3AmbiguousWriteError,
    S3CapabilityReport,
    S3ConditionalConflictError,
    S3Config,
    S3Credentials,
    S3GetResult,
    S3HeadResult,
    S3ListPage,
    S3NotFoundError,
    S3ObjectSummary,
    S3PreconditionFailedError,
    S3PutResult,
    S3RedirectBlockedError,
    S3ResponseTooLargeError,
    S3StorageError,
    S3UploadedPart,
)
from lifeprism.contexts.sync.domain.s3_ports import BinaryWriterPort, ObjectStorePort
from lifeprism.shared import ClockPort, DataIntegrityError, DomainError, ValidationError

_STATIC_USER_AGENT = "LifePrism-S3Sync/2.0"
_MAX_LIST_PARTS_PAGES = 1000
_CONTENT_RANGE_RE = re.compile(r"^bytes\s+([0-9]+)-([0-9]+)/([0-9]+|\*)$", re.IGNORECASE)
_XML_FORBIDDEN_RE = re.compile(rb"<!(?:DOCTYPE|ENTITY)\b", re.IGNORECASE)
_SENSITIVE_LOG_RE = re.compile(
    r"(Authorization\s*[:=]\s*[^\r\n]+|X-Amz-Signature\s*[:=]\s*[^\s,&\r\n]+|"
    r"X-Amz-Security-Token\s*[:=]\s*[^\r\n]+|Signature\s*[:=]\s*[0-9a-fA-F]{16,}|"
    r"Credential=[^/\s,&]+)",
    re.IGNORECASE,
)

_SENSITIVE_CHILD_LOGGERS: tuple[str, ...] = (
    "botocore",
    "botocore.auth",
    "botocore.endpoint",
    "botocore.hooks",
    "botocore.parsers",
    "botocore.httpsession",
    "botocore.retryhandler",
    "urllib3.connectionpool",
)

_LOG_FILTER_LOCK = threading.Lock()
_log_filter_installed = False


class _S3SecretRedactingFilter(logging.Filter):
    """Drop signature-bearing DEBUG logs from botocore.auth and redact any remaining secrets."""

    @override
    def filter(self, record: logging.LogRecord) -> bool:
        # Drop botocore.auth DEBUG logs wholesale (covers multi-line CanonicalRequest,
        # StringToSign, and `Signature:\n%s` templates).
        if record.name.startswith("botocore.auth") and record.levelno <= logging.DEBUG:
            return False
        msg_raw = str(record.msg)
        if record.name.startswith("botocore.endpoint") and "Sending http request:" in msg_raw:
            return False
        try:
            rendered = record.getMessage()
        except Exception:
            rendered = msg_raw
        if _SENSITIVE_LOG_RE.search(rendered):
            record.msg = _SENSITIVE_LOG_RE.sub("[REDACTED_S3_SECRET]", rendered)
            record.args = ()
        return True


def _ensure_s3_log_redaction_installed() -> None:
    """Idempotently attach secret-redacting filters directly to all sensitive child loggers."""
    global _log_filter_installed
    botocore.history.get_global_history_recorder().disable()
    with _LOG_FILTER_LOCK:
        if _log_filter_installed:
            return
        flt = _S3SecretRedactingFilter()
        for name in _SENSITIVE_CHILD_LOGGERS:
            lgr = logging.getLogger(name)
            if not any(isinstance(existing, _S3SecretRedactingFilter) for existing in lgr.filters):
                lgr.addFilter(flt)
        _log_filter_installed = True


def _sanitize_error_detail(text: str, credentials: S3Credentials | None = None) -> str:
    cleaned = _SENSITIVE_LOG_RE.sub("[REDACTED]", text)
    if credentials is not None:
        cleaned = cleaned.replace(credentials.secret_access_key, "[REDACTED]")
        cleaned = cleaned.replace(credentials.access_key_id, "[REDACTED]")
    return cleaned[:240]


def _normalize_etag(raw: str | None) -> str:
    if not raw:
        return ""
    return raw.strip()


def _unquote_etag(raw: str | None) -> str:
    return _normalize_etag(raw).strip('"')


def _strip_prefix(full_key: str, prefix: str) -> str:
    if not prefix:
        return full_key
    lead = f"{prefix}/"
    if full_key.startswith(lead):
        return full_key[len(lead) :]
    return full_key


def _make_pinned_https_pool_cls(
    *,
    expected_host: str,
    pinned_fingerprint: str | None,
    clock: ClockPort | None,
) -> type[urllib3.connectionpool.HTTPSConnectionPool]:
    """Build a per-client HTTPSConnectionPool class enforcing same-connection TLS pinning before write."""

    class _S3PinnedHTTPSConnection(urllib3.connection.HTTPSConnection):
        @override
        def connect(self) -> None:
            super().connect()
            if pinned_fingerprint is not None:
                sock_obj = self.sock
                if not isinstance(sock_obj, ssl.SSLSocket):
                    self.close()
                    raise urllib3.exceptions.SSLError("TLS handshake did not produce an SSLSocket")
                peer_der = sock_obj.getpeercert(binary_form=True)
                if not isinstance(peer_der, bytes) or not peer_der:
                    self.close()
                    raise urllib3.exceptions.SSLError("S3 peer presented empty leaf certificate")
                try:
                    verify_s3_peer_certificate_der(
                        peer_der,
                        expected_host=expected_host,
                        pinned_fingerprint=pinned_fingerprint,
                        clock=clock,
                    )
                    self.is_verified = True
                except DataIntegrityError as exc:
                    self.close()
                    raise urllib3.exceptions.SSLError(f"[{exc.code}] {exc}") from exc

    class _S3PinnedHTTPSConnectionPool(urllib3.connectionpool.HTTPSConnectionPool):
        ConnectionCls = cast(Any, _S3PinnedHTTPSConnection)

    return _S3PinnedHTTPSConnectionPool


class _ControlBodyTooLargeCarrier(botocore.exceptions.HTTPClientError):
    """Internal HTTPClientError carrier propagating S3ResponseTooLargeError past botocore."""

    fmt = "S3 control/error response exceeded limit: {error}"


class _XmlSafetyViolationCarrier(botocore.exceptions.HTTPClientError):
    """Internal HTTPClientError carrier propagating unsafe/truncated XML rejections."""

    fmt = "S3 XML safety check failed: {error}"


class _OriginViolationCarrier(botocore.exceptions.HTTPClientError):
    """Internal HTTPClientError carrier propagating origin/HTTPS policy violations."""

    fmt = "S3 request origin rejected: {error}"


class _IsolatedS3HttpSession(botocore.httpsession.URLLib3Session):
    """Hardened botocore HTTP session: isolated TLS context, dual HTTPS/Origin lock, 4 MiB control/error cap."""

    def __init__(
        self,
        *,
        s3_config: S3Config,
        clock: ClockPort | None = None,
        verify: bool | str = True,
        proxies: Mapping[str, str] | None = None,
        timeout: float | tuple[float, float] | None = None,
        max_pool_connections: int = 10,
        socket_options: Sequence[Any] | None = None,
        client_cert: Any = None,
        proxies_config: Any = None,
    ) -> None:
        self._s3_config = s3_config
        self._clock = clock
        self._expected_scheme, _, self._expected_port = s3_config.parsed_origin
        self._expected_host = s3_config.expected_request_host
        self._ssl_ctx, self._cert_reqs = create_s3_client_ssl_context(
            tls_mode=s3_config.tls_mode,
            ca_cert_pem=s3_config.ca_cert_pem,
        )
        # Never call botocore.httpsession.create_urllib3_context (which reads SSLKEYLOGFILE).
        super().__init__(
            verify=True,
            proxies={},
            timeout=timeout,
            max_pool_connections=max_pool_connections,
            socket_options=socket_options,
            client_cert=None,
            proxies_config=None,
        )
        # Inject our same-connection TLS-pinning HTTPSConnectionPool class.
        https_pool_cls = _make_pinned_https_pool_cls(
            expected_host=self._expected_host,
            pinned_fingerprint=(
                s3_config.pinned_cert_fingerprint if s3_config.tls_mode == "pinned_sha256" else None
            ),
            clock=clock,
        )
        self._manager.pool_classes_by_scheme["https"] = https_pool_cls

    @override
    def _get_ssl_context(self) -> ssl.SSLContext:
        return self._ssl_ctx

    @override
    def _get_pool_manager_kwargs(self, **extra_kwargs: Any) -> dict[str, Any]:
        kwargs = super()._get_pool_manager_kwargs(**extra_kwargs)
        kwargs["ssl_context"] = self._ssl_ctx
        kwargs["cert_reqs"] = self._cert_reqs
        return kwargs

    @override
    def _setup_ssl_cert(self, conn: Any, url: str, verify: Any) -> None:
        # Prevent botocore from re-injecting default CA bundles or overriding our SSLContext.
        conn.ca_certs = None
        conn.ca_cert_dir = None
        conn.ca_cert_data = None
        conn.cert_reqs = self._cert_reqs

    def _validate_target_url(self, url: str) -> None:
        parsed = urlparse(url)
        scheme = parsed.scheme.lower()
        host = (parsed.hostname or "").lower()
        port = parsed.port or (443 if scheme == "https" else 80)
        if scheme != "https" and not (
            self._s3_config.allow_insecure_loopback_http
            and host in {"127.0.0.1", "localhost", "::1"}
        ):
            raise _OriginViolationCarrier(
                error=ValidationError(
                    "Plaintext http:// S3 request blocked by transport policy",
                    code="S3_TLS_REQUIRED",
                )
            )
        if (
            scheme != self._expected_scheme
            or host != self._expected_host
            or port != self._expected_port
        ):
            raise _OriginViolationCarrier(
                error=S3RedirectBlockedError(
                    f"S3 request target {scheme}://{host}:{port} violates configured origin "
                    f"{self._expected_scheme}://{self._expected_host}:{self._expected_port}",
                    code="S3_ORIGIN_MISMATCH",
                )
            )

    @override
    def send(self, request: Any) -> botocore.awsrequest.AWSResponse:
        self._validate_target_url(str(request.url))
        try:
            conn = self._manager.connection_from_url(request.url)
            self._setup_ssl_cert(conn, request.url, True)
            request_target = self._get_request_target(request.url, None)
            extra_kwargs: dict[str, Any] = {}
            self_any: Any = self
            request_timeout = self_any._get_request_timeout(request)
            if request_timeout is not None:
                extra_kwargs["timeout"] = request_timeout

            urllib_response = conn.urlopen(
                method=request.method,
                url=request_target,
                body=request.body,
                headers=request.headers,
                retries=urllib3.util.retry.Retry(False),
                assert_same_host=False,
                preload_content=False,
                decode_content=False,
                chunked=self._chunked(request.headers),
                enforce_content_length=not request.stream_output,
                **extra_kwargs,
            )

            status_code = int(urllib_response.status)
            http_response = botocore.awsrequest.AWSResponse(
                request.url,
                status_code,
                urllib_response.headers,
                urllib_response,
            )

            # Enforce 4 MiB hard cap during stream read for ALL control responses AND any
            # status >= 300 error response (including GetObject 403/404/500 error XML!).
            if not request.stream_output or status_code >= 300:
                buf = bytearray()
                try:
                    for chunk in urllib_response.stream(65536, decode_content=False):
                        if not chunk:
                            continue
                        if len(buf) + len(chunk) > MAX_S3_CONTROL_BODY_BYTES:
                            raise _ControlBodyTooLargeCarrier(
                                error=S3ResponseTooLargeError(
                                    f"S3 control/error response exceeded {MAX_S3_CONTROL_BODY_BYTES} bytes",
                                    code="S3_RESPONSE_TOO_LARGE",
                                )
                            )
                        buf.extend(chunk)
                finally:
                    urllib_response.release_conn()

                raw_cl = urllib_response.headers.get("Content-Length")
                if raw_cl is not None and request.method.upper() != "HEAD":
                    try:
                        declared_cl = int(raw_cl)
                    except ValueError:
                        declared_cl = -1
                    if declared_cl >= 0 and len(buf) != declared_cl:
                        raise _XmlSafetyViolationCarrier(
                            error=S3StorageError(
                                f"Truncated S3 control/error body: expected {declared_cl} bytes, got {len(buf)}",
                                code="S3_INCOMPLETE_RESPONSE",
                            )
                        )

                body_bytes = bytes(buf)
                if _XML_FORBIDDEN_RE.search(body_bytes):
                    raise _XmlSafetyViolationCarrier(
                        error=S3StorageError(
                            "S3 XML response contains forbidden DOCTYPE/ENTITY declaration",
                            code="S3_UNSAFE_XML",
                        )
                    )
                cast(Any, http_response)._content = body_bytes

            return http_response
        except (_ControlBodyTooLargeCarrier, _XmlSafetyViolationCarrier, _OriginViolationCarrier):
            raise
        except urllib3.exceptions.SSLError as exc:
            raise botocore.exceptions.SSLError(endpoint_url=request.url, error=exc) from exc
        except urllib3.exceptions.NewConnectionError as exc:
            raise botocore.exceptions.EndpointConnectionError(
                endpoint_url=request.url, error=exc
            ) from exc
        except urllib3.exceptions.ConnectTimeoutError as exc:
            raise botocore.exceptions.ConnectTimeoutError(
                endpoint_url=request.url, error=exc
            ) from exc
        except urllib3.exceptions.ReadTimeoutError as exc:
            raise botocore.exceptions.ReadTimeoutError(endpoint_url=request.url, error=exc) from exc
        except urllib3.exceptions.ProtocolError as exc:
            raise botocore.exceptions.ConnectionClosedError(
                error=exc, request=request, endpoint_url=request.url
            ) from exc
        except Exception as exc:
            raise botocore.exceptions.HTTPClientError(error=exc) from exc


class _IsolatedClientArgsCreator(botocore.args.ClientArgsCreator):
    """ClientArgsCreator subclass that constructs _IsolatedS3HttpSession directly (zero default URLLib3Session)."""

    def __init__(
        self,
        *args: Any,
        s3_config: S3Config,
        clock: ClockPort | None,
        **kwargs: Any,
    ) -> None:
        super().__init__(*args, **kwargs)
        self._s3_config = s3_config
        self._clock = clock

    @override
    def get_client_args(
        self,
        service_model: Any,
        region_name: Any,
        is_secure: Any,
        endpoint_url: Any,
        verify: Any,
        credentials: Any,
        scoped_config: Any,
        client_config: Any,
        endpoint_bridge: Any,
        auth_token: Any = None,
        endpoints_ruleset_data: Any = None,
        partition_data: Any = None,
    ) -> dict[str, Any]:
        final_args: dict[str, Any] = cast(
            dict[str, Any],
            self.compute_client_args(
                service_model,
                client_config,
                endpoint_bridge,
                region_name,
                endpoint_url,
                is_secure,
                scoped_config,
            ),
        )
        service_name = final_args["service_name"]
        parameter_validation = final_args["parameter_validation"]
        endpoint_config: dict[str, Any] = final_args["endpoint_config"]
        protocol = final_args["protocol"]
        config_kwargs: dict[str, Any] = final_args["config_kwargs"]
        s3_cfg_dict = final_args["s3_config"]
        partition = endpoint_config["metadata"].get("partition", None)
        socket_options: Sequence[Any] | None = final_args["socket_options"]
        configured_endpoint_url = final_args["configured_endpoint_url"]
        signing_region = endpoint_config["signing_region"]
        endpoint_region_name = endpoint_config["region_name"]
        account_id_endpoint_mode = config_kwargs["account_id_endpoint_mode"]
        s3_disable_express_session_auth = config_kwargs["s3_disable_express_session_auth"]
        auth_scheme_preference = config_kwargs["auth_scheme_preference"]

        event_emitter = copy.copy(self._event_emitter)
        signer = botocore.signers.RequestSigner(
            service_model.service_id,
            signing_region,
            endpoint_config["signing_name"],
            endpoint_config["signature_version"],
            credentials,
            event_emitter,
            auth_token,
        )

        config_kwargs["s3"] = s3_cfg_dict
        new_config: Any = botocore.config.Config(**config_kwargs)

        # Construct _IsolatedS3HttpSession directly — default URLLib3Session is NEVER instantiated.
        http_session = _IsolatedS3HttpSession(
            s3_config=self._s3_config,
            clock=self._clock,
            verify=True,
            proxies={},
            timeout=(new_config.connect_timeout, new_config.read_timeout),
            max_pool_connections=new_config.max_pool_connections,
            socket_options=socket_options,
        )
        endpoint = botocore.endpoint.Endpoint(
            endpoint_config["endpoint_url"],
            endpoint_prefix=service_model.endpoint_prefix,
            event_emitter=event_emitter,
            response_parser_factory=self._response_parser_factory,
            http_session=http_session,
        )

        serialize_mod: Any = botocore.serialize
        serializer_kwargs = {"timestamp_precision": serialize_mod.TIMESTAMP_PRECISION_DEFAULT}
        event_emitter.emit(
            f"creating-serializer.{service_name}",
            protocol_name=protocol,
            service_model=service_model,
            serializer_kwargs=serializer_kwargs,
        )
        serializer = serialize_mod.create_serializer(
            protocol,
            parameter_validation,
            timestamp_precision=serializer_kwargs["timestamp_precision"],
        )
        response_parser = botocore.parsers.create_parser(protocol)
        self_any: Any = self
        ruleset_resolver = self_any._build_endpoint_resolver(
            endpoints_ruleset_data,
            partition_data,
            client_config,
            service_model,
            endpoint_region_name,
            region_name,
            configured_endpoint_url,
            endpoint,
            is_secure,
            endpoint_bridge,
            event_emitter,
            credentials,
            account_id_endpoint_mode,
            s3_disable_express_session_auth,
            auth_scheme_preference,
        )
        client_ua_creator = self_any._session_ua_creator.with_client_config(new_config)
        new_config._supplied_user_agent = _STATIC_USER_AGENT

        return {
            "serializer": serializer,
            "endpoint": endpoint,
            "response_parser": response_parser,
            "event_emitter": event_emitter,
            "request_signer": signer,
            "service_model": service_model,
            "loader": self._loader,
            "client_config": new_config,
            "partition": partition,
            "exceptions_factory": self._exceptions_factory,
            "endpoint_ruleset_resolver": ruleset_resolver,
            "user_agent_creator": client_ua_creator,
        }


class _IsolatedClientCreator(botocore.client.ClientCreator):
    """ClientCreator that skips S3RegionRedirectorv2 and injects _IsolatedClientArgsCreator."""

    def __init__(
        self,
        *args: Any,
        s3_config: S3Config,
        clock: ClockPort | None,
        **kwargs: Any,
    ) -> None:
        super().__init__(*args, **kwargs)
        self._s3_config = s3_config
        self._clock = clock

    @override
    def _register_s3_events(
        self,
        client: Any,
        endpoint_bridge: Any,
        endpoint_url: Any,
        client_config: Any,
        scoped_config: Any,
    ) -> None:
        if client.meta.service_model.service_name != "s3":
            return
        # Explicitly DO NOT register S3RegionRedirectorv2!
        self._set_s3_presign_signature_version(client.meta, client_config, scoped_config)
        client.meta.events.register("before-parameter-build.s3", self._inject_s3_input_parameters)

    @override
    def _get_client_args(
        self,
        service_model: Any,
        region_name: Any,
        is_secure: Any,
        endpoint_url: Any,
        verify: Any,
        credentials: Any,
        scoped_config: Any,
        client_config: Any,
        endpoint_bridge: Any,
        auth_token: Any,
        endpoints_ruleset_data: Any,
        partition_data: Any,
    ) -> dict[str, Any]:
        args_creator = _IsolatedClientArgsCreator(
            self._event_emitter,
            self._user_agent,
            self._response_parser_factory,
            self._loader,
            self._exceptions_factory,
            config_store=self._config_store,
            user_agent_creator=self._user_agent_creator,
            s3_config=self._s3_config,
            clock=self._clock,
        )
        return args_creator.get_client_args(
            service_model,
            region_name,
            is_secure,
            endpoint_url,
            verify,
            credentials,
            scoped_config,
            client_config,
            endpoint_bridge,
            auth_token,
            endpoints_ruleset_data,
            partition_data,
        )


def _build_pure_constant_config_store() -> Any:
    cp = botocore.configprovider.ConstantProvider
    mapping: dict[str, Any] = {}
    for key, spec in cast(
        dict[str, Any], botocore.configprovider.BOTOCORE_DEFAUT_SESSION_VARIABLES
    ).items():
        default = spec[2] if len(spec) >= 3 else None
        mapping[key] = cp(default)
    mapping.update(
        {
            "api_versions": cp({}),
            "ec2_metadata_disabled": cp(True),
            "metadata_service_num_attempts": cp(0),
            "metadata_service_timeout": cp(0),
            "ignore_configured_endpoint_urls": cp(True),
            "request_checksum_calculation": cp("when_required"),
            "response_checksum_validation": cp("when_required"),
            "disable_request_compression": cp(True),
            "endpoint_discovery_enabled": cp(False),
            "ca_bundle": cp(None),
            "config_file": cp(""),
            "credentials_file": cp(""),
            "data_path": cp(""),
            "defaults_mode": cp("legacy"),
            "s3": cp({}),
        }
    )
    return botocore.configprovider.ConfigValueStore(mapping=mapping)


def create_isolated_botocore_s3_client(
    config: S3Config,
    credentials: S3Credentials,
    *,
    connect_timeout: float = 10.0,
    read_timeout: float = 30.0,
    clock: ClockPort | None = None,
) -> Any:
    """Construct a completely environment-isolated botocore S3 client without touching os.environ."""
    _ensure_s3_log_redaction_installed()
    scheme, host, _ = config.parsed_origin
    if scheme != "https" and not (
        config.allow_insecure_loopback_http and host in {"127.0.0.1", "localhost", "::1"}
    ):
        raise ValidationError(
            "Refusing to create plaintext http:// S3 client outside loopback test mode",
            code="S3_TLS_REQUIRED",
        )

    plugin_token = botocore.plugin.set_plugin_context(botocore.plugin.PluginContext(plugins=""))
    try:
        session: Any = botocore.session.Session()
        loader = botocore.loaders.Loader(
            extra_search_paths=[botocore.loaders.Loader.BUILTIN_DATA_PATH],
            include_default_search_paths=False,
        )
        config_store = _build_pure_constant_config_store()
        session._components.register_component("data_loader", loader)
        session._components.register_component("config_store", config_store)
        session._components.register_component(
            "credential_provider", botocore.credentials.CredentialResolver([])
        )
        session._components.register_component(
            "token_provider", botocore.tokens.TokenProviderChain([])
        )

        # Static UserAgentString (zero AWS_EXECUTION_ENV lookup).
        ua_creator = botocore.useragent.UserAgentString(
            platform_name="LifePrism",
            platform_version="2",
            platform_machine="generic",
            python_version="3",
            python_implementation="CPython",
            execution_env=None,
            crt_version=None,
        )
        ua_creator.set_session_config(
            session_user_agent_name="LifePrism-S3Sync",
            session_user_agent_version="2.0",
            session_user_agent_extra="",
        )

        botocore_cfg = botocore.config.Config(
            region_name=config.region,
            signature_version="s3v4",
            user_agent=_STATIC_USER_AGENT,
            proxies={},
            connect_timeout=connect_timeout,
            read_timeout=read_timeout,
            retries={"total_max_attempts": 1, "mode": "standard"},
            s3={
                "addressing_style": config.addressing_style,
                "payload_signing_enabled": True,
                "us_east_1_regional_endpoint": "regional",
                "disable_s3_express_session_auth": True,
            },
            request_checksum_calculation="when_required",
            response_checksum_validation="when_required",
            ignore_configured_endpoint_urls=True,
            endpoint_discovery_enabled=False,
            disable_request_compression=True,
        )

        event_emitter = copy.copy(session.get_component("event_emitter"))
        # Remove Lambda recursion/trace header injection so _X_AMZN_TRACE_ID / AWS_LAMBDA_FUNCTION_NAME
        # can NEVER enter signed headers (registered on `before-call.*` in botocore).
        event_emitter.unregister(
            "before-call.*", handler=botocore.handlers.add_recursion_detection_header
        )
        event_emitter.unregister(
            "before-call", handler=botocore.handlers.add_recursion_detection_header
        )

        def _no_auth_token(**_kw: Any) -> None:
            return None

        client_creator = _IsolatedClientCreator(
            loader,
            session._get_internal_component("endpoint_resolver"),
            _STATIC_USER_AGENT,
            event_emitter,
            botocore.retryhandler,
            botocore.translate,
            session.get_component("response_parser_factory"),
            session._get_internal_component("exceptions_factory"),
            config_store,
            user_agent_creator=ua_creator,
            auth_token_resolver=_no_auth_token,
            s3_config=config,
            clock=clock,
        )

        explicit_creds = botocore.credentials.Credentials(
            access_key=credentials.access_key_id,
            secret_key=credentials.secret_access_key,
            token=None,
        )
        client = client_creator.create_client(
            service_name="s3",
            region_name=config.region,
            is_secure=(scheme == "https"),
            endpoint_url=config.normalized_endpoint,
            verify=True,
            credentials=explicit_creds,
            scoped_config={},
            client_config=botocore_cfg,
            api_version=None,
            auth_token=None,
        )

        # Defense-in-depth pre-send guard asserting exact configured origin before wire send.
        expected_scheme, _, expected_port = config.parsed_origin
        expected_host = config.expected_request_host

        def _guard_before_send(request: Any, **kwargs: Any) -> None:
            parsed = urlparse(str(request.url))
            req_scheme = parsed.scheme.lower()
            req_host = (parsed.hostname or "").lower()
            req_port = parsed.port or (443 if req_scheme == "https" else 80)
            if (
                req_scheme != expected_scheme
                or req_host != expected_host
                or req_port != expected_port
            ):
                raise _OriginViolationCarrier(
                    error=S3RedirectBlockedError(
                        f"S3 before-send origin guard blocked {req_scheme}://{req_host}:{req_port}",
                        code="S3_ORIGIN_MISMATCH",
                    )
                )

        client.meta.events.register_first("before-send.s3.*", _guard_before_send)
        return client
    finally:
        botocore.plugin.reset_plugin_context(plugin_token)


class BotocoreS3Client(ObjectStorePort):
    """Windows ObjectStorePort backed by an isolated, hardened botocore S3 client."""

    def __init__(
        self,
        config: S3Config,
        credentials: S3Credentials,
        *,
        capabilities: S3CapabilityReport | None = None,
        connect_timeout: float = 10.0,
        read_timeout: float = 30.0,
        clock: ClockPort | None = None,
    ) -> None:
        self._config = config
        self._credentials = credentials
        self._capabilities = capabilities
        self._client = create_isolated_botocore_s3_client(
            config,
            credentials,
            connect_timeout=connect_timeout,
            read_timeout=read_timeout,
            clock=clock,
        )
        self._pool_identity = (
            config.normalized_endpoint,
            config.bucket,
            config.addressing_style,
            config.tls_mode,
            config.ca_cert_pem or "",
            config.pinned_cert_fingerprint or "",
            config.config_revision,
        )

    @property
    def config(self) -> S3Config:
        return self._config

    @property
    def pool_identity(self) -> tuple[str, str, str, str, str, str, int]:
        return self._pool_identity

    @property
    def raw_botocore_client(self) -> Any:
        return self._client

    def _map_exception(
        self,
        exc: Exception,
        *,
        is_write: bool,
        return_none_on_404: bool = False,
        return_not_modified_on_304: bool = False,
    ) -> Any:
        if isinstance(exc, _ControlBodyTooLargeCarrier):
            inner = exc.kwargs.get("error")
            if isinstance(inner, S3ResponseTooLargeError):
                raise inner from exc
            raise S3ResponseTooLargeError(
                "S3 control/error body exceeded 4 MiB ceiling", code="S3_RESPONSE_TOO_LARGE"
            ) from exc
        if isinstance(exc, (_XmlSafetyViolationCarrier, _OriginViolationCarrier)):
            inner = exc.kwargs.get("error")
            if isinstance(inner, Exception):
                raise inner from exc
            raise S3StorageError(
                "S3 transport safety check failed", code="S3_SAFETY_ERROR"
            ) from exc

        if isinstance(exc, botocore.exceptions.ClientError):
            resp = cast(Mapping[str, Any], exc.response)
            err_dict = cast(Mapping[str, Any], resp.get("Error") or {})
            meta_dict = cast(Mapping[str, Any], resp.get("ResponseMetadata") or {})
            status_raw = meta_dict.get("HTTPStatusCode")
            status = int(status_raw) if isinstance(status_raw, int) else 0
            err_code = str(err_dict.get("Code") or "").strip()
            safe_msg = _sanitize_error_detail(str(err_dict.get("Message") or ""), self._credentials)

            # Priority 1: 304 NotModified BEFORE 3xx redirects!
            if status == 304 or err_code == "304":
                if return_not_modified_on_304:
                    return S3GetResult(not_modified=True)
                raise S3StorageError("Unexpected 304 NotModified", code="S3_NOT_MODIFIED") from exc

            # Priority 2: Other 3xx redirects are blocked unconditionally.
            if 300 <= status < 400:
                raise S3RedirectBlockedError(
                    f"S3 HTTP {status} redirect blocked by client policy",
                    code="S3_REDIRECT_BLOCKED",
                ) from exc

            # Priority 3: Recognized S3 Error.Code BEFORE HTTP status (critical because botocore
            # converts HTTP 200 XML <Error><Code>PreconditionFailed</Code> on CompleteMultipartUpload
            # into ClientError with HTTPStatusCode=500!).
            if err_code == "PreconditionFailed":
                raise S3PreconditionFailedError(
                    f"S3 PreconditionFailed: {safe_msg}", code="S3_PRECONDITION_FAILED"
                ) from exc
            if err_code in ("ConditionalRequestConflict", "Conflict"):
                raise S3ConditionalConflictError(
                    f"S3 {err_code}: {safe_msg}", code="S3_CONDITIONAL_CONFLICT"
                ) from exc
            if err_code in ("NoSuchKey", "NotFound", "404", "NoSuchUpload"):
                if return_none_on_404:
                    return None
                raise S3NotFoundError(f"S3 {err_code}: {safe_msg}", code="S3_NOT_FOUND") from exc
            if err_code in (
                "AccessDenied",
                "InvalidAccessKeyId",
                "SignatureDoesNotMatch",
                "Forbidden",
                "403",
            ):
                raise S3AccessDeniedError(
                    f"S3 {err_code}: {safe_msg}", code="S3_ACCESS_DENIED"
                ) from exc

            # Priority 4: Fallback to HTTP status code when Error.Code is absent/unrecognized.
            if status == 412:
                raise S3PreconditionFailedError(
                    f"S3 HTTP 412: {safe_msg}", code="S3_PRECONDITION_FAILED"
                ) from exc
            if status == 409:
                raise S3ConditionalConflictError(
                    f"S3 HTTP 409: {safe_msg}", code="S3_CONDITIONAL_CONFLICT"
                ) from exc
            if status == 403:
                raise S3AccessDeniedError(
                    f"S3 HTTP 403: {safe_msg}", code="S3_ACCESS_DENIED"
                ) from exc
            if status == 404:
                if return_none_on_404:
                    return None
                raise S3NotFoundError(f"S3 HTTP 404: {safe_msg}", code="S3_NOT_FOUND") from exc
            if status == 501 or err_code in (
                "NotImplemented",
                "UnsupportedHeader",
                "UnsupportedOperation",
            ):
                raise S3StorageError("S3 operation unsupported", code="S3_UNSUPPORTED") from exc
            if status >= 500 and is_write:
                raise S3AmbiguousWriteError(
                    f"S3 HTTP {status} during write; remote state must be re-verified",
                    code="S3_AMBIGUOUS_WRITE",
                ) from exc
            raise S3StorageError(
                f"S3 error (HTTP {status}, code={err_code or 'unknown'}): {safe_msg}",
                code="S3_STORAGE_ERROR",
            ) from exc

        if isinstance(exc, botocore.exceptions.SSLError):
            raise S3StorageError(
                f"S3 TLS verification failed: {_sanitize_error_detail(str(exc), self._credentials)}",
                code="S3_TLS_ERROR",
            ) from exc
        if isinstance(exc, botocore.parsers.ResponseParserError):
            raise S3StorageError(
                "S3 returned malformed or incomplete XML response",
                code="S3_MALFORMED_XML",
            ) from exc
        if isinstance(
            exc,
            (
                botocore.exceptions.ConnectTimeoutError,
                botocore.exceptions.ReadTimeoutError,
                botocore.exceptions.ConnectionClosedError,
                botocore.exceptions.EndpointConnectionError,
                botocore.exceptions.HTTPClientError,
            ),
        ):
            if is_write:
                raise S3AmbiguousWriteError(
                    "S3 network/timeout failure during write; remote state must be re-verified",
                    code="S3_AMBIGUOUS_WRITE",
                ) from exc
            raise S3StorageError(
                f"S3 transport error: {_sanitize_error_detail(str(exc), self._credentials)}",
                code="S3_TRANSPORT_ERROR",
            ) from exc

        raise S3StorageError(
            f"Unexpected S3 client error: {_sanitize_error_detail(str(exc), self._credentials)}",
            code="S3_STORAGE_ERROR",
        ) from exc

    @override
    def head_object(self, rel_key: str) -> S3HeadResult | None:
        full_key = self._config.full_key(rel_key)
        try:
            resp = cast(
                Mapping[str, Any],
                self._client.head_object(Bucket=self._config.bucket, Key=full_key),
            )
            return S3HeadResult(
                etag=_normalize_etag(cast(str | None, resp.get("ETag"))),
                content_length=int(resp.get("ContentLength", 0)),
            )
        except Exception as exc:
            return cast(
                S3HeadResult | None,
                self._map_exception(exc, is_write=False, return_none_on_404=True),
            )

    @override
    def get_object(
        self,
        rel_key: str,
        *,
        if_none_match: str | None = None,
        if_match: str | None = None,
        byte_range: tuple[int, int] | None = None,
        max_bytes: int | None = None,
    ) -> S3GetResult | None:
        full_key = self._config.full_key(rel_key)
        kwargs: dict[str, Any] = {"Bucket": self._config.bucket, "Key": full_key}
        if if_none_match is not None:
            kwargs["IfNoneMatch"] = if_none_match
        if if_match is not None:
            kwargs["IfMatch"] = if_match
        if byte_range is not None:
            start, end = byte_range
            if start < 0 or end < start:
                raise ValidationError(f"Invalid byte_range: {byte_range!r}", code="INVALID_RANGE")
            kwargs["Range"] = f"bytes={start}-{end}"
        if max_bytes is not None and (isinstance(max_bytes, bool) or max_bytes < 1):
            raise ValidationError(f"Invalid max_bytes: {max_bytes!r}", code="INVALID_MAX_BYTES")

        try:
            resp = cast(Mapping[str, Any], self._client.get_object(**kwargs))
        except Exception as exc:
            return cast(
                S3GetResult | None,
                self._map_exception(
                    exc,
                    is_write=False,
                    return_none_on_404=True,
                    return_not_modified_on_304=(if_none_match is not None),
                ),
            )

        meta = cast(Mapping[str, Any], resp.get("ResponseMetadata") or {})
        status = int(meta.get("HTTPStatusCode") or 200)
        etag = _normalize_etag(cast(str | None, resp.get("ETag")))
        content_range = cast(str | None, resp.get("ContentRange"))
        raw_content_length = resp.get("ContentLength")
        body_stream = resp["Body"]

        try:
            # Validate headers & byte ceiling BEFORE reading body bytes so an ignored Range (200)
            # or oversized control/segment object can never buffer unbounded memory.
            read_limit: int | None = max_bytes
            expected_range_len: int | None = None
            if byte_range is not None:
                start, end = byte_range
                expected_range_len = end - start + 1
                if status != 206:
                    raise S3StorageError(
                        f"Range GET expected HTTP 206, got HTTP {status}",
                        code="S3_RANGE_UNSUPPORTED",
                    )
                if not content_range:
                    raise S3StorageError(
                        "Range GET 206 missing Content-Range header",
                        code="S3_RANGE_INVALID",
                    )
                m = _CONTENT_RANGE_RE.fullmatch(content_range.strip())
                if not m or int(m.group(1)) != start or int(m.group(2)) != end:
                    raise S3StorageError(
                        f"Range GET Content-Range {content_range!r} mismatches requested bytes {start}-{end}",
                        code="S3_RANGE_INVALID",
                    )
                if if_match is not None and _unquote_etag(etag) != _unquote_etag(if_match):
                    raise S3StorageError(
                        "Range GET response ETag mismatched requested If-Match",
                        code="S3_ETAG_MISMATCH",
                    )
                read_limit = (
                    min(expected_range_len, max_bytes)
                    if max_bytes is not None
                    else expected_range_len
                )
                if raw_content_length is not None and int(raw_content_length) > read_limit:
                    raise S3ResponseTooLargeError(
                        f"Range GET Content-Length {raw_content_length} exceeds limit {read_limit}",
                        code="S3_RESPONSE_TOO_LARGE",
                    )
            elif (
                read_limit is not None
                and raw_content_length is not None
                and int(raw_content_length) > read_limit
            ):
                raise S3ResponseTooLargeError(
                    f"S3 GET Content-Length {raw_content_length} exceeds max_bytes={read_limit}",
                    code="S3_RESPONSE_TOO_LARGE",
                )

            chunks: list[bytes] = []
            total_read = 0
            while True:
                to_read = 65536
                if read_limit is not None:
                    remaining = read_limit - total_read
                    to_read = min(65536, remaining + 1)
                piece = cast(bytes, body_stream.read(to_read))
                if not piece:
                    break
                total_read += len(piece)
                if read_limit is not None and total_read > read_limit:
                    raise S3ResponseTooLargeError(
                        f"S3 GET body exceeded ceiling of {read_limit} bytes",
                        code="S3_RESPONSE_TOO_LARGE",
                    )
                chunks.append(piece)
            data = b"".join(chunks)
        finally:
            body_stream.close()

        if expected_range_len is not None and len(data) != expected_range_len:
            raise S3StorageError(
                f"Range GET returned {len(data)} bytes, expected {expected_range_len}",
                code="S3_RANGE_INVALID",
            )

        return S3GetResult(
            body=data,
            etag=etag,
            content_length=len(data),
            not_modified=False,
            content_range=content_range,
        )

    @override
    def get_object_stream(
        self,
        rel_key: str,
        sink: BinaryWriterPort,
        *,
        if_match: str | None = None,
        max_bytes: int | None = None,
    ) -> S3HeadResult | None:
        full_key = self._config.full_key(rel_key)
        kwargs: dict[str, Any] = {"Bucket": self._config.bucket, "Key": full_key}
        if if_match is not None:
            kwargs["IfMatch"] = if_match
        try:
            resp = cast(Mapping[str, Any], self._client.get_object(**kwargs))
        except Exception as exc:
            return cast(
                S3HeadResult | None,
                self._map_exception(exc, is_write=False, return_none_on_404=True),
            )

        etag = _normalize_etag(cast(str | None, resp.get("ETag")))
        body_stream = resp["Body"]
        total = 0
        try:
            while True:
                chunk = cast(bytes, body_stream.read(65536))
                if not chunk:
                    break
                total += len(chunk)
                if max_bytes is not None and total > max_bytes:
                    raise S3ResponseTooLargeError(
                        f"Streamed S3 object exceeded max_bytes={max_bytes}",
                        code="S3_RESPONSE_TOO_LARGE",
                    )
                sink.write(chunk)
        finally:
            body_stream.close()
        return S3HeadResult(etag=etag, content_length=total)

    def _prepare_write(self, rel_key: str, operation: str, expected: str) -> bool:
        """Return whether to send the native condition. HEAD reduces, but cannot close, the race."""
        report = self._capabilities
        if report is None:
            return True
        native = {
            "create": report.put_if_none_match_supported and report.concurrent_create_race_safe,
            "update": report.put_if_match_supported,
            "multipart": report.multipart_if_none_match_supported,
        }
        if native[operation]:
            return True
        current = self.head_object(rel_key)
        if operation == "update":
            if (
                current is None
                or not current.etag
                or _unquote_etag(current.etag) != _unquote_etag(expected)
            ):
                raise S3PreconditionFailedError("Remote version changed before update")
        elif current is not None:
            raise S3PreconditionFailedError("Remote object already exists")
        # Keep server-side conditions unless this operation explicitly rejected the header.
        return f"{operation}_condition:S3_UNSUPPORTED" not in report.failed_checks

    @override
    def put_object(
        self,
        rel_key: str,
        body: bytes,
        *,
        if_none_match: str | None = None,
        if_match: str | None = None,
        content_type: str = "application/octet-stream",
    ) -> S3PutResult:
        full_key = self._config.full_key(rel_key)
        # Always pass fixed-length seekable BytesIO so botocore computes exact X-Amz-Content-SHA256.
        kwargs: dict[str, Any] = {
            "Bucket": self._config.bucket,
            "Key": full_key,
            "Body": io.BytesIO(body),
            "ContentLength": len(body),
            "ContentType": content_type,
        }
        if if_none_match is not None and self._prepare_write(rel_key, "create", if_none_match):
            kwargs["IfNoneMatch"] = if_none_match
        if if_match is not None and self._prepare_write(rel_key, "update", if_match):
            kwargs["IfMatch"] = if_match
        try:
            resp = cast(Mapping[str, Any], self._client.put_object(**kwargs))
            return S3PutResult(etag=_normalize_etag(cast(str | None, resp.get("ETag"))))
        except Exception as exc:
            self._map_exception(exc, is_write=True)
            raise  # unreachable

    @override
    def list_objects(
        self,
        prefix: str = "",
        *,
        continuation_token: str | None = None,
        max_keys: int = 1000,
    ) -> S3ListPage:
        if prefix:
            clean_prefix = prefix.strip("/")
            full_prefix = (
                f"{self._config.prefix}/{clean_prefix}" if self._config.prefix else clean_prefix
            )
            if prefix.endswith("/") and not full_prefix.endswith("/"):
                full_prefix += "/"
        else:
            full_prefix = f"{self._config.prefix}/" if self._config.prefix else ""

        kwargs: dict[str, Any] = {
            "Bucket": self._config.bucket,
            "Prefix": full_prefix,
            "MaxKeys": max_keys,
        }
        if continuation_token is not None:
            kwargs["ContinuationToken"] = continuation_token
        try:
            resp = cast(Mapping[str, Any], self._client.list_objects_v2(**kwargs))
        except Exception as exc:
            self._map_exception(exc, is_write=False)
            raise  # unreachable

        is_truncated = bool(resp.get("IsTruncated", False))
        next_token = cast(str | None, resp.get("NextContinuationToken"))
        if is_truncated and (not next_token or next_token == continuation_token):
            raise S3StorageError(
                "S3 ListObjectsV2 returned IsTruncated=true without advancing NextContinuationToken",
                code="S3_PAGINATION_STALLED",
            )
        items: list[S3ObjectSummary] = []
        for raw_obj in cast(Sequence[Mapping[str, Any]], resp.get("Contents") or ()):
            key_str = str(raw_obj["Key"])
            rel = _strip_prefix(key_str, self._config.prefix)
            items.append(
                S3ObjectSummary(
                    rel_key=rel,
                    size=int(raw_obj.get("Size", 0)),
                    etag=_normalize_etag(cast(str | None, raw_obj.get("ETag"))),
                )
            )
        return S3ListPage(
            objects=tuple(items),
            is_truncated=is_truncated,
            next_continuation_token=next_token if is_truncated else None,
        )

    def delete_if_unchanged(self, rel_key: str, etag: str) -> None:
        """Explicit removal only. Never fall back to an unconditional delete."""
        try:
            self._client.delete_object(
                Bucket=self._config.bucket, Key=self._config.full_key(rel_key), IfMatch=etag
            )
        except Exception as exc:
            self._map_exception(exc, is_write=True)

    @override
    def delete_object(self, rel_key: str) -> None:
        full_key = self._config.full_key(rel_key)
        try:
            self._client.delete_object(Bucket=self._config.bucket, Key=full_key)
        except Exception as exc:
            self._map_exception(exc, is_write=True, return_none_on_404=True)

    @override
    def create_multipart_upload(
        self,
        rel_key: str,
        *,
        content_type: str = "application/octet-stream",
    ) -> str:
        full_key = self._config.full_key(rel_key)
        try:
            resp = cast(
                Mapping[str, Any],
                self._client.create_multipart_upload(
                    Bucket=self._config.bucket,
                    Key=full_key,
                    ContentType=content_type,
                ),
            )
            upload_id = cast(str | None, resp.get("UploadId"))
            if not upload_id:
                raise S3StorageError(
                    "CreateMultipartUpload returned empty UploadId", code="S3_STORAGE_ERROR"
                )
            return upload_id
        except S3StorageError:
            raise
        except Exception as exc:
            self._map_exception(exc, is_write=True)
            raise  # unreachable

    @override
    def upload_part(
        self,
        rel_key: str,
        *,
        upload_id: str,
        part_number: int,
        body: bytes,
    ) -> S3UploadedPart:
        full_key = self._config.full_key(rel_key)
        try:
            resp = cast(
                Mapping[str, Any],
                self._client.upload_part(
                    Bucket=self._config.bucket,
                    Key=full_key,
                    UploadId=upload_id,
                    PartNumber=part_number,
                    Body=io.BytesIO(body),
                    ContentLength=len(body),
                ),
            )
            return S3UploadedPart(
                part_number=part_number,
                etag=_normalize_etag(cast(str | None, resp.get("ETag"))),
                size=len(body),
            )
        except Exception as exc:
            self._map_exception(exc, is_write=True)
            raise  # unreachable

    @override
    def list_parts(
        self,
        rel_key: str,
        *,
        upload_id: str,
    ) -> tuple[S3UploadedPart, ...]:
        full_key = self._config.full_key(rel_key)
        collected: list[S3UploadedPart] = []
        marker: int | None = None
        for _ in range(_MAX_LIST_PARTS_PAGES):
            kwargs: dict[str, Any] = {
                "Bucket": self._config.bucket,
                "Key": full_key,
                "UploadId": upload_id,
            }
            if marker is not None:
                kwargs["PartNumberMarker"] = marker
            try:
                resp = cast(Mapping[str, Any], self._client.list_parts(**kwargs))
            except Exception as exc:
                self._map_exception(exc, is_write=False)
                raise  # unreachable

            for raw_part in cast(Sequence[Mapping[str, Any]], resp.get("Parts") or ()):
                collected.append(
                    S3UploadedPart(
                        part_number=int(raw_part["PartNumber"]),
                        etag=_normalize_etag(cast(str | None, raw_part.get("ETag"))),
                        size=int(raw_part["Size"]) if "Size" in raw_part else None,
                    )
                )
            is_truncated = bool(resp.get("IsTruncated", False))
            if not is_truncated:
                return tuple(collected)
            next_marker_raw = resp.get("NextPartNumberMarker")
            next_marker = int(next_marker_raw) if next_marker_raw is not None else -1
            if next_marker <= (marker or 0):
                raise S3StorageError(
                    "S3 ListParts returned IsTruncated=true without advancing NextPartNumberMarker",
                    code="S3_PAGINATION_STALLED",
                )
            marker = next_marker
        raise S3StorageError(
            "S3 ListParts exceeded maximum pagination limit", code="S3_PAGINATION_STALLED"
        )

    @override
    def complete_multipart_upload(
        self,
        rel_key: str,
        *,
        upload_id: str,
        parts: Sequence[S3UploadedPart],
        if_none_match: str | None = None,
    ) -> S3PutResult:
        full_key = self._config.full_key(rel_key)
        ordered = sorted(parts, key=lambda p: p.part_number)
        kwargs: dict[str, Any] = {
            "Bucket": self._config.bucket,
            "Key": full_key,
            "UploadId": upload_id,
            "MultipartUpload": {
                "Parts": [{"PartNumber": p.part_number, "ETag": p.etag} for p in ordered]
            },
        }
        if if_none_match is not None and self._prepare_write(rel_key, "multipart", if_none_match):
            kwargs["IfNoneMatch"] = if_none_match
        try:
            resp = cast(Mapping[str, Any], self._client.complete_multipart_upload(**kwargs))
            return S3PutResult(etag=_normalize_etag(cast(str | None, resp.get("ETag"))))
        except Exception as exc:
            self._map_exception(exc, is_write=True)
            raise  # unreachable

    @override
    def abort_multipart_upload(self, rel_key: str, *, upload_id: str) -> None:
        full_key = self._config.full_key(rel_key)
        try:
            self._client.abort_multipart_upload(
                Bucket=self._config.bucket,
                Key=full_key,
                UploadId=upload_id,
            )
        except Exception as exc:
            self._map_exception(exc, is_write=True, return_none_on_404=True)

    @override
    def probe_capabilities(
        self,
        *,
        probe_id_factory: Callable[[], str] | None = None,
    ) -> S3CapabilityReport:
        """Test native support without letting a prior client-side fallback mask failures."""
        if self._capabilities is not None:
            raw = copy.copy(self)
            raw._capabilities = None
            return raw.probe_capabilities(probe_id_factory=probe_id_factory)
        probe_id = probe_id_factory() if probe_id_factory is not None else uuid.uuid4().hex
        base = f"_probes/{probe_id}"
        key_put = f"{base}/cond.bin"
        key_race = f"{base}/race.bin"
        key_mp = f"{base}/mp.bin"
        key_basic = f"{base}/basic.bin"

        put_inm_ok = race_ok = put_im_ok = range_im_ok = mp_inm_ok = False
        failed: list[str] = []
        created_keys: list[str] = []
        mp_uploads_to_abort: list[tuple[str, str]] = []
        blocked = False

        def failure(stage: str, exc: Exception) -> None:
            nonlocal blocked
            code = exc.code if isinstance(exc, DomainError) else "S3_OPERATION_FAILED"
            failed.append(f"{stage}:{code}")
            # Missing optional operations do not imply failure of ordinary reads or writes.
            if code != "S3_UNSUPPORTED" and not (
                stage == "range" and code == "S3_RANGE_UNSUPPORTED"
            ):
                blocked = True

        try:
            # Independently prove a complete write/read cycle, including the version used by HEAD.
            payload = b"0123456789abcdef-lifeprism-probe"
            created_keys.append(key_basic)
            stage = "write"
            try:
                written = self.put_object(key_basic, payload)
                stage = "read"
                head = self.head_object(key_basic)
                got = self.get_object(key_basic, max_bytes=len(payload))
                if (
                    not written.etag
                    or not head
                    or not got
                    or not got.etag
                    or _unquote_etag(head.etag) != _unquote_etag(written.etag)
                    or _unquote_etag(got.etag) != _unquote_etag(head.etag)
                    or got.body != payload
                ):
                    raise S3StorageError("Basic readback failed", code="S3_READBACK_MISMATCH")
            except Exception as exc:
                failure(stage, exc)
                return S3CapabilityReport(
                    writable=False,
                    read_only_restore_only=True,
                    put_if_none_match_supported=False,
                    concurrent_create_race_safe=False,
                    put_if_match_supported=False,
                    range_if_match_supported=False,
                    multipart_if_none_match_supported=False,
                    failed_checks=tuple(failed),
                    detail=failed[0],
                )

            try:
                rg = self.get_object(key_basic, if_match=head.etag, byte_range=(0, 15))
                if rg is None or rg.body != payload[:16]:
                    raise S3StorageError("Range readback failed", code="S3_READBACK_MISMATCH")
                range_im_ok = True
            except Exception as exc:
                failure("range", exc)

            created_keys.append(key_put)
            try:
                r1 = self.put_object(key_put, b"lifeprism-probe-v1", if_none_match="*")
                if not r1.etag:
                    raise S3StorageError("Missing version", code="S3_READBACK_MISMATCH")
                try:
                    self.put_object(key_put, b"lifeprism-probe-dup", if_none_match="*")
                    failed.append("put_if_none_match_duplicate_not_rejected")
                except (S3PreconditionFailedError, S3ConditionalConflictError):
                    put_inm_ok = True
            except Exception as exc:
                failure("create_condition", exc)

            # Concurrent conditional create race (2 parallel If-None-Match: * -> strictly 1 wins).
            try:
                created_keys.append(key_race)
                barrier = threading.Barrier(2, timeout=5.0)

                def _race_put(payload: bytes) -> str:
                    barrier.wait()
                    try:
                        res = self.put_object(key_race, payload, if_none_match="*")
                        return "ok" if res.etag else "no_etag"
                    except (S3PreconditionFailedError, S3ConditionalConflictError):
                        return "conflict"

                with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
                    f1 = pool.submit(_race_put, b"race-worker-1")
                    f2 = pool.submit(_race_put, b"race-worker-2")
                    outcomes = sorted([f1.result(), f2.result()])
                if outcomes == ["conflict", "ok"]:
                    race_ok = True
                elif outcomes == ["ok", "ok"]:
                    failed.append("concurrent_create_both_succeeded")
                else:
                    blocked = True
                    failed.append("concurrent_create_failed")
            except Exception as exc:
                failure("race", exc)

            # Use the independent baseline object even if the duplicate PUT overwrote cond.bin.
            wrong_etag = '"00000000000000000000000000000000"'
            if _unquote_etag(head.etag) == _unquote_etag(wrong_etag):
                wrong_etag = '"11111111111111111111111111111111"'
            try:
                try:
                    self.put_object(key_basic, b"wrong-etag-update", if_match=wrong_etag)
                    failed.append("put_if_match_wrong_etag_not_rejected")
                except (S3PreconditionFailedError, S3ConditionalConflictError):
                    updated = self.put_object(key_basic, b"valid-update", if_match=head.etag)
                    if not updated.etag:
                        raise S3StorageError(
                            "Missing version", code="S3_READBACK_MISMATCH"
                        ) from None
                    put_im_ok = True
            except Exception as exc:
                failure("update_condition", exc)

            # CompleteMultipartUpload If-None-Match: * create + duplicate reject (412 or HTTP 200 XML <Error>).
            mp_stage = "multipart_upload"
            try:
                u1 = self.create_multipart_upload(key_mp)
                mp_uploads_to_abort.append((key_mp, u1))
                p1 = self.upload_part(key_mp, upload_id=u1, part_number=1, body=b"mp-probe-part-1")
                mp_stage = "multipart_condition"
                res_mp = self.complete_multipart_upload(
                    key_mp, upload_id=u1, parts=[p1], if_none_match="*"
                )
                mp_uploads_to_abort.remove((key_mp, u1))
                created_keys.append(key_mp)
                if res_mp.etag:
                    mp_stage = "multipart_upload"
                    u2 = self.create_multipart_upload(key_mp)
                    mp_uploads_to_abort.append((key_mp, u2))
                    p2 = self.upload_part(
                        key_mp, upload_id=u2, part_number=1, body=b"mp-probe-part-dup"
                    )
                    mp_stage = "multipart_condition"
                    try:
                        self.complete_multipart_upload(
                            key_mp, upload_id=u2, parts=[p2], if_none_match="*"
                        )
                        mp_uploads_to_abort.remove((key_mp, u2))
                        failed.append("multipart_if_none_match_duplicate_not_rejected")
                    except (S3PreconditionFailedError, S3ConditionalConflictError):
                        mp_inm_ok = True
                else:
                    raise S3StorageError("Missing multipart version", code="S3_READBACK_MISMATCH")
            except Exception as exc:
                failure(mp_stage, exc)
        finally:
            for k, uid in mp_uploads_to_abort:
                with contextlib.suppress(Exception):
                    self.abort_multipart_upload(k, upload_id=uid)
            for k in created_keys:
                with contextlib.suppress(Exception):
                    self.delete_object(k)

        return S3CapabilityReport(
            writable=not blocked,
            read_only_restore_only=blocked,
            put_if_none_match_supported=put_inm_ok,
            concurrent_create_race_safe=race_ok,
            put_if_match_supported=put_im_ok,
            range_if_match_supported=range_im_ok,
            multipart_if_none_match_supported=mp_inm_ok,
            failed_checks=tuple(failed),
            detail="all capability checks passed" if not failed else "; ".join(failed),
        )

    @override
    def close(self) -> None:
        self._client.close()
