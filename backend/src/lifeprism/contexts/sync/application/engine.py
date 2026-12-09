from __future__ import annotations

from collections.abc import Sequence

from lifeprism.contexts.sync.domain import (
    SYNC_PROTOCOL_VERSION,
    PostSyncHookPort,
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
    InstanceId,
    LocalDate,
    Sha256Hex,
    UnitOfWork,
    ValidationError,
    validate_sha256,
)


def _validate_non_neg_seq(value: int, label: str) -> int:
    if isinstance(value, bool) or value < 0:
        raise ValidationError(f"{label} must be a non-negative int, got {value!r}")
    return value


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
        post_sync_hook: PostSyncHookPort | None = None,
    ) -> None:
        self._store = store
        self._uow = uow
        self._blobs = blobs
        self._post_sync_hook = post_sync_hook

    @property
    def instance_id(self) -> InstanceId:
        return self._store.instance_id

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
        if not str(peer_instance_id).strip():
            raise ValidationError("peer_instance_id must be non-empty", code="INVALID_PEER_ID")
        if peer_instance_id == self._store.instance_id:
            raise ValidationError("Cannot sync a node with itself", code="SELF_SYNC_FORBIDDEN")
        checked_seq = _validate_non_neg_seq(since_seq, "since_seq")
        return self._store.get_changes_since(checked_seq, peer_instance_id)

    def handle_push(self, batch: SyncChangesBatch) -> PushAck:
        if batch.from_instance_id == self._store.instance_id:
            raise ValidationError("Cannot push changes to self", code="SELF_SYNC_FORBIDDEN")
        result = self._store.apply_batch(batch, advance_pull_cursor=False)
        self._notify_diary_dates(result.changed_diary_dates)
        return PushAck(
            host_instance_id=self._store.instance_id,
            acked_client_seq=batch.max_seq,
            mutated=result.mutated,
            host_current_seq=result.local_sync_seq,
            requires_repull=result.generated_local_merges > 0,
        )

    def missing_blobs(self, sha256_list: Sequence[Sha256Hex]) -> list[Sha256Hex]:
        try:
            checked = [validate_sha256(str(s)) for s in sha256_list]
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_SHA256") from exc
        if self._blobs is None:
            return []
        return self._blobs.missing_from(checked)

    def read_blob(self, sha256: Sha256Hex) -> bytes | None:
        try:
            checked = validate_sha256(str(sha256))
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_SHA256") from exc
        if self._blobs is None:
            return None
        return self._blobs.get(checked, verify=True)

    def store_blob(self, sha256: Sha256Hex, data: bytes) -> Sha256Hex:
        try:
            checked = validate_sha256(str(sha256))
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_SHA256") from exc
        if self._blobs is None:
            raise ValidationError("Blob store is not configured on this sync engine")
        return self._blobs.put(data, expected_sha256=checked)

    # ---- Initiator-side bidirectional Pull -> Merge -> Push -> Blob Delta ----

    def sync_with(
        self,
        transport: SyncTransportPort,
        *,
        max_rounds: int = 3,
    ) -> SyncSummary:
        if isinstance(max_rounds, bool) or max_rounds < 1:
            raise ValidationError(f"max_rounds must be >= 1, got {max_rounds!r}")

        peer_hello = transport.hello()
        if peer_hello.protocol_version != SYNC_PROTOCOL_VERSION:
            raise ValidationError(
                f"Unsupported peer sync protocol_version={peer_hello.protocol_version} "
                f"(expected {SYNC_PROTOCOL_VERSION})",
                code="UNSUPPORTED_SYNC_PROTOCOL",
            )
        peer_id = peer_hello.instance_id
        if peer_id == self._store.instance_id:
            raise ValidationError("Cannot sync a node with itself", code="SELF_SYNC_FORBIDDEN")

        rounds = 0
        pulled_rows = 0
        local_mutated = 0
        pushed_rows = 0
        remote_mutated = 0
        changed_dates: set[LocalDate] = set()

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

                pulled_rows += pull_batch.row_count
                apply_res = self._store.apply_batch(pull_batch, advance_pull_cursor=True)
                local_mutated += apply_res.mutated
                changed_dates.update(apply_res.changed_diary_dates)

                cursor_after_pull = self._store.get_cursor(peer_id)
                push_batch = self._store.get_changes_since(
                    cursor_after_pull.last_pushed_seq,
                    peer_id,
                )
                if (
                    push_batch.row_count > 0
                    or push_batch.max_seq > cursor_after_pull.last_pushed_seq
                ):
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
                    remote_mutated += ack.mutated
                    with self._uow.transaction():
                        self._store.advance_pushed_seq(peer_id, ack.acked_client_seq)

                    # CRITICAL (Quint-verified invariant): NEVER optimistically advance
                    # last_pulled_seq from push ack; only pull_changes advances it so
                    # host-generated concurrent merges and conflict copies are never skipped.
                    expected_host_seq = pull_batch.max_seq + ack.mutated
                    if ack.requires_repull or ack.host_current_seq > expected_host_seq:
                        continue
                    break
                break
        finally:
            # Always reconcile any diary rows already committed to SQLite even if a later
            # push/blob step fails (e.g. Push Ack drop over flaky LAN).
            self._notify_diary_dates(frozenset(changed_dates))

        blobs_downloaded = 0
        blobs_uploaded = 0
        if self._blobs is not None:
            active_hashes = self._store.active_blob_hashes()
            needed = self._blobs.missing_from(active_hashes)
            for sha in needed:
                data = transport.download_blob(sha)
                if data is not None:
                    self._blobs.put(data, expected_sha256=sha)
                    blobs_downloaded += 1

            local_present = [h for h in active_hashes if self._blobs.has(h)]
            remote_missing = transport.missing_blobs(local_present) if local_present else []
            for sha in remote_missing:
                blob = self._blobs.get(sha, verify=True)
                if blob is not None:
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
        )
