from __future__ import annotations

from dataclasses import replace

from lifeprism.contexts.time_blocks.domain import (
    TimeBlock,
    TimeBlockRepository,
    normalize_time_block_color,
    normalize_time_block_content,
)
from lifeprism.shared import (
    ClockPort,
    ExpectedVersion,
    InstanceId,
    NotFoundError,
    UnitOfWork,
    ValidationError,
    VersionSnapshot,
    format_utc_us,
    hlc_next,
    new_uuid7,
    normalize_utc_us,
    parse_utc_us,
    require_identifier,
    verify_expected_version,
)


def _snapshot_for(
    block_id: str,
    existing: TimeBlock | None,
    instance_id: InstanceId,
) -> VersionSnapshot:
    if existing is None:
        return VersionSnapshot(
            resource_type="time_block",
            resource_id=block_id,
            instance_id=instance_id,
            state="absent",
            sync_seq=0,
        )
    if existing.deleted_at is not None:
        return VersionSnapshot(
            resource_type="time_block",
            resource_id=block_id,
            instance_id=instance_id,
            state="deleted",
            sync_seq=existing.sync_seq,
            deleted_at=existing.deleted_at,
        )
    return VersionSnapshot(
        resource_type="time_block",
        resource_id=block_id,
        instance_id=instance_id,
        state="active",
        sync_seq=existing.sync_seq,
        latest=existing,
    )


class TimeBlockService:
    """Application service for standalone bidirectional Time Blocks (时段记录)."""

    def __init__(
        self,
        *,
        repo: TimeBlockRepository,
        uow: UnitOfWork,
        clock: ClockPort,
        instance_id: InstanceId,
    ) -> None:
        self._repo = repo
        self._uow = uow
        self._clock = clock
        self._instance_id = instance_id

    def list_blocks(self, *, start_utc: str, end_utc: str) -> list[TimeBlock]:
        try:
            clean_start = normalize_utc_us(start_utc)
            clean_end = normalize_utc_us(end_utc)
            start_us = parse_utc_us(clean_start)
            end_us = parse_utc_us(clean_end)
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_TIME_BLOCK_QUERY") from exc
        if end_us <= start_us:
            raise ValidationError(
                "end_utc must be strictly greater than start_utc",
                code="INVALID_TIME_BLOCK_QUERY",
            )
        return self._repo.list_overlapping(start_utc=clean_start, end_utc=clean_end)

    def get_block(self, block_id: str) -> TimeBlock | None:
        require_identifier(block_id, "block_id")
        existing = self._repo.get_block(block_id)
        if existing is None or existing.deleted_at is not None:
            return None
        return existing

    def create_block(
        self,
        *,
        content: str,
        started_at: str,
        ended_at: str,
        color: str,
        block_id: str | None = None,
    ) -> TimeBlock:
        clean_content = normalize_time_block_content(content)
        clean_color = normalize_time_block_color(color)
        try:
            clean_start = normalize_utc_us(started_at)
            clean_end = normalize_utc_us(ended_at)
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_TIMESTAMP") from exc

        resolved_id: str = (
            require_identifier(block_id, "id") if block_id is not None else new_uuid7()
        )
        with self._uow.transaction():
            now = format_utc_us(self._clock.now_utc())
            item = TimeBlock(
                id=resolved_id,
                content=clean_content,
                started_at=clean_start,
                ended_at=clean_end,
                color=clean_color,
                created_at=now,
                updated_at=now,
                updated_by=self._instance_id,
                deleted_at=None,
                received_from_peer=None,
                sync_seq=0,
            )
            return self._repo.save_block(item)

    def update_block(
        self,
        block_id: str,
        *,
        content: str | None = None,
        started_at: str | None = None,
        ended_at: str | None = None,
        color: str | None = None,
        expected: ExpectedVersion | None = None,
    ) -> TimeBlock:
        require_identifier(block_id, "block_id")
        next_content = normalize_time_block_content(content) if content is not None else None
        next_color = normalize_time_block_color(color) if color is not None else None
        try:
            next_start = normalize_utc_us(started_at) if started_at is not None else None
            next_end = normalize_utc_us(ended_at) if ended_at is not None else None
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_TIMESTAMP") from exc

        with self._uow.transaction():
            existing = self._repo.get_block(block_id)
            if expected is not None:
                verify_expected_version(
                    expected=expected,
                    actual=_snapshot_for(block_id, existing, self._instance_id),
                )
            if existing is None or existing.deleted_at is not None:
                raise NotFoundError(f"Time block not found: {block_id}")

            final_content = next_content if next_content is not None else existing.content
            final_start = next_start if next_start is not None else existing.started_at
            final_end = next_end if next_end is not None else existing.ended_at
            final_color = next_color if next_color is not None else existing.color

            if (
                final_content == existing.content
                and final_start == existing.started_at
                and final_end == existing.ended_at
                and final_color == existing.color
            ):
                return existing

            now = hlc_next(self._clock.now_utc(), existing.updated_at)
            updated = replace(
                existing,
                content=final_content,
                started_at=final_start,
                ended_at=final_end,
                color=final_color,
                updated_at=now,
                updated_by=self._instance_id,
                received_from_peer=None,
            )
            return self._repo.save_block(updated)

    def delete_block(
        self,
        block_id: str,
        *,
        expected: ExpectedVersion | None = None,
    ) -> None:
        require_identifier(block_id, "block_id")
        with self._uow.transaction():
            existing = self._repo.get_block(block_id)
            if expected is not None:
                verify_expected_version(
                    expected=expected,
                    actual=_snapshot_for(block_id, existing, self._instance_id),
                )
                if existing is not None and existing.deleted_at is not None:
                    return
            if existing is None or existing.deleted_at is not None:
                raise NotFoundError(f"Time block not found: {block_id}")
            now = hlc_next(self._clock.now_utc(), existing.updated_at)
            self._repo.save_block(
                replace(
                    existing,
                    deleted_at=now,
                    updated_at=now,
                    updated_by=self._instance_id,
                    received_from_peer=None,
                )
            )
