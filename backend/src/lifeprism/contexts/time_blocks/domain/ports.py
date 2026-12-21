from __future__ import annotations

from typing import Protocol

from lifeprism.contexts.time_blocks.domain.entities import TimeBlock
from lifeprism.shared import UtcTimestamp


class TimeBlockRepository(Protocol):
    def list_overlapping(
        self,
        *,
        start_utc: UtcTimestamp,
        end_utc: UtcTimestamp,
    ) -> list[TimeBlock]: ...

    def get_block(self, block_id: str) -> TimeBlock | None: ...

    def save_block(self, item: TimeBlock) -> TimeBlock: ...
