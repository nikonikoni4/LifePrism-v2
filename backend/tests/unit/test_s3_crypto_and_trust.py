from __future__ import annotations

import base64
import io
import json
import time
import zlib
from pathlib import Path
from typing import Any, cast

import pytest

from lifeprism.adapters.sync.s3_crypto import (
    CryptographySyncCryptoAdapter,
    compute_kdf_pre_key,
    derive_argon2id_raw,
)
from lifeprism.contexts.sync.domain.s3_models import (
    DEVICE_ROSTER_REL_KEY,
    LPB2_MAX_BLOB_BYTES,
    LPE2_FLAG_NONE,
    LPE2_FLAG_ZLIB,
    LPE2_MAX_PLAINTEXT_LEN,
    LPE2_SIGNER_ADMIN,
    LPE2_SIGNER_DEVICE,
    S3_ROSTER_FORMAT,
    S3_SYNC_PROTOCOL_VERSION,
    S3_SYNC_SCHEMA_VERSION,
    CommitCheckpoint,
    DeviceRoster,
    RosterDeviceEntry,
    S3CryptoError,
    S3GetResult,
    S3ObjectKind,
    S3PreconditionFailedError,
    S3PutResult,
    S3TrustError,
    SnapshotLatestPointer,
    SnapshotMeta,
    SnapshotPartRef,
    VaultHeader,
    compute_registered_tables_hash_input,
    encode_strict_base64,
    parse_strict_control_json,
    roster_archive_rel_key,
)
from lifeprism.contexts.sync.domain.s3_trust import (
    issue_device_cert,
    issue_handover_auth,
    publish_roster_update_safely,
    verify_and_authorize_active_envelope,
    verify_authenticated_roster,
    verify_authenticated_snapshot,
    verify_device_cert,
    verify_historical_commit_chain,
)
from lifeprism.shared import InstanceId, ValidationError, canonical_json_value, sha256_bytes

REPO_ROOT = Path(__file__).resolve().parents[3]
CRYPTO_CONTRACT_PATH = REPO_ROOT / "contracts" / "s3-crypto.v2.json"
CRYPTO_FIXTURE_PATH = REPO_ROOT / "contracts" / "fixtures" / "s3_crypto_v2.json"


class _DeterministicBytes:
    def __init__(self, chunks: list[bytes]) -> None:
        self._chunks = list(chunks)

    def __call__(self, n: int) -> bytes:
        chunk = self._chunks.pop(0)
        assert len(chunk) == n
        return chunk


def _load_fixture() -> dict[str, Any]:
    return cast(dict[str, Any], json.loads(CRYPTO_FIXTURE_PATH.read_text(encoding="utf-8")))


