from __future__ import annotations

import base64
import binascii
import json
import re
from collections.abc import Mapping, Sequence
from dataclasses import dataclass
from enum import StrEnum
from typing import Literal, cast, override

from lifeprism.contexts.sync.domain.models import DEFAULT_MAX_BLOB_BYTES, SYNC_PROTOCOL_VERSION
from lifeprism.shared import (
    VALID_SYNC_ROLES,
    ConflictError,
    DataIntegrityError,
    DomainError,
    InstanceId,
    NotFoundError,
    Sha256Hex,
    SyncRole,
    UtcTimestamp,
    ValidationError,
    canonical_json_value,
    parse_utc_us,
    require_identifier,
    require_sqlite_non_neg_int,
    sha256_bytes,
    validate_sha256,
)

# ---------------------------------------------------------------------------
# Frozen Protocol & Cryptographic Envelope Constants (mirrors contracts/s3-crypto.v2.json)
# ---------------------------------------------------------------------------

S3_VAULT_FORMAT = "lifeprism-s3-vault-v2"
S3_ROSTER_FORMAT = "lifeprism-s3-roster-v2"
S3_ROSTER_FORMAT_V2 = "lifeprism-s3-roster-v2"
S3_ROSTER_FORMAT_V3 = "lifeprism-s3-roster-v3"
S3_SNAPSHOT_META_FORMAT = "lifeprism-s3-snapshot-meta-v2"
S3_SNAPSHOT_PART_FORMAT = "lifeprism-s3-snapshot-part-v2"
S3_SYNC_PROTOCOL_VERSION = SYNC_PROTOCOL_VERSION  # 3
S3_SYNC_SCHEMA_VERSION = 2

S3_SNAPSHOT_META_MAX_ENVELOPE_BYTES = 4 * 1024 * 1024
S3_SNAPSHOT_PART_SOFT_BUDGET_BYTES = 8 * 1024 * 1024
S3_SNAPSHOT_PART_MAX_PLAIN_BYTES = 16 * 1024 * 1024 + 64 * 1024
S3_SNAPSHOT_PART_MAX_ENVELOPE_BYTES = 20 * 1024 * 1024
S3_SNAPSHOT_MAX_PARTS = 512
S3_SNAPSHOT_MAX_TOTAL_PLAIN_BYTES = 512 * 1024 * 1024

RECOVERY_KEY_ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
RECOVERY_KEY_PREFIX = "LP2-"
RECOVERY_KEY_BYTES = 16
RECOVERY_KEY_NET_CHARS = 28
RECOVERY_KEY_CHECK_DOMAIN = b"LP2-RK-CHK|"
MAX_PASSPHRASE_UTF8_BYTES = 1024

ARGON2ID_ALG = "argon2id"
ARGON2ID_VERSION = 19  # 0x13
ARGON2ID_DEFAULT_M_KIB = 65536
ARGON2ID_DEFAULT_T = 3
ARGON2ID_DEFAULT_P = 1
ARGON2ID_MIN_M_KIB = 16384
ARGON2ID_MAX_M_KIB = 262144
ARGON2ID_MIN_T = 1
ARGON2ID_MAX_T = 10
ARGON2ID_MIN_P = 1
ARGON2ID_MAX_P = 4
ARGON2ID_DK_LEN = 32
ARGON2ID_SALT_LEN = 32

WRAP_NONCE_LEN = 12
WRAP_CIPHERTEXT_LEN = 32
WRAP_TAG_LEN = 16
WRAP_AAD_RDK_PREFIX = b"LP2-WRAP|rdk|"
WRAP_AAD_ADMIN_PREFIX = b"LP2-WRAP|admin|"

HKDF_INFO_OBJ_AEAD = b"lp-v2:obj-aead"
HKDF_INFO_BLOB_AEAD = b"lp-v2:blob-aead"
HKDF_INFO_BLOB_PATH_MAC = b"lp-v2:blob-path-mac"

LPE2_MAGIC = b"LPE2"
LPE2_HEADER_LEN = 50
LPE2_TAG_LEN = 16
LPE2_SIG_LEN = 64
LPE2_MIN_ENVELOPE_LEN = LPE2_HEADER_LEN + LPE2_TAG_LEN + LPE2_SIG_LEN  # 130
LPE2_MAX_ENVELOPE_LEN = 20 * 1024 * 1024
LPE2_MAX_PLAINTEXT_LEN = 16 * 1024 * 1024 + 64 * 1024
LPE2_FLAG_NONE = 0x00
LPE2_FLAG_ZLIB = 0x01
LPE2_SIGNER_ADMIN = 0x01
LPE2_SIGNER_DEVICE = 0x02
LPE2_ADMIN_SLOT_BYTES = b"\x00" * 16
LPE2_AAD_PREFIX = b"LPE2-AAD|"
LPE2_SIG_PREFIX = b"LPE2-SIG|"

LPB2_MAGIC = b"LPB2"
LPB2_HEADER_LEN = 48
LPB2_PLAIN_CHUNK_SIZE = 4 * 1024 * 1024
LPB2_TAG_LEN = 16
LPB2_MAX_BLOB_BYTES = DEFAULT_MAX_BLOB_BYTES  # 512 MiB
LPB2_MAX_CHUNKS = (1 << 31) - 1
LPB2_RESERVED_BYTES = b"\x00" * 8
LPB2_AAD_PREFIX = b"LPB2-AAD|"

CERT_VERSION = 1
CERT_SIG_PREFIX = b"LP2-CERT|"
HANDOVER_SIG_PREFIX = b"LP2-HANDOVER|"
RETIRE_TICKET_VERSION = 1
RETIRE_TICKET_SIG_PREFIX = b"LP2-RETIRE-TICKET|"

VAULT_HEADER_REL_KEY = "vault.json"
DEVICE_ROSTER_REL_KEY = "device_roster.lpe"
MAX_S3_CONTROL_BODY_BYTES = 4 * 1024 * 1024
MAX_REL_KEY_UTF8_BYTES = 65535

S3AddressingStyle = Literal["path", "virtual"]
S3TlsMode = Literal["system", "custom_ca", "pinned_sha256"]
RosterDeviceStatus = Literal["active", "retired", "revoked"]
S3RecoveryProofKind = Literal["genesis_chain", "snapshot_baseline"]
FrozenHeadProofKind = Literal["manifest_ticket", "genesis_chain", "snapshot_baseline", "legacy_v2"]
SnapshotCoveredHeadKind = Literal["none", "manifest", "final_checkpoint"]

VALID_ADDRESSING_STYLES: frozenset[str] = frozenset({"path", "virtual"})
VALID_TLS_MODES: frozenset[str] = frozenset({"system", "custom_ca", "pinned_sha256"})
VALID_ROSTER_STATUSES: frozenset[str] = frozenset({"active", "retired", "revoked"})
VALID_RECOVERY_PROOF_KINDS: frozenset[str] = frozenset({"genesis_chain", "snapshot_baseline"})
VALID_FROZEN_HEAD_PROOF_KINDS: frozenset[str] = frozenset(
    {"manifest_ticket", "genesis_chain", "snapshot_baseline", "legacy_v2"}
)
VALID_SNAPSHOT_COVERED_HEAD_KINDS: frozenset[str] = frozenset(
    {"none", "manifest", "final_checkpoint"}
)
VALID_ROSTER_FORMATS: frozenset[str] = frozenset({S3_ROSTER_FORMAT_V2, S3_ROSTER_FORMAT_V3})

_HEX32_RE = re.compile(r"^[0-9a-f]{32}$")
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
_BUCKET_RE = re.compile(r"^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$")
_REGION_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,62}$")
_PREFIX_FORBIDDEN_RE = re.compile(r"[\x00-\x1f\x7f]")
_ENDPOINT_RE = re.compile(r"^(https?)://(\[[0-9a-fA-F:]+\]|[A-Za-z0-9.-]+)(?::([0-9]{1,5}))?(/?)$")
_LOOPBACK_HOSTS: frozenset[str] = frozenset({"127.0.0.1", "localhost", "::1", "[::1]"})


# ---------------------------------------------------------------------------
# Typed S3 & Crypto Domain Errors
# ---------------------------------------------------------------------------


class S3CryptoError(DataIntegrityError):
    """Raised when KDF, AEAD, signature, envelope, or compression verification fails."""

    def __init__(self, message: str, *, code: str = "S3_CRYPTO_ERROR") -> None:
        super().__init__(message, code=code)


class S3TrustError(DataIntegrityError):
    """Raised when device certificate, roster chain, handover, or history verification fails."""

    def __init__(self, message: str, *, code: str = "S3_TRUST_ERROR") -> None:
        super().__init__(message, code=code)


class S3PreconditionFailedError(ConflictError):
    """Deterministic S3 412 / PreconditionFailed conflict."""

    def __init__(self, message: str, *, code: str = "S3_PRECONDITION_FAILED") -> None:
        super().__init__(message, code=code)


class S3ConditionalConflictError(ConflictError):
    """Deterministic S3 409 / ConditionalRequestConflict."""

    def __init__(self, message: str, *, code: str = "S3_CONDITIONAL_CONFLICT") -> None:
        super().__init__(message, code=code)


class S3AccessDeniedError(ValidationError):
    """S3 403 / credential or authorization rejection."""

    def __init__(self, message: str, *, code: str = "S3_ACCESS_DENIED") -> None:
        super().__init__(message, code=code)


class S3RedirectBlockedError(ValidationError):
    """S3 3xx redirect rejected by client security policy."""

    def __init__(self, message: str, *, code: str = "S3_REDIRECT_BLOCKED") -> None:
        super().__init__(message, code=code)


class S3NotFoundError(NotFoundError):
    """S3 404 / NoSuchKey / NoSuchUpload."""

    def __init__(self, message: str, *, code: str = "S3_NOT_FOUND") -> None:
        super().__init__(message, code=code)


class S3AmbiguousWriteError(DomainError):
    """Uncertain write outcome (5xx, timeout, dropped connection); caller MUST re-verify remote."""

    def __init__(self, message: str, *, code: str = "S3_AMBIGUOUS_WRITE") -> None:
        super().__init__(message, code=code)


class S3ResponseTooLargeError(DataIntegrityError):
    """Control-plane or error response exceeded MAX_S3_CONTROL_BODY_BYTES during stream read."""

    def __init__(self, message: str, *, code: str = "S3_RESPONSE_TOO_LARGE") -> None:
        super().__init__(message, code=code)


class S3StorageError(DomainError):
    """Generic sanitized S3 transport/protocol failure."""

    def __init__(self, message: str, *, code: str = "S3_STORAGE_ERROR") -> None:
        super().__init__(message, code=code)


class S3KeyStoreUnavailableError(DomainError):
    """OS credential store (DPAPI / Keychain) temporarily unavailable or failed to unprotect.

    Distinct from `None` (key genuinely absent); callers MUST NOT regenerate keys or slots.
    """

    def __init__(self, message: str, *, code: str = "S3_KEYSTORE_UNAVAILABLE") -> None:
        super().__init__(message, code=code)


class SnapshotBaselineRebaseRequired(DomainError):
    """Raised when an inactive slot's broken prefix lies behind an authorized snapshot baseline."""

    def __init__(
        self,
        message: str,
        *,
        slot_id: str,
        snapshot_ref: SnapshotAuthorizedRef,
        unprovable_local_anchor: bool = False,
        code: str = "SNAPSHOT_BASELINE_REBASE_REQUIRED",
    ) -> None:
        super().__init__(message, code=code)
        self.slot_id = slot_id
        self.snapshot_ref = snapshot_ref
        self.unprovable_local_anchor = unprovable_local_anchor


# ---------------------------------------------------------------------------
# Strict Validation & Canonical Control JSON Helpers (Pure Domain)
# ---------------------------------------------------------------------------


def require_strict_int(value: object, field_name: str) -> int:
    """Validate an exact integer (explicitly rejecting Python bool, float, and str)."""
    if isinstance(value, bool) or not isinstance(value, int):
        raise ValidationError(
            f"{field_name} must be an integer, got {type(value).__name__}",
            code="INVALID_CONTROL_JSON",
        )
    return value


def require_hex32(value: str, field_name: str, *, allow_all_zero: bool = False) -> str:
    if not _HEX32_RE.fullmatch(value):
        raise ValidationError(
            f"{field_name} must be 32 lowercase hex characters",
            code="INVALID_HEX_ID",
        )
    if not allow_all_zero and value == "0" * 32:
        raise ValidationError(
            f"{field_name} must not be all-zero",
            code="INVALID_HEX_ID",
        )
    return value


def require_hex64(value: str, field_name: str) -> Sha256Hex:
    if not _HEX64_RE.fullmatch(value):
        raise ValidationError(
            f"{field_name} must be 64 lowercase hex characters",
            code="INVALID_DIGEST",
        )
    return validate_sha256(value)


def decode_strict_base64(value: str, field_name: str, *, expected_len: int | None = None) -> bytes:
    """Decode canonical RFC 4648 base64 (with '=' padding, zero whitespace, canonical tail bits)."""
    if not value or any(ch.isspace() for ch in value):
        raise ValidationError(
            f"{field_name} must be non-empty canonical base64 without whitespace",
            code="INVALID_BASE64",
        )
    try:
        raw = base64.b64decode(value.encode("ascii"), validate=True)
    except (UnicodeEncodeError, binascii.Error, ValueError) as exc:
        raise ValidationError(
            f"{field_name} is not valid RFC 4648 base64",
            code="INVALID_BASE64",
        ) from exc
    if base64.b64encode(raw).decode("ascii") != value:
        raise ValidationError(
            f"{field_name} is not canonical RFC 4648 base64 (non-zero padding bits or bad padding)",
            code="INVALID_BASE64",
        )
    if expected_len is not None and len(raw) != expected_len:
        raise ValidationError(
            f"{field_name} must decode to exactly {expected_len} bytes, got {len(raw)}",
            code="INVALID_BASE64_LENGTH",
        )
    return raw


def encode_strict_base64(raw: bytes) -> str:
    return base64.b64encode(raw).decode("ascii")


def parse_strict_control_json(raw: bytes | str) -> dict[str, object]:
    """Parse a UTF-8 JSON control object while rejecting duplicate keys, NaN/Inf, and non-ASCII keys."""
    if isinstance(raw, bytes):
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError as exc:
            raise ValidationError(
                "Control JSON is not valid UTF-8",
                code="INVALID_CONTROL_JSON",
            ) from exc
    else:
        text = raw

    def _reject_duplicates(pairs: list[tuple[str, object]]) -> dict[str, object]:
        out: dict[str, object] = {}
        for k, v in pairs:
            if not k.isascii():
                raise ValidationError(
                    f"Control JSON key must be ASCII: {k!r}",
                    code="INVALID_CONTROL_JSON",
                )
            if k in out:
                raise ValidationError(
                    f"Duplicate key in control JSON: {k!r}",
                    code="INVALID_CONTROL_JSON",
                )
            out[k] = v
        return out

    def _reject_constant(token: str) -> object:
        raise ValidationError(
            f"Non-standard JSON constant forbidden: {token!r}",
            code="INVALID_CONTROL_JSON",
        )

    try:
        parsed: object = json.loads(
            text,
            object_pairs_hook=_reject_duplicates,
            parse_constant=_reject_constant,
        )
    except ValidationError:
        raise
    except (json.JSONDecodeError, RecursionError, ValueError) as exc:
        raise ValidationError(
            f"Malformed control JSON: {exc}",
            code="INVALID_CONTROL_JSON",
        ) from exc

    if not isinstance(parsed, dict):
        raise ValidationError(
            "Control JSON root must be an object",
            code="INVALID_CONTROL_JSON",
        )
    return cast(dict[str, object], parsed)


