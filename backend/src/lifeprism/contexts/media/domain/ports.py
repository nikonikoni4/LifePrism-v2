from __future__ import annotations

from collections.abc import Iterable, Iterator, Sequence
from typing import Protocol

from lifeprism.contexts.media.domain.entities import MediaAttachment
from lifeprism.shared import Sha256Hex


class MediaRepository(Protocol):
    """Outbound persistence port for shared media_attachments rows."""

    def get(self, attachment_id: str) -> MediaAttachment | None: ...

    def stage(self, attachment: MediaAttachment) -> None: ...

    def get_staged(self, attachment_id: str) -> MediaAttachment | None: ...

    def discard_staged(self, attachment_id: str) -> bool: ...

    def list_by_owner(
        self,
        owner_type: str,
        owner_id: str,
        *,
        include_deleted: bool = False,
    ) -> list[MediaAttachment]: ...

    def list_by_owner_type(
        self,
        owner_type: str,
        *,
        include_deleted: bool = False,
    ) -> list[MediaAttachment]: ...

    def active_blob_hashes(self) -> list[Sha256Hex]: ...

    def save(self, attachment: MediaAttachment) -> MediaAttachment: ...


class BlobReadStream(Protocol):
    """Single-handle read-only blob stream (eliminates per-chunk open/stat TOCTOU)."""

    @property
    def size(self) -> int: ...

    def iter_range(
        self,
        start: int,
        end_inclusive: int,
        *,
        chunk_size: int = 256 * 1024,
    ) -> Iterator[bytes]: ...

    def close(self) -> None: ...


class BlobIngestWriter(Protocol):
    """Incremental constant-memory blob writer with atomic content-addressed commit."""

    def write(self, chunk: bytes) -> None: ...

    def commit(self) -> tuple[Sha256Hex, int]: ...

    def abort(self) -> None: ...


class BlobStorePort(Protocol):
    """Outbound immutable content-addressed SHA-256 binary blob storage port."""

    def has(self, sha256: Sha256Hex) -> bool: ...

    def stat_size(self, sha256: Sha256Hex) -> int | None: ...

    def get(self, sha256: Sha256Hex, *, verify: bool = True) -> bytes | None: ...

    def read_chunk(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        length: int,
    ) -> bytes | None: ...

    def open_read_stream(self, sha256: Sha256Hex) -> BlobReadStream | None: ...

    def put(self, data: bytes, *, expected_sha256: Sha256Hex | None = None) -> Sha256Hex: ...

    def begin_ingest(
        self,
        *,
        max_bytes: int | None = None,
        expected_sha256: Sha256Hex | None = None,
    ) -> BlobIngestWriter: ...

    def put_stream(
        self,
        chunks: Iterable[bytes],
        *,
        max_bytes: int | None = None,
        expected_sha256: Sha256Hex | None = None,
    ) -> tuple[Sha256Hex, int]: ...

    def missing_from(self, sha256_list: Sequence[Sha256Hex]) -> list[Sha256Hex]: ...