def test_crypto_contract_and_golden_vectors_match_byte_for_byte() -> None:
    contract = cast(dict[str, Any], json.loads(CRYPTO_CONTRACT_PATH.read_text(encoding="utf-8")))
    assert contract["contract_version"] == 2
    assert contract["sync_protocol_version"] == 3
    assert contract["sync_schema_version"] == 2

    fx = _load_fixture()
    crypto = CryptographySyncCryptoAdapter()

    # 1. Recovery key encode/decode + alias folding + prefix-first order
    rk_raw = bytes.fromhex(fx["recovery_key"]["raw_hex"])
    assert crypto.format_recovery_key(rk_raw) == fx["recovery_key"]["formatted"]
    assert crypto.parse_recovery_key(fx["recovery_key"]["formatted"]) == rk_raw
    assert crypto.parse_recovery_key(fx["recovery_key"]["alias_variant"]) == rk_raw

    # Leading 'L' in LP2- MUST NOT be folded to '1P2-' before prefix stripping
    assert (
        crypto.parse_recovery_key("lp2" + fx["recovery_key"]["formatted"][4:].replace("-", ""))
        == rk_raw
    )
    with pytest.raises(S3CryptoError) as exc_pref:
        crypto.parse_recovery_key("1P2-" + fx["recovery_key"]["formatted"][4:])
    assert exc_pref.value.code == "INVALID_RECOVERY_KEY_PREFIX"

    # Negative recovery key vectors: U char, wrong length, tampered checksum, non-zero low 2 bits, non-ASCII
    with pytest.raises(S3CryptoError) as exc_char:
        crypto.parse_recovery_key("LP2-" + "U" * 28)
    assert exc_char.value.code == "INVALID_RECOVERY_KEY_CHAR"
    with pytest.raises(S3CryptoError) as exc_len:
        crypto.parse_recovery_key("LP2-0000-0000")
    assert exc_len.value.code == "INVALID_RECOVERY_KEY_LENGTH"
    bad_chk = fx["recovery_key"]["formatted"][:-1] + (
        "0" if fx["recovery_key"]["formatted"][-1] != "0" else "1"
    )
    with pytest.raises(S3CryptoError) as exc_chk:
        crypto.parse_recovery_key(bad_chk)
    assert exc_chk.value.code == "INVALID_RECOVERY_KEY_CHECKSUM"
    with pytest.raises(S3CryptoError):
        crypto.parse_recovery_key("LP2-中文" + "0" * 26)
    # Non-zero trailing 2 bits on 26th char (index 25 = '1' -> lowest bit = 1)
    with pytest.raises(S3CryptoError) as exc_pad:
        crypto.parse_recovery_key("LP2-" + "0" * 25 + "100")
    assert exc_pad.value.code == "INVALID_RECOVERY_KEY_PADDING"

    # 2. Argon2id RFC 9106 Section 5.3 (with secret & ad) + primitive & 64 MiB production vectors
    rfc = fx["argon2id"]["rfc9106_section_5_3"]
    got_rfc = derive_argon2id_raw(
        bytes.fromhex(rfc["password_hex"]),
        bytes.fromhex(rfc["salt_hex"]),
        m_kib=rfc["m_kib"],
        t=rfc["t"],
        p=rfc["p"],
        dk_len=rfc["dk_len"],
        secret=bytes.fromhex(rfc["secret_hex"]),
        ad=bytes.fromhex(rfc["ad_hex"]),
    )
    assert got_rfc.hex() == rfc["expected_hex"]

    for vec_key in ("pre_key_empty_passphrase", "pre_key_nfkc_untrimmed_passphrase"):
        vec = fx["argon2id"][vec_key]
        pre = compute_kdf_pre_key(
            bytes.fromhex(vec["rk_hex"]), vec["passphrase"], bytes.fromhex(vec["salt_hex"])
        )
        assert pre.hex() == vec["pre_key_hex"]
        kek = derive_argon2id_raw(
            pre,
            bytes.fromhex(vec["salt_hex"]),
            m_kib=vec["m_kib"],
            t=vec["t"],
            p=vec["p"],
            dk_len=32,
        )
        assert kek.hex() == vec["kek_hex"]

    # Confirm passphrase is NOT auto-trimmed (trimmed variant yields different pre-key!)
    nfkc_vec = fx["argon2id"]["pre_key_nfkc_untrimmed_passphrase"]
    trimmed_pre = compute_kdf_pre_key(
        bytes.fromhex(nfkc_vec["rk_hex"]),
        nfkc_vec["passphrase"].strip(),
        bytes.fromhex(nfkc_vec["salt_hex"]),
    )
    assert trimmed_pre.hex() != nfkc_vec["pre_key_hex"]

    # Real 64 MiB production KDF parity & timing sanity
    prod = fx["argon2id"]["production_64mib_default"]
    t0 = time.perf_counter()
    got_prod = crypto.derive_vault_kek(
        bytes.fromhex(prod["rk_hex"]),
        prod["passphrase"],
        salt_32b=bytes.fromhex(prod["salt_hex"]),
        m_kib=prod["m_kib"],
        t=prod["t"],
        p=prod["p"],
    )
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    assert got_prod.hex() == prod["kek_hex"]
    assert elapsed_ms < 10_000.0

    # 3. Vault unwrap golden vector
    v_fx = fx["vault"]
    vh = VaultHeader.from_bytes(base64.b64decode(v_fx["vault_json_b64"]))
    secrets = crypto.unwrap_vault_keys(
        vh, rk_16b=bytes.fromhex(v_fx["rk_hex"]), passphrase=v_fx["passphrase"]
    )
    assert secrets.rdk.hex() == v_fx["rdk_hex"]
    assert secrets.vault_admin_seed.hex() == v_fx["admin_seed_hex"]
    assert secrets.vault_admin_pubkey.hex() == v_fx["admin_pubkey_hex"]

    # 4. LPE2 uncompressed & pre-frozen zlib golden vectors
    for k_name in ("uncompressed_admin", "compressed_device_frozen_zlib"):
        lv = fx["lpe2"][k_name]
        env = base64.b64decode(lv["envelope_b64"])
        _, plain = crypto.open_lpe2(
            env,
            vault_id=lv["vault_id"],
            rel_key=lv["rel_key"],
            expected_signer_kind=lv["signer_kind"],
            expected_signer_slot_id_hex=lv["signer_slot_id_hex"],
            signer_pubkey_32b=bytes.fromhex(lv["signer_pubkey_hex"]),
            rdk=bytes.fromhex(lv["rdk_hex"]),
        )
        assert plain == base64.b64decode(lv["plaintext_b64"])

    # 5. LPB2 empty 0B, small single-chunk, and deterministic 2-chunk (4 MiB + 100B)
    for k_name in ("empty_0b", "small_single_chunk"):
        bv = fx["lpb2"][k_name]
        ct = base64.b64decode(bv["ciphertext_b64"])
        out_plain = io.BytesIO()
        res = crypto.decrypt_lpb2_stream(
            io.BytesIO(ct),
            out_plain,
            vault_id=bv["vault_id"],
            rel_key=bv["rel_key"],
            expected_plain_sha256=bv["plain_sha256"],
            expected_plain_size=bv["plain_size"],
            expected_partition="media",
            rdk=bytes.fromhex(bv["rdk_hex"]),
        )
        expected_plain = b"" if k_name == "empty_0b" else base64.b64decode(bv["plaintext_b64"])
        assert out_plain.getvalue() == expected_plain
        assert res.plain_size == bv["plain_size"]

    mv = fx["lpb2"]["multi_chunk_4mib_plus_100"]
    multi_plain = bytes(((i * 131 + 17) & 0xFF) for i in range(mv["plain_size"]))
    det_multi = CryptographySyncCryptoAdapter(
        rand_bytes=_DeterministicBytes(
            [bytes.fromhex(mv["blob_salt_hex"]), bytes.fromhex(mv["nonce_prefix_hex"])]
        )
    )
    plan_m = det_multi.create_lpb2_upload_plan(
        vault_id=mv["vault_id"],
        plain_sha256=mv["plain_sha256"],
        total_plain_size=mv["plain_size"],
        rdk=bytes.fromhex(mv["rdk_hex"]),
    )
    assert plan_m.rel_key == mv["rel_key"]
    ct_buf = io.BytesIO()
    det_multi.encrypt_lpb2_stream(
        plan_m, io.BytesIO(multi_plain), ct_buf, rdk=bytes.fromhex(mv["rdk_hex"])
    )
    ct_bytes = ct_buf.getvalue()
    assert len(ct_bytes) == mv["expected_ciphertext_size"]
    assert str(sha256_bytes(ct_bytes)) == mv["expected_ciphertext_sha256"]
    # Verify streaming decrypt of 2-chunk ciphertext
    dec_buf = io.BytesIO()
    crypto.decrypt_lpb2_stream(
        io.BytesIO(ct_bytes),
        dec_buf,
        vault_id=mv["vault_id"],
        rel_key=mv["rel_key"],
        expected_plain_sha256=mv["plain_sha256"],
        expected_plain_size=mv["plain_size"],
        expected_partition="media",
        rdk=bytes.fromhex(mv["rdk_hex"]),
    )
    assert dec_buf.getvalue() == multi_plain


