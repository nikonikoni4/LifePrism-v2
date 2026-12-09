from __future__ import annotations

from dataclasses import dataclass, replace

from lifeprism.contexts.sync.domain.models import (
    DiaryConflictSyncRecord,
    DiarySyncRecord,
    MediaSyncRecord,
    sync_conflict_id,
)
from lifeprism.shared import (
    InstanceId,
    UtcTimestamp,
    canonical_vv,
    dot_seen,
    vv_eq,
    vv_merge,
    vv_strict_lt,
)


def _diary_rank(row: DiarySyncRecord) -> tuple[str, str, str, str, int, str]:
    """Strict total-order tie-breaker aligned with sync_protocol.qnt and logical_tuple()."""
    return (
        str(row.updated_at),
        str(row.updated_by),
        row.content_hash,
        row.dot_actor,
        row.dot_seq,
        str(row.deleted_at) if row.deleted_at is not None else "",
    )


def _diary_wins(a: DiarySyncRecord, b: DiarySyncRecord) -> bool:
    return _diary_rank(a) > _diary_rank(b)


def _earliest_created(a: UtcTimestamp, b: UtcTimestamp) -> UtcTimestamp:
    return a if str(a) <= str(b) else b


def _conflict_rank(row: DiaryConflictSyncRecord) -> tuple[str, bool, bool, str, str, str]:
    """Strict total-order LWW tie-breaker: delete > resolved > active on exact timestamp tie."""
    return (
        str(row.updated_at),
        row.deleted_at is not None,
        row.resolved_at is not None,
        str(row.updated_by),
        str(row.resolved_at) if row.resolved_at is not None else "",
        str(row.deleted_at) if row.deleted_at is not None else "",
    )


def _conflict_wins(a: DiaryConflictSyncRecord, b: DiaryConflictSyncRecord) -> bool:
    return _conflict_rank(a) > _conflict_rank(b)


def _media_rank(
    row: MediaSyncRecord,
) -> tuple[str, bool, str, str, str, int, str, str, str, str, str, int, str]:
    """Strict total-order LWW tie-breaker (Quint seed=0x99486675a300b6ba: deleted beats active)."""
    return (
        str(row.updated_at),
        row.is_deleted,
        str(row.updated_by),
        str(row.sha256),
        row.transcript_text or "",
        row.sort_order,
        row.owner_type,
        row.owner_id,
        row.media_kind,
        row.ext,
        row.mime_type,
        row.size_bytes,
        str(row.deleted_at) if row.deleted_at is not None else "",
    )


def _media_wins(a: MediaSyncRecord, b: MediaSyncRecord) -> bool:
    return _media_rank(a) > _media_rank(b)


@dataclass(frozen=True, slots=True)
class DiaryMergeOutcome:
    """Pure outcome of symmetric DVV merge between local and remote diary rows."""

    row: DiarySyncRecord
    changed: bool
    conflict_copy: DiaryConflictSyncRecord | None = None


def _make_conflict_copy(loser: DiarySyncRecord) -> DiaryConflictSyncRecord:
    cid = sync_conflict_id(
        diary_date=loser.date,
        content_hash=loser.content_hash,
        source_device=str(loser.updated_by),
        source_updated_at=loser.updated_at,
    )
    return DiaryConflictSyncRecord(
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
    local: DiarySyncRecord | None,
    remote: DiarySyncRecord,
    peer_instance_id: InstanceId,
) -> DiaryMergeOutcome:
    """Symmetric Dotted Version Vector merge for diary rows (verified in sync_protocol.qnt).

    Guarantees strong eventual convergence, zero lost concurrent edits, zero 3-node ghost
    conflicts (Quint seed=0xede676efe7221659), and deterministic 3-node diamond soft-delete
    convergence (Quint seed=0xe27d8e48ac115413).
    """
    if local is None:
        return DiaryMergeOutcome(
            row=replace(remote, vv=canonical_vv(remote.vv), received_from_peer=peer_instance_id),
            changed=True,
        )

    created = _earliest_created(local.created_at, remote.created_at)

    if vv_eq(local.vv, remote.vv):
        if local.logical_tuple() == remote.logical_tuple():
            return DiaryMergeOutcome(row=local, changed=False)
        # Quint catch #3 (seed=0xe27d8e48ac115413): 3-node diamond same-VV convergence.
        if local.is_deleted and not remote.is_deleted:
            return DiaryMergeOutcome(
                row=replace(
                    remote,
                    created_at=created,
                    vv=canonical_vv(remote.vv),
                    received_from_peer=peer_instance_id,
                ),
                changed=True,
            )
        if not local.is_deleted and remote.is_deleted:
            return DiaryMergeOutcome(row=local, changed=False)
        both_active_diff = (
            not local.is_deleted
            and not remote.is_deleted
            and local.content_hash != remote.content_hash
        )
        if _diary_wins(remote, local):
            return DiaryMergeOutcome(
                row=replace(
                    remote,
                    created_at=created,
                    vv=canonical_vv(remote.vv),
                    received_from_peer=peer_instance_id,
                ),
                changed=True,
                conflict_copy=_make_conflict_copy(local) if both_active_diff else None,
            )
        return DiaryMergeOutcome(
            row=local,
            changed=False,
            conflict_copy=_make_conflict_copy(remote) if both_active_diff else None,
        )

    if vv_strict_lt(local.vv, remote.vv):
        return DiaryMergeOutcome(
            row=replace(
                remote,
                created_at=created,
                vv=canonical_vv(remote.vv),
                received_from_peer=peer_instance_id,
            ),
            changed=True,
        )

    if vv_strict_lt(remote.vv, local.vv):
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


def merge_conflict_copy(
    local: DiaryConflictSyncRecord | None,
    remote: DiaryConflictSyncRecord,
    peer_instance_id: InstanceId,
) -> tuple[DiaryConflictSyncRecord, bool]:
    """Symmetric LWW merge for deterministic diary conflict copies."""
    if local is None:
        return replace(remote, received_from_peer=peer_instance_id), True
    if local.logical_tuple() == remote.logical_tuple() or not _conflict_wins(remote, local):
        return local, False
    return (
        replace(
            remote,
            created_at=_earliest_created(local.created_at, remote.created_at),
            received_from_peer=peer_instance_id,
        ),
        True,
    )


def merge_media(
    local: MediaSyncRecord | None,
    remote: MediaSyncRecord,
    peer_instance_id: InstanceId,
) -> tuple[MediaSyncRecord, bool]:
    """Symmetric LWW merge for media_attachments (delete beats active on exact timestamp tie)."""
    if local is None:
        return replace(remote, received_from_peer=peer_instance_id), True
    if local.logical_tuple() == remote.logical_tuple() or not _media_wins(remote, local):
        return local, False
    return (
        replace(
            remote,
            created_at=_earliest_created(local.created_at, remote.created_at),
            received_from_peer=peer_instance_id,
        ),
        True,
    )