def validate_rel_key(rel_key: str) -> bytes:
    """Validate a vault-relative S3 key and return its UTF-8 bytes."""
    if not rel_key:
        raise ValidationError("rel_key must be non-empty", code="INVALID_REL_KEY")
    if rel_key.startswith("/") or rel_key.endswith("/") or "//" in rel_key:
        raise ValidationError(
            f"rel_key must not start/end with '/' or contain '//': {rel_key!r}",
            code="INVALID_REL_KEY",
        )
    if ".." in rel_key.split("/"):
        raise ValidationError(
            f"rel_key must not contain '..' path segments: {rel_key!r}",
            code="INVALID_REL_KEY",
        )
    raw = rel_key.encode("utf-8")
    if len(raw) > MAX_REL_KEY_UTF8_BYTES:
        raise ValidationError(
            f"rel_key UTF-8 length {len(raw)} exceeds {MAX_REL_KEY_UTF8_BYTES}",
            code="INVALID_REL_KEY",
        )
    return raw


def roster_archive_rel_key(generation: int) -> str:
    gen = require_strict_int(generation, "generation")
    if gen < 1:
        raise ValidationError("generation must be >= 1", code="INVALID_ROSTER")
    return f"rosters/gen-{gen:020d}.lpe"


def snapshot_latest_rel_key(primary_term: int) -> str:
    term = require_strict_int(primary_term, "primary_term")
    if term < 1:
        raise ValidationError("primary_term must be >= 1", code="INVALID_SNAPSHOT_TERM")
    return f"snapshots/terms/{term}/latest.lpe"


def snapshot_meta_rel_key(primary_term: int, snapshot_id: str) -> str:
    term = require_strict_int(primary_term, "primary_term")
    if term < 1:
        raise ValidationError("primary_term must be >= 1", code="INVALID_SNAPSHOT_TERM")
    require_identifier(snapshot_id, "snapshot_id")
    return f"snapshots/terms/{term}/{snapshot_id}/meta.lpe"


def snapshot_part_rel_key(primary_term: int, snapshot_id: str, index: int) -> str:
    term = require_strict_int(primary_term, "primary_term")
    if term < 1:
        raise ValidationError("primary_term must be >= 1", code="INVALID_SNAPSHOT_TERM")
    require_identifier(snapshot_id, "snapshot_id")
    idx = require_strict_int(index, "part_index")
    if idx < 0 or idx >= S3_SNAPSHOT_MAX_PARTS:
        raise ValidationError(f"part_index {idx} out of range", code="INVALID_SNAPSHOT_META")
    return f"snapshots/terms/{term}/{snapshot_id}/parts/{idx:06d}.lpe"


def compute_registered_tables_hash_input(registered_tables: Sequence[str]) -> bytes:
    """Return canonical UTF-8 JCS bytes of sorted unique registered table names."""
    cleaned = sorted(
        {require_identifier(t, "registered_table") for t in registered_tables},
        key=lambda item: item.encode("utf-8"),
    )
    if not cleaned:
        raise ValidationError("registered_tables must be non-empty", code="INVALID_TABLES")
    return canonical_json_value(cleaned).encode("utf-8")


# ---------------------------------------------------------------------------
# S3 Endpoint Configuration & Redacted Credentials
# ---------------------------------------------------------------------------


@dataclass(frozen=True, slots=True)
class S3Config:
    """Validated S3-compatible bucket endpoint configuration."""

    endpoint: str
    region: str
    bucket: str
    prefix: str = ""
    addressing_style: S3AddressingStyle = "path"
    tls_mode: S3TlsMode = "system"
    ca_cert_pem: str | None = None
    pinned_cert_fingerprint: str | None = None
    config_revision: int = 1
    allow_insecure_loopback_http: bool = False

    def __post_init__(self) -> None:
        m = _ENDPOINT_RE.fullmatch(self.endpoint.strip())
        if not m:
            raise ValidationError(
                "S3 endpoint must be a valid origin URL without path/query/userinfo",
                code="INVALID_S3_CONFIG",
            )
        scheme = m.group(1).lower()
        host = m.group(2).lower()
        port_raw = m.group(3)
        if port_raw is not None:
            port = int(port_raw)
            if not (1 <= port <= 65535):
                raise ValidationError("S3 endpoint port out of range", code="INVALID_S3_CONFIG")
        if scheme != "https" and not (
            self.allow_insecure_loopback_http and host in _LOOPBACK_HOSTS
        ):
            raise ValidationError(
                "S3 endpoint MUST use https:// (plaintext http:// is forbidden in production)",
                code="S3_TLS_REQUIRED",
            )
        if not _REGION_RE.fullmatch(self.region):
            raise ValidationError(
                f"Invalid S3 region: {self.region!r}",
                code="INVALID_S3_CONFIG",
            )
        if not _BUCKET_RE.fullmatch(self.bucket):
            raise ValidationError(
                f"Invalid S3 bucket name: {self.bucket!r}",
                code="INVALID_S3_CONFIG",
            )
        if _PREFIX_FORBIDDEN_RE.search(self.prefix):
            raise ValidationError("S3 prefix contains control characters", code="INVALID_S3_CONFIG")
        if self.prefix.startswith("/") or self.prefix.endswith("/") or "//" in self.prefix:
            raise ValidationError(
                "S3 prefix must not start/end with '/' or contain '//'",
                code="INVALID_S3_CONFIG",
            )
        if self.addressing_style not in VALID_ADDRESSING_STYLES:
            raise ValidationError(
                f"Unsupported addressing_style: {self.addressing_style!r}",
                code="INVALID_S3_CONFIG",
            )
        if self.tls_mode not in VALID_TLS_MODES:
            raise ValidationError(
                f"Unsupported tls_mode: {self.tls_mode!r}",
                code="INVALID_S3_CONFIG",
            )
        if self.tls_mode == "custom_ca" and (
            not self.ca_cert_pem or "BEGIN CERTIFICATE" not in self.ca_cert_pem
        ):
            raise ValidationError(
                "custom_ca tls_mode requires a valid PEM certificate",
                code="INVALID_S3_CONFIG",
            )
        if self.tls_mode == "pinned_sha256":
            if not self.pinned_cert_fingerprint:
                raise ValidationError(
                    "pinned_sha256 tls_mode requires pinned_cert_fingerprint",
                    code="INVALID_S3_CONFIG",
                )
            require_hex64(self.pinned_cert_fingerprint, "pinned_cert_fingerprint")
            if self.ca_cert_pem is not None and "BEGIN CERTIFICATE" not in self.ca_cert_pem:
                raise ValidationError(
                    "ca_cert_pem must contain valid PEM certificate when set",
                    code="INVALID_S3_CONFIG",
                )
        rev = require_strict_int(self.config_revision, "config_revision")
        if rev < 1:
            raise ValidationError("config_revision must be >= 1", code="INVALID_S3_CONFIG")

    @property
    def normalized_endpoint(self) -> str:
        return self.endpoint.strip().rstrip("/")

    @property
    def parsed_origin(self) -> tuple[str, str, int]:
        m = _ENDPOINT_RE.fullmatch(self.endpoint.strip())
        if m is None:
            raise ValidationError("Invalid S3 endpoint", code="INVALID_S3_CONFIG")
        scheme = m.group(1).lower()
        host = m.group(2).lower().strip("[]")
        port = int(m.group(3)) if m.group(3) else (443 if scheme == "https" else 80)
        return scheme, host, port

    @property
    def expected_request_host(self) -> str:
        _, host, _ = self.parsed_origin
        if self.addressing_style == "virtual":
            return f"{self.bucket}.{host}"
        return host

    def full_key(self, rel_key: str) -> str:
        validate_rel_key(rel_key)
        return f"{self.prefix}/{rel_key}" if self.prefix else rel_key


@dataclass(frozen=True, slots=True)
class S3Credentials:
    """S3 static credentials with mandatory redaction in repr/str."""

    access_key_id: str
    secret_access_key: str

    def __post_init__(self) -> None:
        if not self.access_key_id or any(ch.isspace() for ch in self.access_key_id):
            raise ValidationError("access_key_id must be non-empty without whitespace")
        if not self.secret_access_key or any(ch.isspace() for ch in self.secret_access_key):
            raise ValidationError("secret_access_key must be non-empty without whitespace")

    @override
    def __repr__(self) -> str:
        return "S3Credentials(access_key_id='***REDACTED***', secret_access_key='***REDACTED***')"

    @override
    def __str__(self) -> str:
        return self.__repr__()


# ---------------------------------------------------------------------------
# Vault Header, KDF & Key Wrapping Models
# ---------------------------------------------------------------------------


@dataclass(frozen=True, slots=True)
class KdfParams:
    """Argon2id (RFC 9106 v0x13) KDF parameters with strict production whitelist."""

    alg: str
    version: int
    m_kib: int
    t: int
    p: int
    dk_len: int
    salt_b64: str

    def __post_init__(self) -> None:
        if self.alg != ARGON2ID_ALG:
            raise S3CryptoError(f"Unsupported KDF alg: {self.alg!r}", code="UNSUPPORTED_KDF")
        ver = require_strict_int(self.version, "kdf.version")
        if ver != ARGON2ID_VERSION:
            raise S3CryptoError(f"Unsupported Argon2id version: {ver}", code="UNSUPPORTED_KDF")
        m_kib = require_strict_int(self.m_kib, "kdf.m_kib")
        t = require_strict_int(self.t, "kdf.t")
        p = require_strict_int(self.p, "kdf.p")
        dk_len = require_strict_int(self.dk_len, "kdf.dk_len")
        if not (ARGON2ID_MIN_M_KIB <= m_kib <= ARGON2ID_MAX_M_KIB):
            raise S3CryptoError(
                f"kdf.m_kib {m_kib} outside production whitelist [{ARGON2ID_MIN_M_KIB}, {ARGON2ID_MAX_M_KIB}]",
                code="KDF_PARAMS_OUT_OF_RANGE",
            )
        if not (ARGON2ID_MIN_T <= t <= ARGON2ID_MAX_T):
            raise S3CryptoError(
                f"kdf.t {t} outside production whitelist [{ARGON2ID_MIN_T}, {ARGON2ID_MAX_T}]",
                code="KDF_PARAMS_OUT_OF_RANGE",
            )
        if not (ARGON2ID_MIN_P <= p <= ARGON2ID_MAX_P):
            raise S3CryptoError(
                f"kdf.p {p} outside production whitelist [{ARGON2ID_MIN_P}, {ARGON2ID_MAX_P}]",
                code="KDF_PARAMS_OUT_OF_RANGE",
            )
        if dk_len != ARGON2ID_DK_LEN:
            raise S3CryptoError(
                f"kdf.dk_len must be {ARGON2ID_DK_LEN}, got {dk_len}",
                code="KDF_PARAMS_OUT_OF_RANGE",
            )
        decode_strict_base64(self.salt_b64, "kdf.salt_b64", expected_len=ARGON2ID_SALT_LEN)

    @property
    def salt_bytes(self) -> bytes:
        return decode_strict_base64(self.salt_b64, "kdf.salt_b64", expected_len=ARGON2ID_SALT_LEN)

    def to_dict(self) -> dict[str, object]:
        return {
            "alg": self.alg,
            "dk_len": self.dk_len,
            "m_kib": self.m_kib,
            "p": self.p,
            "salt_b64": self.salt_b64,
            "t": self.t,
            "version": self.version,
        }

    @classmethod
    def from_dict(cls, data: Mapping[str, object]) -> KdfParams:
        expected = {"alg", "dk_len", "m_kib", "p", "salt_b64", "t", "version"}
        if set(data.keys()) != expected:
            raise S3CryptoError("Unexpected fields in vault.kdf", code="INVALID_VAULT_HEADER")
        alg = data["alg"]
        salt_b64 = data["salt_b64"]
        if not isinstance(alg, str) or not isinstance(salt_b64, str):
            raise S3CryptoError("Invalid string fields in vault.kdf", code="INVALID_VAULT_HEADER")
        return cls(
            alg=alg,
            version=require_strict_int(data["version"], "kdf.version"),
            m_kib=require_strict_int(data["m_kib"], "kdf.m_kib"),
            t=require_strict_int(data["t"], "kdf.t"),
            p=require_strict_int(data["p"], "kdf.p"),
            dk_len=require_strict_int(data["dk_len"], "kdf.dk_len"),
            salt_b64=salt_b64,
        )


@dataclass(frozen=True, slots=True)
class WrappedKey:
    """AES-256-GCM wrapped 32-byte secret key with explicit nonce/ciphertext/tag fields."""

    nonce_b64: str
    ciphertext_b64: str
    tag_b64: str

    def __post_init__(self) -> None:
        decode_strict_base64(self.nonce_b64, "wrapped.nonce_b64", expected_len=WRAP_NONCE_LEN)
        decode_strict_base64(
            self.ciphertext_b64, "wrapped.ciphertext_b64", expected_len=WRAP_CIPHERTEXT_LEN
        )
        decode_strict_base64(self.tag_b64, "wrapped.tag_b64", expected_len=WRAP_TAG_LEN)

    @property
    def nonce_bytes(self) -> bytes:
        return decode_strict_base64(
            self.nonce_b64, "wrapped.nonce_b64", expected_len=WRAP_NONCE_LEN
        )

    @property
    def ciphertext_bytes(self) -> bytes:
        return decode_strict_base64(
            self.ciphertext_b64, "wrapped.ciphertext_b64", expected_len=WRAP_CIPHERTEXT_LEN
        )

    @property
    def tag_bytes(self) -> bytes:
        return decode_strict_base64(self.tag_b64, "wrapped.tag_b64", expected_len=WRAP_TAG_LEN)

    def to_dict(self) -> dict[str, object]:
        return {
            "ciphertext_b64": self.ciphertext_b64,
            "nonce_b64": self.nonce_b64,
            "tag_b64": self.tag_b64,
        }

    @classmethod
    def from_dict(cls, data: Mapping[str, object]) -> WrappedKey:
        if set(data.keys()) != {"nonce_b64", "ciphertext_b64", "tag_b64"}:
            raise S3CryptoError("Unexpected fields in WrappedKey", code="INVALID_VAULT_HEADER")
        nonce_b64 = data["nonce_b64"]
        ciphertext_b64 = data["ciphertext_b64"]
        tag_b64 = data["tag_b64"]
        if (
            not isinstance(nonce_b64, str)
            or not isinstance(ciphertext_b64, str)
            or not isinstance(tag_b64, str)
        ):
            raise S3CryptoError("Invalid field types in WrappedKey", code="INVALID_VAULT_HEADER")
        return cls(nonce_b64=nonce_b64, ciphertext_b64=ciphertext_b64, tag_b64=tag_b64)