def test_kdf_whitelist_nonce_uniqueness_swap_and_duplicate_json_rejections() -> None:
    fx = _load_fixture()
    crypto = CryptographySyncCryptoAdapter()
    raw_vault_bytes = base64.b64decode(fx["vault"]["vault_json_b64"])
    vault_dict = parse_strict_control_json(raw_vault_bytes)

    # Duplicate JSON key rejected
    with pytest.raises(ValidationError) as exc_dup:
        parse_strict_control_json('{"a": 1, "a": 2}')
    assert exc_dup.value.code == "INVALID_CONTROL_JSON"

    # KDF whitelist rejections: bool, float, below-min (1024), above-max (512 MiB), bad t/p
    for bad_kdf_patch in (
        {"m_kib": True},
        {"m_kib": 65536.0},
        {"m_kib": 1024},  # low-memory test param MUST be rejected by production VaultHeader!
        {"m_kib": 524288},
        {"t": 0},
        {"t": 11},
        {"p": 0},
        {"p": 5},
        {"version": 16},
        {"alg": "pbkdf2"},
    ):
        mutated = json.loads(raw_vault_bytes.decode("utf-8"))
        mutated["kdf"].update(bad_kdf_patch)
        with pytest.raises((S3CryptoError, ValidationError)):
            VaultHeader.from_bytes(json.dumps(mutated).encode("utf-8"))

    # Duplicate nonce across wrapped_rdk and wrapped_admin_key MUST be rejected (P0-03)
    same_nonce = json.loads(raw_vault_bytes.decode("utf-8"))
    same_nonce["wrapped_admin_key"]["nonce_b64"] = same_nonce["wrapped_rdk"]["nonce_b64"]
    with pytest.raises(S3CryptoError) as exc_nonce:
        VaultHeader.from_bytes(json.dumps(same_nonce).encode("utf-8"))
    assert exc_nonce.value.code == "CRYPTO_NONCE_REUSE_DETECTED"

    # Swapping wrapped_rdk and wrapped_admin_key MUST fail AEAD tag check due to distinct AAD tags
    swapped = json.loads(raw_vault_bytes.decode("utf-8"))
    swapped["wrapped_rdk"], swapped["wrapped_admin_key"] = (
        swapped["wrapped_admin_key"],
        swapped["wrapped_rdk"],
    )
    swapped_header = VaultHeader.from_bytes(json.dumps(swapped).encode("utf-8"))
    with pytest.raises(S3CryptoError) as exc_swap:
        crypto.unwrap_vault_keys(
            swapped_header,
            rk_16b=bytes.fromhex(fx["vault"]["rk_hex"]),
            passphrase=fx["vault"]["passphrase"],
        )
    assert exc_swap.value.code == "AEAD_AUTH_FAILED"

    # Tampering immutable vault_id breaks AAD authentication
    tampered_vid = dict(vault_dict)
    tampered_vid["vault_id"] = "ff" * 16
    tampered_header = VaultHeader.from_bytes(json.dumps(tampered_vid).encode("utf-8"))
    with pytest.raises(S3CryptoError) as exc_aad:
        crypto.unwrap_vault_keys(
            tampered_header,
            rk_16b=bytes.fromhex(fx["vault"]["rk_hex"]),
            passphrase=fx["vault"]["passphrase"],
        )
    assert exc_aad.value.code == "AEAD_AUTH_FAILED"


