from __future__ import annotations

from collections.abc import Callable, Sequence
from typing import Protocol, runtime_checkable

from lifeprism.contexts.sync.domain.s3_models import (
    ARGON2ID_DEFAULT_M_KIB,
    ARGON2ID_DEFAULT_P,
    ARGON2ID_DEFAULT_T,
    LPB2UploadPlan,
    LPE2Header,
    S3CapabilityReport,
    S3GetResult,
    S3HeadResult,
    S3ListPage,
    S3PutResult,
    S3UploadedPart,
    UnwrappedVaultSecrets,
    VaultHeader,
    VerifiedBlobResult,
)
from lifeprism.shared import Sha256Hex


@runtime_checkable
class BinaryReaderPort(Protocol):
    """Minimal pure-domain binary reader protocol (zero `io` import in domain)."""

    def read(self, size: int = -1, /) -> bytes: ...


@runtime_checkable
class BinaryWriterPort(Protocol):
    """Minimal pure-domain binary writer protocol (zero `io` import in domain)."""

    def write(self, data: bytes, /) -> int: ...


@runtime_checkable
class SyncCryptoPort(Protocol):
    """Pure cryptographic port for LifePrism S3 E2EE envelopes, KDF, Ed25519, and LPB2 streams."""

    def sha256_hex(self, data: bytes) -> Sha256Hex: ...

    def generate_ed25519_keypair(self) -> tuple[bytes, bytes]:
        """Return (private_seed_32b, public_key_32b)."""
        ...

    def ed25519_pubkey_from_seed(self, seed_32b: bytes) -> bytes: ...

    def ed25519_sign(self, seed_32b: bytes, message: bytes) -> bytes: ...

    def ed25519_verify(self, pubkey_32b: bytes, message: bytes, signature_64b: bytes) -> bool: ...

    def generate_recovery_key(self) -> tuple[bytes, str]:
        """Return (rk_16b, formatted_LP2_string)."""
        ...

    def format_recovery_key(self, rk_16b: bytes) -> str: ...

    def parse_recovery_key(self, formatted: str) -> bytes: ...

    def derive_vault_kek(
        self,
        rk_16b: bytes,
        passphrase: str | None,
        *,
        salt_32b: bytes,
        m_kib: int,
        t: int,
        p: int,
    ) -> bytes: ...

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
    ) -> tuple[VaultHeader, UnwrappedVaultSecrets]: ...

    def unwrap_vault_keys(
        self,
        header: VaultHeader,
        *,
        rk_16b: bytes,
        passphrase: str | None,
    ) -> UnwrappedVaultSecrets: ...

    def compute_blinded_blob_rel_key(
        self,
        *,
        vault_id: str,
        plain_sha256: Sha256Hex,
        rdk: bytes,
    ) -> str: ...

    def parse_lpe2_header(self, envelope_bytes: bytes) -> LPE2Header: ...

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
    ) -> bytes: ...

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
    ) -> tuple[LPE2Header, bytes]: ...

    def create_lpb2_upload_plan(
        self,
        *,
        vault_id: str,
        plain_sha256: Sha256Hex,
        total_plain_size: int,
        rdk: bytes,
    ) -> LPB2UploadPlan: ...

    def encrypt_lpb2_stream(
        self,
        plan: LPB2UploadPlan,
        plaintext_reader: BinaryReaderPort,
        ciphertext_writer: BinaryWriterPort,
        *,
        rdk: bytes,
    ) -> int: ...

    def encrypt_lpb2_part(
        self,
        plan: LPB2UploadPlan,
        plain_part_bytes: bytes,
        *,
        part_number: int,
        chunks_per_part: int,
        rdk: bytes,
    ) -> bytes: ...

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
    ) -> VerifiedBlobResult: ...


@runtime_checkable
class AppendOnlyObjectStorePort(Protocol):
    """Append-only S3-compatible object store port for ObjectSyncEngine (ZERO delete_object!)."""

    def head_object(self, rel_key: str) -> S3HeadResult | None: ...

    def get_object(
        self,
        rel_key: str,
        *,
        if_none_match: str | None = None,
        if_match: str | None = None,
        byte_range: tuple[int, int] | None = None,
        max_bytes: int | None = None,
    ) -> S3GetResult | None: ...

    def get_object_stream(
        self,
        rel_key: str,
        sink: BinaryWriterPort,
        *,
        if_match: str | None = None,
        max_bytes: int | None = None,
    ) -> S3HeadResult | None: ...

    def put_object(
        self,
        rel_key: str,
        body: bytes,
        *,
        if_none_match: str | None = None,
        if_match: str | None = None,
        content_type: str = "application/octet-stream",
    ) -> S3PutResult: ...

    def list_objects(
        self,
        prefix: str = "",
        *,
        continuation_token: str | None = None,
        max_keys: int = 1000,
    ) -> S3ListPage: ...

    def create_multipart_upload(
        self,
        rel_key: str,
        *,
        content_type: str = "application/octet-stream",
    ) -> str: ...

    def upload_part(
        self,
        rel_key: str,
        *,
        upload_id: str,
        part_number: int,
        body: bytes,
    ) -> S3UploadedPart: ...

    def list_parts(
        self,
        rel_key: str,
        *,
        upload_id: str,
    ) -> tuple[S3UploadedPart, ...]: ...

    def complete_multipart_upload(
        self,
        rel_key: str,
        *,
        upload_id: str,
        parts: Sequence[S3UploadedPart],
        if_none_match: str | None = None,
    ) -> S3PutResult: ...

    def abort_multipart_upload(self, rel_key: str, *, upload_id: str) -> None: ...

    def probe_capabilities(
        self,
        *,
        probe_id_factory: Callable[[], str] | None = None,
    ) -> S3CapabilityReport: ...

    def close(self) -> None: ...


@runtime_checkable
class ObjectStorePort(AppendOnlyObjectStorePort, Protocol):
    """Extended object store port including delete_object solely for capability probe cleanup & tests."""

    def delete_object(self, rel_key: str) -> None: ...
