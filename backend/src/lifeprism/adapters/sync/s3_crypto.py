from __future__ import annotations

import hashlib
import hmac
import os
import struct
import unicodedata
import zlib
from collections.abc import Callable
from dataclasses import replace
from typing import override

from cryptography.exceptions import InvalidSignature, InvalidTag
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import (
    Ed25519PrivateKey,
    Ed25519PublicKey,
)
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.argon2 import Argon2id
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

from lifeprism.contexts.sync.domain.s3_models import (
    ARGON2ID_ALG,
    ARGON2ID_DEFAULT_M_KIB,
    ARGON2ID_DEFAULT_P,
    ARGON2ID_DEFAULT_T,
    ARGON2ID_DK_LEN,
    ARGON2ID_MAX_M_KIB,
    ARGON2ID_MAX_P,
    ARGON2ID_MAX_T,
    ARGON2ID_MIN_M_KIB,
    ARGON2ID_MIN_P,
    ARGON2ID_MIN_T,
    ARGON2ID_SALT_LEN,
    ARGON2ID_VERSION,
    HKDF_INFO_BLOB_AEAD,
    HKDF_INFO_BLOB_PATH_MAC,
    HKDF_INFO_OBJ_AEAD,
    LPB2_AAD_PREFIX,
    LPB2_HEADER_LEN,
    LPB2_MAGIC,
    LPB2_MAX_BLOB_BYTES,
    LPB2_MAX_CHUNKS,
    LPB2_PLAIN_CHUNK_SIZE,
    LPB2_RESERVED_BYTES,
    LPB2_TAG_LEN,
    LPE2_AAD_PREFIX,
    LPE2_FLAG_NONE,
    LPE2_FLAG_ZLIB,
    LPE2_HEADER_LEN,
    LPE2_MAGIC,
    LPE2_MAX_ENVELOPE_LEN,
    LPE2_MAX_PLAINTEXT_LEN,
    LPE2_MIN_ENVELOPE_LEN,
    LPE2_SIG_LEN,
    LPE2_SIG_PREFIX,
    LPE2_SIGNER_ADMIN,
    LPE2_SIGNER_DEVICE,
    LPE2_TAG_LEN,
    MAX_PASSPHRASE_UTF8_BYTES,
    RECOVERY_KEY_ALPHABET,
    RECOVERY_KEY_BYTES,
    RECOVERY_KEY_CHECK_DOMAIN,
    RECOVERY_KEY_NET_CHARS,
    RECOVERY_KEY_PREFIX,
    S3_VAULT_FORMAT,
    WRAP_AAD_ADMIN_PREFIX,
    WRAP_AAD_RDK_PREFIX,
    WRAP_NONCE_LEN,
    KdfParams,
    LPB2UploadPlan,
    LPE2Header,
    S3CryptoError,
    UnwrappedVaultSecrets,
    VaultHeader,
    VerifiedBlobResult,
    WrappedKey,
    encode_strict_base64,
    require_hex32,
    require_hex64,
    require_strict_int,
    validate_rel_key,
)
from lifeprism.contexts.sync.domain.s3_ports import (
    BinaryReaderPort,
    BinaryWriterPort,
    SyncCryptoPort,
)
from lifeprism.shared import Sha256Hex, sha256_bytes

_ALPHABET_INDEX: dict[str, int] = {ch: idx for idx, ch in enumerate(RECOVERY_KEY_ALPHABET)}
_ALLOWED_RK_WS: frozenset[str] = frozenset({" ", "\t", "\r", "\n"})
_ZLIB_IN_CHUNK_BYTES = 64 * 1024


def _rk_check_chars(rk_16b: bytes) -> str:
    digest = hashlib.sha256(RECOVERY_KEY_CHECK_DOMAIN + rk_16b).digest()
    c0 = RECOVERY_KEY_ALPHABET[digest[0] >> 3]
    c1 = RECOVERY_KEY_ALPHABET[((digest[0] & 0x07) << 2) | (digest[1] >> 6)]
    return c0 + c1


def _normalize_passphrase_utf8(passphrase: str | None) -> bytes:
    """Normalize optional passphrase with NFKC and UTF-8 encoding WITHOUT trimming whitespace."""
    if passphrase is None or passphrase == "":
        return b""
    normalized = unicodedata.normalize("NFKC", passphrase)
    raw = normalized.encode("utf-8")
    if len(raw) > MAX_PASSPHRASE_UTF8_BYTES:
        raise S3CryptoError(
            f"Passphrase UTF-8 byte length {len(raw)} exceeds {MAX_PASSPHRASE_UTF8_BYTES}",
            code="PASSPHRASE_TOO_LONG",
        )
    return raw


def compute_kdf_pre_key(rk_16b: bytes, passphrase: str | None, salt_32b: bytes) -> bytes:
    """Compute raw HMAC-SHA256(key=vault_salt_32b, msg=rk_16b || uint32_be(len) || pass_utf8)."""
    if len(rk_16b) != RECOVERY_KEY_BYTES:
        raise S3CryptoError("Recovery key must be 16 bytes", code="INVALID_RECOVERY_KEY")
    if len(salt_32b) != ARGON2ID_SALT_LEN:
        raise S3CryptoError("Vault salt must be 32 bytes", code="INVALID_SALT")
    pass_utf8 = _normalize_passphrase_utf8(passphrase)
    msg = rk_16b + struct.pack(">I", len(pass_utf8)) + pass_utf8
    return hmac.new(salt_32b, msg, hashlib.sha256).digest()


def derive_argon2id_raw(
    password: bytes,
    salt: bytes,
    *,
    m_kib: int,
    t: int,
    p: int,
    dk_len: int = ARGON2ID_DK_LEN,
    secret: bytes | None = None,
    ad: bytes | None = None,
) -> bytes:
    """Low-level RFC 9106 v0x13 Argon2id primitive (used directly by RFC 9106 & primitive tests)."""
    kdf = Argon2id(
        salt=salt,
        length=dk_len,
        iterations=t,
        lanes=p,
        memory_cost=m_kib,
        ad=ad,
        secret=secret,
    )
    return kdf.derive(password)


def _hkdf_sha256(ikm: bytes, *, salt: bytes, info: bytes, length: int = 32) -> bytes:
    return HKDF(
        algorithm=hashes.SHA256(),
        length=length,
        salt=salt,
        info=info,
    ).derive(ikm)


