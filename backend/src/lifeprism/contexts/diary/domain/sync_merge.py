from __future__ import annotations

from dataclasses import dataclass, replace

from lifeprism.contexts.diary.domain.entities import (
    DiaryConflictCopy,
    DiaryEntry,
    deterministic_conflict_id,
)
from lifeprism.shared import (
    InstanceId,
    LwwExtraRankKey,
    SyncRow,
    UtcTimestamp,
    canonical_vv,
    dot_seen,
    vv_eq,
    vv_merge,
    vv_strict_lt,
)


def diary_rank(row: DiaryEntry) -> tuple[str, str, str, str, int, str]:
    """Strict total-order tie-breaker aligned with sync_protocol.qnt and logical_tuple()."""
    return (
        str(row.updated_at),
        str(row.updated_by),
        row.content_hash,
        row.dot_actor,
        row.dot_seq,
        str(row.deleted_at) if row.deleted_at is not None else "",
    )


def diary_conflict_extra_rank(row: SyncRow) -> LwwExtraRankKey:
    """Priority key for diary_conflict_copies LWW merge: resolved beats unresolved on exact tie."""
    return (row.payload.get("resolved_at") is not None,)


def _diary_wins(a: DiaryEntry, b: DiaryEntry) -> bool:
    return diary_rank(a) > diary_rank(b)


def _earliest_created(a: UtcTimestamp, b: UtcTimestamp) -> UtcTimestamp:
    return a if str(a) <= str(b) else b


@dataclass(frozen=True, slots=True)
class DiaryMergeOutcome:
    """Pure outcome of symmetric DVV merge between local and remote diary entries."""

    row: DiaryEntry
    changed: bool
    conflict_copy: DiaryConflictCopy | None = None


def _make_conflict_copy(loser: DiaryEntry) -> DiaryConflictCopy:
    cid = deterministic_conflict_id(
        diary_date=loser.date,
        content_hash=loser.content_hash,
        source_device=str(loser.updated_by),
        source_updated_at=loser.updated_at,
    )
    return DiaryConflictCopy(
        id=cid,
        diary_date=loser.date,
        content_md=loser.content_md,
        content_hash=loser.content_hash,
        source_device=loser.updated_by,
        source_updated_at=loser.updated_at,
        resolved_at=None,
        created_at=loser.updated_at,
        updated_at=loser.updated_at,
        updated_by=loser.updated_by,
        deleted_at=None,
        received_from_peer=None,
        sync_seq=0,
    )