@dataclass(frozen=True, slots=True)
class VaultHeader:
    """Minimal-plaintext `vault.json` document (no creator instance_id or timestamps)."""

    format: str
    vault_id: str
    protocol_version: int
    schema_version: int
    registered_tables_hash: Sha256Hex
    vault_admin_pubkey_b64: str
    kdf: KdfParams
    wrapped_rdk: WrappedKey
    wrapped_admin_key: WrappedKey

    def __post_init__(self) -> None:
        if self.format != S3_VAULT_FORMAT:
            raise S3CryptoError(
                f"Unsupported vault format: {self.format!r}", code="INVALID_VAULT_HEADER"
            )
        require_hex32(self.vault_id, "vault_id")
        pv = require_strict_int(self.protocol_version, "protocol_version")
        sv = require_strict_int(self.schema_version, "schema_version")
        if pv < 1 or sv < 1:
            raise S3CryptoError("Vault versions must be >= 1", code="INVALID_VAULT_HEADER")
        require_hex64(str(self.registered_tables_hash), "registered_tables_hash")
        decode_strict_base64(self.vault_admin_pubkey_b64, "vault_admin_pubkey_b64", expected_len=32)
        if self.wrapped_rdk.nonce_bytes == self.wrapped_admin_key.nonce_bytes:
            raise S3CryptoError(
                "wrapped_rdk and wrapped_admin_key MUST NOT share the same AES-GCM nonce under KEK",
                code="CRYPTO_NONCE_REUSE_DETECTED",
            )

    @property
    def vault_id_bytes(self) -> bytes:
        return bytes.fromhex(self.vault_id)

    @property
    def vault_admin_pubkey_bytes(self) -> bytes:
        return decode_strict_base64(
            self.vault_admin_pubkey_b64, "vault_admin_pubkey_b64", expected_len=32
        )

    def immutable_header_dict(self) -> dict[str, object]:
        return {
            "format": self.format,
            "kdf": self.kdf.to_dict(),
            "protocol_version": self.protocol_version,
            "registered_tables_hash": str(self.registered_tables_hash),
            "schema_version": self.schema_version,
            "vault_admin_pubkey_b64": self.vault_admin_pubkey_b64,
            "vault_id": self.vault_id,
        }

    def immutable_header_jcs_bytes(self) -> bytes:
        return canonical_json_value(self.immutable_header_dict()).encode("utf-8")

    def to_dict(self) -> dict[str, object]:
        out = self.immutable_header_dict()
        out["wrapped_admin_key"] = self.wrapped_admin_key.to_dict()
        out["wrapped_rdk"] = self.wrapped_rdk.to_dict()
        return out

    def to_canonical_bytes(self) -> bytes:
        return canonical_json_value(self.to_dict()).encode("utf-8")

    @classmethod
    def from_bytes(cls, raw: bytes) -> VaultHeader:
        data = parse_strict_control_json(raw)
        expected = {
            "format",
            "vault_id",
            "protocol_version",
            "schema_version",
            "registered_tables_hash",
            "vault_admin_pubkey_b64",
            "kdf",
            "wrapped_rdk",
            "wrapped_admin_key",
        }
        if set(data.keys()) != expected:
            raise S3CryptoError("Unexpected fields in vault.json", code="INVALID_VAULT_HEADER")
        fmt = data["format"]
        vault_id = data["vault_id"]
        rth = data["registered_tables_hash"]
        pub = data["vault_admin_pubkey_b64"]
        kdf_raw = data["kdf"]
        w_rdk_raw = data["wrapped_rdk"]
        w_adm_raw = data["wrapped_admin_key"]
        if (
            not isinstance(fmt, str)
            or not isinstance(vault_id, str)
            or not isinstance(rth, str)
            or not isinstance(pub, str)
            or not isinstance(kdf_raw, Mapping)
            or not isinstance(w_rdk_raw, Mapping)
            or not isinstance(w_adm_raw, Mapping)
        ):
            raise S3CryptoError("Invalid field types in vault.json", code="INVALID_VAULT_HEADER")
        return cls(
            format=fmt,
            vault_id=vault_id,
            protocol_version=require_strict_int(data["protocol_version"], "protocol_version"),
            schema_version=require_strict_int(data["schema_version"], "schema_version"),
            registered_tables_hash=require_hex64(rth, "registered_tables_hash"),
            vault_admin_pubkey_b64=pub,
            kdf=KdfParams.from_dict(cast(Mapping[str, object], kdf_raw)),
            wrapped_rdk=WrappedKey.from_dict(cast(Mapping[str, object], w_rdk_raw)),
            wrapped_admin_key=WrappedKey.from_dict(cast(Mapping[str, object], w_adm_raw)),
        )


@dataclass(frozen=True, slots=True)
class UnwrappedVaultSecrets:
    """Unlocked vault master keys (kept in memory/OS credential store only; redacted in repr)."""

    vault_id: str
    rdk: bytes
    vault_admin_seed: bytes
    vault_admin_pubkey: bytes

    def __post_init__(self) -> None:
        require_hex32(self.vault_id, "vault_id")
        if len(self.rdk) != 32:
            raise S3CryptoError("rdk must be 32 bytes", code="INVALID_KEY_LENGTH")
        if len(self.vault_admin_seed) != 32:
            raise S3CryptoError("vault_admin_seed must be 32 bytes", code="INVALID_KEY_LENGTH")
        if len(self.vault_admin_pubkey) != 32:
            raise S3CryptoError("vault_admin_pubkey must be 32 bytes", code="INVALID_KEY_LENGTH")

    @override
    def __repr__(self) -> str:
        return f"UnwrappedVaultSecrets(vault_id={self.vault_id!r}, rdk=***REDACTED***)"


# ---------------------------------------------------------------------------
# Envelope & LPB2 Upload Plan Models
# ---------------------------------------------------------------------------


@dataclass(frozen=True, slots=True)
class LPE2Header:
    """Parsed 50-byte LPE2 small-object envelope header."""

    flags: int
    signer_kind: int
    signer_slot_id_hex: str
    obj_salt: bytes
    nonce: bytes
    raw_header: bytes

    def __post_init__(self) -> None:
        if self.flags not in (LPE2_FLAG_NONE, LPE2_FLAG_ZLIB):
            raise S3CryptoError(f"Unsupported LPE2 flags: 0x{self.flags:02x}", code="INVALID_LPE2")
        if self.signer_kind not in (LPE2_SIGNER_ADMIN, LPE2_SIGNER_DEVICE):
            raise S3CryptoError(
                f"Unsupported LPE2 signer_kind: 0x{self.signer_kind:02x}", code="INVALID_LPE2"
            )
        require_hex32(
            self.signer_slot_id_hex,
            "signer_slot_id",
            allow_all_zero=(self.signer_kind == LPE2_SIGNER_ADMIN),
        )
        if self.signer_kind == LPE2_SIGNER_ADMIN and self.signer_slot_id_hex != "0" * 32:
            raise S3CryptoError(
                "Admin LPE2 envelope MUST have all-zero signer_slot_id", code="INVALID_LPE2"
            )
        if (
            len(self.obj_salt) != 16
            or len(self.nonce) != 12
            or len(self.raw_header) != LPE2_HEADER_LEN
        ):
            raise S3CryptoError("Invalid LPE2 header lengths", code="INVALID_LPE2")

    @property
    def is_compressed(self) -> bool:
        return (self.flags & LPE2_FLAG_ZLIB) != 0


@dataclass(frozen=True, slots=True)
class LPB2UploadPlan:
    """Frozen immutable LPB2 encryption header & layout reused identically across Multipart retries."""

    vault_id: str
    plain_sha256: Sha256Hex
    total_plain_size: int
    rel_key: str
    plain_chunk_size: int
    chunk_count: int
    expected_ciphertext_size: int
    blob_salt: bytes
    nonce_prefix: bytes
    header_bytes: bytes

    def __post_init__(self) -> None:
        require_hex32(self.vault_id, "vault_id")
        require_hex64(str(self.plain_sha256), "plain_sha256")
        size = require_strict_int(self.total_plain_size, "total_plain_size")
        if not (0 <= size <= LPB2_MAX_BLOB_BYTES):
            raise S3CryptoError(
                f"LPB2 total_plain_size {size} outside [0, {LPB2_MAX_BLOB_BYTES}]",
                code="LPB2_SIZE_LIMIT",
            )
        if self.plain_chunk_size != LPB2_PLAIN_CHUNK_SIZE:
            raise S3CryptoError("LPB2 plain_chunk_size must be 4 MiB", code="INVALID_LPB2")
        expected_chunks = (
            1 if size == 0 else (size + self.plain_chunk_size - 1) // self.plain_chunk_size
        )
        if self.chunk_count != expected_chunks or not (1 <= self.chunk_count <= LPB2_MAX_CHUNKS):
            raise S3CryptoError("LPB2 chunk_count mismatch", code="INVALID_LPB2")
        expected_ct = LPB2_HEADER_LEN + size + LPB2_TAG_LEN * self.chunk_count
        if self.expected_ciphertext_size != expected_ct:
            raise S3CryptoError("LPB2 expected_ciphertext_size mismatch", code="INVALID_LPB2")
        if (
            len(self.blob_salt) != 16
            or len(self.nonce_prefix) != 8
            or len(self.header_bytes) != LPB2_HEADER_LEN
        ):
            raise S3CryptoError("LPB2 header material length mismatch", code="INVALID_LPB2")
        validate_rel_key(self.rel_key)


@dataclass(frozen=True, slots=True)
class VerifiedBlobResult:
    """Result of authenticated streaming LPB2 decryption + SHA-256 verification."""

    rel_key: str
    partition: str
    plain_sha256: Sha256Hex
    plain_size: int
    ciphertext_size: int
    chunk_count: int


# ---------------------------------------------------------------------------
# Device Identity, Roster, Handover, Commit & Snapshot Trust Models
# ---------------------------------------------------------------------------


class S3ObjectKind(StrEnum):
    """Strict S3 LPE2 object kinds bound to unique signer authorization rules."""

    DEVICE_ROSTER = "device_roster"
    ROSTER_ARCHIVE = "roster_archive"
    DEVICE_MANIFEST = "device_manifest"
    DEVICE_SEGMENT = "device_segment"
    SNAPSHOT_LATEST = "snapshot_latest"
    SNAPSHOT_META = "snapshot_meta"
    SNAPSHOT_PART = "snapshot_part"


@dataclass(frozen=True, slots=True)
class DeviceCert:
    """Admin-signed device certificate binding vault, slot, instance, pubkey, role, and term."""

    cert_version: int
    vault_id: str
    slot_id: str
    instance_id: InstanceId
    device_pubkey_b64: str
    role: SyncRole
    issued_term: int
    signature_b64: str

    def __post_init__(self) -> None:
        if require_strict_int(self.cert_version, "cert_version") != CERT_VERSION:
            raise S3TrustError(
                f"Unsupported cert_version: {self.cert_version}", code="INVALID_DEVICE_CERT"
            )
        require_hex32(self.vault_id, "cert.vault_id")
        require_hex32(self.slot_id, "cert.slot_id")
        require_identifier(str(self.instance_id), "cert.instance_id")
        decode_strict_base64(self.device_pubkey_b64, "cert.device_pubkey_b64", expected_len=32)
        if self.role not in VALID_SYNC_ROLES:
            raise S3TrustError(f"Invalid cert role: {self.role!r}", code="INVALID_DEVICE_CERT")
        term = require_strict_int(self.issued_term, "cert.issued_term")
        if term < 1:
            raise S3TrustError("cert.issued_term must be >= 1", code="INVALID_DEVICE_CERT")
        decode_strict_base64(self.signature_b64, "cert.signature_b64", expected_len=64)

    @property
    def device_pubkey_bytes(self) -> bytes:
        return decode_strict_base64(
            self.device_pubkey_b64, "cert.device_pubkey_b64", expected_len=32
        )

    @property
    def signature_bytes(self) -> bytes:
        return decode_strict_base64(self.signature_b64, "cert.signature_b64", expected_len=64)

    def body_dict(self) -> dict[str, object]:
        return {
            "cert_version": self.cert_version,
            "device_pubkey_b64": self.device_pubkey_b64,
            "instance_id": str(self.instance_id),
            "issued_term": self.issued_term,
            "role": self.role,
            "slot_id": self.slot_id,
            "vault_id": self.vault_id,
        }

    def signing_message(self) -> bytes:
        return CERT_SIG_PREFIX + canonical_json_value(self.body_dict()).encode("utf-8")

    def to_dict(self) -> dict[str, object]:
        out = self.body_dict()
        out["signature_b64"] = self.signature_b64
        return out

    @classmethod
    def from_dict(cls, data: Mapping[str, object]) -> DeviceCert:
        expected = {
            "cert_version",
            "vault_id",
            "slot_id",
            "instance_id",
            "device_pubkey_b64",
            "role",
            "issued_term",
            "signature_b64",
        }
        if set(data.keys()) != expected:
            raise S3TrustError("Unexpected fields in DeviceCert", code="INVALID_DEVICE_CERT")
        vault_id = data["vault_id"]
        slot_id = data["slot_id"]
        instance_id = data["instance_id"]
        pub = data["device_pubkey_b64"]
        role = data["role"]
        sig = data["signature_b64"]
        if (
            not isinstance(vault_id, str)
            or not isinstance(slot_id, str)
            or not isinstance(instance_id, str)
            or not isinstance(pub, str)
            or not isinstance(role, str)
            or not isinstance(sig, str)
        ):
            raise S3TrustError("Invalid field types in DeviceCert", code="INVALID_DEVICE_CERT")
        if role not in VALID_SYNC_ROLES:
            raise S3TrustError(f"Invalid cert role: {role!r}", code="INVALID_DEVICE_CERT")
        return cls(
            cert_version=require_strict_int(data["cert_version"], "cert_version"),
            vault_id=vault_id,
            slot_id=slot_id,
            instance_id=InstanceId(instance_id),
            device_pubkey_b64=pub,
            role=cast(SyncRole, role),
            issued_term=require_strict_int(data["issued_term"], "issued_term"),
            signature_b64=sig,
        )


@dataclass(frozen=True, slots=True)
class CommitCheckpoint:
    """Cryptographically complete commit checkpoint (explicit genesis (0, None, None) or data >= 1)."""

    through_seq: int
    last_commit_id: str | None
    last_commit_digest: Sha256Hex | None

    def __post_init__(self) -> None:
        seq = require_strict_int(self.through_seq, "checkpoint.through_seq")
        require_sqlite_non_neg_int(seq, "checkpoint.through_seq")
        if seq == 0:
            if self.last_commit_id is not None or self.last_commit_digest is not None:
                raise S3TrustError(
                    "Genesis CommitCheckpoint (through_seq=0) must have null commit_id & commit_digest",
                    code="INVALID_CHECKPOINT",
                )
        else:
            if self.last_commit_id is None or self.last_commit_digest is None:
                raise S3TrustError(
                    "Non-genesis CommitCheckpoint (through_seq>=1) requires commit_id & commit_digest",
                    code="INVALID_CHECKPOINT",
                )
            require_identifier(self.last_commit_id, "checkpoint.last_commit_id")
            require_hex64(str(self.last_commit_digest), "checkpoint.last_commit_digest")

    @classmethod
    def genesis(cls) -> CommitCheckpoint:
        return cls(through_seq=0, last_commit_id=None, last_commit_digest=None)

    @property
    def is_genesis(self) -> bool:
        return self.through_seq == 0

    def to_dict(self) -> dict[str, object]:
        return {
            "last_commit_digest": (
                str(self.last_commit_digest) if self.last_commit_digest is not None else None
            ),
            "last_commit_id": self.last_commit_id,
            "through_seq": self.through_seq,
        }

    @classmethod
    def from_dict(cls, data: Mapping[str, object]) -> CommitCheckpoint:
        if set(data.keys()) != {"through_seq", "last_commit_id", "last_commit_digest"}:
            raise S3TrustError("Unexpected fields in CommitCheckpoint", code="INVALID_CHECKPOINT")
        cid = data["last_commit_id"]
        dig = data["last_commit_digest"]
        if (cid is not None and not isinstance(cid, str)) or (
            dig is not None and not isinstance(dig, str)
        ):
            raise S3TrustError("Invalid field types in CommitCheckpoint", code="INVALID_CHECKPOINT")
        return cls(
            through_seq=require_strict_int(data["through_seq"], "through_seq"),
            last_commit_id=cid,
            last_commit_digest=require_hex64(dig, "last_commit_digest")
            if dig is not None
            else None,
        )