def test_lpe2_tamper_incompressible_fallback_and_zlib_bomb_defenses() -> None:
    crypto = CryptographySyncCryptoAdapter()
    vault_id = "11" * 16
    rdk = b"\x22" * 32
    seed, pub = crypto.generate_ed25519_keypair()
    slot_id = "33" * 16
    rel_key = f"devices/{slot_id}/manifest.lpe"

    # Incompressible small random bytes fall back to Flags=0x00 (uncompressed)
    incompressible = bytes((i * 73 + 19) & 0xFF for i in range(32))
    env_incomp = crypto.seal_lpe2(
        incompressible,
        vault_id=vault_id,
        rel_key=rel_key,
        signer_kind=LPE2_SIGNER_DEVICE,
        signer_slot_id_hex=slot_id,
        signing_seed_32b=seed,
        rdk=rdk,
        compress=True,
    )
    hdr_incomp, out_incomp = crypto.open_lpe2(
        env_incomp,
        vault_id=vault_id,
        rel_key=rel_key,
        expected_signer_kind=LPE2_SIGNER_DEVICE,
        expected_signer_slot_id_hex=slot_id,
        signer_pubkey_32b=pub,
        rdk=rdk,
    )
    assert hdr_incomp.flags == LPE2_FLAG_NONE
    assert out_incomp == incompressible

    # Tamper tests: header byte, ciphertext, tag, sig, wrong rel_key, wrong vault_id
    for pos in (0, 4, 25, 50, len(env_incomp) - 70, len(env_incomp) - 1):
        mutated = bytearray(env_incomp)
        mutated[pos] ^= 0x01
        with pytest.raises(S3CryptoError):
            crypto.open_lpe2(
                bytes(mutated),
                vault_id=vault_id,
                rel_key=rel_key,
                expected_signer_kind=LPE2_SIGNER_DEVICE,
                expected_signer_slot_id_hex=slot_id,
                signer_pubkey_32b=pub,
                rdk=rdk,
            )
    with pytest.raises(S3CryptoError):
        crypto.open_lpe2(
            env_incomp,
            vault_id=vault_id,
            rel_key=f"devices/{slot_id}/segments/other.lpe",
            expected_signer_kind=LPE2_SIGNER_DEVICE,
            expected_signer_slot_id_hex=slot_id,
            signer_pubkey_32b=pub,
            rdk=rdk,
        )

    # Zlib bomb: compress (MAX_PLAINTEXT + 64 KiB) of zeros -> tiny compressed stream, MUST fail limit!
    bomb_compressed = zlib.compress(b"\x00" * (LPE2_MAX_PLAINTEXT_LEN + 65536), level=9)
    assert len(bomb_compressed) < 128 * 1024
    bomb_env = crypto.seal_lpe2_preformatted(
        bomb_compressed,
        flags=LPE2_FLAG_ZLIB,
        vault_id=vault_id,
        rel_key=rel_key,
        signer_kind=LPE2_SIGNER_DEVICE,
        signer_slot_id_hex=slot_id,
        signing_seed_32b=seed,
        rdk=rdk,
    )
    with pytest.raises(S3CryptoError) as exc_bomb:
        crypto.open_lpe2(
            bomb_env,
            vault_id=vault_id,
            rel_key=rel_key,
            expected_signer_kind=LPE2_SIGNER_DEVICE,
            expected_signer_slot_id_hex=slot_id,
            signer_pubkey_32b=pub,
            rdk=rdk,
        )
    assert exc_bomb.value.code == "LPE2_DECOMPRESS_LIMIT_EXCEEDED"

    # Truncated zlib, concatenated double zlib stream, trailing garbage bytes -> ALL rejected!
    good_z = zlib.compress(b"hello lifeprism " * 50)
    for bad_z in (good_z[:-4], good_z + good_z, good_z + b"\x00"):
        bad_env = crypto.seal_lpe2_preformatted(
            bad_z,
            flags=LPE2_FLAG_ZLIB,
            vault_id=vault_id,
            rel_key=rel_key,
            signer_kind=LPE2_SIGNER_DEVICE,
            signer_slot_id_hex=slot_id,
            signing_seed_32b=seed,
            rdk=rdk,
        )
        with pytest.raises(S3CryptoError) as exc_z:
            crypto.open_lpe2(
                bad_env,
                vault_id=vault_id,
                rel_key=rel_key,
                expected_signer_kind=LPE2_SIGNER_DEVICE,
                expected_signer_slot_id_hex=slot_id,
                signer_pubkey_32b=pub,
                rdk=rdk,
            )
        assert exc_z.value.code == "LPE2_INVALID_ZLIB_STREAM"


def test_lpb2_negative_guards_and_412_different_salt_same_plaintext_verify() -> None:
    crypto = CryptographySyncCryptoAdapter()
    vault_id = "aa" * 16
    rdk = b"\x55" * 32
    plain = b"identical media blob content" * 100
    plain_sha = sha256_bytes(plain)

    # Encrypt identical plaintext twice -> different random salts produce different ciphertext bytes,
    # yet both decrypt & verify identically against (rel_key, plain_sha, len(plain)) (P1-03 412 rule).
    plan1 = crypto.create_lpb2_upload_plan(
        vault_id=vault_id, plain_sha256=plain_sha, total_plain_size=len(plain), rdk=rdk
    )
    plan2 = crypto.create_lpb2_upload_plan(
        vault_id=vault_id, plain_sha256=plain_sha, total_plain_size=len(plain), rdk=rdk
    )
    assert plan1.rel_key == plan2.rel_key
    buf1, buf2 = io.BytesIO(), io.BytesIO()
    crypto.encrypt_lpb2_stream(plan1, io.BytesIO(plain), buf1, rdk=rdk)
    crypto.encrypt_lpb2_stream(plan2, io.BytesIO(plain), buf2, rdk=rdk)
    ct1, ct2 = buf1.getvalue(), buf2.getvalue()
    assert ct1 != ct2
    for ct in (ct1, ct2):
        out = io.BytesIO()
        res = crypto.decrypt_lpb2_stream(
            io.BytesIO(ct),
            out,
            vault_id=vault_id,
            rel_key=plan1.rel_key,
            expected_plain_sha256=plain_sha,
            expected_plain_size=len(plain),
            expected_partition="media",
            rdk=rdk,
        )
        assert out.getvalue() == plain
        assert res.plain_sha256 == plain_sha

    # Negative guards: wrong rel_key, wrong expected_size, wrong expected_sha, trailing byte,
    # truncated stream, non-zero reserved byte, > 512 MiB cap
    with pytest.raises(S3CryptoError) as exc_key:
        crypto.decrypt_lpb2_stream(
            io.BytesIO(ct1),
            io.BytesIO(),
            vault_id=vault_id,
            rel_key="blobs/" + "0" * 64 + ".lpb",
            expected_plain_sha256=plain_sha,
            expected_plain_size=len(plain),
            expected_partition="media",
            rdk=rdk,
        )
    assert exc_key.value.code == "LPB2_KEY_MISMATCH"

    with pytest.raises(S3CryptoError) as exc_sz:
        crypto.decrypt_lpb2_stream(
            io.BytesIO(ct1),
            io.BytesIO(),
            vault_id=vault_id,
            rel_key=plan1.rel_key,
            expected_plain_sha256=plain_sha,
            expected_plain_size=len(plain) + 1,
            expected_partition="media",
            rdk=rdk,
        )
    assert exc_sz.value.code == "LPB2_SIZE_MISMATCH"

    with pytest.raises(S3CryptoError) as exc_trail:
        crypto.decrypt_lpb2_stream(
            io.BytesIO(ct1 + b"\x00"),
            io.BytesIO(),
            vault_id=vault_id,
            rel_key=plan1.rel_key,
            expected_plain_sha256=plain_sha,
            expected_plain_size=len(plain),
            expected_partition="media",
            rdk=rdk,
        )
    assert exc_trail.value.code == "LPB2_TRAILING_BYTES"

    with pytest.raises(S3CryptoError) as exc_trunc:
        crypto.decrypt_lpb2_stream(
            io.BytesIO(ct1[:-1]),
            io.BytesIO(),
            vault_id=vault_id,
            rel_key=plan1.rel_key,
            expected_plain_sha256=plain_sha,
            expected_plain_size=len(plain),
            expected_partition="media",
            rdk=rdk,
        )
    assert exc_trunc.value.code == "LPB2_TRUNCATED"

    bad_reserved = bytearray(ct1)
    bad_reserved[47] = 1
    with pytest.raises(S3CryptoError) as exc_res:
        crypto.decrypt_lpb2_stream(
            io.BytesIO(bytes(bad_reserved)),
            io.BytesIO(),
            vault_id=vault_id,
            rel_key=plan1.rel_key,
            expected_plain_sha256=plain_sha,
            expected_plain_size=len(plain),
            expected_partition="media",
            rdk=rdk,
        )
    assert exc_res.value.code == "INVALID_LPB2"

    with pytest.raises(S3CryptoError) as exc_cap:
        crypto.create_lpb2_upload_plan(
            vault_id=vault_id,
            plain_sha256=plain_sha,
            total_plain_size=LPB2_MAX_BLOB_BYTES + 1,
            rdk=rdk,
        )
    assert exc_cap.value.code == "LPB2_SIZE_LIMIT"