def _aes256_gcm_encrypt_split(
    key_32b: bytes, nonce_12b: bytes, plaintext: bytes, aad: bytes
) -> tuple[bytes, bytes]:
    if len(key_32b) != 32 or len(nonce_12b) != 12:
        raise S3CryptoError("AES-256-GCM requires 32B key and 12B nonce", code="INVALID_KEY_LENGTH")
    combined = AESGCM(key_32b).encrypt(nonce_12b, plaintext, aad)
    return combined[:-16], combined[-16:]


def _aes256_gcm_decrypt_split(
    key_32b: bytes, nonce_12b: bytes, ciphertext: bytes, tag_16b: bytes, aad: bytes
) -> bytes:
    if len(key_32b) != 32 or len(nonce_12b) != 12 or len(tag_16b) != 16:
        raise S3CryptoError("Invalid AES-256-GCM key/nonce/tag length", code="INVALID_AEAD_INPUT")
    try:
        return AESGCM(key_32b).decrypt(nonce_12b, ciphertext + tag_16b, aad)
    except InvalidTag as exc:
        raise S3CryptoError(
            "AES-256-GCM authentication tag verification failed", code="AEAD_AUTH_FAILED"
        ) from exc


def _zlib_compress_rfc1950(plaintext: bytes) -> bytes:
    comp = zlib.compressobj(level=6, method=zlib.DEFLATED, wbits=15)
    return comp.compress(plaintext) + comp.flush()


def _zlib_decompress_bounded_rfc1950(compressed: bytes, *, max_output_bytes: int) -> bytes:
    """Strictly bounded RFC 1950 zlib decompression WITHOUT flush() (immune to zip bombs & tail junk)."""
    if not compressed:
        raise S3CryptoError("Empty zlib stream in LPE2 envelope", code="LPE2_INVALID_ZLIB_STREAM")
    decomp = zlib.decompressobj(wbits=15)
    chunks_out: list[bytes] = []
    total_out = 0
    pos = 0
    total_in = len(compressed)

    try:
        while pos < total_in:
            in_slice = compressed[pos : pos + _ZLIB_IN_CHUNK_BYTES]
            pos += len(in_slice)
            pending = in_slice
            while pending:
                remaining = max_output_bytes - total_out
                # Never pass max_length=0 (0 means unbounded in Python's zlib!).
                out = decomp.decompress(pending, max_length=remaining + 1)
                if out:
                    total_out += len(out)
                    if total_out > max_output_bytes:
                        raise S3CryptoError(
                            f"LPE2 decompressed payload exceeds hard limit {max_output_bytes}",
                            code="LPE2_DECOMPRESS_LIMIT_EXCEEDED",
                        )
                    chunks_out.append(out)
                pending = decomp.unconsumed_tail
                if pending and total_out >= max_output_bytes:
                    # Probe 1 more byte to distinguish exact-limit EOF vs bomb overflow.
                    probe = decomp.decompress(pending, max_length=1)
                    if probe:
                        raise S3CryptoError(
                            f"LPE2 decompressed payload exceeds hard limit {max_output_bytes}",
                            code="LPE2_DECOMPRESS_LIMIT_EXCEEDED",
                        )
                    pending = decomp.unconsumed_tail
                    if pending:
                        raise S3CryptoError(
                            "LPE2 zlib stream did not complete within hard output limit",
                            code="LPE2_DECOMPRESS_LIMIT_EXCEEDED",
                        )
                if decomp.eof:
                    if pos < total_in or decomp.unused_data or decomp.unconsumed_tail:
                        raise S3CryptoError(
                            "Trailing or concatenated data after zlib stream end",
                            code="LPE2_INVALID_ZLIB_STREAM",
                        )
                    break
    except zlib.error as exc:
        raise S3CryptoError(
            f"Malformed RFC 1950 zlib stream: {exc}", code="LPE2_INVALID_ZLIB_STREAM"
        ) from exc

    # Explicitly do NOT call decomp.flush() (its length arg is not a hard cap).
    if not decomp.eof or decomp.unused_data or decomp.unconsumed_tail:
        raise S3CryptoError(
            "Truncated or trailing-byte RFC 1950 zlib stream in LPE2",
            code="LPE2_INVALID_ZLIB_STREAM",
        )
    return b"".join(chunks_out)


def _read_exact(reader: BinaryReaderPort, n: int) -> bytes:
    """Read up to n bytes from a BinaryReaderPort across short reads until n bytes or EOF."""
    if n == 0:
        return b""
    buf = bytearray()
    while len(buf) < n:
        piece = reader.read(n - len(buf))
        if not piece:
            break
        buf.extend(piece)
    return bytes(buf)


def _lpe2_aad(vault_id_16b: bytes, rel_key_utf8: bytes, header_50b: bytes) -> bytes:
    return (
        LPE2_AAD_PREFIX
        + vault_id_16b
        + struct.pack(">H", len(rel_key_utf8))
        + rel_key_utf8
        + header_50b
    )


def _lpe2_sig_msg(vault_id_16b: bytes, rel_key_utf8: bytes, body_without_sig: bytes) -> bytes:
    body_hash = hashlib.sha256(body_without_sig).digest()
    return (
        LPE2_SIG_PREFIX
        + vault_id_16b
        + struct.pack(">H", len(rel_key_utf8))
        + rel_key_utf8
        + body_hash
    )


def _lpb2_header_bytes(
    *,
    plain_chunk_size: int,
    total_plain_size: int,
    blob_salt_16b: bytes,
    nonce_prefix_8b: bytes,
) -> bytes:
    return (
        LPB2_MAGIC
        + struct.pack(">IQ", plain_chunk_size, total_plain_size)
        + blob_salt_16b
        + nonce_prefix_8b
        + LPB2_RESERVED_BYTES
    )


def _lpb2_chunk_aad(
    vault_id_16b: bytes,
    rel_key_utf8: bytes,
    header_48b: bytes,
    chunk_index: int,
    is_final: bool,
) -> bytes:
    return (
        LPB2_AAD_PREFIX
        + vault_id_16b
        + struct.pack(">H", len(rel_key_utf8))
        + rel_key_utf8
        + header_48b
        + struct.pack(">IB", chunk_index, 1 if is_final else 0)
    )


