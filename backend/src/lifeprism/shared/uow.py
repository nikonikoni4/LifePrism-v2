from __future__ import annotations

from contextlib import AbstractContextManager
from typing import Protocol


class UnitOfWork(Protocol):
    """Minimal transaction boundary consumed by application services without importing sqlite3."""

    def transaction(self) -> AbstractContextManager[object]: ...
