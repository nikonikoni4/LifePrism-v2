from __future__ import annotations

from collections.abc import Sequence
from typing import Protocol

from lifeprism.contexts.media.domain.entities import MediaAttachment
from lifeprism.shared import Sha256Hex


class MediaRepository(Protocol):
    """Outbound persistence port for shared media_attachments rows."""

    def get(self, attachment_id: str) -> MediaAttachment | None: ...

    def list_by_owner(
        self,
        owner_type: str,
        owner_id: str,
        *,
        include_deleted: bool = False,
    ) -> list[MediaAttachment]: ...

    def active_blob_hashes(self) -> list[Sha256Hex]: ...

    def save(self, attachment: MediaAttachment) -> MediaAttachment: ...


class BlobStorePort(Protocol):
    """Outbound immutable content-addressed SHA-256 binary blob storage port."""

    def has(self, sha256: Sha256Hex) -> bool: ...

    def get(self, sha256: Sha256Hex, *, verify: bool = True) -> bytes | None: ...

    def put(self, data: bytes, *, expected_sha256: Sha256Hex | None = None) -> Sha256Hex: ...

    def missing_from(self, sha256_list: Sequence[Sha256Hex]) -> list[Sha256Hex]: ...
