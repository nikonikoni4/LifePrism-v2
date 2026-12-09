from __future__ import annotations

from collections.abc import Sequence
from typing import Protocol

from lifeprism.contexts.sync.domain.models import (
    BatchApplyResult,
    BlobChunk,
    PushAck,
    SyncChangesBatch,
    SyncCursor,
    SyncHello,
)
from lifeprism.shared import (
    InstanceId,
    PostSyncHookPort,
    PreSyncHookPort,
    Sha256Hex,
)

__all__ = [
    "PostSyncHookPort",
    "PreSyncHookPort",
    "SyncBlobPort",
    "SyncStorePort",
    "SyncTransportPort",
]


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

    def apply_batch(
        self,
        batch: SyncChangesBatch,
        *,
        advance_pull_cursor: bool = False,
    ) -> BatchApplyResult: ...

    def active_blob_hashes(self) -> list[Sha256Hex]: ...

    def active_blob_sizes(self) -> dict[Sha256Hex, frozenset[int]]: ...


class SyncBlobPort(Protocol):
    """Streaming, resumable content-addressed blob port (satisfied by LocalBlobStore)."""

    def has(self, sha256: Sha256Hex) -> bool: ...

    def stat_size(self, sha256: Sha256Hex) -> int | None: ...

    def read_chunk(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        length: int,
    ) -> bytes | None: ...

    def partial_size(self, sha256: Sha256Hex) -> int: ...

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
    ) -> Sha256Hex: ...

    def abort_partial(self, sha256: Sha256Hex) -> None: ...

    def missing_from(self, sha256_list: Sequence[Sha256Hex]) -> list[Sha256Hex]: ...


class SyncTransportPort(Protocol):
    """Abstract peer transport implemented by top-layer adapters/sync/ (LAN HTTP, relay, etc.)."""

    def hello(self) -> SyncHello: ...

    def pull_changes(
        self,
        client_instance_id: InstanceId,
        since_seq: int,
    ) -> SyncChangesBatch: ...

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
