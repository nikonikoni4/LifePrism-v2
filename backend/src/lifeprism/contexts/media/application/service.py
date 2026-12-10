from __future__ import annotations

from collections.abc import Iterable

from lifeprism.contexts.media.domain import (
    BlobStorePort,
    MediaAttachment,
    MediaKind,
    MediaRepository,
    normalize_ext,
)
from lifeprism.shared import (
    ClockPort,
    ConflictError,
    InstanceId,
    NotFoundError,
    Sha256Hex,
    UnitOfWork,
    ValidationError,
    normalize_lf,
    require_identifier,
    require_sqlite_non_neg_int,
    require_valid_utf8,
    sha256_bytes,
    validate_sha256,
)

DEFAULT_MAX_MEDIA_BLOB_BYTES = 512 * 1024 * 1024
_PROBE_SHA256 = Sha256Hex("0" * 64)


class MediaService:
    """Stateless application service managing immutable content-addressed media attachments."""

    def __init__(
        self,
        *,
        media_repo: MediaRepository,
        blob_store: BlobStorePort,
        uow: UnitOfWork,
        clock: ClockPort,
        instance_id: InstanceId,
    ) -> None:
        self._media = media_repo
        self._blobs = blob_store
        self._uow = uow
        self._clock = clock
        self._instance_id = instance_id

    def attach_bytes(
        self,
        *,
        owner_type: str,
        owner_id: str,
        data: bytes,
        media_kind: MediaKind,
        ext: str,
        mime_type: str,
        sort_order: int = 0,
        transcript_text: str | None = None,
        attachment_id: str | None = None,
    ) -> MediaAttachment:
        """Validate metadata strictly first, write verified blob atomically, then save DB row."""
        digest = sha256_bytes(data)
        try:
            clean_ext = normalize_ext(ext)
            candidate = MediaAttachment.create(
                owner_type=owner_type,
                owner_id=owner_id,
                sha256=digest,
                media_kind=media_kind,
                ext=clean_ext,
                mime_type=mime_type,
                size_bytes=len(data),
                now_utc=self._clock.now_utc(),
                actor=self._instance_id,
                sort_order=sort_order,
                transcript_text=transcript_text,
                attachment_id=attachment_id,
            )
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MEDIA_ATTACHMENT") from exc

        if attachment_id is not None and self._media.get(candidate.id) is not None:
            raise ConflictError(
                f"Media attachment already exists: {candidate.id}",
                code="DUPLICATE_MEDIA_ID",
            )

        # Persist verified immutable blob first so DB rows created locally always resolve on disk.
        self._blobs.put(data, expected_sha256=digest)
        with self._uow.transaction():
            if attachment_id is not None and self._media.get(candidate.id) is not None:
                raise ConflictError(
                    f"Media attachment already exists: {candidate.id}",
                    code="DUPLICATE_MEDIA_ID",
                )
            return self._media.save(candidate)

    def attach_stream(
        self,
        *,
        owner_type: str,
        owner_id: str,
        chunks: Iterable[bytes],
        media_kind: MediaKind,
        ext: str,
        mime_type: str,
        max_bytes: int = DEFAULT_MAX_MEDIA_BLOB_BYTES,
        sort_order: int = 0,
        transcript_text: str | None = None,
        attachment_id: str | None = None,
    ) -> MediaAttachment:
        """Validate metadata strictly BEFORE streaming chunks to disk, then commit DB row."""
        try:
            checked_max = require_sqlite_non_neg_int(max_bytes, "max_bytes")
            clean_ext = normalize_ext(ext)
            probe = MediaAttachment.create(
                owner_type=owner_type,
                owner_id=owner_id,
                sha256=_PROBE_SHA256,
                media_kind=media_kind,
                ext=clean_ext,
                mime_type=mime_type,
                size_bytes=0,
                now_utc=self._clock.now_utc(),
                actor=self._instance_id,
                sort_order=sort_order,
                transcript_text=transcript_text,
                attachment_id=attachment_id,
            )
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MEDIA_ATTACHMENT") from exc

        if attachment_id is not None and self._media.get(probe.id) is not None:
            raise ConflictError(
                f"Media attachment already exists: {probe.id}",
                code="DUPLICATE_MEDIA_ID",
            )

        digest, total_size = self._blobs.put_stream(chunks, max_bytes=checked_max)
        candidate = MediaAttachment.create(
            owner_type=owner_type,
            owner_id=owner_id,
            sha256=digest,
            media_kind=media_kind,
            ext=clean_ext,
            mime_type=mime_type,
            size_bytes=total_size,
            now_utc=self._clock.now_utc(),
            actor=self._instance_id,
            sort_order=sort_order,
            transcript_text=transcript_text,
            attachment_id=probe.id,
        )
        with self._uow.transaction():
            if attachment_id is not None and self._media.get(candidate.id) is not None:
                raise ConflictError(
                    f"Media attachment already exists: {candidate.id}",
                    code="DUPLICATE_MEDIA_ID",
                )
            return self._media.save(candidate)

    def get_attachment(self, attachment_id: str) -> MediaAttachment | None:
        """Fetch an active media attachment by ID (pure read)."""
        try:
            checked_id = require_identifier(attachment_id, "attachment_id")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MEDIA_ID") from exc
        item = self._media.get(checked_id)
        if item is None or item.is_deleted:
            return None
        return item

    def stat_blob(self, sha256: Sha256Hex) -> int | None:
        """Return local blob byte length without reading payload into RAM (for HTTP Range)."""
        try:
            checked = validate_sha256(str(sha256))
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_SHA256") from exc
        return self._blobs.stat_size(checked)

    def read_blob(self, sha256: Sha256Hex, *, verify: bool = True) -> bytes | None:
        """Read verified raw blob bytes by SHA-256 (returns None if not yet synced locally)."""
        try:
            checked = validate_sha256(str(sha256))
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_SHA256") from exc
        return self._blobs.get(checked, verify=verify)

    def read_blob_chunk(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        length: int,
    ) -> bytes | None:
        """Read a constant-memory byte slice `[offset, offset + length)` for streaming/Range IO."""
        try:
            checked = validate_sha256(str(sha256))
            checked_offset = require_sqlite_non_neg_int(offset, "offset")
            checked_length = require_sqlite_non_neg_int(length, "length")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_CHUNK_RANGE") from exc
        if checked_length < 1:
            raise ValidationError(
                f"Chunk length must be >= 1, got {length!r}",
                code="INVALID_CHUNK_RANGE",
            )
        return self._blobs.read_chunk(checked, offset=checked_offset, length=checked_length)

    def list_for_owner(
        self,
        owner_type: str,
        owner_id: str,
        *,
        include_deleted: bool = False,
    ) -> list[MediaAttachment]:
        try:
            clean_type = require_identifier(owner_type.strip(), "owner_type")
            clean_id = require_identifier(owner_id.strip(), "owner_id")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MEDIA_OWNER") from exc
        return self._media.list_by_owner(
            clean_type,
            clean_id,
            include_deleted=include_deleted,
        )

    def update_transcript(
        self,
        attachment_id: str,
        transcript_text: str | None,
    ) -> MediaAttachment:
        """Update ASR transcript text on an active attachment (canonical LF, idempotent)."""
        try:
            checked_id = require_identifier(attachment_id, "attachment_id")
            normalized = (
                normalize_lf(require_valid_utf8(transcript_text, "transcript_text"))
                if transcript_text is not None
                else None
            )
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_TRANSCRIPT") from exc

        with self._uow.transaction():
            existing = self._media.get(checked_id)
            if existing is None or existing.is_deleted:
                raise NotFoundError(f"Media attachment not found: {checked_id}")
            if existing.transcript_text == normalized:
                return existing
            updated = existing.update_transcript(
                transcript_text=normalized,
                now_utc=self._clock.now_utc(),
                actor=self._instance_id,
            )
            return self._media.save(updated)

    def update_sort_order(self, attachment_id: str, sort_order: int) -> MediaAttachment:
        """Reorder an active attachment monotonically (idempotent when unchanged)."""
        try:
            checked_id = require_identifier(attachment_id, "attachment_id")
            checked_order = require_sqlite_non_neg_int(sort_order, "sort_order")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_SORT_ORDER") from exc

        with self._uow.transaction():
            existing = self._media.get(checked_id)
            if existing is None or existing.is_deleted:
                raise NotFoundError(f"Media attachment not found: {checked_id}")
            if existing.sort_order == checked_order:
                return existing
            updated = existing.update_sort_order(
                sort_order=checked_order,
                now_utc=self._clock.now_utc(),
                actor=self._instance_id,
            )
            return self._media.save(updated)

    def delete_attachment(self, attachment_id: str) -> bool:
        """Soft-delete metadata only (shared content-addressed blobs are never eagerly unlinked)."""
        try:
            checked_id = require_identifier(attachment_id, "attachment_id")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MEDIA_ID") from exc
        with self._uow.transaction():
            existing = self._media.get(checked_id)
            if existing is None or existing.is_deleted:
                return False
            deleted = existing.soft_delete(
                now_utc=self._clock.now_utc(),
                actor=self._instance_id,
            )
            self._media.save(deleted)
            return True