@dataclass(frozen=True, slots=True)
class SnapshotAuthorizedRef:
    """Self-locating immutable historical/predecessor snapshot binding (decoupled from mutable latest.lpe)."""

    primary_term: int
    snapshot_id: str
    meta_digest: Sha256Hex

    def __post_init__(self) -> None:
        term = require_strict_int(self.primary_term, "snapshot_ref.primary_term")
        if term < 1:
            raise S3TrustError(
                "snapshot_ref.primary_term must be >= 1", code="INVALID_SNAPSHOT_REF"
            )
        require_identifier(self.snapshot_id, "snapshot_ref.snapshot_id")
        require_hex64(str(self.meta_digest), "snapshot_ref.meta_digest")

    def meta_rel_key(self) -> str:
        return snapshot_meta_rel_key(self.primary_term, self.snapshot_id)

    def to_dict(self) -> dict[str, object]:
        return {
            "meta_digest": str(self.meta_digest),
            "primary_term": self.primary_term,
            "snapshot_id": self.snapshot_id,
        }

    @classmethod
    def from_dict(cls, data: Mapping[str, object]) -> SnapshotAuthorizedRef:
        if set(data.keys()) != {"primary_term", "snapshot_id", "meta_digest"}:
            raise S3TrustError(
                "Unexpected fields in SnapshotAuthorizedRef", code="INVALID_SNAPSHOT_REF"
            )
        sid = data["snapshot_id"]
        md = data["meta_digest"]
        if not isinstance(sid, str) or not isinstance(md, str):
            raise S3TrustError(
                "Invalid field types in SnapshotAuthorizedRef", code="INVALID_SNAPSHOT_REF"
            )
        return cls(
            primary_term=require_strict_int(data["primary_term"], "primary_term"),
            snapshot_id=sid,
            meta_digest=require_hex64(md, "meta_digest"),
        )


@dataclass(frozen=True, slots=True)
class FrozenSlotHead:
    """Complete frozen terminal slot state inside Roster v3 & HandoverAuth v2."""

    checkpoint: CommitCheckpoint
    last_manifest_generation: int
    last_manifest_digest: Sha256Hex | None
    device_name: str | None
    proof_kind: FrozenHeadProofKind
    recovery_baseline_ref: SnapshotAuthorizedRef | None = None

    def __post_init__(self) -> None:
        gen = require_strict_int(
            self.last_manifest_generation, "frozen_head.last_manifest_generation"
        )
        require_sqlite_non_neg_int(gen, "frozen_head.last_manifest_generation")
        if self.proof_kind not in VALID_FROZEN_HEAD_PROOF_KINDS:
            raise S3TrustError(
                f"Invalid frozen_head proof_kind: {self.proof_kind!r}", code="INVALID_FROZEN_HEAD"
            )
        if gen == 0:
            if self.last_manifest_digest is not None:
                raise S3TrustError(
                    "frozen_head with last_manifest_generation=0 must have null last_manifest_digest",
                    code="INVALID_FROZEN_HEAD",
                )
        else:
            if self.last_manifest_digest is None:
                raise S3TrustError(
                    "frozen_head with last_manifest_generation>=1 requires last_manifest_digest",
                    code="INVALID_FROZEN_HEAD",
                )
            require_hex64(str(self.last_manifest_digest), "frozen_head.last_manifest_digest")
        if self.device_name is not None and not self.device_name.strip():
            raise S3TrustError(
                "frozen_head.device_name must be non-empty when present",
                code="INVALID_FROZEN_HEAD",
            )
        if self.proof_kind == "manifest_ticket":
            if self.recovery_baseline_ref is not None:
                raise S3TrustError(
                    "manifest_ticket frozen_head must not carry recovery_baseline_ref",
                    code="INVALID_FROZEN_HEAD",
                )
            if gen == 0 and self.checkpoint.through_seq > 0:
                raise S3TrustError(
                    "manifest_ticket frozen_head with data commits requires last_manifest_generation>=1",
                    code="INVALID_FROZEN_HEAD",
                )
        elif self.proof_kind == "genesis_chain":
            if self.recovery_baseline_ref is not None:
                raise S3TrustError(
                    "genesis_chain frozen_head must not carry recovery_baseline_ref",
                    code="INVALID_FROZEN_HEAD",
                )
        elif self.proof_kind == "snapshot_baseline":
            if self.recovery_baseline_ref is None:
                raise S3TrustError(
                    "snapshot_baseline frozen_head requires recovery_baseline_ref",
                    code="INVALID_FROZEN_HEAD",
                )
        elif self.proof_kind == "legacy_v2" and (
            gen != 0
            or self.last_manifest_digest is not None
            or self.device_name is not None
            or self.recovery_baseline_ref is not None
        ):
            raise S3TrustError(
                "legacy_v2 frozen_head must have gen=0, digest=None, device_name=None, recovery_baseline_ref=None",
                code="INVALID_FROZEN_HEAD",
            )

    def to_dict(self) -> dict[str, object]:
        return {
            "checkpoint": self.checkpoint.to_dict(),
            "device_name": self.device_name,
            "last_manifest_digest": (
                str(self.last_manifest_digest) if self.last_manifest_digest is not None else None
            ),
            "last_manifest_generation": self.last_manifest_generation,
            "proof_kind": self.proof_kind,
            "recovery_baseline_ref": (
                self.recovery_baseline_ref.to_dict()
                if self.recovery_baseline_ref is not None
                else None
            ),
        }

    @classmethod
    def from_dict(cls, data: Mapping[str, object]) -> FrozenSlotHead:
        expected = {
            "checkpoint",
            "last_manifest_generation",
            "last_manifest_digest",
            "device_name",
            "proof_kind",
            "recovery_baseline_ref",
        }
        if set(data.keys()) != expected:
            raise S3TrustError("Unexpected fields in FrozenSlotHead", code="INVALID_FROZEN_HEAD")
        cp_raw = data["checkpoint"]
        dig_raw = data["last_manifest_digest"]
        dname_raw = data["device_name"]
        pk_raw = data["proof_kind"]
        ref_raw = data["recovery_baseline_ref"]
        if not isinstance(cp_raw, Mapping) or not isinstance(pk_raw, str):
            raise S3TrustError("Invalid field types in FrozenSlotHead", code="INVALID_FROZEN_HEAD")
        if dig_raw is not None and not isinstance(dig_raw, str):
            raise S3TrustError(
                "Invalid last_manifest_digest in FrozenSlotHead", code="INVALID_FROZEN_HEAD"
            )
        if dname_raw is not None and not isinstance(dname_raw, str):
            raise S3TrustError("Invalid device_name in FrozenSlotHead", code="INVALID_FROZEN_HEAD")
        if pk_raw not in VALID_FROZEN_HEAD_PROOF_KINDS:
            raise S3TrustError(f"Invalid proof_kind {pk_raw!r}", code="INVALID_FROZEN_HEAD")
        ref: SnapshotAuthorizedRef | None = None
        if ref_raw is not None:
            if not isinstance(ref_raw, Mapping):
                raise S3TrustError(
                    "Invalid recovery_baseline_ref in FrozenSlotHead", code="INVALID_FROZEN_HEAD"
                )
            ref = SnapshotAuthorizedRef.from_dict(cast(Mapping[str, object], ref_raw))
        return cls(
            checkpoint=CommitCheckpoint.from_dict(cast(Mapping[str, object], cp_raw)),
            last_manifest_generation=require_strict_int(
                data["last_manifest_generation"], "last_manifest_generation"
            ),
            last_manifest_digest=(
                require_hex64(dig_raw, "last_manifest_digest") if dig_raw is not None else None
            ),
            device_name=dname_raw,
            proof_kind=cast(FrozenHeadProofKind, pk_raw),
            recovery_baseline_ref=ref,
        )


@dataclass(frozen=True, slots=True)
class DeviceRetirementTicket:
    """Device-signed retirement proof mandatory for planned primary handover or mobile retirement."""

    ticket_version: int
    vault_id: str
    slot_id: str
    instance_id: InstanceId
    role: SyncRole
    primary_term: int
    roster_generation: int
    roster_digest: Sha256Hex
    manifest_generation: int
    manifest_digest: Sha256Hex | None
    final_checkpoint: CommitCheckpoint
    final_snapshot_ref: SnapshotAuthorizedRef | None
    device_name: str
    signature_b64: str

    def __post_init__(self) -> None:
        if require_strict_int(self.ticket_version, "ticket_version") != RETIRE_TICKET_VERSION:
            raise S3TrustError(
                "Unsupported retirement ticket_version", code="INVALID_RETIRE_TICKET"
            )
        require_hex32(self.vault_id, "ticket.vault_id")
        require_hex32(self.slot_id, "ticket.slot_id")
        require_identifier(str(self.instance_id), "ticket.instance_id")
        if self.role not in VALID_SYNC_ROLES:
            raise S3TrustError("Invalid role in retirement ticket", code="INVALID_RETIRE_TICKET")
        pt = require_strict_int(self.primary_term, "ticket.primary_term")
        rg = require_strict_int(self.roster_generation, "ticket.roster_generation")
        mg = require_strict_int(self.manifest_generation, "ticket.manifest_generation")
        if pt < 1 or rg < 1 or mg < 0:
            raise S3TrustError(
                "Invalid term/generation in retirement ticket", code="INVALID_RETIRE_TICKET"
            )
        require_hex64(str(self.roster_digest), "ticket.roster_digest")
        if mg == 0:
            if self.manifest_digest is not None or self.final_checkpoint.through_seq > 0:
                raise S3TrustError(
                    "Ticket with manifest_generation=0 must have null manifest_digest and seq=0",
                    code="INVALID_RETIRE_TICKET",
                )
        else:
            if self.manifest_digest is None:
                raise S3TrustError(
                    "Ticket with manifest_generation>=1 requires manifest_digest",
                    code="INVALID_RETIRE_TICKET",
                )
            require_hex64(str(self.manifest_digest), "ticket.manifest_digest")
        if self.role == "windows_primary":
            if self.final_snapshot_ref is None:
                raise S3TrustError(
                    "windows_primary retirement ticket requires final_snapshot_ref",
                    code="INVALID_RETIRE_TICKET",
                )
            if self.final_snapshot_ref.primary_term != pt:
                raise S3TrustError(
                    "windows_primary ticket final_snapshot_ref.primary_term mismatch",
                    code="INVALID_RETIRE_TICKET",
                )
        elif self.final_snapshot_ref is not None:
            raise S3TrustError(
                "mobile_client retirement ticket must not carry final_snapshot_ref",
                code="INVALID_RETIRE_TICKET",
            )
        if not self.device_name.strip():
            raise S3TrustError("ticket.device_name must be non-empty", code="INVALID_RETIRE_TICKET")
        decode_strict_base64(self.signature_b64, "ticket.signature_b64", expected_len=64)

    @property
    def signature_bytes(self) -> bytes:
        return decode_strict_base64(self.signature_b64, "ticket.signature_b64", expected_len=64)

    def to_frozen_head(self) -> FrozenSlotHead:
        return FrozenSlotHead(
            checkpoint=self.final_checkpoint,
            last_manifest_generation=self.manifest_generation,
            last_manifest_digest=self.manifest_digest,
            device_name=self.device_name,
            proof_kind="manifest_ticket",
            recovery_baseline_ref=None,
        )

    def body_dict(self) -> dict[str, object]:
        return {
            "device_name": self.device_name,
            "final_checkpoint": self.final_checkpoint.to_dict(),
            "final_snapshot_ref": (
                self.final_snapshot_ref.to_dict() if self.final_snapshot_ref is not None else None
            ),
            "instance_id": str(self.instance_id),
            "manifest_digest": (
                str(self.manifest_digest) if self.manifest_digest is not None else None
            ),
            "manifest_generation": self.manifest_generation,
            "primary_term": self.primary_term,
            "role": self.role,
            "roster_digest": str(self.roster_digest),
            "roster_generation": self.roster_generation,
            "slot_id": self.slot_id,
            "ticket_version": self.ticket_version,
            "vault_id": self.vault_id,
        }

    def signing_message(self) -> bytes:
        return RETIRE_TICKET_SIG_PREFIX + canonical_json_value(self.body_dict()).encode("utf-8")

    def to_dict(self) -> dict[str, object]:
        out = self.body_dict()
        out["signature_b64"] = self.signature_b64
        return out

    def to_canonical_bytes(self) -> bytes:
        return canonical_json_value(self.to_dict()).encode("utf-8")

    @classmethod
    def from_bytes(cls, raw: bytes | str) -> DeviceRetirementTicket:
        return cls.from_dict(parse_strict_control_json(raw))

    @classmethod
    def from_dict(cls, data: Mapping[str, object]) -> DeviceRetirementTicket:
        expected = {
            "ticket_version",
            "vault_id",
            "slot_id",
            "instance_id",
            "role",
            "primary_term",
            "roster_generation",
            "roster_digest",
            "manifest_generation",
            "manifest_digest",
            "final_checkpoint",
            "final_snapshot_ref",
            "device_name",
            "signature_b64",
        }
        if set(data.keys()) != expected:
            raise S3TrustError(
                "Unexpected fields in DeviceRetirementTicket", code="INVALID_RETIRE_TICKET"
            )
        vault_id = data["vault_id"]
        slot_id = data["slot_id"]
        inst = data["instance_id"]
        role = data["role"]
        rdig = data["roster_digest"]
        mdig = data["manifest_digest"]
        cp_raw = data["final_checkpoint"]
        sref_raw = data["final_snapshot_ref"]
        dname = data["device_name"]
        sig = data["signature_b64"]
        if (
            not isinstance(vault_id, str)
            or not isinstance(slot_id, str)
            or not isinstance(inst, str)
            or not isinstance(role, str)
            or role not in VALID_SYNC_ROLES
            or not isinstance(rdig, str)
            or (mdig is not None and not isinstance(mdig, str))
            or not isinstance(cp_raw, Mapping)
            or not isinstance(dname, str)
            or not isinstance(sig, str)
        ):
            raise S3TrustError(
                "Invalid field types in DeviceRetirementTicket", code="INVALID_RETIRE_TICKET"
            )
        sref: SnapshotAuthorizedRef | None = None
        if sref_raw is not None:
            if not isinstance(sref_raw, Mapping):
                raise S3TrustError(
                    "Invalid final_snapshot_ref in ticket", code="INVALID_RETIRE_TICKET"
                )
            sref = SnapshotAuthorizedRef.from_dict(cast(Mapping[str, object], sref_raw))
        return cls(
            ticket_version=require_strict_int(data["ticket_version"], "ticket_version"),
            vault_id=vault_id,
            slot_id=slot_id,
            instance_id=InstanceId(inst),
            role=cast(SyncRole, role),
            primary_term=require_strict_int(data["primary_term"], "primary_term"),
            roster_generation=require_strict_int(data["roster_generation"], "roster_generation"),
            roster_digest=require_hex64(rdig, "roster_digest"),
            manifest_generation=require_strict_int(
                data["manifest_generation"], "manifest_generation"
            ),
            manifest_digest=require_hex64(mdig, "manifest_digest") if mdig is not None else None,
            final_checkpoint=CommitCheckpoint.from_dict(cast(Mapping[str, object], cp_raw)),
            final_snapshot_ref=sref,
            device_name=dname,
            signature_b64=sig,
        )