class CryptographySyncCryptoAdapter(SyncCryptoPort):
    """Production SyncCryptoPort using `cryptography>=51` (Argon2id, Ed25519, AES-256-GCM, HKDF) + RFC 1950 zlib."""

    def __init__(self, *, rand_bytes: Callable[[int], bytes] = os.urandom) -> None:
        self._rand_bytes = rand_bytes

    @override
    def sha256_hex(self, data: bytes) -> Sha256Hex:
        return sha256_bytes(data)

    @override
    def generate_ed25519_keypair(self) -> tuple[bytes, bytes]:
        seed = self._rand_bytes(32)
        return seed, self.ed25519_pubkey_from_seed(seed)

    @override
    def ed25519_pubkey_from_seed(self, seed_32b: bytes) -> bytes:
        if len(seed_32b) != 32:
            raise S3CryptoError("Ed25519 seed must be 32 bytes", code="INVALID_KEY_LENGTH")
        priv = Ed25519PrivateKey.from_private_bytes(seed_32b)
        return priv.public_key().public_bytes(
            encoding=serialization.Encoding.Raw,
            format=serialization.PublicFormat.Raw,
        )

    @override
    def ed25519_sign(self, seed_32b: bytes, message: bytes) -> bytes:
        if len(seed_32b) != 32:
            raise S3CryptoError("Ed25519 seed must be 32 bytes", code="INVALID_KEY_LENGTH")
        priv = Ed25519PrivateKey.from_private_bytes(seed_32b)
        return priv.sign(message)

    @override
    def ed25519_verify(self, pubkey_32b: bytes, message: bytes, signature_64b: bytes) -> bool:
        if len(pubkey_32b) != 32 or len(signature_64b) != 64:
            return False
        try:
            pub = Ed25519PublicKey.from_public_bytes(pubkey_32b)
            pub.verify(signature_64b, message)
            return True
        except (InvalidSignature, ValueError):
            return False

    @override
    def generate_recovery_key(self) -> tuple[bytes, str]:
        rk = self._rand_bytes(RECOVERY_KEY_BYTES)
        return rk, self.format_recovery_key(rk)

    @override
    def format_recovery_key(self, rk_16b: bytes) -> str:
        if len(rk_16b) != RECOVERY_KEY_BYTES:
            raise S3CryptoError("Recovery key must be 16 bytes", code="INVALID_RECOVERY_KEY")
        val_130 = int.from_bytes(rk_16b, "big") << 2
        chars: list[str] = []
        for shift in range(125, -1, -5):
            chars.append(RECOVERY_KEY_ALPHABET[(val_130 >> shift) & 0x1F])
        net_28 = "".join(chars) + _rk_check_chars(rk_16b)
        groups = [net_28[i : i + 4] for i in range(0, RECOVERY_KEY_NET_CHARS, 4)]
        return RECOVERY_KEY_PREFIX + "-".join(groups)

    @override
    def parse_recovery_key(self, formatted: str) -> bytes:
        if not formatted.isascii():
            raise S3CryptoError(
                "Recovery key must contain ASCII characters only",
                code="INVALID_RECOVERY_KEY",
            )
        # Step 1: Strip ONLY allowed ASCII whitespace separators and uppercase.
        stripped = "".join(ch for ch in formatted if ch not in _ALLOWED_RK_WS).upper()
        # Step 2: Strip mandatory LP2- / LP2 prefix BEFORE Crockford L->1 alias folding!
        if stripped.startswith("LP2-"):
            body = stripped[4:]
        elif stripped.startswith("LP2"):
            body = stripped[3:]
        else:
            raise S3CryptoError(
                "Recovery key must start with mandatory 'LP2-' prefix",
                code="INVALID_RECOVERY_KEY_PREFIX",
            )
        # Step 3: Remove ASCII hyphen group separators only.
        net = body.replace("-", "")
        if len(net) != RECOVERY_KEY_NET_CHARS:
            raise S3CryptoError(
                f"Recovery key net length must be {RECOVERY_KEY_NET_CHARS}, got {len(net)}",
                code="INVALID_RECOVERY_KEY_LENGTH",
            )
        # Step 4: Fold Crockford aliases I/L -> 1, O -> 0; reject U and unknown chars.
        folded_chars: list[str] = []
        for ch in net:
            if ch in ("I", "L"):
                folded_chars.append("1")
            elif ch == "O":
                folded_chars.append("0")
            elif ch in _ALPHABET_INDEX:
                folded_chars.append(ch)
            else:
                raise S3CryptoError(
                    f"Illegal character {ch!r} in recovery key",
                    code="INVALID_RECOVERY_KEY_CHAR",
                )
        folded = "".join(folded_chars)
        val_130 = 0
        for ch in folded[:26]:
            val_130 = (val_130 << 5) | _ALPHABET_INDEX[ch]
        if (val_130 & 0x03) != 0:
            raise S3CryptoError(
                "Recovery key trailing 2 padding bits must be zero",
                code="INVALID_RECOVERY_KEY_PADDING",
            )
        rk_16b = (val_130 >> 2).to_bytes(RECOVERY_KEY_BYTES, "big")
        expected_chk = _rk_check_chars(rk_16b)
        if not hmac.compare_digest(folded[26:], expected_chk):
            raise S3CryptoError(
                "Recovery key checksum verification failed",
                code="INVALID_RECOVERY_KEY_CHECKSUM",
            )
        return rk_16b

    @override
    def derive_vault_kek(
        self,
        rk_16b: bytes,
        passphrase: str | None,
        *,
        salt_32b: bytes,
        m_kib: int,
        t: int,
        p: int,
    ) -> bytes:
        checked_m = require_strict_int(m_kib, "m_kib")
        checked_t = require_strict_int(t, "t")
        checked_p = require_strict_int(p, "p")
        if not (ARGON2ID_MIN_M_KIB <= checked_m <= ARGON2ID_MAX_M_KIB):
            raise S3CryptoError(
                "m_kib outside production whitelist", code="KDF_PARAMS_OUT_OF_RANGE"
            )
        if not (ARGON2ID_MIN_T <= checked_t <= ARGON2ID_MAX_T):
            raise S3CryptoError("t outside production whitelist", code="KDF_PARAMS_OUT_OF_RANGE")
        if not (ARGON2ID_MIN_P <= checked_p <= ARGON2ID_MAX_P):
            raise S3CryptoError("p outside production whitelist", code="KDF_PARAMS_OUT_OF_RANGE")
        pre_key = compute_kdf_pre_key(rk_16b, passphrase, salt_32b)
        return derive_argon2id_raw(
            pre_key,
            salt_32b,
            m_kib=checked_m,
            t=checked_t,
            p=checked_p,
            dk_len=ARGON2ID_DK_LEN,
        )

    @override
    def create_vault_header(
        self,
        *,
        rk_16b: bytes,
        passphrase: str | None,
        protocol_version: int,
        schema_version: int,
        registered_tables_hash: Sha256Hex,
        m_kib: int = ARGON2ID_DEFAULT_M_KIB,
        t: int = ARGON2ID_DEFAULT_T,
        p: int = ARGON2ID_DEFAULT_P,
    ) -> tuple[VaultHeader, UnwrappedVaultSecrets]:
        vault_id_bytes = self._rand_bytes(16)
        while vault_id_bytes == b"\x00" * 16:
            vault_id_bytes = self._rand_bytes(16)
        vault_id = vault_id_bytes.hex()
        vault_salt = self._rand_bytes(ARGON2ID_SALT_LEN)
        rdk = self._rand_bytes(32)
        admin_seed, admin_pubkey = self.generate_ed25519_keypair()

        kdf = KdfParams(
            alg=ARGON2ID_ALG,
            version=ARGON2ID_VERSION,
            m_kib=m_kib,
            t=t,
            p=p,
            dk_len=ARGON2ID_DK_LEN,
            salt_b64=encode_strict_base64(vault_salt),
        )
        kek = self.derive_vault_kek(
            rk_16b,
            passphrase,
            salt_32b=vault_salt,
            m_kib=kdf.m_kib,
            t=kdf.t,
            p=kdf.p,
        )

        # Build immutable header JCS bytes before wrapping both keys.
        dummy_rdk = WrappedKey(
            nonce_b64=encode_strict_base64(b"\x01" * 12),
            ciphertext_b64=encode_strict_base64(b"\x00" * 32),
            tag_b64=encode_strict_base64(b"\x00" * 16),
        )
        dummy_adm = WrappedKey(
            nonce_b64=encode_strict_base64(b"\x02" * 12),
            ciphertext_b64=encode_strict_base64(b"\x00" * 32),
            tag_b64=encode_strict_base64(b"\x00" * 16),
        )
        draft = VaultHeader(
            format=S3_VAULT_FORMAT,
            vault_id=vault_id,
            protocol_version=protocol_version,
            schema_version=schema_version,
            registered_tables_hash=registered_tables_hash,
            vault_admin_pubkey_b64=encode_strict_base64(admin_pubkey),
            kdf=kdf,
            wrapped_rdk=dummy_rdk,
            wrapped_admin_key=dummy_adm,
        )
        header_jcs = draft.immutable_header_jcs_bytes()

        # Generate two strictly distinct CSPRNG 12B nonces under the shared KEK.
        nonce_rdk = self._rand_bytes(WRAP_NONCE_LEN)
        nonce_admin = self._rand_bytes(WRAP_NONCE_LEN)
        while nonce_admin == nonce_rdk:
            nonce_admin = self._rand_bytes(WRAP_NONCE_LEN)

        rdk_ct, rdk_tag = _aes256_gcm_encrypt_split(
            kek, nonce_rdk, rdk, WRAP_AAD_RDK_PREFIX + header_jcs
        )
        adm_ct, adm_tag = _aes256_gcm_encrypt_split(
            kek, nonce_admin, admin_seed, WRAP_AAD_ADMIN_PREFIX + header_jcs
        )

        header = VaultHeader(
            format=draft.format,
            vault_id=draft.vault_id,
            protocol_version=draft.protocol_version,
            schema_version=draft.schema_version,
            registered_tables_hash=draft.registered_tables_hash,
            vault_admin_pubkey_b64=draft.vault_admin_pubkey_b64,
            kdf=draft.kdf,
            wrapped_rdk=WrappedKey(
                nonce_b64=encode_strict_base64(nonce_rdk),
                ciphertext_b64=encode_strict_base64(rdk_ct),
                tag_b64=encode_strict_base64(rdk_tag),
            ),
            wrapped_admin_key=WrappedKey(
                nonce_b64=encode_strict_base64(nonce_admin),
                ciphertext_b64=encode_strict_base64(adm_ct),
                tag_b64=encode_strict_base64(adm_tag),
            ),
        )
        secrets = UnwrappedVaultSecrets(
            vault_id=vault_id,
            rdk=rdk,
            vault_admin_seed=admin_seed,
            vault_admin_pubkey=admin_pubkey,
        )
        return header, secrets

    def rewrap_vault(
        self,
        header: VaultHeader,
        opened: UnwrappedVaultSecrets,
        new_rk: bytes,
        passphrase: str | None,
    ) -> VaultHeader:
        """Rotate only the two key envelopes, retaining the original vault identity."""
        salt = self._rand_bytes(ARGON2ID_SALT_LEN)
        kdf = replace(header.kdf, salt_b64=encode_strict_base64(salt))
        draft = replace(header, kdf=kdf)
        kek = self.derive_vault_kek(
            new_rk, passphrase, salt_32b=salt, m_kib=kdf.m_kib, t=kdf.t, p=kdf.p
        )

        def wrap(secret: bytes, prefix: bytes) -> WrappedKey:
            nonce = self._rand_bytes(WRAP_NONCE_LEN)
            ciphertext, tag = _aes256_gcm_encrypt_split(
                kek, nonce, secret, prefix + draft.immutable_header_jcs_bytes()
            )
            return WrappedKey(
                nonce_b64=encode_strict_base64(nonce),
                ciphertext_b64=encode_strict_base64(ciphertext),
                tag_b64=encode_strict_base64(tag),
            )

        return replace(
            draft,
            wrapped_rdk=wrap(opened.rdk, WRAP_AAD_RDK_PREFIX),
            wrapped_admin_key=wrap(opened.vault_admin_seed, WRAP_AAD_ADMIN_PREFIX),
        )

    @override
    def unwrap_vault_keys(
        self,
        header: VaultHeader,
        *,
        rk_16b: bytes,
        passphrase: str | None,
    ) -> UnwrappedVaultSecrets:
        # VaultHeader already validated production KDF whitelist and distinct wrap nonces.
        if header.wrapped_rdk.nonce_bytes == header.wrapped_admin_key.nonce_bytes:
            raise S3CryptoError(
                "wrapped_rdk and wrapped_admin_key share identical nonce",
                code="CRYPTO_NONCE_REUSE_DETECTED",
            )
        kek = self.derive_vault_kek(
            rk_16b,
            passphrase,
            salt_32b=header.kdf.salt_bytes,
            m_kib=header.kdf.m_kib,
            t=header.kdf.t,
            p=header.kdf.p,
        )
        header_jcs = header.immutable_header_jcs_bytes()
        rdk = _aes256_gcm_decrypt_split(
            kek,
            header.wrapped_rdk.nonce_bytes,
            header.wrapped_rdk.ciphertext_bytes,
            header.wrapped_rdk.tag_bytes,
            WRAP_AAD_RDK_PREFIX + header_jcs,
        )
        admin_seed = _aes256_gcm_decrypt_split(
            kek,
            header.wrapped_admin_key.nonce_bytes,
            header.wrapped_admin_key.ciphertext_bytes,
            header.wrapped_admin_key.tag_bytes,
            WRAP_AAD_ADMIN_PREFIX + header_jcs,
        )
        derived_pub = self.ed25519_pubkey_from_seed(admin_seed)
        if not hmac.compare_digest(derived_pub, header.vault_admin_pubkey_bytes):
            raise S3CryptoError(
                "Unwrapped VaultAdminKey does not match vault_admin_pubkey_b64 in vault.json",
                code="VAULT_ADMIN_PUBKEY_MISMATCH",
            )
        return UnwrappedVaultSecrets(
            vault_id=header.vault_id,
            rdk=rdk,
            vault_admin_seed=admin_seed,
            vault_admin_pubkey=derived_pub,
        )

    @override
    def compute_blinded_blob_rel_key(
        self,
        *,
        vault_id: str,
        plain_sha256: Sha256Hex,
        rdk: bytes,
    ) -> str:
        require_hex32(vault_id, "vault_id")
        checked_sha = require_hex64(str(plain_sha256), "plain_sha256")
        if len(rdk) != 32:
            raise S3CryptoError("rdk must be 32 bytes", code="INVALID_KEY_LENGTH")
        mac_key = _hkdf_sha256(
            rdk, salt=bytes.fromhex(vault_id), info=HKDF_INFO_BLOB_PATH_MAC, length=32
        )
        blinded = hmac.new(mac_key, str(checked_sha).encode("ascii"), hashlib.sha256).hexdigest()
        return f"blobs/{blinded}.lpb"

    @override
    def parse_lpe2_header(self, envelope_bytes: bytes) -> LPE2Header:
        total_len = len(envelope_bytes)
        if total_len < LPE2_MIN_ENVELOPE_LEN or total_len > LPE2_MAX_ENVELOPE_LEN:
            raise S3CryptoError(
                f"LPE2 envelope length {total_len} outside [{LPE2_MIN_ENVELOPE_LEN}, {LPE2_MAX_ENVELOPE_LEN}]",
                code="INVALID_LPE2_LENGTH",
            )
        raw_header = envelope_bytes[:LPE2_HEADER_LEN]
        if raw_header[:4] != LPE2_MAGIC:
            raise S3CryptoError("Invalid LPE2 magic header", code="INVALID_LPE2")
        flags = raw_header[4]
        signer_kind = raw_header[5]
        slot_id_hex = raw_header[6:22].hex()
        obj_salt = raw_header[22:38]
        nonce = raw_header[38:50]
        return LPE2Header(
            flags=flags,
            signer_kind=signer_kind,
            signer_slot_id_hex=slot_id_hex,
            obj_salt=obj_salt,
            nonce=nonce,
            raw_header=raw_header,
        )

    def seal_lpe2_preformatted(
        self,
        body_payload: bytes,
        *,
        flags: int,
        vault_id: str,
        rel_key: str,
        signer_kind: int,
        signer_slot_id_hex: str,
        signing_seed_32b: bytes,
        rdk: bytes,
    ) -> bytes:
        """Seal an LPE2 envelope from already-prepared (raw or pre-compressed) bytes."""
        require_hex32(vault_id, "vault_id")
        rel_key_utf8 = validate_rel_key(rel_key)
        if len(rdk) != 32:
            raise S3CryptoError("rdk must be 32 bytes", code="INVALID_KEY_LENGTH")
        if flags not in (LPE2_FLAG_NONE, LPE2_FLAG_ZLIB):
            raise S3CryptoError(f"Unsupported LPE2 flags: 0x{flags:02x}", code="INVALID_LPE2")
        if len(body_payload) > LPE2_MAX_PLAINTEXT_LEN:
            raise S3CryptoError(
                f"LPE2 payload {len(body_payload)} exceeds {LPE2_MAX_PLAINTEXT_LEN}",
                code="LPE2_PAYLOAD_TOO_LARGE",
            )
        if signer_kind == LPE2_SIGNER_ADMIN:
            if signer_slot_id_hex != "0" * 32:
                raise S3CryptoError(
                    "Admin LPE2 requires all-zero signer_slot_id", code="INVALID_LPE2"
                )
            slot_bytes = b"\x00" * 16
        elif signer_kind == LPE2_SIGNER_DEVICE:
            require_hex32(signer_slot_id_hex, "signer_slot_id")
            slot_bytes = bytes.fromhex(signer_slot_id_hex)
        else:
            raise S3CryptoError(f"Unsupported signer_kind {signer_kind}", code="INVALID_LPE2")

        obj_salt = self._rand_bytes(16)
        nonce = self._rand_bytes(12)
        header_50b = LPE2_MAGIC + bytes([flags, signer_kind]) + slot_bytes + obj_salt + nonce
        vault_id_16b = bytes.fromhex(vault_id)
        obj_key = _hkdf_sha256(rdk, salt=obj_salt, info=HKDF_INFO_OBJ_AEAD, length=32)
        aad = _lpe2_aad(vault_id_16b, rel_key_utf8, header_50b)
        ct, tag = _aes256_gcm_encrypt_split(obj_key, nonce, body_payload, aad)
        without_sig = header_50b + ct + tag
        sig = self.ed25519_sign(
            signing_seed_32b, _lpe2_sig_msg(vault_id_16b, rel_key_utf8, without_sig)
        )
        envelope = without_sig + sig
        if len(envelope) > LPE2_MAX_ENVELOPE_LEN:
            raise S3CryptoError(
                "Sealed LPE2 exceeds max envelope ceiling", code="LPE2_PAYLOAD_TOO_LARGE"
            )
        return envelope

    @override
    def seal_lpe2(
        self,
        plaintext: bytes,
        *,
        vault_id: str,
        rel_key: str,
        signer_kind: int,
        signer_slot_id_hex: str,
        signing_seed_32b: bytes,
        rdk: bytes,
        compress: bool = True,
    ) -> bytes:
        if len(plaintext) > LPE2_MAX_PLAINTEXT_LEN:
            raise S3CryptoError(
                f"LPE2 plaintext {len(plaintext)} exceeds {LPE2_MAX_PLAINTEXT_LEN}",
                code="LPE2_PAYLOAD_TOO_LARGE",
            )
        flags = LPE2_FLAG_NONE
        body_payload = plaintext
        if compress and plaintext:
            compressed = _zlib_compress_rfc1950(plaintext)
            if len(compressed) < len(plaintext) and len(compressed) <= LPE2_MAX_PLAINTEXT_LEN:
                flags = LPE2_FLAG_ZLIB
                body_payload = compressed
        return self.seal_lpe2_preformatted(
            body_payload,
            flags=flags,
            vault_id=vault_id,
            rel_key=rel_key,
            signer_kind=signer_kind,
            signer_slot_id_hex=signer_slot_id_hex,
            signing_seed_32b=signing_seed_32b,
            rdk=rdk,
        )

    @override
    def open_lpe2(
        self,
        envelope_bytes: bytes,
        *,
        vault_id: str,
        rel_key: str,
        expected_signer_kind: int,
        expected_signer_slot_id_hex: str,
        signer_pubkey_32b: bytes,
        rdk: bytes,
    ) -> tuple[LPE2Header, bytes]:
        require_hex32(vault_id, "vault_id")
        rel_key_utf8 = validate_rel_key(rel_key)
        if len(rdk) != 32:
            raise S3CryptoError("rdk must be 32 bytes", code="INVALID_KEY_LENGTH")

        # 1. Parse and validate 50B header + signer identity before signature/AEAD/decompress.
        header = self.parse_lpe2_header(envelope_bytes)
        if header.signer_kind != expected_signer_kind:
            raise S3CryptoError(
                f"LPE2 signer_kind 0x{header.signer_kind:02x} != expected 0x{expected_signer_kind:02x}",
                code="LPE2_SIGNER_MISMATCH",
            )
        if header.signer_slot_id_hex != expected_signer_slot_id_hex:
            raise S3CryptoError(
                f"LPE2 signer_slot_id {header.signer_slot_id_hex} != expected {expected_signer_slot_id_hex}",
                code="LPE2_SIGNER_MISMATCH",
            )

        # 2. Verify Ed25519 signature FIRST (before AEAD decrypt or zlib decompress!).
        vault_id_16b = bytes.fromhex(vault_id)
        without_sig = envelope_bytes[:-LPE2_SIG_LEN]
        sig = envelope_bytes[-LPE2_SIG_LEN:]
        sig_msg = _lpe2_sig_msg(vault_id_16b, rel_key_utf8, without_sig)
        if not self.ed25519_verify(signer_pubkey_32b, sig_msg, sig):
            raise S3CryptoError(
                "LPE2 Ed25519 signature verification failed", code="LPE2_SIG_INVALID"
            )

        # 3. Verify AES-256-GCM tag and decrypt.
        ct = without_sig[LPE2_HEADER_LEN:-LPE2_TAG_LEN]
        tag = without_sig[-LPE2_TAG_LEN:]
        if len(ct) > LPE2_MAX_PLAINTEXT_LEN:
            raise S3CryptoError(
                f"LPE2 ciphertext payload {len(ct)} exceeds {LPE2_MAX_PLAINTEXT_LEN}",
                code="LPE2_PAYLOAD_TOO_LARGE",
            )
        obj_key = _hkdf_sha256(rdk, salt=header.obj_salt, info=HKDF_INFO_OBJ_AEAD, length=32)
        aad = _lpe2_aad(vault_id_16b, rel_key_utf8, header.raw_header)
        raw_payload = _aes256_gcm_decrypt_split(obj_key, header.nonce, ct, tag, aad)

        # 4. Bounded RFC 1950 zlib decompression ONLY after authenticated signature & tag.
        if header.is_compressed:
            plaintext = _zlib_decompress_bounded_rfc1950(
                raw_payload, max_output_bytes=LPE2_MAX_PLAINTEXT_LEN
            )
        else:
            if len(raw_payload) > LPE2_MAX_PLAINTEXT_LEN:
                raise S3CryptoError(
                    "LPE2 plaintext exceeds hard ceiling", code="LPE2_PAYLOAD_TOO_LARGE"
                )
            plaintext = raw_payload
        return header, plaintext

    @override
    def create_lpb2_upload_plan(
        self,
        *,
        vault_id: str,
        plain_sha256: Sha256Hex,
        total_plain_size: int,
        rdk: bytes,
    ) -> LPB2UploadPlan:
        require_hex32(vault_id, "vault_id")
        checked_sha = require_hex64(str(plain_sha256), "plain_sha256")
        size = require_strict_int(total_plain_size, "total_plain_size")
        if not (0 <= size <= LPB2_MAX_BLOB_BYTES):
            raise S3CryptoError(
                f"Blob size {size} exceeds LPB2 ceiling {LPB2_MAX_BLOB_BYTES}",
                code="LPB2_SIZE_LIMIT",
            )
        rel_key = self.compute_blinded_blob_rel_key(
            vault_id=vault_id, plain_sha256=checked_sha, rdk=rdk
        )
        blob_salt = self._rand_bytes(16)
        nonce_prefix = self._rand_bytes(8)
        chunk_count = (
            1 if size == 0 else (size + LPB2_PLAIN_CHUNK_SIZE - 1) // LPB2_PLAIN_CHUNK_SIZE
        )
        header_bytes = _lpb2_header_bytes(
            plain_chunk_size=LPB2_PLAIN_CHUNK_SIZE,
            total_plain_size=size,
            blob_salt_16b=blob_salt,
            nonce_prefix_8b=nonce_prefix,
        )
        return LPB2UploadPlan(
            vault_id=vault_id,
            plain_sha256=checked_sha,
            total_plain_size=size,
            rel_key=rel_key,
            plain_chunk_size=LPB2_PLAIN_CHUNK_SIZE,
            chunk_count=chunk_count,
            expected_ciphertext_size=LPB2_HEADER_LEN + size + LPB2_TAG_LEN * chunk_count,
            blob_salt=blob_salt,
            nonce_prefix=nonce_prefix,
            header_bytes=header_bytes,
        )

    def _encrypt_lpb2_chunk(
        self,
        plan: LPB2UploadPlan,
        blob_key: bytes,
        chunk_index: int,
        chunk_plain: bytes,
    ) -> bytes:
        is_final = chunk_index == plan.chunk_count - 1
        nonce_12b = plan.nonce_prefix + struct.pack(">I", chunk_index)
        aad = _lpb2_chunk_aad(
            bytes.fromhex(plan.vault_id),
            plan.rel_key.encode("utf-8"),
            plan.header_bytes,
            chunk_index,
            is_final,
        )
        ct, tag = _aes256_gcm_encrypt_split(blob_key, nonce_12b, chunk_plain, aad)
        return ct + tag

    @override
    def encrypt_lpb2_stream(
        self,
        plan: LPB2UploadPlan,
        plaintext_reader: BinaryReaderPort,
        ciphertext_writer: BinaryWriterPort,
        *,
        rdk: bytes,
    ) -> int:
        if len(rdk) != 32:
            raise S3CryptoError("rdk must be 32 bytes", code="INVALID_KEY_LENGTH")
        blob_key = _hkdf_sha256(rdk, salt=plan.blob_salt, info=HKDF_INFO_BLOB_AEAD, length=32)
        ciphertext_writer.write(plan.header_bytes)
        total_written = LPB2_HEADER_LEN
        hasher = hashlib.sha256()
        total_read = 0

        if plan.total_plain_size == 0:
            extra = _read_exact(plaintext_reader, 1)
            if extra:
                raise S3CryptoError(
                    "Plaintext source has extra bytes beyond plan.total_plain_size=0",
                    code="LPB2_SOURCE_MISMATCH",
                )
            ct_tag = self._encrypt_lpb2_chunk(plan, blob_key, 0, b"")
            ciphertext_writer.write(ct_tag)
            total_written += len(ct_tag)
        else:
            for chunk_index in range(plan.chunk_count):
                expected_chunk_len = min(plan.plain_chunk_size, plan.total_plain_size - total_read)
                chunk_plain = _read_exact(plaintext_reader, expected_chunk_len)
                if len(chunk_plain) != expected_chunk_len:
                    raise S3CryptoError(
                        "Plaintext source shorter than plan.total_plain_size",
                        code="LPB2_SOURCE_MISMATCH",
                    )
                total_read += len(chunk_plain)
                hasher.update(chunk_plain)
                ct_tag = self._encrypt_lpb2_chunk(plan, blob_key, chunk_index, chunk_plain)
                ciphertext_writer.write(ct_tag)
                total_written += len(ct_tag)
            if _read_exact(plaintext_reader, 1):
                raise S3CryptoError(
                    "Plaintext source has extra bytes beyond plan.total_plain_size",
                    code="LPB2_SOURCE_MISMATCH",
                )

        if hasher.hexdigest() != str(plan.plain_sha256):
            raise S3CryptoError(
                "Plaintext source SHA-256 mutated/mismatches plan.plain_sha256",
                code="LPB2_SOURCE_MISMATCH",
            )
        if total_written != plan.expected_ciphertext_size:
            raise S3CryptoError("LPB2 output ciphertext length mismatch", code="INVALID_LPB2")
        return total_written

    @override
    def encrypt_lpb2_part(
        self,
        plan: LPB2UploadPlan,
        plain_part_bytes: bytes,
        *,
        part_number: int,
        chunks_per_part: int,
        rdk: bytes,
    ) -> bytes:
        """Deterministically encrypt one S3 Multipart part reusing frozen plan.header_bytes."""
        pn = require_strict_int(part_number, "part_number")
        cpp = require_strict_int(chunks_per_part, "chunks_per_part")
        if pn < 1 or cpp < 1:
            raise S3CryptoError("part_number and chunks_per_part must be >= 1", code="INVALID_LPB2")
        start_chunk = (pn - 1) * cpp
        if start_chunk >= plan.chunk_count:
            raise S3CryptoError(f"part_number {pn} out of range for plan", code="INVALID_LPB2")
        end_chunk = min(start_chunk + cpp, plan.chunk_count)
        expected_plain_len = 0
        if plan.total_plain_size > 0:
            part_plain_start = start_chunk * plan.plain_chunk_size
            part_plain_end = min(end_chunk * plan.plain_chunk_size, plan.total_plain_size)
            expected_plain_len = part_plain_end - part_plain_start
        if len(plain_part_bytes) != expected_plain_len:
            raise S3CryptoError(
                f"Part {pn} plaintext length {len(plain_part_bytes)} != expected {expected_plain_len}",
                code="LPB2_SOURCE_MISMATCH",
            )
        blob_key = _hkdf_sha256(rdk, salt=plan.blob_salt, info=HKDF_INFO_BLOB_AEAD, length=32)
        out = bytearray()
        if pn == 1:
            out.extend(plan.header_bytes)
        offset = 0
        for chunk_index in range(start_chunk, end_chunk):
            if plan.total_plain_size == 0:
                chunk_plain = b""
            else:
                chunk_len = min(plan.plain_chunk_size, len(plain_part_bytes) - offset)
                chunk_plain = plain_part_bytes[offset : offset + chunk_len]
                offset += chunk_len
            out.extend(self._encrypt_lpb2_chunk(plan, blob_key, chunk_index, chunk_plain))
        return bytes(out)

    @override
    def decrypt_lpb2_stream(
        self,
        ciphertext_reader: BinaryReaderPort,
        plaintext_writer: BinaryWriterPort,
        *,
        vault_id: str,
        rel_key: str,
        expected_plain_sha256: Sha256Hex,
        expected_plain_size: int,
        expected_partition: str,
        rdk: bytes,
    ) -> VerifiedBlobResult:
        """Streaming LPB2 decryptor enforcing authenticated rel_key, size, chunk tags, EOF, and SHA-256."""
        require_hex32(vault_id, "vault_id")
        rel_key_utf8 = validate_rel_key(rel_key)
        checked_sha = require_hex64(str(expected_plain_sha256), "expected_plain_sha256")
        checked_size = require_strict_int(expected_plain_size, "expected_plain_size")
        if not expected_partition or not expected_partition.isascii():
            raise S3CryptoError("expected_partition must be non-empty ASCII", code="INVALID_LPB2")
        if not (0 <= checked_size <= LPB2_MAX_BLOB_BYTES):
            raise S3CryptoError(
                f"expected_plain_size {checked_size} exceeds hard ceiling {LPB2_MAX_BLOB_BYTES}",
                code="LPB2_SIZE_LIMIT",
            )
        if len(rdk) != 32:
            raise S3CryptoError("rdk must be 32 bytes", code="INVALID_KEY_LENGTH")

        # 1. Bind fetched rel_key to blinded HMAC of authenticated plain_sha256.
        expected_rel_key = self.compute_blinded_blob_rel_key(
            vault_id=vault_id, plain_sha256=checked_sha, rdk=rdk
        )
        if not hmac.compare_digest(rel_key, expected_rel_key):
            raise S3CryptoError(
                "LPB2 rel_key does not match blinded HMAC of expected_plain_sha256",
                code="LPB2_KEY_MISMATCH",
            )

        # 2. Read and validate 48B header WITHOUT allocating based on untrusted sizes.
        header_48b = _read_exact(ciphertext_reader, LPB2_HEADER_LEN)
        if len(header_48b) != LPB2_HEADER_LEN:
            raise S3CryptoError("Truncated LPB2 header", code="INVALID_LPB2")
        if header_48b[:4] != LPB2_MAGIC:
            raise S3CryptoError("Invalid LPB2 magic", code="INVALID_LPB2")
        plain_chunk_size, total_plain_size = struct.unpack(">IQ", header_48b[4:16])
        blob_salt = header_48b[16:32]
        nonce_prefix = header_48b[32:40]
        reserved = header_48b[40:48]
        if plain_chunk_size != LPB2_PLAIN_CHUNK_SIZE:
            raise S3CryptoError(
                f"Unsupported LPB2 plain_chunk_size {plain_chunk_size}", code="INVALID_LPB2"
            )
        if reserved != LPB2_RESERVED_BYTES:
            raise S3CryptoError("LPB2 reserved header bytes must be zero", code="INVALID_LPB2")
        if total_plain_size != checked_size:
            raise S3CryptoError(
                f"LPB2 header total_plain_size {total_plain_size} != expected {checked_size}",
                code="LPB2_SIZE_MISMATCH",
            )

        chunk_count = (
            1
            if checked_size == 0
            else (checked_size + LPB2_PLAIN_CHUNK_SIZE - 1) // LPB2_PLAIN_CHUNK_SIZE
        )
        if not (1 <= chunk_count <= LPB2_MAX_CHUNKS):
            raise S3CryptoError("LPB2 chunk_count overflow", code="INVALID_LPB2")

        vault_id_16b = bytes.fromhex(vault_id)
        blob_key = _hkdf_sha256(rdk, salt=blob_salt, info=HKDF_INFO_BLOB_AEAD, length=32)

        hasher = hashlib.sha256()
        total_plain_out = 0
        total_ct_in = LPB2_HEADER_LEN

        # 3. Stream-decrypt strictly chunk-by-chunk (max 4 MiB + 16B buffer in RAM).
        for chunk_index in range(chunk_count):
            is_final = chunk_index == chunk_count - 1
            if checked_size == 0:
                expected_chunk_plain = 0
            else:
                expected_chunk_plain = min(LPB2_PLAIN_CHUNK_SIZE, checked_size - total_plain_out)
            ct_tag_len = expected_chunk_plain + LPB2_TAG_LEN
            ct_tag = _read_exact(ciphertext_reader, ct_tag_len)
            if len(ct_tag) != ct_tag_len:
                raise S3CryptoError(
                    f"Truncated LPB2 chunk {chunk_index} (expected {ct_tag_len}, got {len(ct_tag)})",
                    code="LPB2_TRUNCATED",
                )
            total_ct_in += len(ct_tag)
            ct = ct_tag[:-LPB2_TAG_LEN]
            tag = ct_tag[-LPB2_TAG_LEN:]
            nonce_12b = nonce_prefix + struct.pack(">I", chunk_index)
            aad = _lpb2_chunk_aad(vault_id_16b, rel_key_utf8, header_48b, chunk_index, is_final)
            plain_chunk = _aes256_gcm_decrypt_split(blob_key, nonce_12b, ct, tag, aad)
            if len(plain_chunk) != expected_chunk_plain:
                raise S3CryptoError("LPB2 decrypted chunk size mismatch", code="INVALID_LPB2")
            if plain_chunk:
                hasher.update(plain_chunk)
                plaintext_writer.write(plain_chunk)
                total_plain_out += len(plain_chunk)

        # 4. Reject any trailing bytes after the final chunk.
        if _read_exact(ciphertext_reader, 1):
            raise S3CryptoError(
                "Trailing bytes detected after LPB2 final chunk", code="LPB2_TRAILING_BYTES"
            )

        expected_ct_total = LPB2_HEADER_LEN + checked_size + LPB2_TAG_LEN * chunk_count
        if total_ct_in != expected_ct_total or total_plain_out != checked_size:
            raise S3CryptoError("LPB2 total length mismatch", code="LPB2_SIZE_MISMATCH")

        actual_sha = hasher.hexdigest()
        if not hmac.compare_digest(actual_sha, str(checked_sha)):
            raise S3CryptoError(
                "LPB2 decrypted plaintext SHA-256 does not match expected authenticated digest",
                code="LPB2_SHA256_MISMATCH",
            )

        return VerifiedBlobResult(
            rel_key=rel_key,
            partition=expected_partition,
            plain_sha256=checked_sha,
            plain_size=total_plain_out,
            ciphertext_size=total_ct_in,
            chunk_count=chunk_count,
        )