def merge_diary(
    local: DiaryEntry | None,
    remote: DiaryEntry,
    peer_instance_id: InstanceId,
) -> DiaryMergeOutcome:
    """Symmetric Dotted Version Vector merge for diary entries (verified in sync_protocol.qnt).

    Guarantees commutativity, idempotency, zero lost concurrent edits, zero 3-node ghost
    conflicts (Quint seed=0xede676efe7221659), and deterministic 3-node diamond soft-delete
    convergence (Quint seed=0xe27d8e48ac115413).

    Note: As a single-shot binary operator on 3 concurrent nodes involving a soft-delete,
    merge_diary is not strictly associative, but pairwise gossip converges strongly via the
    same-VV active-beats-deleted rule below. SyncChangesBatch therefore enforces unique PKs.
    """
    if local is None:
        return DiaryMergeOutcome(
            row=replace(remote, vv=canonical_vv(remote.vv), received_from_peer=peer_instance_id),
            changed=True,
        )

    created = _earliest_created(local.created_at, remote.created_at)
    earlier_created_from_remote = created != local.created_at

    if vv_eq(local.vv, remote.vv):
        if local.logical_tuple() == remote.logical_tuple():
            if earlier_created_from_remote:
                return DiaryMergeOutcome(
                    row=replace(local, created_at=created, received_from_peer=peer_instance_id),
                    changed=True,
                )
            return DiaryMergeOutcome(row=local, changed=False)
        # Quint catch #3 (seed=0xe27d8e48ac115413): 3-node diamond same-VV convergence.
        if local.is_deleted and not remote.is_deleted:
            origin = None if created != remote.created_at else peer_instance_id
            return DiaryMergeOutcome(
                row=replace(
                    remote,
                    created_at=created,
                    vv=canonical_vv(remote.vv),
                    received_from_peer=origin,
                ),
                changed=True,
            )
        if not local.is_deleted and remote.is_deleted:
            if earlier_created_from_remote:
                return DiaryMergeOutcome(
                    row=replace(local, created_at=created, received_from_peer=None),
                    changed=True,
                )
            return DiaryMergeOutcome(row=local, changed=False)
        both_active_diff = (
            not local.is_deleted
            and not remote.is_deleted
            and local.content_hash != remote.content_hash
        )
        if _diary_wins(remote, local):
            origin = None if created != remote.created_at else peer_instance_id
            return DiaryMergeOutcome(
                row=replace(
                    remote,
                    created_at=created,
                    vv=canonical_vv(remote.vv),
                    received_from_peer=origin,
                ),
                changed=True,
                conflict_copy=_make_conflict_copy(local) if both_active_diff else None,
            )
        if earlier_created_from_remote:
            return DiaryMergeOutcome(
                row=replace(local, created_at=created, received_from_peer=None),
                changed=True,
                conflict_copy=_make_conflict_copy(remote) if both_active_diff else None,
            )
        return DiaryMergeOutcome(
            row=local,
            changed=False,
            conflict_copy=_make_conflict_copy(remote) if both_active_diff else None,
        )

    if vv_strict_lt(local.vv, remote.vv):
        origin = None if created != remote.created_at else peer_instance_id
        return DiaryMergeOutcome(
            row=replace(
                remote,
                created_at=created,
                vv=canonical_vv(remote.vv),
                received_from_peer=origin,
            ),
            changed=True,
        )

    if vv_strict_lt(remote.vv, local.vv):
        if earlier_created_from_remote:
            return DiaryMergeOutcome(
                row=replace(local, created_at=created, received_from_peer=None),
                changed=True,
            )
        return DiaryMergeOutcome(row=local, changed=False)

    # Incomparable VVs: evaluate Dotted Version Vector write dots (dot_actor, dot_seq).
    mvv = vv_merge(local.vv, remote.vv)
    local_seen = dot_seen(local.dot_actor, local.dot_seq, remote.vv)
    remote_seen = dot_seen(remote.dot_actor, remote.dot_seq, local.vv)

    if local.is_deleted and remote.is_deleted:
        winner = local if _diary_wins(local, remote) else remote
        return DiaryMergeOutcome(
            row=replace(
                winner,
                created_at=created,
                content_md="",
                content_hash="",
                word_count=0,
                dot_actor="",
                dot_seq=0,
                vv=mvv,
                received_from_peer=None,
            ),
            changed=True,
        )

    if local.is_deleted and not remote.is_deleted:
        if remote_seen:
            return DiaryMergeOutcome(
                row=replace(
                    local,
                    created_at=created,
                    dot_actor="",
                    dot_seq=0,
                    vv=mvv,
                    received_from_peer=None,
                ),
                changed=True,
            )
        return DiaryMergeOutcome(
            row=replace(remote, created_at=created, vv=mvv, received_from_peer=None),
            changed=True,
        )

    if not local.is_deleted and remote.is_deleted:
        if local_seen:
            return DiaryMergeOutcome(
                row=replace(
                    remote,
                    created_at=created,
                    dot_actor="",
                    dot_seq=0,
                    vv=mvv,
                    received_from_peer=None,
                ),
                changed=True,
            )
        return DiaryMergeOutcome(
            row=replace(local, created_at=created, vv=mvv, received_from_peer=None),
            changed=True,
        )

    # Both active — Quint catch #2 (seed=0xede676efe7221659): DVV avoids 3-node ghost conflicts.
    if remote_seen and not local_seen:
        return DiaryMergeOutcome(
            row=replace(local, created_at=created, vv=mvv, received_from_peer=None),
            changed=True,
        )
    if local_seen and not remote_seen:
        return DiaryMergeOutcome(
            row=replace(remote, created_at=created, vv=mvv, received_from_peer=None),
            changed=True,
        )
    if local_seen and remote_seen:
        winner = local if _diary_wins(local, remote) else remote
        return DiaryMergeOutcome(
            row=replace(winner, created_at=created, vv=mvv, received_from_peer=None),
            changed=True,
        )

    # Both active and neither dot observed -> true concurrent edit.
    if local.content_hash == remote.content_hash:
        winner = local if _diary_wins(local, remote) else remote
        return DiaryMergeOutcome(
            row=replace(winner, created_at=created, vv=mvv, received_from_peer=None),
            changed=True,
        )

    winner, loser = (local, remote) if _diary_wins(local, remote) else (remote, local)
    return DiaryMergeOutcome(
        row=replace(winner, created_at=created, vv=mvv, received_from_peer=None),
        changed=True,
        conflict_copy=_make_conflict_copy(loser),
    )