@dataclass(frozen=True, slots=True)
class HandoverAuth:
    """Admin-signed primary handover authorization (v1 for Roster v2; v2 for Roster v3)."""

    vault_id: str
    from_slot_id: str
    to_slot_id: str
    from_term: int
    to_term: int
    prev_roster_digest: Sha256Hex
    old_primary_status: Literal["retired", "revoked"]
    old_primary_final_checkpoint: CommitCheckpoint | None
    old_primary_final_snapshot_digest: Sha256Hex | None
    signature_b64: str
    auth_version: int = 1
    old_primary_final_head: FrozenSlotHead | None = None
    old_primary_final_snapshot_ref: SnapshotAuthorizedRef | None = None

    def __post_init__(self) -> None:
        av = require_strict_int(self.auth_version, "handover.auth_version")
        if av not in (1, 2):
            raise S3TrustError(
                f"Unsupported HandoverAuth auth_version {av}", code="INVALID_HANDOVER"
            )
        require_hex32(self.vault_id, "handover.vault_id")
        require_hex32(self.from_slot_id, "handover.from_slot_id")
        require_hex32(self.to_slot_id, "handover.to_slot_id")
        if self.from_slot_id == self.to_slot_id:
            raise S3TrustError(
                "Handover from_slot_id and to_slot_id must differ", code="INVALID_HANDOVER"
            )
        ft = require_strict_int(self.from_term, "handover.from_term")
        tt = require_strict_int(self.to_term, "handover.to_term")
        if ft < 1 or tt != ft + 1:
            raise S3TrustError(
                f"Handover must increment primary_term strictly by +1 ({ft} -> {tt})",
                code="INVALID_HANDOVER",
            )
        require_hex64(str(self.prev_roster_digest), "handover.prev_roster_digest")
        if self.old_primary_status not in ("retired", "revoked"):
            raise S3TrustError(
                f"Handover old_primary_status must be retired or revoked, got {self.old_primary_status!r}",
                code="INVALID_HANDOVER",
            )
        if av == 1:
            if (
                self.old_primary_final_head is not None
                or self.old_primary_final_snapshot_ref is not None
            ):
                raise S3TrustError(
                    "HandoverAuth v1 must not carry v2 final_head/final_snapshot_ref",
                    code="INVALID_HANDOVER",
                )
            if self.old_primary_status == "retired" and (
                self.old_primary_final_checkpoint is None
                or self.old_primary_final_snapshot_digest is None
            ):
                raise S3TrustError(
                    "Normal primary retirement handover MUST freeze both final_checkpoint and final_snapshot_digest",
                    code="INVALID_HANDOVER",
                )
            if self.old_primary_final_snapshot_digest is not None:
                require_hex64(
                    str(self.old_primary_final_snapshot_digest),
                    "handover.old_primary_final_snapshot_digest",
                )
        else:
            if self.old_primary_final_snapshot_digest is not None:
                raise S3TrustError(
                    "HandoverAuth v2 uses old_primary_final_snapshot_ref, not legacy digest",
                    code="INVALID_HANDOVER",
                )
            if self.old_primary_final_head is not None:
                if self.old_primary_final_head.proof_kind == "legacy_v2":
                    raise S3TrustError(
                        "HandoverAuth v2 must not use legacy_v2 proof_kind",
                        code="INVALID_HANDOVER",
                    )
                if (
                    self.old_primary_final_checkpoint is not None
                    and self.old_primary_final_checkpoint != self.old_primary_final_head.checkpoint
                ):
                    raise S3TrustError(
                        "HandoverAuth v2 final_checkpoint mismatches final_head.checkpoint",
                        code="INVALID_HANDOVER",
                    )
            elif self.old_primary_final_checkpoint is not None:
                raise S3TrustError(
                    "HandoverAuth v2 requires old_primary_final_head when checkpoint is set",
                    code="INVALID_HANDOVER",
                )
            if self.old_primary_status == "retired" and (
                self.old_primary_final_head is None
                or self.old_primary_final_head.proof_kind != "manifest_ticket"
                or self.old_primary_final_snapshot_ref is None
            ):
                raise S3TrustError(
                    "Normal v2 primary retirement handover requires manifest_ticket final_head and final_snapshot_ref",
                    code="INVALID_HANDOVER",
                )
            if (
                self.old_primary_final_snapshot_ref is not None
                and self.old_primary_final_snapshot_ref.primary_term != ft
            ):
                raise S3TrustError(
                    "HandoverAuth v2 old_primary_final_snapshot_ref.primary_term != from_term",
                    code="INVALID_HANDOVER",
                )
        decode_strict_base64(self.signature_b64, "handover.signature_b64", expected_len=64)

    @property
    def signature_bytes(self) -> bytes:
        return decode_strict_base64(self.signature_b64, "handover.signature_b64", expected_len=64)

    def body_dict(self) -> dict[str, object]:
        if self.auth_version == 1:
            return {
                "from_slot_id": self.from_slot_id,
                "from_term": self.from_term,
                "old_primary_final_checkpoint": (
                    self.old_primary_final_checkpoint.to_dict()
                    if self.old_primary_final_checkpoint is not None
                    else None
                ),
                "old_primary_final_snapshot_digest": (
                    str(self.old_primary_final_snapshot_digest)
                    if self.old_primary_final_snapshot_digest is not None
                    else None
                ),
                "old_primary_status": self.old_primary_status,
                "prev_roster_digest": str(self.prev_roster_digest),
                "to_slot_id": self.to_slot_id,
                "to_term": self.to_term,
                "vault_id": self.vault_id,
            }
        return {
            "auth_version": 2,
            "from_slot_id": self.from_slot_id,
            "from_term": self.from_term,
            "old_primary_final_head": (
                self.old_primary_final_head.to_dict()
                if self.old_primary_final_head is not None
                else None
            ),
            "old_primary_final_snapshot_ref": (
                self.old_primary_final_snapshot_ref.to_dict()
                if self.old_primary_final_snapshot_ref is not None
                else None
            ),
            "old_primary_status": self.old_primary_status,
            "prev_roster_digest": str(self.prev_roster_digest),
            "to_slot_id": self.to_slot_id,
            "to_term": self.to_term,
            "vault_id": self.vault_id,
        }

    def signing_message(self) -> bytes:
        return HANDOVER_SIG_PREFIX + canonical_json_value(self.body_dict()).encode("utf-8")

    def to_dict(self) -> dict[str, object]:
        out = self.body_dict()
        out["signature_b64"] = self.signature_b64
        return out

    @classmethod
    def from_dict(cls, data: Mapping[str, object]) -> HandoverAuth:
        if "auth_version" in data:
            av = require_strict_int(data["auth_version"], "auth_version")
            if av != 2:
                raise S3TrustError(
                    f"Unsupported HandoverAuth auth_version {av}", code="INVALID_HANDOVER"
                )
            expected_v2 = {
                "auth_version",
                "vault_id",
                "from_slot_id",
                "to_slot_id",
                "from_term",
                "to_term",
                "prev_roster_digest",
                "old_primary_status",
                "old_primary_final_head",
                "old_primary_final_snapshot_ref",
                "signature_b64",
            }
            if set(data.keys()) != expected_v2:
                raise S3TrustError("Unexpected fields in HandoverAuth v2", code="INVALID_HANDOVER")
            vault_id = data["vault_id"]
            from_slot = data["from_slot_id"]
            to_slot = data["to_slot_id"]
            prev_dig = data["prev_roster_digest"]
            old_status = data["old_primary_status"]
            head_raw = data["old_primary_final_head"]
            sref_raw = data["old_primary_final_snapshot_ref"]
            sig = data["signature_b64"]
            if (
                not isinstance(vault_id, str)
                or not isinstance(from_slot, str)
                or not isinstance(to_slot, str)
                or not isinstance(prev_dig, str)
                or not isinstance(old_status, str)
                or old_status not in ("retired", "revoked")
                or not isinstance(sig, str)
            ):
                raise S3TrustError(
                    "Invalid field types in HandoverAuth v2", code="INVALID_HANDOVER"
                )
            head: FrozenSlotHead | None = None
            if head_raw is not None:
                if not isinstance(head_raw, Mapping):
                    raise S3TrustError(
                        "Invalid final_head in HandoverAuth v2", code="INVALID_HANDOVER"
                    )
                head = FrozenSlotHead.from_dict(cast(Mapping[str, object], head_raw))
            sref: SnapshotAuthorizedRef | None = None
            if sref_raw is not None:
                if not isinstance(sref_raw, Mapping):
                    raise S3TrustError(
                        "Invalid final_snapshot_ref in HandoverAuth v2", code="INVALID_HANDOVER"
                    )
                sref = SnapshotAuthorizedRef.from_dict(cast(Mapping[str, object], sref_raw))
            return cls(
                auth_version=2,
                vault_id=vault_id,
                from_slot_id=from_slot,
                to_slot_id=to_slot,
                from_term=require_strict_int(data["from_term"], "from_term"),
                to_term=require_strict_int(data["to_term"], "to_term"),
                prev_roster_digest=require_hex64(prev_dig, "prev_roster_digest"),
                old_primary_status=old_status,
                old_primary_final_checkpoint=head.checkpoint if head is not None else None,
                old_primary_final_snapshot_digest=None,
                old_primary_final_head=head,
                old_primary_final_snapshot_ref=sref,
                signature_b64=sig,
            )

        expected = {
            "vault_id",
            "from_slot_id",
            "to_slot_id",
            "from_term",
            "to_term",
            "prev_roster_digest",
            "old_primary_status",
            "old_primary_final_checkpoint",
            "old_primary_final_snapshot_digest",
            "signature_b64",
        }
        if set(data.keys()) != expected:
            raise S3TrustError("Unexpected fields in HandoverAuth", code="INVALID_HANDOVER")
        vault_id = data["vault_id"]
        from_slot = data["from_slot_id"]
        to_slot = data["to_slot_id"]
        prev_dig = data["prev_roster_digest"]
        old_status = data["old_primary_status"]
        cp_raw = data["old_primary_final_checkpoint"]
        snap_raw = data["old_primary_final_snapshot_digest"]
        sig = data["signature_b64"]
        if (
            not isinstance(vault_id, str)
            or not isinstance(from_slot, str)
            or not isinstance(to_slot, str)
            or not isinstance(prev_dig, str)
            or not isinstance(old_status, str)
            or not isinstance(sig, str)
        ):
            raise S3TrustError("Invalid field types in HandoverAuth", code="INVALID_HANDOVER")
        if old_status not in ("retired", "revoked"):
            raise S3TrustError(
                "Invalid old_primary_status in HandoverAuth", code="INVALID_HANDOVER"
            )
        cp: CommitCheckpoint | None = None
        if cp_raw is not None:
            if not isinstance(cp_raw, Mapping):
                raise S3TrustError("Invalid checkpoint in HandoverAuth", code="INVALID_HANDOVER")
            cp = CommitCheckpoint.from_dict(cast(Mapping[str, object], cp_raw))
        snap_dig: Sha256Hex | None = None
        if snap_raw is not None:
            if not isinstance(snap_raw, str):
                raise S3TrustError(
                    "Invalid snapshot digest in HandoverAuth", code="INVALID_HANDOVER"
                )
            snap_dig = require_hex64(snap_raw, "old_primary_final_snapshot_digest")
        return cls(
            auth_version=1,
            vault_id=vault_id,
            from_slot_id=from_slot,
            to_slot_id=to_slot,
            from_term=require_strict_int(data["from_term"], "from_term"),
            to_term=require_strict_int(data["to_term"], "to_term"),
            prev_roster_digest=require_hex64(prev_dig, "prev_roster_digest"),
            old_primary_status=old_status,
            old_primary_final_checkpoint=cp,
            old_primary_final_snapshot_digest=snap_dig,
            signature_b64=sig,
        )


