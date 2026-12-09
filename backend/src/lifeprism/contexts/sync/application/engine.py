from __future__ import annotations

import threading
from collections.abc import Sequence

from lifeprism.contexts.sync.domain import (
    DEFAULT_MAX_BLOB_BYTES,
    MAX_SYNC_ROUNDS,
    SYNC_PROTOCOL_VERSION,
    PostSyncHookPort,
    PreSyncHookPort,
    PushAck,
    SyncBlobPort,
    SyncChangesBatch,
    SyncHello,
    SyncStorePort,
    SyncSummary,
    SyncTransportPort,
)
from lifeprism.shared import (
    ConflictError,
    DataIntegrityError,
    InstanceId,
    LocalDate,
    Sha256Hex,
    UnitOfWork,
    ValidationError,
    require_identifier,
    require_sqlite_non_neg_int,
    validate_sha256,
)


def _validate_peer_id(raw: InstanceId, local_id: InstanceId, *, label: str) -> InstanceId:
    try:
        cleaned = require_identifier(str(raw), label)
    except ValueError as exc:
        raise ValidationError(str(exc), code="INVALID_PEER_ID") from exc
    checked = InstanceId(cleaned)
    if checked == local_id:
        raise ValidationError("Cannot sync a node with itself", code="SELF_SYNC_FORBIDDEN")
    return checked


def _validate_seq(value: int, label: str) -> int:
    try:
        return require_sqlite_non_neg_int(value, label)
    except ValueError as exc:
        raise ValidationError(str(exc), code="INVALID_SYNC_SEQ") from exc


def _verify_blob_size(
    sha: Sha256Hex,
    actual_len: int,
    expected_sizes: frozenset[int],
    max_blob_bytes: int,
) -> None:
    if actual_len > max_blob_bytes:
        raise ValidationError(
            f"Blob {sha} size {actual_len} exceeds limit {max_blob_bytes}",
            code="BLOB_TOO_LARGE",
        )
    if expected_sizes != frozenset({actual_len}):
        raise DataIntegrityError(
            f"Blob {sha} length {actual_len} does not match active metadata size_bytes "
            f"{sorted(expected_sizes)}",
            code="BLOB_SIZE_MISMATCH",
        )


