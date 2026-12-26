from __future__ import annotations

from collections.abc import Callable, Iterable

from lifeprism.contexts.media.domain import (
    BlobIngestWriter,
    BlobReadStream,
    BlobStorePort,
    MediaAttachment,
    MediaKind,
    MediaRepository,
    normalize_ext,
    normalize_mime_type,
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


class MediaUploadSession:
    """Application-level incremental streaming media upload session (metadata pre-validated)."""

    def __init__(
        self,
        *,
        writer: BlobIngestWriter,
        on_commit: Callable[[Sha256Hex, int], MediaAttachment],
    ) -> None:
        self._writer = writer
        self._on_commit = on_commit

    def write(self, chunk: bytes) -> None:
        self._writer.write(chunk)

    def commit(self) -> MediaAttachment:
        digest, total_size = self._writer.commit()
        return self._on_commit(digest, total_size)

    def abort(self) -> None:
        self._writer.abort()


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
        max_blob_bytes: int = DEFAULT_MAX_MEDIA_BLOB_BYTES,
    ) -> None:
        if isinstance(max_blob_bytes, bool) or max_blob_bytes < 1:
            raise ValueError(f"max_blob_bytes must be int >= 1, got {max_blob_bytes!r}")
        self._media = media_repo
        self._blobs = blob_store
        self._uow = uow
        self._clock = clock
        self._instance_id = instance_id
        self._max_blob_bytes = max_blob_bytes

    @property
    def max_blob_bytes(self) -> int:
        return self._max_blob_bytes

    def _require_unused_id(self, attachment_id: str) -> None:
        if self._media.get(attachment_id) or self._media.get_staged(attachment_id):
            raise ConflictError(
                f"Media attachment already exists: {attachment_id}",
                code="DUPLICATE_MEDIA_ID",
            )

    def _commit_uploaded_attachment(
        self,
        *,
        probe: MediaAttachment,
        sha256: Sha256Hex,
        size_bytes: int,
        staged: bool,
    ) -> MediaAttachment:
        candidate = MediaAttachment.create(
            owner_type=probe.owner_type,
            owner_id=probe.owner_id,
            sha256=sha256,
            media_kind=probe.media_kind,
            ext=probe.ext,
            mime_type=probe.mime_type,
            size_bytes=size_bytes,
            now_utc=self._clock.now_utc(),
            actor=self._instance_id,
            sort_order=probe.sort_order,
            transcript_text=probe.transcript_text,
            attachment_id=probe.id,
        )
        with self._uow.transaction():
            self._require_unused_id(candidate.id)
            if staged:
                self._media.stage(candidate)
                return candidate
            return self._media.save(candidate)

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
        if len(data) > self._max_blob_bytes:
            raise ValidationError(
                f"Blob size {len(data)} exceeds limit {self._max_blob_bytes} bytes",
                code="BLOB_TOO_LARGE",
            )
        digest = sha256_bytes(data)
        try:
            clean_ext = normalize_ext(ext)
            clean_mime = normalize_mime_type(mime_type)
            candidate = MediaAttachment.create(
                owner_type=owner_type,
                owner_id=owner_id,
                sha256=digest,
                media_kind=media_kind,
                ext=clean_ext,
                mime_type=clean_mime,
                size_bytes=len(data),
                now_utc=self._clock.now_utc(),
                actor=self._instance_id,
                sort_order=sort_order,
                transcript_text=transcript_text,
                attachment_id=attachment_id,
            )
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MEDIA_ATTACHMENT") from exc

        if attachment_id is not None:
            self._require_unused_id(candidate.id)

        # Persist verified immutable blob first so DB rows created locally always resolve on disk.
        self._blobs.put(data, expected_sha256=digest)
        with self._uow.transaction():
            self._require_unused_id(candidate.id)
            return self._media.save(candidate)

    def begin_stream_upload(
        self,
        *,
        owner_type: str,
        owner_id: str,
        media_kind: MediaKind,
        ext: str,
        mime_type: str,
        max_bytes: int | None = None,
        sort_order: int = 0,
        transcript_text: str | None = None,
        attachment_id: str | None = None,
        staged: bool = False,
    ) -> MediaUploadSession:
        """Validate ALL metadata and duplicate IDs BEFORE opening an incremental blob writer."""
        if staged and (owner_type != "custom_record" or attachment_id is not None):
            raise ValidationError("仅自定义记录可暂存附件。暂存标识由系统分配")
        try:
            effective_max = (
                min(require_sqlite_non_neg_int(max_bytes, "max_bytes"), self._max_blob_bytes)
                if max_bytes is not None
                else self._max_blob_bytes
            )
            clean_ext = normalize_ext(ext)
            clean_mime = normalize_mime_type(mime_type)
            probe = MediaAttachment.create(
                owner_type=owner_type,
                owner_id=owner_id,
                sha256=_PROBE_SHA256,
                media_kind=media_kind,
                ext=clean_ext,
                mime_type=clean_mime,
                size_bytes=0,
                now_utc=self._clock.now_utc(),
                actor=self._instance_id,
                sort_order=sort_order,
                transcript_text=transcript_text,
                attachment_id=attachment_id,
            )
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MEDIA_ATTACHMENT") from exc

        if attachment_id is not None:
            self._require_unused_id(probe.id)

        writer = self._blobs.begin_ingest(max_bytes=effective_max)
        return MediaUploadSession(
            writer=writer,
            on_commit=lambda digest, total_size: self._commit_uploaded_attachment(
                probe=probe,
                sha256=digest,
                size_bytes=total_size,
                staged=staged,
            ),
        )

    def attach_stream(
        self,
        *,
        owner_type: str,
        owner_id: str,
        chunks: Iterable[bytes],
        media_kind: MediaKind,
        ext: str,
        mime_type: str,
        max_bytes: int | None = None,
        sort_order: int = 0,
        transcript_text: str | None = None,
        attachment_id: str | None = None,
    ) -> MediaAttachment:
        """Validate metadata strictly BEFORE streaming chunks to disk, then commit DB row."""
        session = self.begin_stream_upload(
            owner_type=owner_type,
            owner_id=owner_id,
            media_kind=media_kind,
            ext=ext,
            mime_type=mime_type,
            max_bytes=max_bytes,
            sort_order=sort_order,
            transcript_text=transcript_text,
            attachment_id=attachment_id,
        )
        try:
            for chunk in chunks:
                session.write(chunk)
            return session.commit()
        except BaseException:
            session.abort()
            raise

    def consume_record_draft(
        self, owner_id: str, attachment_id: str, *, publish: bool
    ) -> MediaAttachment:
        """Consume only the drafts named by this editor, inside the record save transaction."""
        with self._uow.transaction():
            draft = self._media.get_staged(attachment_id)
            if (
                draft is None
                or draft.owner_type != "custom_record"
                or draft.owner_id != owner_id
                or self._media.get(attachment_id) is not None
            ):
                raise ValidationError("暂存附件不存在或不属于当前记录。请重新添加")
            self._media.discard_staged(attachment_id)
            return self._media.save(draft) if publish else draft

    def get_attachment(
        self, attachment_id: str, *, include_staged: bool = False
    ) -> MediaAttachment | None:
        """Fetch an active media attachment by ID (pure read)."""
        try:
            checked_id = require_identifier(attachment_id, "attachment_id")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MEDIA_ID") from exc
        if include_staged and (draft := self._media.get_staged(checked_id)) is not None:
            return draft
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

    def open_blob_stream(self, sha256: Sha256Hex) -> BlobReadStream | None:
        """Open a single-handle verified blob read stream for Range/full HTTP playback."""
        try:
            checked = validate_sha256(str(sha256))
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_SHA256") from exc
        return self._blobs.open_read_stream(checked)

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

    def list_for_owner_type(
        self,
        owner_type: str,
        *,
        include_deleted: bool = False,
    ) -> list[MediaAttachment]:
        try:
            clean_type = require_identifier(owner_type.strip(), "owner_type")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MEDIA_OWNER") from exc
        return self._media.list_by_owner_type(
            clean_type,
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

    def delete_attachment(self, attachment_id: str, *, staged_only: bool = False) -> bool:
        """Soft-delete metadata only (shared content-addressed blobs are never eagerly unlinked)."""
        try:
            checked_id = require_identifier(attachment_id, "attachment_id")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MEDIA_ID") from exc
        with self._uow.transaction():
            if self._media.discard_staged(checked_id):
                return True
            if staged_only:
                return False
            existing = self._media.get(checked_id)
            if existing is None or existing.is_deleted:
                return False
            deleted = existing.soft_delete(
                now_utc=self._clock.now_utc(),
                actor=self._instance_id,
            )
            self._media.save(deleted)
            return True

    def delete_for_owner(self, owner_type: str, owner_id: str) -> int:
        """Soft-delete all active attachments belonging to a deleted business owner atomically."""
        try:
            clean_type = require_identifier(owner_type.strip(), "owner_type")
            clean_id = require_identifier(owner_id.strip(), "owner_id")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MEDIA_OWNER") from exc
        with self._uow.transaction():
            active_items = self._media.list_by_owner(
                clean_type,
                clean_id,
                include_deleted=False,
            )
            now = self._clock.now_utc()
            deleted_count = 0
            for item in active_items:
                if item.is_deleted:
                    continue
                self._media.save(item.soft_delete(now_utc=now, actor=self._instance_id))
                deleted_count += 1
            return deleted_count