@dataclass(frozen=True, slots=True)
class RosterDeviceEntry:
    """Single immutable-identity device slot entry inside `device_roster.lpe` (supports Roster v2 & v3)."""

    slot_id: str
    instance_id: InstanceId
    role: SyncRole
    device_pubkey_b64: str
    status: RosterDeviceStatus
    cert: DeviceCert
    final_checkpoint: CommitCheckpoint | None = None
    final_snapshot_digest: Sha256Hex | None = None
    final_head: FrozenSlotHead | None = None
    final_snapshot_ref: SnapshotAuthorizedRef | None = None
    legacy_v2_final_snapshot_digest: Sha256Hex | None = None
    entry_format: Literal["v2", "v3"] = "v2"

    def __post_init__(self) -> None:
        require_hex32(self.slot_id, "entry.slot_id")
        require_identifier(str(self.instance_id), "entry.instance_id")
        if self.role not in VALID_SYNC_ROLES:
            raise S3TrustError(f"Invalid roster role: {self.role!r}", code="INVALID_ROSTER")
        decode_strict_base64(self.device_pubkey_b64, "entry.device_pubkey_b64", expected_len=32)
        if self.status not in VALID_ROSTER_STATUSES:
            raise S3TrustError(f"Invalid roster status: {self.status!r}", code="INVALID_ROSTER")
        if self.entry_format not in ("v2", "v3"):
            raise S3TrustError(
                f"Invalid entry_format: {self.entry_format!r}", code="INVALID_ROSTER"
            )
        if (
            self.cert.slot_id != self.slot_id
            or self.cert.instance_id != self.instance_id
            or self.cert.role != self.role
            or self.cert.device_pubkey_b64 != self.device_pubkey_b64
        ):
            raise S3TrustError(
                f"Roster entry {self.slot_id} mismatches embedded DeviceCert",
                code="INVALID_ROSTER",
            )
        if self.entry_format == "v2":
            if (
                self.final_head is not None
                or self.final_snapshot_ref is not None
                or self.legacy_v2_final_snapshot_digest is not None
            ):
                raise S3TrustError(
                    "Roster v2 entry must not carry v3 final_head/final_snapshot_ref/legacy_v2_final_snapshot_digest",
                    code="INVALID_ROSTER",
                )
            if self.status == "active" and (
                self.final_checkpoint is not None or self.final_snapshot_digest is not None
            ):
                raise S3TrustError(
                    "Active roster entry must not carry frozen final_checkpoint/final_snapshot_digest",
                    code="INVALID_ROSTER",
                )
            if self.status == "retired":
                if self.final_checkpoint is None:
                    raise S3TrustError(
                        "Retired roster entry must carry frozen final_checkpoint",
                        code="INVALID_ROSTER",
                    )
                if self.role == "windows_primary" and self.final_snapshot_digest is None:
                    raise S3TrustError(
                        "Retired primary slot must carry frozen final_snapshot_digest",
                        code="INVALID_ROSTER",
                    )
            if self.role != "windows_primary" and self.final_snapshot_digest is not None:
                raise S3TrustError(
                    "Non-primary slot must not carry final_snapshot_digest",
                    code="INVALID_ROSTER",
                )
            if self.final_snapshot_digest is not None:
                require_hex64(str(self.final_snapshot_digest), "entry.final_snapshot_digest")
        else:
            # Roster v3 entry invariants.
            if self.final_snapshot_digest is not None:
                raise S3TrustError(
                    "Roster v3 entry must use final_snapshot_ref or legacy_v2_final_snapshot_digest",
                    code="INVALID_ROSTER",
                )
            if self.final_head is not None:
                if (
                    self.final_checkpoint is not None
                    and self.final_checkpoint != self.final_head.checkpoint
                ):
                    raise S3TrustError(
                        "Roster v3 entry final_checkpoint mismatches final_head.checkpoint",
                        code="INVALID_ROSTER",
                    )
            elif self.final_checkpoint is not None:
                raise S3TrustError(
                    "Roster v3 entry requires final_head when final_checkpoint is provided",
                    code="INVALID_ROSTER",
                )
            if self.status == "active" and (
                self.final_head is not None
                or self.final_snapshot_ref is not None
                or self.legacy_v2_final_snapshot_digest is not None
            ):
                raise S3TrustError(
                    "Active v3 roster entry must not carry frozen head or snapshot refs",
                    code="INVALID_ROSTER",
                )
            if self.role != "windows_primary" and (
                self.final_snapshot_ref is not None
                or self.legacy_v2_final_snapshot_digest is not None
            ):
                raise S3TrustError(
                    "Non-primary v3 slot must not carry final_snapshot_ref or legacy_v2_final_snapshot_digest",
                    code="INVALID_ROSTER",
                )
            if (
                self.final_snapshot_ref is not None
                and self.legacy_v2_final_snapshot_digest is not None
            ):
                raise S3TrustError(
                    "final_snapshot_ref and legacy_v2_final_snapshot_digest are mutually exclusive",
                    code="INVALID_ROSTER",
                )
            if (
                self.final_snapshot_ref is not None
                and self.final_snapshot_ref.primary_term != self.cert.issued_term
            ):
                raise S3TrustError(
                    "final_snapshot_ref.primary_term must equal cert.issued_term",
                    code="INVALID_ROSTER",
                )
            if self.legacy_v2_final_snapshot_digest is not None:
                require_hex64(
                    str(self.legacy_v2_final_snapshot_digest),
                    "entry.legacy_v2_final_snapshot_digest",
                )
                # Legal ONLY with legacy_v2 head OR revoked primary with final_head=None (P1-03).
                if self.final_head is not None and self.final_head.proof_kind != "legacy_v2":
                    raise S3TrustError(
                        "legacy_v2_final_snapshot_digest forbidden with non-legacy_v2 final_head",
                        code="INVALID_ROSTER",
                    )
                if self.final_head is None and self.status != "revoked":
                    raise S3TrustError(
                        "legacy_v2_final_snapshot_digest without final_head is legal only on revoked primary",
                        code="INVALID_ROSTER",
                    )
            if self.status == "retired":
                if self.final_head is None or self.final_head.proof_kind not in (
                    "manifest_ticket",
                    "legacy_v2",
                ):
                    raise S3TrustError(
                        "Retired v3 entry requires manifest_ticket or legacy_v2 final_head",
                        code="INVALID_ROSTER",
                    )
                if self.role == "windows_primary":
                    if self.final_head.proof_kind == "manifest_ticket":
                        if self.final_snapshot_ref is None:
                            raise S3TrustError(
                                "Retired v3 windows_primary requires final_snapshot_ref",
                                code="INVALID_ROSTER",
                            )
                    elif self.legacy_v2_final_snapshot_digest is None:
                        raise S3TrustError(
                            "Retired legacy_v2 windows_primary requires legacy_v2_final_snapshot_digest",
                            code="INVALID_ROSTER",
                        )

    @property
    def effective_final_checkpoint(self) -> CommitCheckpoint | None:
        if self.entry_format == "v3":
            return self.final_head.checkpoint if self.final_head is not None else None
        return self.final_checkpoint

    @property
    def effective_final_snapshot_digest(self) -> Sha256Hex | None:
        if self.entry_format == "v3":
            if self.final_snapshot_ref is not None:
                return self.final_snapshot_ref.meta_digest
            return self.legacy_v2_final_snapshot_digest
        return self.final_snapshot_digest

    def to_dict(self) -> dict[str, object]:
        if self.entry_format == "v3":
            return {
                "cert": self.cert.to_dict(),
                "device_pubkey_b64": self.device_pubkey_b64,
                "final_head": self.final_head.to_dict() if self.final_head is not None else None,
                "final_snapshot_ref": (
                    self.final_snapshot_ref.to_dict()
                    if self.final_snapshot_ref is not None
                    else None
                ),
                "instance_id": str(self.instance_id),
                "legacy_v2_final_snapshot_digest": (
                    str(self.legacy_v2_final_snapshot_digest)
                    if self.legacy_v2_final_snapshot_digest is not None
                    else None
                ),
                "role": self.role,
                "slot_id": self.slot_id,
                "status": self.status,
            }
        return {
            "cert": self.cert.to_dict(),
            "device_pubkey_b64": self.device_pubkey_b64,
            "final_checkpoint": (
                self.final_checkpoint.to_dict() if self.final_checkpoint is not None else None
            ),
            "final_snapshot_digest": (
                str(self.final_snapshot_digest) if self.final_snapshot_digest is not None else None
            ),
            "instance_id": str(self.instance_id),
            "role": self.role,
            "slot_id": self.slot_id,
            "status": self.status,
        }

    @classmethod
    def from_dict(
        cls,
        data: Mapping[str, object],
        *,
        entry_format: Literal["v2", "v3"] = "v2",
    ) -> RosterDeviceEntry:
        if entry_format == "v3":
            expected_v3 = {
                "slot_id",
                "instance_id",
                "role",
                "device_pubkey_b64",
                "status",
                "cert",
                "final_head",
                "final_snapshot_ref",
                "legacy_v2_final_snapshot_digest",
            }
            if set(data.keys()) != expected_v3:
                raise S3TrustError(
                    "Unexpected fields in RosterDeviceEntry v3", code="INVALID_ROSTER"
                )
            slot_id = data["slot_id"]
            instance_id = data["instance_id"]
            role = data["role"]
            pub = data["device_pubkey_b64"]
            status = data["status"]
            cert_raw = data["cert"]
            fh_raw = data["final_head"]
            sref_raw = data["final_snapshot_ref"]
            leg_raw = data["legacy_v2_final_snapshot_digest"]
            if (
                not isinstance(slot_id, str)
                or not isinstance(instance_id, str)
                or not isinstance(role, str)
                or not isinstance(pub, str)
                or not isinstance(status, str)
                or not isinstance(cert_raw, Mapping)
                or role not in VALID_SYNC_ROLES
                or status not in VALID_ROSTER_STATUSES
            ):
                raise S3TrustError(
                    "Invalid field types in RosterDeviceEntry v3", code="INVALID_ROSTER"
                )
            fh: FrozenSlotHead | None = None
            if fh_raw is not None:
                if not isinstance(fh_raw, Mapping):
                    raise S3TrustError(
                        "Invalid final_head in RosterDeviceEntry v3", code="INVALID_ROSTER"
                    )
                fh = FrozenSlotHead.from_dict(cast(Mapping[str, object], fh_raw))
            sref: SnapshotAuthorizedRef | None = None
            if sref_raw is not None:
                if not isinstance(sref_raw, Mapping):
                    raise S3TrustError(
                        "Invalid final_snapshot_ref in RosterDeviceEntry v3", code="INVALID_ROSTER"
                    )
                sref = SnapshotAuthorizedRef.from_dict(cast(Mapping[str, object], sref_raw))
            leg: Sha256Hex | None = None
            if leg_raw is not None:
                if not isinstance(leg_raw, str):
                    raise S3TrustError(
                        "Invalid legacy_v2_final_snapshot_digest", code="INVALID_ROSTER"
                    )
                leg = require_hex64(leg_raw, "legacy_v2_final_snapshot_digest")
            return cls(
                slot_id=slot_id,
                instance_id=InstanceId(instance_id),
                role=cast(SyncRole, role),
                device_pubkey_b64=pub,
                status=cast(RosterDeviceStatus, status),
                cert=DeviceCert.from_dict(cast(Mapping[str, object], cert_raw)),
                final_checkpoint=fh.checkpoint if fh is not None else None,
                final_snapshot_digest=None,
                final_head=fh,
                final_snapshot_ref=sref,
                legacy_v2_final_snapshot_digest=leg,
                entry_format="v3",
            )

        expected = {
            "slot_id",
            "instance_id",
            "role",
            "device_pubkey_b64",
            "status",
            "cert",
            "final_checkpoint",
            "final_snapshot_digest",
        }
        if set(data.keys()) != expected:
            raise S3TrustError("Unexpected fields in RosterDeviceEntry", code="INVALID_ROSTER")
        slot_id = data["slot_id"]
        instance_id = data["instance_id"]
        role = data["role"]
        pub = data["device_pubkey_b64"]
        status = data["status"]
        cert_raw = data["cert"]
        cp_raw = data["final_checkpoint"]
        snap_raw = data["final_snapshot_digest"]
        if (
            not isinstance(slot_id, str)
            or not isinstance(instance_id, str)
            or not isinstance(role, str)
            or not isinstance(pub, str)
            or not isinstance(status, str)
            or not isinstance(cert_raw, Mapping)
        ):
            raise S3TrustError("Invalid field types in RosterDeviceEntry", code="INVALID_ROSTER")
        if role not in VALID_SYNC_ROLES or status not in VALID_ROSTER_STATUSES:
            raise S3TrustError("Invalid role or status in RosterDeviceEntry", code="INVALID_ROSTER")
        cp: CommitCheckpoint | None = None
        if cp_raw is not None:
            if not isinstance(cp_raw, Mapping):
                raise S3TrustError(
                    "Invalid final_checkpoint in RosterDeviceEntry", code="INVALID_ROSTER"
                )
            cp = CommitCheckpoint.from_dict(cast(Mapping[str, object], cp_raw))
        snap: Sha256Hex | None = None
        if snap_raw is not None:
            if not isinstance(snap_raw, str):
                raise S3TrustError(
                    "Invalid final_snapshot_digest in RosterDeviceEntry", code="INVALID_ROSTER"
                )
            snap = require_hex64(snap_raw, "final_snapshot_digest")
        return cls(
            slot_id=slot_id,
            instance_id=InstanceId(instance_id),
            role=cast(SyncRole, role),
            device_pubkey_b64=pub,
            status=cast(RosterDeviceStatus, status),
            cert=DeviceCert.from_dict(cast(Mapping[str, object], cert_raw)),
            final_checkpoint=cp,
            final_snapshot_digest=snap,
            entry_format="v2",
        )


@dataclass(frozen=True, slots=True)
class DeviceRoster:
    """Admin-signed device roster payload carried inside `device_roster.lpe` & `rosters/gen-*.lpe`."""

    format: str
    vault_id: str
    protocol_version: int
    schema_version: int
    registered_tables_hash: Sha256Hex
    roster_generation: int
    prev_roster_digest: Sha256Hex | None
    primary_term: int
    active_primary_slot_id: str
    devices: tuple[RosterDeviceEntry, ...]
    handover_auth: HandoverAuth | None = None

    def __post_init__(self) -> None:
        if self.format not in VALID_ROSTER_FORMATS:
            raise S3TrustError(f"Unsupported roster format: {self.format!r}", code="INVALID_ROSTER")
        expected_entry_fmt: Literal["v2", "v3"] = (
            "v3" if self.format == S3_ROSTER_FORMAT_V3 else "v2"
        )
        require_hex32(self.vault_id, "roster.vault_id")
        pv = require_strict_int(self.protocol_version, "roster.protocol_version")
        sv = require_strict_int(self.schema_version, "roster.schema_version")
        if pv < 1 or sv < 1:
            raise S3TrustError("Roster versions must be >= 1", code="INVALID_ROSTER")
        require_hex64(str(self.registered_tables_hash), "roster.registered_tables_hash")
        gen = require_strict_int(self.roster_generation, "roster.roster_generation")
        if gen < 1:
            raise S3TrustError("roster_generation must be >= 1", code="INVALID_ROSTER")
        if gen == 1 and self.prev_roster_digest is not None:
            raise S3TrustError(
                "Genesis roster (generation=1) must have prev_roster_digest=None",
                code="INVALID_ROSTER",
            )
        if gen > 1 and self.prev_roster_digest is None:
            raise S3TrustError(
                "Non-genesis roster (generation>1) must carry prev_roster_digest",
                code="INVALID_ROSTER",
            )
        if self.prev_roster_digest is not None:
            require_hex64(str(self.prev_roster_digest), "roster.prev_roster_digest")
        pt = require_strict_int(self.primary_term, "roster.primary_term")
        if pt < 1:
            raise S3TrustError("primary_term must be >= 1", code="INVALID_ROSTER")
        require_hex32(self.active_primary_slot_id, "roster.active_primary_slot_id")
        if not self.devices:
            raise S3TrustError("Roster devices must be non-empty", code="INVALID_ROSTER")
        if self.handover_auth is not None:
            expected_ho_ver = 2 if expected_entry_fmt == "v3" else 1
            if self.handover_auth.auth_version != expected_ho_ver:
                raise S3TrustError(
                    f"Roster {self.format} requires HandoverAuth v{expected_ho_ver}",
                    code="INVALID_ROSTER",
                )

        seen_slots: set[str] = set()
        seen_pubkeys: set[str] = set()
        active_primaries: list[RosterDeviceEntry] = []
        for entry in self.devices:
            if entry.entry_format != expected_entry_fmt:
                raise S3TrustError(
                    f"Roster {self.format} entry {entry.slot_id} has mismatched format {entry.entry_format}",
                    code="INVALID_ROSTER",
                )
            if entry.cert.vault_id != self.vault_id:
                raise S3TrustError("DeviceCert vault_id mismatches roster", code="INVALID_ROSTER")
            if entry.slot_id in seen_slots:
                raise S3TrustError(
                    f"Duplicate slot_id in roster: {entry.slot_id}", code="INVALID_ROSTER"
                )
            seen_slots.add(entry.slot_id)
            if entry.device_pubkey_b64 in seen_pubkeys:
                raise S3TrustError(
                    "Duplicate device_pubkey_b64 across roster slots is forbidden",
                    code="INVALID_ROSTER",
                )
            seen_pubkeys.add(entry.device_pubkey_b64)
            if entry.status == "active" and entry.role == "windows_primary":
                active_primaries.append(entry)

        if len(active_primaries) != 1:
            raise S3TrustError(
                f"Roster must have exactly 1 active windows_primary slot, found {len(active_primaries)}",
                code="INVALID_ROSTER",
            )
        active_primary = active_primaries[0]
        if active_primary.slot_id != self.active_primary_slot_id:
            raise S3TrustError(
                "active_primary_slot_id does not match the unique active windows_primary slot",
                code="INVALID_ROSTER",
            )
        if active_primary.cert.issued_term != self.primary_term:
            raise S3TrustError(
                f"Active primary cert issued_term ({active_primary.cert.issued_term}) "
                f"must equal roster primary_term ({self.primary_term})",
                code="INVALID_ROSTER",
            )

    @property
    def is_v3(self) -> bool:
        return self.format == S3_ROSTER_FORMAT_V3

    def device_by_slot(self, slot_id: str) -> RosterDeviceEntry | None:
        for entry in self.devices:
            if entry.slot_id == slot_id:
                return entry
        return None

    def to_dict(self) -> dict[str, object]:
        sorted_devices = sorted(self.devices, key=lambda d: d.slot_id)
        return {
            "active_primary_slot_id": self.active_primary_slot_id,
            "devices": [d.to_dict() for d in sorted_devices],
            "format": self.format,
            "handover_auth": self.handover_auth.to_dict()
            if self.handover_auth is not None
            else None,
            "prev_roster_digest": (
                str(self.prev_roster_digest) if self.prev_roster_digest is not None else None
            ),
            "primary_term": self.primary_term,
            "protocol_version": self.protocol_version,
            "registered_tables_hash": str(self.registered_tables_hash),
            "roster_generation": self.roster_generation,
            "schema_version": self.schema_version,
            "vault_id": self.vault_id,
        }

    def to_canonical_bytes(self) -> bytes:
        return canonical_json_value(self.to_dict()).encode("utf-8")

    @classmethod
    def from_bytes(cls, raw: bytes) -> DeviceRoster:
        data = parse_strict_control_json(raw)
        return cls.from_dict(data)

    @classmethod
    def from_dict(cls, data: Mapping[str, object]) -> DeviceRoster:
        expected = {
            "format",
            "vault_id",
            "protocol_version",
            "schema_version",
            "registered_tables_hash",
            "roster_generation",
            "prev_roster_digest",
            "primary_term",
            "active_primary_slot_id",
            "devices",
            "handover_auth",
        }
        if set(data.keys()) != expected:
            raise S3TrustError("Unexpected fields in DeviceRoster", code="INVALID_ROSTER")
        fmt = data["format"]
        vault_id = data["vault_id"]
        rth = data["registered_tables_hash"]
        prev_dig = data["prev_roster_digest"]
        active_primary = data["active_primary_slot_id"]
        devs_raw = data["devices"]
        ho_raw = data["handover_auth"]
        if (
            not isinstance(fmt, str)
            or fmt not in VALID_ROSTER_FORMATS
            or not isinstance(vault_id, str)
            or not isinstance(rth, str)
            or not isinstance(active_primary, str)
            or not isinstance(devs_raw, list)
        ):
            raise S3TrustError("Invalid field types in DeviceRoster", code="INVALID_ROSTER")
        entry_fmt: Literal["v2", "v3"] = "v3" if fmt == S3_ROSTER_FORMAT_V3 else "v2"
        prev_digest_val: Sha256Hex | None = None
        if prev_dig is not None:
            if not isinstance(prev_dig, str):
                raise S3TrustError(
                    "Invalid prev_roster_digest in DeviceRoster", code="INVALID_ROSTER"
                )
            prev_digest_val = require_hex64(prev_dig, "prev_roster_digest")
        devices: list[RosterDeviceEntry] = []
        for item in cast(list[object], devs_raw):
            if not isinstance(item, Mapping):
                raise S3TrustError("Invalid device entry in DeviceRoster", code="INVALID_ROSTER")
            devices.append(
                RosterDeviceEntry.from_dict(
                    cast(Mapping[str, object], item),
                    entry_format=entry_fmt,
                )
            )
        handover: HandoverAuth | None = None
        if ho_raw is not None:
            if not isinstance(ho_raw, Mapping):
                raise S3TrustError("Invalid handover_auth in DeviceRoster", code="INVALID_ROSTER")
            handover = HandoverAuth.from_dict(cast(Mapping[str, object], ho_raw))
        return cls(
            format=fmt,
            vault_id=vault_id,
            protocol_version=require_strict_int(data["protocol_version"], "protocol_version"),
            schema_version=require_strict_int(data["schema_version"], "schema_version"),
            registered_tables_hash=require_hex64(rth, "registered_tables_hash"),
            roster_generation=require_strict_int(data["roster_generation"], "roster_generation"),
            prev_roster_digest=prev_digest_val,
            primary_term=require_strict_int(data["primary_term"], "primary_term"),
            active_primary_slot_id=active_primary,
            devices=tuple(devices),
            handover_auth=handover,
        )


