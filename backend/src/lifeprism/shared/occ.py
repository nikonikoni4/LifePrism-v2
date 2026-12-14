from __future__ import annotations

from dataclasses import dataclass
from typing import Literal

from lifeprism.shared.errors import ConflictError, NotFoundError
from lifeprism.shared.ids import InstanceId, UtcTimestamp
from lifeprism.shared.time import parse_utc_us
from lifeprism.shared.validation import require_identifier, require_sqlite_non_neg_int

ResourceState = Literal["absent", "active", "deleted"]
VALID_RESOURCE_STATES: frozenset[str] = frozenset({"absent", "active", "deleted"})
StaleVersionCode = Literal["STALE_VERSION", "INSTANCE_MISMATCH"]


@dataclass(frozen=True, slots=True)
class ExpectedVersion:
    """Explicit three-state local optimistic concurrency baseline bound to one DB instance."""

    instance_id: InstanceId
    state: ResourceState
    sync_seq: int

    def __post_init__(self) -> None:
        require_identifier(str(self.instance_id), "expected_instance_id")
        if self.state not in VALID_RESOURCE_STATES:
            raise ValueError(
                f"expected_state must be one of {sorted(VALID_RESOURCE_STATES)}, got {self.state!r}"
            )
        require_sqlite_non_neg_int(self.sync_seq, "expected_sync_seq")
        if self.state == "absent":
            if self.sync_seq != 0:
                raise ValueError("expected_sync_seq must be 0 when expected_state is 'absent'")
        elif self.sync_seq < 1:
            raise ValueError(
                f"expected_sync_seq must be >= 1 when expected_state is {self.state!r}"
            )

    @classmethod
    def absent(cls, instance_id: InstanceId) -> ExpectedVersion:
        return cls(instance_id=instance_id, state="absent", sync_seq=0)

    @classmethod
    def active(cls, instance_id: InstanceId, sync_seq: int) -> ExpectedVersion:
        return cls(instance_id=instance_id, state="active", sync_seq=sync_seq)

    @classmethod
    def deleted(cls, instance_id: InstanceId, sync_seq: int) -> ExpectedVersion:
        return cls(instance_id=instance_id, state="deleted", sync_seq=sync_seq)

    @classmethod
    def from_snapshot(cls, snapshot: VersionSnapshot) -> ExpectedVersion:
        return cls(
            instance_id=snapshot.instance_id,
            state=snapshot.state,
            sync_seq=snapshot.sync_seq,
        )


@dataclass(frozen=True, slots=True)
class VersionSnapshot:
    """Authoritative in-transaction resource state snapshot used for 404 and 409 responses."""

    resource_type: str
    resource_id: str
    instance_id: InstanceId
    state: ResourceState
    sync_seq: int
    deleted_at: UtcTimestamp | None = None
    latest: object | None = None

    def __post_init__(self) -> None:
        require_identifier(self.resource_type, "resource_type")
        require_identifier(self.resource_id, "resource_id")
        require_identifier(str(self.instance_id), "instance_id")
        if self.state not in VALID_RESOURCE_STATES:
            raise ValueError(
                f"resource_state must be one of {sorted(VALID_RESOURCE_STATES)}, got {self.state!r}"
            )
        require_sqlite_non_neg_int(self.sync_seq, "sync_seq")
        if self.deleted_at is not None:
            parse_utc_us(self.deleted_at)
        if self.state == "absent":
            if self.sync_seq != 0:
                raise ValueError("Absent VersionSnapshot must have sync_seq == 0")
            if self.deleted_at is not None or self.latest is not None:
                raise ValueError("Absent VersionSnapshot must have deleted_at=None and latest=None")
        elif self.state == "active":
            if self.sync_seq < 1:
                raise ValueError("Active VersionSnapshot must have sync_seq >= 1")
            if self.deleted_at is not None:
                raise ValueError("Active VersionSnapshot must have deleted_at=None")
        else:
            if self.sync_seq < 1:
                raise ValueError("Deleted VersionSnapshot must have sync_seq >= 1")
            if self.deleted_at is None:
                raise ValueError("Deleted VersionSnapshot must have non-null deleted_at")
            if self.latest is not None:
                raise ValueError("Deleted VersionSnapshot must have latest=None")

    def to_expected_version(self) -> ExpectedVersion:
        return ExpectedVersion.from_snapshot(self)


class StaleVersionError(ConflictError):
    """Raised when a local mutation's ExpectedVersion mismatches the in-transaction state."""

    def __init__(
        self,
        message: str,
        *,
        code: StaleVersionCode,
        expected: ExpectedVersion,
        actual: VersionSnapshot,
    ) -> None:
        super().__init__(message, code=code)
        self.expected = expected
        self.actual = actual


class ResourceNotFoundError(NotFoundError):
    """NotFoundError carrying the authoritative absent/deleted baseline snapshot for OCC clients."""

    def __init__(
        self,
        message: str,
        *,
        snapshot: VersionSnapshot,
        code: str = "NOT_FOUND",
    ) -> None:
        if snapshot.state == "active":
            raise ValueError("ResourceNotFoundError requires an 'absent' or 'deleted' snapshot")
        super().__init__(message, code=code)
        self.snapshot = snapshot


def verify_expected_version(
    *,
    expected: ExpectedVersion,
    actual: VersionSnapshot,
) -> None:
    """Validate instance identity first, then local three-state version baseline."""
    if expected.instance_id != actual.instance_id:
        raise StaleVersionError(
            f"{actual.resource_type} '{actual.resource_id}' belongs to instance "
            f"'{actual.instance_id}', not '{expected.instance_id}'",
            code="INSTANCE_MISMATCH",
            expected=expected,
            actual=actual,
        )
    if expected.state != actual.state or expected.sync_seq != actual.sync_seq:
        raise StaleVersionError(
            f"{actual.resource_type} '{actual.resource_id}' version mismatch "
            f"(expected {expected.state}@{expected.sync_seq}, "
            f"actual {actual.state}@{actual.sync_seq})",
            code="STALE_VERSION",
            expected=expected,
            actual=actual,
        )
