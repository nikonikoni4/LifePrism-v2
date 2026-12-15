from __future__ import annotations

from typing import Protocol

from lifeprism.contexts.commitments.domain.entities import (
    Commitment,
    CommitmentStatus,
)


class CommitmentRepository(Protocol):
    def list_commitments(
        self,
        *,
        status: CommitmentStatus | None = None,
    ) -> list[Commitment]: ...
    def get_commitment(self, commitment_id: str) -> Commitment | None: ...
    def save_commitment(self, item: Commitment) -> Commitment: ...