class _InMemoryMiniStore:
    """Minimal in-memory conditional store for unit-testing publish_roster_update_safely."""

    def __init__(self) -> None:
        self.objs: dict[str, tuple[bytes, str]] = {}
        self.etag_seq = 0

    def put_object(
        self,
        rel_key: str,
        body: bytes,
        *,
        if_none_match: str | None = None,
        if_match: str | None = None,
        content_type: str = "application/octet-stream",
    ) -> S3PutResult:
        existing = self.objs.get(rel_key)
        if if_none_match == "*" and existing is not None:
            raise S3PreconditionFailedError("exists")
        if if_match is not None and (existing is None or existing[1] != if_match):
            raise S3PreconditionFailedError("etag mismatch")
        self.etag_seq += 1
        etag = f'"e-{self.etag_seq}"'
        self.objs[rel_key] = (body, etag)
        return S3PutResult(etag=etag)

    def get_object(self, rel_key: str, **_kw: Any) -> S3GetResult | None:
        existing = self.objs.get(rel_key)
        if existing is None:
            return None
        return S3GetResult(body=existing[0], etag=existing[1], content_length=len(existing[0]))


def test_trust_chain_roster_archive_handover_historical_commits_and_snapshots() -> None:
    crypto = CryptographySyncCryptoAdapter()
    vault_id = "ab" * 16
    rdk = b"\x77" * 32
    reg_hash = sha256_bytes(compute_registered_tables_hash_input(["activities", "custom_records"]))
    admin_seed, admin_pub = crypto.generate_ed25519_keypair()
    win1_seed, win1_pub = crypto.generate_ed25519_keypair()
    mob1_seed, mob1_pub = crypto.generate_ed25519_keypair()
    _win2_seed, win2_pub = crypto.generate_ed25519_keypair()
    win1_slot = "11" * 16
    mob1_slot = "22" * 16
    win2_slot = "33" * 16

    cert_win1 = issue_device_cert(
        vault_id=vault_id,
        slot_id=win1_slot,
        instance_id=InstanceId("win-1"),
        device_pubkey_b64=encode_strict_base64(win1_pub),
        role="windows_primary",
        issued_term=1,
        admin_seed_32b=admin_seed,
        crypto=crypto,
    )
    verify_device_cert(
        cert_win1, expected_vault_id=vault_id, expected_admin_pubkey_bytes=admin_pub, crypto=crypto
    )

    # Gen 1: win1 active
    r1 = DeviceRoster(
        format=S3_ROSTER_FORMAT,
        vault_id=vault_id,
        protocol_version=S3_SYNC_PROTOCOL_VERSION,
        schema_version=S3_SYNC_SCHEMA_VERSION,
        registered_tables_hash=reg_hash,
        roster_generation=1,
        prev_roster_digest=None,
        primary_term=1,
        active_primary_slot_id=win1_slot,
        devices=(
            RosterDeviceEntry(
                slot_id=win1_slot,
                instance_id=InstanceId("win-1"),
                role="windows_primary",
                device_pubkey_b64=encode_strict_base64(win1_pub),
                status="active",
                cert=cert_win1,
            ),
        ),
    )
    env_r1 = crypto.seal_lpe2(
        r1.to_canonical_bytes(),
        vault_id=vault_id,
        rel_key=DEVICE_ROSTER_REL_KEY,
        signer_kind=LPE2_SIGNER_ADMIN,
        signer_slot_id_hex="0" * 32,
        signing_seed_32b=admin_seed,
        rdk=rdk,
    )
    store = _InMemoryMiniStore()
    etag1 = store.put_object(DEVICE_ROSTER_REL_KEY, env_r1, if_none_match="*").etag
    vr1 = verify_authenticated_roster(
        None,
        env_r1,
        expected_vault_id=vault_id,
        expected_admin_pubkey_bytes=admin_pub,
        expected_protocol_version=S3_SYNC_PROTOCOL_VERSION,
        expected_schema_version=S3_SYNC_SCHEMA_VERSION,
        expected_registered_tables_hash=reg_hash,
        rdk=rdk,
        crypto=crypto,
    )

    # Same gen + same digest -> idempotent unchanged=True
    vr1_idem = verify_authenticated_roster(
        vr1.checkpoint,
        env_r1,
        expected_vault_id=vault_id,
        expected_admin_pubkey_bytes=admin_pub,
        expected_protocol_version=S3_SYNC_PROTOCOL_VERSION,
        expected_schema_version=S3_SYNC_SCHEMA_VERSION,
        expected_registered_tables_hash=reg_hash,
        rdk=rdk,
        crypto=crypto,
    )
    assert vr1_idem.unchanged is True

    # Gen 2: add mobile device (via deadlock-free publish_roster_update_safely -> archives gen-1 first!)
    cert_mob1 = issue_device_cert(
        vault_id=vault_id,
        slot_id=mob1_slot,
        instance_id=InstanceId("ios-1"),
        device_pubkey_b64=encode_strict_base64(mob1_pub),
        role="mobile_client",
        issued_term=1,
        admin_seed_32b=admin_seed,
        crypto=crypto,
    )
    r2 = DeviceRoster(
        format=S3_ROSTER_FORMAT,
        vault_id=vault_id,
        protocol_version=S3_SYNC_PROTOCOL_VERSION,
        schema_version=S3_SYNC_SCHEMA_VERSION,
        registered_tables_hash=reg_hash,
        roster_generation=2,
        prev_roster_digest=vr1.roster_digest,
        primary_term=1,
        active_primary_slot_id=win1_slot,
        devices=(
            r1.devices[0],
            RosterDeviceEntry(
                slot_id=mob1_slot,
                instance_id=InstanceId("ios-1"),
                role="mobile_client",
                device_pubkey_b64=encode_strict_base64(mob1_pub),
                status="active",
                cert=cert_mob1,
            ),
        ),
    )
    etag2, vr2 = publish_roster_update_safely(
        cast(Any, store),
        current_verified=vr1,
        current_head_etag=etag1,
        next_roster=r2,
        admin_seed_32b=admin_seed,
        expected_admin_pubkey_bytes=admin_pub,
        rdk=rdk,
        crypto=crypto,
    )
    assert roster_archive_rel_key(1) in store.objs

    # Mobile MUST NOT be authorized to sign any snapshot object (P0-01)!
    fake_snap_latest = SnapshotLatestPointer(
        vault_id=vault_id,
        protocol_version=S3_SYNC_PROTOCOL_VERSION,
        schema_version=S3_SYNC_SCHEMA_VERSION,
        registered_tables_hash=reg_hash,
        primary_term=1,
        snapshot_id="snap-1",
        meta_digest=sha256_bytes(b"meta"),
    )
    mob_forged_latest = crypto.seal_lpe2(
        fake_snap_latest.to_canonical_bytes(),
        vault_id=vault_id,
        rel_key="snapshots/terms/1/latest.lpe",
        signer_kind=LPE2_SIGNER_DEVICE,
        signer_slot_id_hex=mob1_slot,
        signing_seed_32b=mob1_seed,
        rdk=rdk,
    )
    with pytest.raises(S3CryptoError) as exc_mob_snap:
        verify_and_authorize_active_envelope(
            mob_forged_latest,
            rel_key="snapshots/terms/1/latest.lpe",
            object_kind=S3ObjectKind.SNAPSHOT_LATEST,
            verified_roster=vr2,
            rdk=rdk,
            crypto=crypto,
        )
    assert exc_mob_snap.value.code == "LPE2_SIGNER_MISMATCH"

    # Build win1 historical commit chain (c1: 0->5, c2: 5->12) and term-1 snapshot (2 parts)
    c1_payload: dict[str, Any] = {
        "commit_id": "c1",
        "from_seq_exclusive": 0,
        "prev_commit_digest": None,
        "prev_commit_id": None,
        "primary_term": 1,
        "protocol_version": S3_SYNC_PROTOCOL_VERSION,
        "registered_tables_hash": str(reg_hash),
        "schema_version": S3_SYNC_SCHEMA_VERSION,
        "slot_id": win1_slot,
        "through_seq": 5,
        "vault_id": vault_id,
    }
    c1_bytes = canonical_json_value(c1_payload).encode("utf-8")
    c1_digest = sha256_bytes(c1_bytes)
    c1_key = f"devices/{win1_slot}/segments/c1.lpe"
    c1_env = crypto.seal_lpe2(
        c1_bytes,
        vault_id=vault_id,
        rel_key=c1_key,
        signer_kind=LPE2_SIGNER_DEVICE,
        signer_slot_id_hex=win1_slot,
        signing_seed_32b=win1_seed,
        rdk=rdk,
    )
    c2_payload: dict[str, Any] = {
        "commit_id": "c2",
        "from_seq_exclusive": 5,
        "prev_commit_digest": str(c1_digest),
        "prev_commit_id": "c1",
        "primary_term": 1,
        "protocol_version": S3_SYNC_PROTOCOL_VERSION,
        "registered_tables_hash": str(reg_hash),
        "schema_version": S3_SYNC_SCHEMA_VERSION,
        "slot_id": win1_slot,
        "through_seq": 12,
        "vault_id": vault_id,
    }
    c2_bytes = canonical_json_value(c2_payload).encode("utf-8")
    c2_digest = sha256_bytes(c2_bytes)
    c2_key = f"devices/{win1_slot}/segments/c2.lpe"
    c2_env = crypto.seal_lpe2(
        c2_bytes,
        vault_id=vault_id,
        rel_key=c2_key,
        signer_kind=LPE2_SIGNER_DEVICE,
        signer_slot_id_hex=win1_slot,
        signing_seed_32b=win1_seed,
        rdk=rdk,
    )

    p0_plain = b'{"part":0}'
    p1_plain = b'{"part":1}'
    p0_key = "snapshots/terms/1/snap-term1/parts/000000.lpe"
    p1_key = "snapshots/terms/1/snap-term1/parts/000001.lpe"
    p0_env = crypto.seal_lpe2(
        p0_plain,
        vault_id=vault_id,
        rel_key=p0_key,
        signer_kind=LPE2_SIGNER_DEVICE,
        signer_slot_id_hex=win1_slot,
        signing_seed_32b=win1_seed,
        rdk=rdk,
    )
    p1_env = crypto.seal_lpe2(
        p1_plain,
        vault_id=vault_id,
        rel_key=p1_key,
        signer_kind=LPE2_SIGNER_DEVICE,
        signer_slot_id_hex=win1_slot,
        signing_seed_32b=win1_seed,
        rdk=rdk,
    )
    snap_meta = SnapshotMeta(
        vault_id=vault_id,
        protocol_version=S3_SYNC_PROTOCOL_VERSION,
        schema_version=S3_SYNC_SCHEMA_VERSION,
        registered_tables_hash=reg_hash,
        primary_term=1,
        snapshot_id="snap-term1",
        part_count=2,
        parts=(
            SnapshotPartRef(
                index=0,
                rel_key=p0_key,
                plain_size=len(p0_plain),
                plain_sha256=sha256_bytes(p0_plain),
                ciphertext_size=len(p0_env),
                ciphertext_sha256=sha256_bytes(p0_env),
            ),
            SnapshotPartRef(
                index=1,
                rel_key=p1_key,
                plain_size=len(p1_plain),
                plain_sha256=sha256_bytes(p1_plain),
                ciphertext_size=len(p1_env),
                ciphertext_sha256=sha256_bytes(p1_env),
            ),
        ),
    )
    meta_digest = sha256_bytes(snap_meta.to_canonical_bytes())
    meta_env = crypto.seal_lpe2(
        snap_meta.to_canonical_bytes(),
        vault_id=vault_id,
        rel_key="snapshots/terms/1/snap-term1/meta.lpe",
        signer_kind=LPE2_SIGNER_DEVICE,
        signer_slot_id_hex=win1_slot,
        signing_seed_32b=win1_seed,
        rdk=rdk,
    )
    latest_ptr = SnapshotLatestPointer(
        vault_id=vault_id,
        protocol_version=S3_SYNC_PROTOCOL_VERSION,
        schema_version=S3_SYNC_SCHEMA_VERSION,
        registered_tables_hash=reg_hash,
        primary_term=1,
        snapshot_id="snap-term1",
        meta_digest=meta_digest,
    )
    latest_env = crypto.seal_lpe2(
        latest_ptr.to_canonical_bytes(),
        vault_id=vault_id,
        rel_key="snapshots/terms/1/latest.lpe",
        signer_kind=LPE2_SIGNER_DEVICE,
        signer_slot_id_hex=win1_slot,
        signing_seed_32b=win1_seed,
        rdk=rdk,
    )

    # Active snapshot verification passes with complete parts, fails with missing part!
    vs_active = verify_authenticated_snapshot(
        vr2,
        term=1,
        latest_envelope=latest_env,
        meta_envelope=meta_env,
        part_envelopes_by_index={0: p0_env, 1: p1_env},
        rdk=rdk,
        crypto=crypto,
    )
    assert vs_active.parts_plaintext == (p0_plain, p1_plain)
    with pytest.raises(S3TrustError) as exc_inc:
        verify_authenticated_snapshot(
            vr2,
            term=1,
            latest_envelope=latest_env,
            meta_envelope=meta_env,
            part_envelopes_by_index={0: p0_env},
            rdk=rdk,
            crypto=crypto,
        )
    assert exc_inc.value.code == "SNAPSHOT_PARTS_INCOMPLETE"

    # Gen 3: Handover win1 (retired) -> win2 (active, primary_term=2)
    cert_win2 = issue_device_cert(
        vault_id=vault_id,
        slot_id=win2_slot,
        instance_id=InstanceId("win-2"),
        device_pubkey_b64=encode_strict_base64(win2_pub),
        role="windows_primary",
        issued_term=2,
        admin_seed_32b=admin_seed,
        crypto=crypto,
    )
    win1_cp = CommitCheckpoint(through_seq=12, last_commit_id="c2", last_commit_digest=c2_digest)
    ho = issue_handover_auth(
        vault_id=vault_id,
        from_slot_id=win1_slot,
        to_slot_id=win2_slot,
        from_term=1,
        to_term=2,
        prev_roster_digest=vr2.roster_digest,
        old_primary_status="retired",
        old_primary_final_checkpoint=win1_cp,
        old_primary_final_snapshot_digest=meta_digest,
        admin_seed_32b=admin_seed,
        crypto=crypto,
    )
    r3 = DeviceRoster(
        format=S3_ROSTER_FORMAT,
        vault_id=vault_id,
        protocol_version=S3_SYNC_PROTOCOL_VERSION,
        schema_version=S3_SYNC_SCHEMA_VERSION,
        registered_tables_hash=reg_hash,
        roster_generation=3,
        prev_roster_digest=vr2.roster_digest,
        primary_term=2,
        active_primary_slot_id=win2_slot,
        devices=(
            RosterDeviceEntry(
                slot_id=win1_slot,
                instance_id=InstanceId("win-1"),
                role="windows_primary",
                device_pubkey_b64=encode_strict_base64(win1_pub),
                status="retired",
                cert=cert_win1,
                final_checkpoint=win1_cp,
                final_snapshot_digest=meta_digest,
            ),
            r2.devices[1],
            RosterDeviceEntry(
                slot_id=win2_slot,
                instance_id=InstanceId("win-2"),
                role="windows_primary",
                device_pubkey_b64=encode_strict_base64(win2_pub),
                status="active",
                cert=cert_win2,
            ),
        ),
        handover_auth=ho,
    )
    _, vr3 = publish_roster_update_safely(
        cast(Any, store),
        current_verified=vr2,
        current_head_etag=etag2,
        next_roster=r3,
        admin_seed_32b=admin_seed,
        expected_admin_pubkey_bytes=admin_pub,
        rdk=rdk,
        crypto=crypto,
    )

    # Skipped generation upgrade (vr1 -> r3): fails WITHOUT gen-2 archive, succeeds WITH gen-2 archive!
    r3_head_env = store.objs[DEVICE_ROSTER_REL_KEY][0]
    with pytest.raises(S3TrustError) as exc_skip:
        verify_authenticated_roster(
            vr1.checkpoint,
            r3_head_env,
            expected_vault_id=vault_id,
            expected_admin_pubkey_bytes=admin_pub,
            expected_protocol_version=S3_SYNC_PROTOCOL_VERSION,
            expected_schema_version=S3_SYNC_SCHEMA_VERSION,
            expected_registered_tables_hash=reg_hash,
            rdk=rdk,
            crypto=crypto,
        )
    assert exc_skip.value.code == "ROSTER_CHAIN_BROKEN"

    arc2_key = roster_archive_rel_key(2)
    vr3_via_skip = verify_authenticated_roster(
        vr1.checkpoint,
        r3_head_env,
        expected_vault_id=vault_id,
        expected_admin_pubkey_bytes=admin_pub,
        expected_protocol_version=S3_SYNC_PROTOCOL_VERSION,
        expected_schema_version=S3_SYNC_SCHEMA_VERSION,
        expected_registered_tables_hash=reg_hash,
        rdk=rdk,
        crypto=crypto,
        intermediate_envelopes=[(arc2_key, store.objs[arc2_key][0])],
    )
    assert vr3_via_skip.roster_digest == vr3.roster_digest

    # Rollback (vr3 -> r1) rejected!
    with pytest.raises(S3TrustError) as exc_rb:
        verify_authenticated_roster(
            vr3.checkpoint,
            env_r1,
            expected_vault_id=vault_id,
            expected_admin_pubkey_bytes=admin_pub,
            expected_protocol_version=S3_SYNC_PROTOCOL_VERSION,
            expected_schema_version=S3_SYNC_SCHEMA_VERSION,
            expected_registered_tables_hash=reg_hash,
            rdk=rdk,
            crypto=crypto,
        )
    assert exc_rb.value.code == "ROSTER_ROLLBACK_DETECTED"

    # Deleting an existing active slot (mob1) in gen 4 is forbidden (R2 P0-01)!
    r4_drop_mob = DeviceRoster(
        format=S3_ROSTER_FORMAT,
        vault_id=vault_id,
        protocol_version=S3_SYNC_PROTOCOL_VERSION,
        schema_version=S3_SYNC_SCHEMA_VERSION,
        registered_tables_hash=reg_hash,
        roster_generation=4,
        prev_roster_digest=vr3.roster_digest,
        primary_term=2,
        active_primary_slot_id=win2_slot,
        devices=(r3.devices[0], r3.devices[2]),
    )
    r4_env = crypto.seal_lpe2(
        r4_drop_mob.to_canonical_bytes(),
        vault_id=vault_id,
        rel_key=DEVICE_ROSTER_REL_KEY,
        signer_kind=LPE2_SIGNER_ADMIN,
        signer_slot_id_hex="0" * 32,
        signing_seed_32b=admin_seed,
        rdk=rdk,
    )
    with pytest.raises(S3TrustError) as exc_del:
        verify_authenticated_roster(
            vr3.checkpoint,
            r4_env,
            expected_vault_id=vault_id,
            expected_admin_pubkey_bytes=admin_pub,
            expected_protocol_version=S3_SYNC_PROTOCOL_VERSION,
            expected_schema_version=S3_SYNC_SCHEMA_VERSION,
            expected_registered_tables_hash=reg_hash,
            rdk=rdk,
            crypto=crypto,
        )
    assert exc_del.value.code == "ROSTER_SLOT_MUTATION_FORBIDDEN"

    # Retired win1 historical commit chain: full genesis chain & incremental stop_at_checkpoint pass;
    # mismatched stop_at_checkpoint digest or missing c1 fails!
    hist_full = verify_historical_commit_chain(
        vr3,
        slot_id=win1_slot,
        commit_envelopes_newest_to_oldest=[(c2_key, c2_env), (c1_key, c1_env)],
        rdk=rdk,
        crypto=crypto,
    )
    assert [c.commit_id for c in hist_full] == ["c1", "c2"]

    c1_cp = CommitCheckpoint(through_seq=5, last_commit_id="c1", last_commit_digest=c1_digest)
    hist_inc = verify_historical_commit_chain(
        vr3,
        slot_id=win1_slot,
        commit_envelopes_newest_to_oldest=[(c2_key, c2_env)],
        stop_at_checkpoint=c1_cp,
        rdk=rdk,
        crypto=crypto,
    )
    assert [c.commit_id for c in hist_inc] == ["c2"]

    bad_cp = CommitCheckpoint(
        through_seq=5, last_commit_id="c1", last_commit_digest=sha256_bytes(b"wrong-branch")
    )
    with pytest.raises(S3TrustError) as exc_branch:
        verify_historical_commit_chain(
            vr3,
            slot_id=win1_slot,
            commit_envelopes_newest_to_oldest=[(c2_key, c2_env)],
            stop_at_checkpoint=bad_cp,
            rdk=rdk,
            crypto=crypto,
        )
    assert exc_branch.value.code == "HISTORICAL_CHAIN_INVALID"

    # Retired win1 term-1 snapshot verifiable ONLY with allow_historical_term=True!
    vs_hist = verify_authenticated_snapshot(
        vr3,
        term=1,
        latest_envelope=latest_env,
        meta_envelope=meta_env,
        part_envelopes_by_index={0: p0_env, 1: p1_env},
        allow_historical_term=True,
        rdk=rdk,
        crypto=crypto,
    )
    assert vs_hist.meta_digest == meta_digest
    with pytest.raises(S3TrustError) as exc_no_hist:
        verify_authenticated_snapshot(
            vr3,
            term=1,
            latest_envelope=latest_env,
            meta_envelope=meta_env,
            part_envelopes_by_index={0: p0_env, 1: p1_env},
            allow_historical_term=False,
            rdk=rdk,
            crypto=crypto,
        )
    assert exc_no_hist.value.code == "SNAPSHOT_TERM_UNAUTHORIZED"
