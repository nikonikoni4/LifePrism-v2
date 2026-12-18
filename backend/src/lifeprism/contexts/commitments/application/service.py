from __future__ import annotations

import uuid
from dataclasses import replace

from lifeprism.contexts.commitments.domain import (
    Commitment,
    CommitmentRepository,
    CommitmentStatus,
)
from lifeprism.shared import (
    ClockPort,
    InstanceId,
    NotFoundError,
    UnitOfWork,
    format_utc_us,
    hlc_next,
)


class CommitmentService:
    """Application service for standalone Commitments list."""

    def __init__(
        self,
        *,
        repo: CommitmentRepository,
        uow: UnitOfWork,
        clock: ClockPort,
        instance_id: InstanceId,
    ) -> None:
        self._repo = repo
        self._uow = uow
        self._clock = clock
        self._instance_id = instance_id

    def list_commitments(
        self,
        *,
        status: CommitmentStatus | None = None,
    ) -> list[Commitment]:
        return self._repo.list_commitments(status=status)

    def create_commitment(
        self,
        *,
        content: str,
        value_label: str = "",
    ) -> Commitment:
        with self._uow.transaction():
            now = format_utc_us(self._clock.now_utc())
            item = Commitment(
                id=f"cmt-{uuid.uuid4().hex[:12]}",
                content=content.strip(),
                value_label=value_label.strip(),
                status="active",
                status_note="",
                created_at=now,
                updated_at=now,
                updated_by=self._instance_id,
                deleted_at=None,
                received_from_peer=None,
                sync_seq=0,
            )
            return self._repo.save_commitment(item)

    def update_commitment(
        self,
        commitment_id: str,
        *,
        content: str | None = None,
        value_label: str | None = None,
        status: CommitmentStatus | None = None,
        status_note: str | None = None,
    ) -> Commitment:
        with self._uow.transaction():
            existing = self._repo.get_commitment(commitment_id)
            if existing is None or existing.deleted_at is not None:
                raise NotFoundError(f"Commitment not found: {commitment_id}")
            now = hlc_next(self._clock.now_utc(), existing.updated_at)
            updated = replace(
                existing,
                content=content.strip() if content is not None else existing.content,
                value_label=(
                    value_label.strip() if value_label is not None else existing.value_label
                ),
                status=status if status is not None else existing.status,
                status_note=(
                    status_note.strip() if status_note is not None else existing.status_note
                ),
                updated_at=now,
                updated_by=self._instance_id,
                received_from_peer=None,
            )
            return self._repo.save_commitment(updated)

    def delete_commitment(self, commitment_id: str) -> None:
        with self._uow.transaction():
            existing = self._repo.get_commitment(commitment_id)
            if existing is None or existing.deleted_at is not None:
                raise NotFoundError(f"Commitment not found: {commitment_id}")
            now = hlc_next(self._clock.now_utc(), existing.updated_at)
            self._repo.save_commitment(
                replace(
                    existing,
                    deleted_at=now,
                    updated_at=now,
                    updated_by=self._instance_id,
                    received_from_peer=None,
                )
            )
