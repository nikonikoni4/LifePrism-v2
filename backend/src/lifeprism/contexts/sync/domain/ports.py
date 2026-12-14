from __future__ import annotations

from collections.abc import Sequence
from typing import Protocol

from lifeprism.contexts.sync.domain.models import (
    DEFAULT_CHANGES_PAGE_BYTES,
    BatchApplyResult,
    BlobChunk,
    PushAck,
    SyncChangesBatch,
    SyncChangesPage,
    SyncCursor,
    SyncHello,
)
from lifeprism.shared import (
    InstanceId,
    PostSyncHookPort,
    PreSyncHookPort,
    Sha256Hex,
    SyncRow,
)

__all__ = [
    "PostSyncHookPort",
    "PreSyncHookPort",
    "SyncBlobPort",
    "SyncChangesWireEncoderPort",
    "SyncStorePort",
    "SyncTransportPort",
]


class SyncChangesWireEncoderPort(Protocol):
    """Port for exact wire JSON UTF-8 byte sizing and single-pass page encoding (DI from adapters)."""

    def encode_row_bytes(self, row: SyncRow) -> int: ...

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
    ) -> SyncChangesPage: ...

    def apply_batch(
        self,
        batch: SyncChangesBatch,
        *,
        advance_pull_cursor: bool = False,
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