@dataclass(frozen=True, slots=True)
class RosterCheckpoint:
    """Persisted local anti-rollback checkpoint retaining full verified previous DeviceRoster."""

    vault_id: str
    roster_generation: int
    roster_digest: Sha256Hex
    primary_term: int
    active_primary_slot_id: str
    verified_roster: DeviceRoster

    def __post_init__(self) -> None:
        require_hex32(self.vault_id, "checkpoint.vault_id")
        require_hex64(str(self.roster_digest), "checkpoint.roster_digest")
        if (
            self.verified_roster.vault_id != self.vault_id
            or self.verified_roster.roster_generation != self.roster_generation
            or self.verified_roster.primary_term != self.primary_term
            or self.verified_roster.active_primary_slot_id != self.active_primary_slot_id
        ):
            raise S3TrustError(
                "RosterCheckpoint summary fields mismatch embedded verified_roster",
                code="INVALID_ROSTER_CHECKPOINT",
            )


@dataclass(frozen=True, slots=True)
class SnapshotPartRef:
    """Authenticated reference to one ordered snapshot part binding both ciphertext & plaintext digests."""

    index: int
    rel_key: str
    plain_size: int
    plain_sha256: Sha256Hex
    ciphertext_size: int
    ciphertext_sha256: Sha256Hex

    def __post_init__(self) -> None:
        idx = require_strict_int(self.index, "part.index")
        if idx < 0:
            raise S3TrustError("part.index must be >= 0", code="INVALID_SNAPSHOT_META")
        validate_rel_key(self.rel_key)
        ps = require_strict_int(self.plain_size, "part.plain_size")
        cs = require_strict_int(self.ciphertext_size, "part.ciphertext_size")
        if ps < 0 or cs < LPE2_MIN_ENVELOPE_LEN or cs > LPE2_MAX_ENVELOPE_LEN:
            raise S3TrustError("part sizes out of valid LPE2 range", code="INVALID_SNAPSHOT_META")
        require_hex64(str(self.plain_sha256), "part.plain_sha256")
        require_hex64(str(self.ciphertext_sha256), "part.ciphertext_sha256")

    def to_dict(self) -> dict[str, object]:
        return {
            "ciphertext_sha256": str(self.ciphertext_sha256),
            "ciphertext_size": self.ciphertext_size,
            "index": self.index,
            "plain_sha256": str(self.plain_sha256),
            "plain_size": self.plain_size,
            "rel_key": self.rel_key,
        }

    @classmethod
    def from_dict(cls, data: Mapping[str, object]) -> SnapshotPartRef:
        expected = {
            "index",
            "rel_key",
            "plain_size",
            "plain_sha256",
            "ciphertext_size",
            "ciphertext_sha256",
        }
        if set(data.keys()) != expected:
            raise S3TrustError("Unexpected fields in SnapshotPartRef", code="INVALID_SNAPSHOT_META")
        rel_key = data["rel_key"]
        p_sha = data["plain_sha256"]
        c_sha = data["ciphertext_sha256"]
        if not isinstance(rel_key, str) or not isinstance(p_sha, str) or not isinstance(c_sha, str):
            raise S3TrustError(
                "Invalid field types in SnapshotPartRef", code="INVALID_SNAPSHOT_META"
            )
        return cls(
            index=require_strict_int(data["index"], "index"),
            rel_key=rel_key,
            plain_size=require_strict_int(data["plain_size"], "plain_size"),
            plain_sha256=require_hex64(p_sha, "plain_sha256"),
            ciphertext_size=require_strict_int(data["ciphertext_size"], "ciphertext_size"),
            ciphertext_sha256=require_hex64(c_sha, "ciphertext_sha256"),
        )


@dataclass(frozen=True, slots=True)
class SnapshotLatestPointer:
    """Term-isolated latest snapshot pointer payload inside `snapshots/terms/<term>/latest.lpe`."""

    vault_id: str
    protocol_version: int
    schema_version: int
    registered_tables_hash: Sha256Hex
    primary_term: int
    snapshot_id: str
    meta_digest: Sha256Hex

    def __post_init__(self) -> None:
        require_hex32(self.vault_id, "latest.vault_id")
        require_strict_int(self.protocol_version, "latest.protocol_version")
        require_strict_int(self.schema_version, "latest.schema_version")
        require_hex64(str(self.registered_tables_hash), "latest.registered_tables_hash")
        if require_strict_int(self.primary_term, "latest.primary_term") < 1:
            raise S3TrustError("latest.primary_term must be >= 1", code="INVALID_SNAPSHOT_LATEST")
        require_identifier(self.snapshot_id, "latest.snapshot_id")
        require_hex64(str(self.meta_digest), "latest.meta_digest")

    def to_dict(self) -> dict[str, object]:
        return {
            "meta_digest": str(self.meta_digest),
            "primary_term": self.primary_term,
            "protocol_version": self.protocol_version,
            "registered_tables_hash": str(self.registered_tables_hash),
            "schema_version": self.schema_version,
            "snapshot_id": self.snapshot_id,
            "vault_id": self.vault_id,
        }

    def to_canonical_bytes(self) -> bytes:
        return canonical_json_value(self.to_dict()).encode("utf-8")

    @classmethod
    def from_bytes(cls, raw: bytes) -> SnapshotLatestPointer:
        data = parse_strict_control_json(raw)
        expected = {
            "vault_id",
            "protocol_version",
            "schema_version",
            "registered_tables_hash",
            "primary_term",
            "snapshot_id",
            "meta_digest",
        }
        if set(data.keys()) != expected:
            raise S3TrustError(
                "Unexpected fields in SnapshotLatestPointer", code="INVALID_SNAPSHOT_LATEST"
            )
        vault_id = data["vault_id"]
        rth = data["registered_tables_hash"]
        sid = data["snapshot_id"]
        md = data["meta_digest"]
        if (
            not isinstance(vault_id, str)
            or not isinstance(rth, str)
            or not isinstance(sid, str)
            or not isinstance(md, str)
        ):
            raise S3TrustError(
                "Invalid field types in SnapshotLatestPointer", code="INVALID_SNAPSHOT_LATEST"
            )
        return cls(
            vault_id=vault_id,
            protocol_version=require_strict_int(data["protocol_version"], "protocol_version"),
            schema_version=require_strict_int(data["schema_version"], "schema_version"),
            registered_tables_hash=require_hex64(rth, "registered_tables_hash"),
            primary_term=require_strict_int(data["primary_term"], "primary_term"),
            snapshot_id=sid,
            meta_digest=require_hex64(md, "meta_digest"),
        )


@dataclass(frozen=True, slots=True)
class SnapshotCoveredCheckpoint:
    """Per-slot covered commit-chain head bound inside `SnapshotMeta` v2."""

    slot_id: str
    instance_id: InstanceId
    role: SyncRole
    head_kind: SnapshotCoveredHeadKind
    manifest_generation: int
    manifest_digest: Sha256Hex | None
    through_seq: int
    commit_id: str | None
    commit_digest: Sha256Hex | None
    device_name: str | None = None
    proof_kind: FrozenHeadProofKind | None = None

    def __post_init__(self) -> None:
        require_hex32(self.slot_id, "covered.slot_id")
        require_identifier(str(self.instance_id), "covered.instance_id")
        if self.role not in VALID_SYNC_ROLES:
            raise S3TrustError(f"Invalid covered role: {self.role!r}", code="INVALID_SNAPSHOT_META")
        if self.head_kind not in VALID_SNAPSHOT_COVERED_HEAD_KINDS:
            raise S3TrustError(
                f"Invalid covered head_kind: {self.head_kind!r}", code="INVALID_SNAPSHOT_META"
            )
        gen = require_strict_int(self.manifest_generation, "covered.manifest_generation")
        seq = require_strict_int(self.through_seq, "covered.through_seq")
        require_sqlite_non_neg_int(gen, "covered.manifest_generation")
        require_sqlite_non_neg_int(seq, "covered.through_seq")
        if seq == 0:
            if self.commit_id is not None or self.commit_digest is not None:
                raise S3TrustError(
                    "covered checkpoint with seq=0 must have null commit_id & commit_digest",
                    code="INVALID_SNAPSHOT_META",
                )
        else:
            if self.commit_id is None or self.commit_digest is None:
                raise S3TrustError(
                    "covered checkpoint with seq>=1 requires commit_id & commit_digest",
                    code="INVALID_SNAPSHOT_META",
                )
            require_identifier(self.commit_id, "covered.commit_id")
            require_hex64(str(self.commit_digest), "covered.commit_digest")

        if self.device_name is not None and not self.device_name.strip():
            raise S3TrustError(
                "covered.device_name must be non-empty when set", code="INVALID_SNAPSHOT_META"
            )

        if self.head_kind == "none":
            if (
                gen != 0
                or self.manifest_digest is not None
                or seq != 0
                or self.proof_kind is not None
            ):
                raise S3TrustError(
                    "covered head_kind='none' must have gen=0, manifest_digest=None, seq=0, proof_kind=None",
                    code="INVALID_SNAPSHOT_META",
                )
        elif self.head_kind == "manifest":
            if gen < 1 or self.manifest_digest is None or self.proof_kind is not None:
                raise S3TrustError(
                    "covered head_kind='manifest' requires gen>=1, manifest_digest!=None, proof_kind=None",
                    code="INVALID_SNAPSHOT_META",
                )
            require_hex64(str(self.manifest_digest), "covered.manifest_digest")
        else:  # final_checkpoint
            if gen == 0:
                if self.manifest_digest is not None:
                    raise S3TrustError(
                        "covered final_checkpoint with gen=0 must have manifest_digest=None",
                        code="INVALID_SNAPSHOT_META",
                    )
            else:
                if self.manifest_digest is None:
                    raise S3TrustError(
                        "covered final_checkpoint with gen>=1 requires manifest_digest",
                        code="INVALID_SNAPSHOT_META",
                    )
                require_hex64(str(self.manifest_digest), "covered.manifest_digest")
            if self.proof_kind is not None and self.proof_kind not in VALID_FROZEN_HEAD_PROOF_KINDS:
                raise S3TrustError(
                    f"Invalid covered proof_kind {self.proof_kind!r}",
                    code="INVALID_SNAPSHOT_META",
                )

    def to_dict(self) -> dict[str, object]:
        return {
            "commit_digest": str(self.commit_digest) if self.commit_digest is not None else None,
            "commit_id": self.commit_id,
            "device_name": self.device_name,
            "head_kind": self.head_kind,
            "instance_id": str(self.instance_id),
            "manifest_digest": (
                str(self.manifest_digest) if self.manifest_digest is not None else None
            ),
            "manifest_generation": self.manifest_generation,
            "proof_kind": self.proof_kind,
            "role": self.role,
            "slot_id": self.slot_id,
            "through_seq": self.through_seq,
        }

    @classmethod
    def from_dict(cls, data: Mapping[str, object]) -> SnapshotCoveredCheckpoint:
        expected = {
            "slot_id",
            "instance_id",
            "role",
            "head_kind",
            "manifest_generation",
            "manifest_digest",
            "through_seq",
            "commit_id",
            "commit_digest",
            "device_name",
            "proof_kind",
        }
        if set(data.keys()) != expected:
            raise S3TrustError(
                "Unexpected fields in SnapshotCoveredCheckpoint", code="INVALID_SNAPSHOT_META"
            )
        sid = data["slot_id"]
        inst = data["instance_id"]
        role = data["role"]
        hk = data["head_kind"]
        mdig = data["manifest_digest"]
        cid = data["commit_id"]
        cdig = data["commit_digest"]
        dname = data["device_name"]
        pk = data["proof_kind"]
        if (
            not isinstance(sid, str)
            or not isinstance(inst, str)
            or not isinstance(role, str)
            or role not in VALID_SYNC_ROLES
            or not isinstance(hk, str)
            or hk not in VALID_SNAPSHOT_COVERED_HEAD_KINDS
            or (mdig is not None and not isinstance(mdig, str))
            or (cid is not None and not isinstance(cid, str))
            or (cdig is not None and not isinstance(cdig, str))
            or (dname is not None and not isinstance(dname, str))
            or (pk is not None and not isinstance(pk, str))
        ):
            raise S3TrustError(
                "Invalid field types in SnapshotCoveredCheckpoint", code="INVALID_SNAPSHOT_META"
            )
        return cls(
            slot_id=sid,
            instance_id=InstanceId(inst),
            role=cast(SyncRole, role),
            head_kind=cast(SnapshotCoveredHeadKind, hk),
            manifest_generation=require_strict_int(
                data["manifest_generation"], "manifest_generation"
            ),
            manifest_digest=require_hex64(mdig, "manifest_digest") if mdig is not None else None,
            through_seq=require_strict_int(data["through_seq"], "through_seq"),
            commit_id=cid,
            commit_digest=require_hex64(cdig, "commit_digest") if cdig is not None else None,
            device_name=dname,
            proof_kind=cast(FrozenHeadProofKind, pk) if pk is not None else None,
        )


