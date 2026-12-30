from __future__ import annotations

from collections.abc import Callable, Sequence
from contextlib import AbstractContextManager
from typing import Protocol

from lifeprism.contexts.sync.domain.models import (
    DEFAULT_CHANGES_PAGE_BYTES,
    BatchApplyResult,
    BlobChunk,
    LanSyncSessionLease,
    PushAck,
    S3LeaseToken,
    SyncChangesBatch,
    SyncChangesPage,
    SyncCursor,
    SyncHello,
)
from lifeprism.shared import (
    InstanceId,
    MobileTypeCreationProof,
    PostSyncHookPort,
    PreSyncHookPort,
    RecordTypeDependencyHint,
    Sha256Hex,
    SyncApplyContext,
    SyncRole,
    SyncRow,
)

__all__ = [
    "PostSyncHookPort",
    "PreSyncHookPort",
    "SyncBlobPort",
    "SyncChangesWireEncoderPort",
    "SyncChannelCoordinatorPort",
    "SyncStorePort",
    "SyncTransportPort",
]


class SyncChannelCoordinatorPort(Protocol):
    """Single-channel mutual exclusion & explicit LAN session lease coordinator."""

    @property
    def s3_enabled(self) -> bool: ...

    def set_s3_enabled(self, enabled: bool, *, drain_timeout_s: float = 5.0) -> None: ...

    def acquire_s3(self, owner_id: str, *, drain_timeout_s: float = 5.0) -> S3LeaseToken: ...

    def release_s3(self, token: S3LeaseToken) -> None: ...

    def s3_lease(
        self, owner_id: str, *, drain_timeout_s: float = 5.0
    ) -> AbstractContextManager[S3LeaseToken]: ...

    def acquire_lan_client(self, owner_id: str, *, drain_timeout_s: float = 5.0) -> int: ...

    def release_lan_client(self, owner_id: str, lease_generation: int) -> None: ...

    def lan_client_lease(
        self, owner_id: str, *, drain_timeout_s: float = 5.0
    ) -> AbstractContextManager[int]: ...

    def acquire_lan_session(
        self,
        peer_instance_id: InstanceId,
        *,
        ttl_seconds: float = 60.0,
        drain_timeout_s: float = 5.0,
    ) -> LanSyncSessionLease: ...

    def heartbeat_lan_session(
        self,
        session_id: str,
        peer_instance_id: InstanceId,
        lease_generation: int,
        *,
        ttl_seconds: float | None = None,
    ) -> LanSyncSessionLease: ...

    def release_lan_session(
        self,
        session_id: str,
        peer_instance_id: InstanceId,
        lease_generation: int,
        *,
        drain_timeout_s: float = 5.0,
    ) -> None: ...

    def lan_operation(
        self,
        session_id: str,
        peer_instance_id: InstanceId,
        lease_generation: int,
    ) -> AbstractContextManager[None]: ...

    def legacy_lan_operation(self) -> AbstractContextManager[None]: ...

    def lan_commit_permit(
        self,
        session_id: str,
        peer_instance_id: InstanceId,
        lease_generation: int,
    ) -> AbstractContextManager[None]: ...


class SyncChangesWireEncoderPort(Protocol):
    """Port for exact wire JSON UTF-8 byte sizing and single-pass page encoding (DI from adapters)."""

    def encode_row_bytes(self, row: SyncRow) -> int: ...

    def encode_creation_proof_bytes(self, proof: MobileTypeCreationProof) -> int: ...

    def encode_dependency_hint_bytes(self, hint: RecordTypeDependencyHint) -> int: ...

    def encode_page(self, page: SyncChangesPage) -> bytes: ...

    def encode_push_batch(self, batch: SyncChangesBatch) -> bytes: ...


class SyncStorePort(Protocol):
    """Outbound persistence port for table-agnostic incremental extraction, merge, and cursors."""

    @property
    def instance_id(self) -> InstanceId: ...

    @property
    def registered_tables(self) -> frozenset[str]: ...

    def current_sync_seq(self) -> int: ...

    def get_cursor(self, peer_instance_id: InstanceId) -> SyncCursor: ...

    def advance_pushed_seq(self, peer_instance_id: InstanceId, seq: int) -> None: ...

    def get_changes_since(
        self,
        since_seq: int,
        target_peer_id: InstanceId,
    ) -> SyncChangesBatch: ...

    def get_changes_page(
        self,
        since_seq: int,
        target_peer_id: InstanceId,
        *,
        upper_seq: int | None = None,
        max_bytes: int = DEFAULT_CHANGES_PAGE_BYTES,
        for_push: bool = False,
        publish_role: SyncRole = "windows_primary",
    ) -> SyncChangesPage: ...

    def apply_batch(
        self,
        batch: SyncChangesBatch,
        *,
        advance_pull_cursor: bool = False,
        apply_context: SyncApplyContext | None = None,
        before_commit: Callable[[], AbstractContextManager[None]] | None = None,
    ) -> BatchApplyResult: ...

    def active_blob_hashes(self) -> list[Sha256Hex]: ...

    def active_blob_sizes(self) -> dict[Sha256Hex, frozenset[int]]: ...


class SyncBlobPort(Protocol):
    """Integrity-verified streaming, resumable content-addressed blob port for sync."""

    def has_verified(
        self,
        sha256: Sha256Hex,
        *,
        expected_size: int | None = None,
    ) -> bool: ...

    def read_verified_chunk(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        length: int,
        expected_size: int,
    ) -> bytes | None: ...

    def partial_size(self, sha256: Sha256Hex) -> int: ...

    def reset_partial_if_oversized(
        self,
        sha256: Sha256Hex,
        *,
        expected_size: int,
    ) -> int: ...

    def write_chunk(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        data: bytes,
        expected_total_size: int | None = None,
    ) -> int: ...

    def finalize_partial(
        self,
        sha256: Sha256Hex,
        *,
        expected_total_size: int,
        commit_permit_factory: Callable[[], AbstractContextManager[None]] | None = None,
    ) -> Sha256Hex: ...

    def abort_partial(self, sha256: Sha256Hex) -> None: ...


class SyncTransportPort(Protocol):
    """Abstract peer transport implemented by top-layer adapters/sync/ (LAN HTTP, relay, etc.)."""

    def hello(self) -> SyncHello: ...

    def pull_changes(
        self,
        client_instance_id: InstanceId,
        since_seq: int,
        *,
        upper_seq: int | None = None,
        max_bytes: int | None = None,
    ) -> SyncChangesPage: ...

    def push_changes(self, batch: SyncChangesBatch) -> PushAck: ...

    def missing_blobs(self, sha256_list: Sequence[Sha256Hex]) -> list[Sha256Hex]: ...

    def download_blob_chunk(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        length: int,
    ) -> BlobChunk | None: ...

    def blob_upload_offset(self, sha256: Sha256Hex) -> int: ...

    def upload_blob_chunk(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        data: bytes,
    ) -> int: ...

    def finalize_blob_upload(self, sha256: Sha256Hex) -> None: ...
