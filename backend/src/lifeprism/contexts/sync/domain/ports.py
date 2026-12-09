from __future__ import annotations

from collections.abc import Sequence
from typing import Protocol

from lifeprism.contexts.sync.domain.models import (
    BatchApplyResult,
    PushAck,
    SyncChangesBatch,
    SyncCursor,
    SyncHello,
)
from lifeprism.shared import InstanceId, LocalDate, Sha256Hex


class SyncStorePort(Protocol):
    """Outbound persistence port for incremental sync extraction, atomic merge, and cursors."""

    @property
    def instance_id(self) -> InstanceId: ...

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
    """Outbound content-addressed blob port (satisfied structurally by LocalBlobStore)."""

    def has(self, sha256: Sha256Hex) -> bool: ...

    def get(self, sha256: Sha256Hex, *, verify: bool = True) -> bytes | None: ...

    def put(self, data: bytes, *, expected_sha256: Sha256Hex | None = None) -> Sha256Hex: ...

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

    def download_blob(self, sha256: Sha256Hex) -> bytes | None: ...

    def upload_blob(self, sha256: Sha256Hex, data: bytes) -> None: ...


class PreSyncHookPort(Protocol):
    """Optional narrow hook triggered before reading local deltas (e.g. fast-path .md scan)."""

    def before_sync_read(self) -> None: ...


class PostSyncHookPort(Protocol):
    """Optional narrow hook triggered after incoming diary sync mutations commit (e.g. .md mirror)."""

    def on_diary_dates_changed(self, dates: frozenset[LocalDate]) -> None: ...