@dataclass(frozen=True, slots=True)
class SnapshotRequiredBlob:
    """Physical deduplicated blob entry carried inside snapshot parts and digested into SnapshotMeta."""

    partition: Literal["media", "session_snapshot"]
    sha256: Sha256Hex
    size_bytes: int

    def __post_init__(self) -> None:
        if self.partition not in ("media", "session_snapshot"):
            raise S3TrustError(
                f"Invalid snapshot blob partition: {self.partition!r}", code="INVALID_SNAPSHOT_PART"
            )
        require_hex64(str(self.sha256), "snapshot_blob.sha256")
        require_sqlite_non_neg_int(self.size_bytes, "snapshot_blob.size_bytes")

    def to_dict(self) -> dict[str, object]:
        return {
            "partition": self.partition,
            "sha256": str(self.sha256),
            "size_bytes": self.size_bytes,
        }

    @classmethod
    def from_dict(cls, data: Mapping[str, object]) -> SnapshotRequiredBlob:
        if set(data.keys()) != {"partition", "sha256", "size_bytes"}:
            raise S3TrustError(
                "Unexpected fields in SnapshotRequiredBlob", code="INVALID_SNAPSHOT_PART"
            )
        part = data["partition"]
        sha = data["sha256"]
        if part not in ("media", "session_snapshot") or not isinstance(sha, str):
            raise S3TrustError(
                "Invalid field types in SnapshotRequiredBlob", code="INVALID_SNAPSHOT_PART"
            )
        return cls(
            partition=part,
            sha256=require_hex64(sha, "sha256"),
            size_bytes=require_strict_int(data["size_bytes"], "size_bytes"),
        )


def compute_snapshot_required_blobs_digest(blobs: Sequence[SnapshotRequiredBlob]) -> Sha256Hex:
    """Canonical SHA-256 of sorted physical SnapshotRequiredBlob list (distinct from business ref_version digest)."""
    ordered = sorted(blobs, key=lambda b: (b.partition, str(b.sha256)))
    return sha256_bytes(canonical_json_value([b.to_dict() for b in ordered]).encode("utf-8"))


_DEFAULT_SNAPSHOT_CREATED_AT = UtcTimestamp("2000-01-01T00:00:00.000000Z")
_DEFAULT_SNAPSHOT_INSTANCE_ID = InstanceId("win#000000000000")
_DEFAULT_ZERO_SHA256 = Sha256Hex("0" * 64)
_DEFAULT_EMPTY_BLOBS_DIGEST = Sha256Hex(
    "4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"  # sha256("[]")
)


@dataclass(frozen=True, slots=True)
class SnapshotMeta:
    """Authenticated snapshot manifest inside `snapshots/terms/<term>/<snapshot_id>/meta.lpe` (v2)."""

    vault_id: str
    protocol_version: int
    schema_version: int
    registered_tables_hash: Sha256Hex
    primary_term: int
    snapshot_id: str
    part_count: int
    parts: tuple[SnapshotPartRef, ...]
    format: str = S3_SNAPSHOT_META_FORMAT
    registered_tables: tuple[str, ...] = ()
    created_at: UtcTimestamp = _DEFAULT_SNAPSHOT_CREATED_AT
    created_by_slot_id: str = "0" * 32
    created_by_instance_id: InstanceId = _DEFAULT_SNAPSHOT_INSTANCE_ID
    roster_generation: int = 1
    roster_digest: Sha256Hex = _DEFAULT_ZERO_SHA256
    prev_snapshot_ref: SnapshotAuthorizedRef | None = None
    covered_checkpoints: tuple[SnapshotCoveredCheckpoint, ...] = ()
    required_blobs_digest: Sha256Hex = _DEFAULT_EMPTY_BLOBS_DIGEST
    required_blob_count: int = 0
    total_row_count: int = 0
    accepted_mobile_type_creations_count: int = 0

    def __post_init__(self) -> None:
        if self.format != S3_SNAPSHOT_META_FORMAT:
            raise S3TrustError(
                f"Unsupported SnapshotMeta format: {self.format!r}", code="INVALID_SNAPSHOT_META"
            )
        require_hex32(self.vault_id, "meta.vault_id")
        require_strict_int(self.protocol_version, "meta.protocol_version")
        require_strict_int(self.schema_version, "meta.schema_version")
        require_hex64(str(self.registered_tables_hash), "meta.registered_tables_hash")
        if self.registered_tables:
            expected_rth = sha256_bytes(
                compute_registered_tables_hash_input(self.registered_tables)
            )
            if expected_rth != self.registered_tables_hash:
                raise S3TrustError(
                    "SnapshotMeta registered_tables does not match registered_tables_hash",
                    code="INVALID_SNAPSHOT_META",
                )
            sorted_tbls = tuple(sorted(self.registered_tables, key=lambda s: s.encode("utf-8")))
            if tuple(self.registered_tables) != sorted_tbls:
                raise S3TrustError(
                    "SnapshotMeta registered_tables must be canonically sorted",
                    code="INVALID_SNAPSHOT_META",
                )
        pt = require_strict_int(self.primary_term, "meta.primary_term")
        if pt < 1:
            raise S3TrustError("meta.primary_term must be >= 1", code="INVALID_SNAPSHOT_META")
        require_identifier(self.snapshot_id, "meta.snapshot_id")
        parse_utc_us(self.created_at)
        if self.created_by_slot_id != "0" * 32:
            require_hex32(self.created_by_slot_id, "meta.created_by_slot_id")
        require_identifier(str(self.created_by_instance_id), "meta.created_by_instance_id")
        rg = require_strict_int(self.roster_generation, "meta.roster_generation")
        if rg < 1:
            raise S3TrustError("meta.roster_generation must be >= 1", code="INVALID_SNAPSHOT_META")
        require_hex64(str(self.roster_digest), "meta.roster_digest")
        if self.prev_snapshot_ref is not None and self.prev_snapshot_ref.primary_term > pt:
            raise S3TrustError(
                "meta.prev_snapshot_ref.primary_term exceeds meta.primary_term",
                code="INVALID_SNAPSHOT_META",
            )
        prev_slot: str | None = None
        for cp in self.covered_checkpoints:
            if prev_slot is not None and cp.slot_id <= prev_slot:
                raise S3TrustError(
                    "meta.covered_checkpoints must be strictly sorted by unique slot_id",
                    code="INVALID_SNAPSHOT_META",
                )
            prev_slot = cp.slot_id
        require_hex64(str(self.required_blobs_digest), "meta.required_blobs_digest")
        require_sqlite_non_neg_int(self.required_blob_count, "meta.required_blob_count")
        require_sqlite_non_neg_int(self.total_row_count, "meta.total_row_count")
        require_sqlite_non_neg_int(
            self.accepted_mobile_type_creations_count, "meta.accepted_mobile_type_creations_count"
        )
        pc = require_strict_int(self.part_count, "meta.part_count")
        if pc < 1 or pc > S3_SNAPSHOT_MAX_PARTS or len(self.parts) != pc:
            raise S3TrustError(
                f"SnapshotMeta part_count ({pc}) invalid or mismatches parts length ({len(self.parts)})",
                code="INVALID_SNAPSHOT_META",
            )
        total_plain = 0
        for expected_idx, part in enumerate(self.parts):
            expected_key = snapshot_part_rel_key(pt, self.snapshot_id, expected_idx)
            if part.index != expected_idx or part.rel_key != expected_key:
                raise S3TrustError(
                    f"SnapshotPartRef at position {expected_idx} has mismatched index/rel_key",
                    code="INVALID_SNAPSHOT_META",
                )
            if part.plain_size > S3_SNAPSHOT_PART_MAX_PLAIN_BYTES:
                raise S3TrustError(
                    f"SnapshotPartRef {expected_idx} plain_size exceeds hard ceiling",
                    code="INVALID_SNAPSHOT_META",
                )
            total_plain += part.plain_size
        if total_plain > S3_SNAPSHOT_MAX_TOTAL_PLAIN_BYTES:
            raise S3TrustError(
                f"Snapshot total plaintext size {total_plain} exceeds {S3_SNAPSHOT_MAX_TOTAL_PLAIN_BYTES}",
                code="SNAPSHOT_TOO_LARGE",
            )

    def covered_by_slot(self, slot_id: str) -> SnapshotCoveredCheckpoint | None:
        for cp in self.covered_checkpoints:
            if cp.slot_id == slot_id:
                return cp
        return None

    def to_dict(self) -> dict[str, object]:
        return {
            "accepted_mobile_type_creations_count": self.accepted_mobile_type_creations_count,
            "covered_checkpoints": [c.to_dict() for c in self.covered_checkpoints],
            "created_at": str(self.created_at),
            "created_by_instance_id": str(self.created_by_instance_id),
            "created_by_slot_id": self.created_by_slot_id,
            "format": self.format,
            "part_count": self.part_count,
            "parts": [p.to_dict() for p in self.parts],
            "prev_snapshot_ref": (
                self.prev_snapshot_ref.to_dict() if self.prev_snapshot_ref is not None else None
            ),
            "primary_term": self.primary_term,
            "protocol_version": self.protocol_version,
            "registered_tables": list(self.registered_tables),
            "registered_tables_hash": str(self.registered_tables_hash),
            "required_blob_count": self.required_blob_count,
            "required_blobs_digest": str(self.required_blobs_digest),
            "roster_digest": str(self.roster_digest),
            "roster_generation": self.roster_generation,
            "schema_version": self.schema_version,
            "snapshot_id": self.snapshot_id,
            "total_row_count": self.total_row_count,
            "vault_id": self.vault_id,
        }

    def to_canonical_bytes(self) -> bytes:
        return canonical_json_value(self.to_dict()).encode("utf-8")

    @classmethod
    def from_bytes(cls, raw: bytes) -> SnapshotMeta:
        data = parse_strict_control_json(raw)
        expected = {
            "format",
            "vault_id",
            "protocol_version",
            "schema_version",
            "registered_tables",
            "registered_tables_hash",
            "primary_term",
            "snapshot_id",
            "created_at",
            "created_by_slot_id",
            "created_by_instance_id",
            "roster_generation",
            "roster_digest",
            "prev_snapshot_ref",
            "covered_checkpoints",
            "required_blobs_digest",
            "required_blob_count",
            "total_row_count",
            "accepted_mobile_type_creations_count",
            "part_count",
            "parts",
        }
        if set(data.keys()) != expected:
            raise S3TrustError("Unexpected fields in SnapshotMeta", code="INVALID_SNAPSHOT_META")
        fmt = data["format"]
        vault_id = data["vault_id"]
        rtbls_raw = data["registered_tables"]
        rth = data["registered_tables_hash"]
        sid = data["snapshot_id"]
        cat = data["created_at"]
        cbs = data["created_by_slot_id"]
        cbi = data["created_by_instance_id"]
        rdig = data["roster_digest"]
        pref_raw = data["prev_snapshot_ref"]
        cov_raw = data["covered_checkpoints"]
        rbd = data["required_blobs_digest"]
        parts_raw = data["parts"]
        if (
            not isinstance(fmt, str)
            or not isinstance(vault_id, str)
            or not isinstance(rtbls_raw, list)
            or not isinstance(rth, str)
            or not isinstance(sid, str)
            or not isinstance(cat, str)
            or not isinstance(cbs, str)
            or not isinstance(cbi, str)
            or not isinstance(rdig, str)
            or not isinstance(cov_raw, list)
            or not isinstance(rbd, str)
            or not isinstance(parts_raw, list)
        ):
            raise S3TrustError("Invalid field types in SnapshotMeta", code="INVALID_SNAPSHOT_META")
        rtbls: list[str] = []
        for item in cast(list[object], rtbls_raw):
            if not isinstance(item, str):
                raise S3TrustError(
                    "Invalid registered_tables entry in SnapshotMeta", code="INVALID_SNAPSHOT_META"
                )
            rtbls.append(item)
        pref: SnapshotAuthorizedRef | None = None
        if pref_raw is not None:
            if not isinstance(pref_raw, Mapping):
                raise S3TrustError(
                    "Invalid prev_snapshot_ref in SnapshotMeta", code="INVALID_SNAPSHOT_META"
                )
            pref = SnapshotAuthorizedRef.from_dict(cast(Mapping[str, object], pref_raw))
        covered: list[SnapshotCoveredCheckpoint] = []
        for item in cast(list[object], cov_raw):
            if not isinstance(item, Mapping):
                raise S3TrustError("Invalid covered_checkpoint entry", code="INVALID_SNAPSHOT_META")
            covered.append(SnapshotCoveredCheckpoint.from_dict(cast(Mapping[str, object], item)))
        parts: list[SnapshotPartRef] = []
        for item in cast(list[object], parts_raw):
            if not isinstance(item, Mapping):
                raise S3TrustError(
                    "Invalid part entry in SnapshotMeta", code="INVALID_SNAPSHOT_META"
                )
            parts.append(SnapshotPartRef.from_dict(cast(Mapping[str, object], item)))
        return cls(
            format=fmt,
            vault_id=vault_id,
            protocol_version=require_strict_int(data["protocol_version"], "protocol_version"),
            schema_version=require_strict_int(data["schema_version"], "schema_version"),
            registered_tables=tuple(rtbls),
            registered_tables_hash=require_hex64(rth, "registered_tables_hash"),
            primary_term=require_strict_int(data["primary_term"], "primary_term"),
            snapshot_id=sid,
            created_at=UtcTimestamp(cat),
            created_by_slot_id=cbs,
            created_by_instance_id=InstanceId(cbi),
            roster_generation=require_strict_int(data["roster_generation"], "roster_generation"),
            roster_digest=require_hex64(rdig, "roster_digest"),
            prev_snapshot_ref=pref,
            covered_checkpoints=tuple(covered),
            required_blobs_digest=require_hex64(rbd, "required_blobs_digest"),
            required_blob_count=require_strict_int(
                data["required_blob_count"], "required_blob_count"
            ),
            total_row_count=require_strict_int(data["total_row_count"], "total_row_count"),
            accepted_mobile_type_creations_count=require_strict_int(
                data["accepted_mobile_type_creations_count"],
                "accepted_mobile_type_creations_count",
            ),
            part_count=require_strict_int(data["part_count"], "part_count"),
            parts=tuple(parts),
        )


# ---------------------------------------------------------------------------
# S3 Storage Operation Result Models
# ---------------------------------------------------------------------------


@dataclass(frozen=True, slots=True)
class S3HeadResult:
    etag: str
    content_length: int


@dataclass(frozen=True, slots=True)
class S3PutResult:
    etag: str


@dataclass(frozen=True, slots=True)
class S3GetResult:
    body: bytes = b""
    etag: str | None = None
    content_length: int | None = None
    not_modified: bool = False
    content_range: str | None = None


@dataclass(frozen=True, slots=True)
class S3ObjectSummary:
    rel_key: str
    size: int
    etag: str


@dataclass(frozen=True, slots=True)
class S3ListPage:
    objects: tuple[S3ObjectSummary, ...]
    is_truncated: bool
    next_continuation_token: str | None


@dataclass(frozen=True, slots=True)
class S3UploadedPart:
    part_number: int
    etag: str
    size: int | None = None


@dataclass(frozen=True, slots=True)
class S3CapabilityReport:
    """Result of probing S3 bucket conditional-write, Range, and Multipart capabilities."""

    writable: bool
    read_only_restore_only: bool
    put_if_none_match_supported: bool
    concurrent_create_race_safe: bool
    put_if_match_supported: bool
    range_if_match_supported: bool
    multipart_if_none_match_supported: bool
    failed_checks: tuple[str, ...] = ()
    detail: str = ""