class SyncEngine:
    """Pure application coordinator for peer-to-peer incremental sync (host & initiator).

    Contains zero HTTP/network/SQLite imports. Top-layer adapters/sync/ exposes host handlers
    and implements SyncTransportPort (e.g. LAN HTTP/mDNS or future encrypted object relay).
    """

    def __init__(
        self,
        *,
        store: SyncStorePort,
        uow: UnitOfWork,
        blobs: SyncBlobPort | None = None,
        pre_sync_hook: PreSyncHookPort | None = None,
        post_sync_hook: PostSyncHookPort | None = None,
        max_blob_bytes: int = DEFAULT_MAX_BLOB_BYTES,
    ) -> None:
        if isinstance(max_blob_bytes, bool) or max_blob_bytes < 1:
            raise ValueError(f"max_blob_bytes must be int >= 1, got {max_blob_bytes!r}")
        self._store = store
        self._uow = uow
        self._blobs = blobs
        self._pre_sync_hook = pre_sync_hook
        self._post_sync_hook = post_sync_hook
        self._max_blob_bytes = max_blob_bytes
        self._sync_lock = threading.Lock()

    @property
    def instance_id(self) -> InstanceId:
        return self._store.instance_id

    def _run_pre_sync_hook(self) -> None:
        if self._pre_sync_hook is not None:
            self._pre_sync_hook.before_sync_read()

    def _notify_diary_dates(self, dates: frozenset[LocalDate]) -> None:
        if dates and self._post_sync_hook is not None:
            self._post_sync_hook.on_diary_dates_changed(dates)

    # ---- Host-side handlers (called by adapters/sync/) ----

    def hello(self) -> SyncHello:
        return SyncHello(
            instance_id=self._store.instance_id,
            protocol_version=SYNC_PROTOCOL_VERSION,
            current_sync_seq=self._store.current_sync_seq(),
        )

    def handle_pull(self, peer_instance_id: InstanceId, since_seq: int) -> SyncChangesBatch:
        checked_peer = _validate_peer_id(
            peer_instance_id,
            self._store.instance_id,
            label="peer_instance_id",
        )
        checked_seq = _validate_seq(since_seq, "since_seq")
        self._run_pre_sync_hook()
        return self._store.get_changes_since(checked_seq, checked_peer)

    def handle_push(self, batch: SyncChangesBatch) -> PushAck:
        _validate_peer_id(
            batch.from_instance_id,
            self._store.instance_id,
            label="from_instance_id",
        )
        result = self._store.apply_batch(batch, advance_pull_cursor=False)
        self._notify_diary_dates(result.changed_diary_dates)
        # Re-read seq AFTER post-sync mirror hook so mirror-generated edits/conflicts
        # immediately surface to the initiator via host_current_seq and requires_repull.
        post_seq = self._store.current_sync_seq()
        mirror_mutated = post_seq > result.local_sync_seq
        return PushAck(
            host_instance_id=self._store.instance_id,
            acked_client_seq=batch.max_seq,
            mutated=result.mutated,
            host_current_seq=post_seq,
            requires_repull=result.generated_local_merges > 0 or mirror_mutated,
        )

    def missing_blobs(self, sha256_list: Sequence[Sha256Hex]) -> list[Sha256Hex]:
        try:
            checked = [validate_sha256(str(s)) for s in sha256_list]
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_SHA256") from exc
        if self._blobs is None:
            return []
        # Only request blobs actively referenced by local metadata.
        active = self._store.active_blob_sizes()
        referenced = [s for s in checked if s in active]
        return self._blobs.missing_from(referenced)

    def read_blob(self, sha256: Sha256Hex) -> bytes | None:
        """Serve verified blob bytes ONLY if actively referenced (never expose soft-deleted blobs)."""
        try:
            checked = validate_sha256(str(sha256))
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_SHA256") from exc
        if self._blobs is None:
            return None
        active_sizes = self._store.active_blob_sizes()
        expected_sizes = active_sizes.get(checked)
        if expected_sizes is None:
            return None
        data = self._blobs.get(checked, verify=True)
        if data is None:
            return None
        _verify_blob_size(checked, len(data), expected_sizes, self._max_blob_bytes)
        return data

    def store_blob(self, sha256: Sha256Hex, data: bytes) -> Sha256Hex:
        """Store verified blob bytes ONLY when actively referenced and matching metadata size."""
        try:
            checked = validate_sha256(str(sha256))
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_SHA256") from exc
        if self._blobs is None:
            raise ValidationError("Blob store is not configured on this sync engine")
        active_sizes = self._store.active_blob_sizes()
        expected_sizes = active_sizes.get(checked)
        if expected_sizes is None:
            raise ValidationError(
                f"Refusing to store unreferenced blob: {checked}",
                code="UNREFERENCED_BLOB",
            )
        _verify_blob_size(checked, len(data), expected_sizes, self._max_blob_bytes)
        return self._blobs.put(data, expected_sha256=checked)

    # ---- Initiator-side bidirectional Pull -> Merge -> Mirror -> Push -> Blob Delta ----

    def sync_with(
        self,
        transport: SyncTransportPort,
        *,
        max_rounds: int = 3,
    ) -> SyncSummary:
        try:
            checked_rounds = require_sqlite_non_neg_int(max_rounds, "max_rounds")
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_MAX_ROUNDS") from exc
        if checked_rounds < 1 or checked_rounds > MAX_SYNC_ROUNDS:
            raise ValidationError(
                f"max_rounds must be an int between 1 and {MAX_SYNC_ROUNDS}, got {max_rounds!r}"
            )

        if not self._sync_lock.acquire(blocking=False):
            raise ConflictError(
                "A sync session is already in progress on this engine",
                code="SYNC_IN_PROGRESS",
            )
        try:
            return self._sync_with_locked(transport, max_rounds=max_rounds)
        finally:
            self._sync_lock.release()

    def _sync_with_locked(
        self,
        transport: SyncTransportPort,
        *,
        max_rounds: int,
    ) -> SyncSummary:
        peer_hello = transport.hello()
        if peer_hello.protocol_version != SYNC_PROTOCOL_VERSION:
            raise ValidationError(
                f"Unsupported peer sync protocol_version={peer_hello.protocol_version} "
                f"(expected {SYNC_PROTOCOL_VERSION})",
                code="UNSUPPORTED_SYNC_PROTOCOL",
            )
        peer_id = _validate_peer_id(
            peer_hello.instance_id,
            self._store.instance_id,
            label="peer instance_id",
        )

        initial_cursor = self._store.get_cursor(peer_id)
        if peer_hello.current_sync_seq < initial_cursor.last_pulled_seq:
            raise ConflictError(
                f"Peer {peer_id} sync_seq regressed from {initial_cursor.last_pulled_seq} "
                f"to {peer_hello.current_sync_seq} without rotating instance_id",
                code="PEER_SEQ_REGRESSED",
            )

        self._run_pre_sync_hook()

        rounds = 0
        pulled_rows = 0
        local_mutated = 0
        pushed_rows = 0
        remote_mutated = 0
        changed_dates: set[LocalDate] = set()
        pending_mirror_dates: set[LocalDate] = set()
        converged = False

        try:
            for _ in range(max_rounds):
                rounds += 1
                cursor = self._store.get_cursor(peer_id)
                pull_batch = transport.pull_changes(
                    self._store.instance_id,
                    cursor.last_pulled_seq,
                )
                if pull_batch.from_instance_id != peer_id:
                    raise ConflictError(
                        f"Peer instance_id changed mid-sync: expected {peer_id!r}, "
                        f"got {pull_batch.from_instance_id!r}",
                        code="PEER_EPOCH_CHANGED",
                    )
                if pull_batch.max_seq < cursor.last_pulled_seq:
                    raise ConflictError(
                        f"Peer {peer_id} pull max_seq ({pull_batch.max_seq}) regressed below "
                        f"last_pulled_seq ({cursor.last_pulled_seq})",
                        code="PEER_SEQ_REGRESSED",
                    )

                pulled_rows += pull_batch.row_count
                apply_res = self._store.apply_batch(pull_batch, advance_pull_cursor=True)
                local_mutated += apply_res.mutated
                changed_dates.update(apply_res.changed_diary_dates)
                pending_mirror_dates.update(apply_res.changed_diary_dates)

                # Reconcile pulled dates BEFORE constructing push_batch so any local external
                # .md conflict generated on this initiator is pushed back in the same round.
                if pending_mirror_dates:
                    to_reconcile = frozenset(pending_mirror_dates)
                    pending_mirror_dates.clear()
                    self._notify_diary_dates(to_reconcile)

                cursor_after_pull = self._store.get_cursor(peer_id)
                push_batch = self._store.get_changes_since(
                    cursor_after_pull.last_pushed_seq,
                    peer_id,
                )
                if push_batch.row_count == 0:
                    # Safe under BEGIN DEFERRED WAL snapshot: all rows up to max_seq came
                    # from peer_id itself, so advance last_pushed_seq locally with zero empty RPC.
                    if push_batch.max_seq > cursor_after_pull.last_pushed_seq:
                        with self._uow.transaction():
                            self._store.advance_pushed_seq(peer_id, push_batch.max_seq)
                    converged = True
                    break

                pushed_rows += push_batch.row_count
                ack = transport.push_changes(push_batch)
                if ack.host_instance_id != peer_id:
                    raise ConflictError(
                        f"Peer instance_id changed during push: expected {peer_id!r}, "
                        f"got {ack.host_instance_id!r}",
                        code="PEER_EPOCH_CHANGED",
                    )
                if ack.acked_client_seq > push_batch.max_seq:
                    raise ValidationError(
                        f"Peer acknowledged future client seq {ack.acked_client_seq} "
                        f"> sent {push_batch.max_seq}",
                        code="INVALID_PUSH_ACK",
                    )
                if ack.host_current_seq < pull_batch.max_seq:
                    raise ConflictError(
                        f"Peer {peer_id} host_current_seq ({ack.host_current_seq}) regressed "
                        f"below pull max_seq ({pull_batch.max_seq})",
                        code="PEER_SEQ_REGRESSED",
                    )
                remote_mutated += ack.mutated
                with self._uow.transaction():
                    self._store.advance_pushed_seq(peer_id, ack.acked_client_seq)

                # CRITICAL (Quint-verified invariant): NEVER optimistically advance
                # last_pulled_seq from push ack; only pull_changes advances it so
                # host-generated concurrent merges and mirror conflicts are never skipped.
                expected_host_seq = pull_batch.max_seq + ack.mutated
                if ack.requires_repull or ack.host_current_seq > expected_host_seq:
                    converged = False
                    continue
                converged = True
                break
        finally:
            if pending_mirror_dates:
                self._notify_diary_dates(frozenset(pending_mirror_dates))

        blobs_downloaded = 0
        blobs_uploaded = 0
        if self._blobs is not None:
            active_sizes = self._store.active_blob_sizes()
            active_hashes = sorted(active_sizes.keys())
            needed = self._blobs.missing_from(active_hashes)
            for sha in needed:
                data = transport.download_blob(sha)
                if data is not None:
                    _verify_blob_size(sha, len(data), active_sizes[sha], self._max_blob_bytes)
                    self._blobs.put(data, expected_sha256=sha)
                    blobs_downloaded += 1

            local_present = [h for h in active_hashes if self._blobs.has(h)]
            offered = set(local_present)
            raw_missing = transport.missing_blobs(local_present) if local_present else []
            validated_missing: set[Sha256Hex] = set()
            for raw_sha in raw_missing:
                try:
                    checked_sha = validate_sha256(str(raw_sha))
                except ValueError as exc:
                    raise ValidationError(str(exc), code="INVALID_SHA256") from exc
                if checked_sha not in offered:
                    raise ValidationError(
                        f"Peer requested unoffered/inactive blob: {checked_sha}",
                        code="UNREQUESTED_BLOB",
                    )
                validated_missing.add(checked_sha)

            for sha in sorted(validated_missing):
                blob = self._blobs.get(sha, verify=True)
                if blob is not None:
                    _verify_blob_size(sha, len(blob), active_sizes[sha], self._max_blob_bytes)
                    transport.upload_blob(sha, blob)
                    blobs_uploaded += 1

        return SyncSummary(
            peer_instance_id=peer_id,
            rounds=rounds,
            pulled_rows=pulled_rows,
            local_mutated=local_mutated,
            pushed_rows=pushed_rows,
            remote_mutated=remote_mutated,
            blobs_downloaded=blobs_downloaded,
            blobs_uploaded=blobs_uploaded,
            changed_diary_dates=frozenset(changed_dates),
            converged=converged,
        )
