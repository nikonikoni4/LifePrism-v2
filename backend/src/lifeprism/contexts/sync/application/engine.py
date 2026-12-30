from __future__ import annotations

import threading
from collections.abc import Callable, Mapping, Sequence
from contextlib import AbstractContextManager, nullcontext, suppress

from lifeprism.contexts.sync.domain import (
    DEFAULT_BLOB_CHUNK_BYTES,
    DEFAULT_CHANGES_PAGE_BYTES,
    DEFAULT_MAX_BLOB_BYTES,
    DEFAULT_MAX_CLOCK_SKEW_SECONDS,
    MAX_BLOB_CHUNK_BYTES,
    MAX_MISSING_BLOBS_BATCH,
    MAX_PULL_PAGES_PER_ROUND,
    MAX_PUSH_PAGES_PER_ROUND,
    MAX_SYNC_ROUNDS,
    SYNC_PROTOCOL_VERSION,
    BlobChunk,
    BlobSyncSummary,
    PostSyncHookPort,
    PreSyncHookPort,
    PushAck,
    SyncBlobPort,
    SyncChangesBatch,
    SyncChangesPage,
    SyncChannelCoordinatorPort,
    SyncHello,
    SyncStopReason,
    SyncStorePort,
    SyncSummary,
    SyncTransportPort,
)
from lifeprism.shared import (
    SQLITE_INT64_MAX,
    ClockPort,
    ConflictError,
    DataIntegrityError,
    InstanceId,
    Sha256Hex,
    SyncApplyContext,
    SyncRole,
    UnitOfWork,
    ValidationError,
    format_utc_us,
    require_identifier,
    require_sqlite_non_neg_int,
    utc_abs_diff_exceeds,
    validate_sha256,
)

_POST_HOOK_FLUSH_KEY_THRESHOLD = 1000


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


def _resolve_expected_blob_size(
    sha: Sha256Hex,
    expected_sizes: frozenset[int],
    max_blob_bytes: int,
) -> int:
    if len(expected_sizes) != 1:
        raise DataIntegrityError(
            f"Blob {sha} has conflicting active metadata size_bytes {sorted(expected_sizes)}",
            code="BLOB_SIZE_MISMATCH",
        )
    expected = next(iter(expected_sizes))
    if expected > max_blob_bytes:
        raise ValidationError(
            f"Blob {sha} size {expected} exceeds limit {max_blob_bytes}",
            code="BLOB_TOO_LARGE",
        )
    return expected


def _merge_changed_keys(
    target: dict[str, set[str]],
    delta: Mapping[str, frozenset[str]],
) -> None:
    for table_name, keys in delta.items():
        if keys:
            target.setdefault(table_name, set()).update(keys)


def _freeze_changed_map(raw: dict[str, set[str]]) -> dict[str, frozenset[str]]:
    return {tbl: frozenset(keys) for tbl, keys in raw.items() if keys}


def validate_pull_page_in_context(
    page: SyncChangesPage,
    *,
    peer_id: InstanceId,
    since_seq: int,
    expected_upper_seq: int | None,
    observed_host_seq_floor: int = 0,
) -> int:
    """Validate a received pull page against round cursor/upper/floor context before apply.

    Returns the settled `upper_seq` for the current round. Enforces:
    - peer identity & monotonic `max_seq`, `upper_seq`, and `current_seq >= observed_host_seq_floor`
    - every row satisfies `since_seq < row.sync_seq <= max_seq` with unique global `sync_seq`
    - intermediate page (`has_more=True`): `max(row.sync_seq) == max_seq < upper_seq`
    - final page (`has_more=False`): `max_seq == upper_seq` (echo/gap tail permitted)
    """
    batch = page.batch
    if batch.from_instance_id != peer_id:
        raise ConflictError(
            f"Peer instance_id changed mid-sync: expected {peer_id!r}, "
            f"got {batch.from_instance_id!r}",
            code="PEER_EPOCH_CHANGED",
        )
    if batch.max_seq < since_seq:
        raise ConflictError(
            f"Peer {peer_id} pull max_seq ({batch.max_seq}) regressed below since_seq ({since_seq})",
            code="PEER_SEQ_REGRESSED",
        )
    if page.current_seq < observed_host_seq_floor:
        raise ConflictError(
            f"Peer {peer_id} current_seq ({page.current_seq}) regressed below "
            f"observed floor ({observed_host_seq_floor})",
            code="PEER_SEQ_REGRESSED",
        )
    if expected_upper_seq is None:
        if page.upper_seq < since_seq:
            raise ConflictError(
                f"Peer {peer_id} upper_seq ({page.upper_seq}) regressed below "
                f"since_seq ({since_seq})",
                code="PEER_SEQ_REGRESSED",
            )
        settled_upper = page.upper_seq
    else:
        if page.upper_seq != expected_upper_seq:
            raise ValidationError(
                f"Peer {peer_id} changed upper_seq mid-round from {expected_upper_seq} "
                f"to {page.upper_seq}",
                code="INVALID_SYNC_PAGE",
            )
        settled_upper = expected_upper_seq

    seen_seqs: set[int] = set()
    max_row_seq = -1
    for rows in batch.tables.values():
        for row in rows:
            if row.sync_seq <= since_seq or row.sync_seq > batch.max_seq:
                raise ValidationError(
                    f"Peer {peer_id} returned row ({row.table}, {row.pk}) with out-of-range "
                    f"sync_seq={row.sync_seq} for window ({since_seq}, {batch.max_seq}]",
                    code="INVALID_SYNC_PAGE",
                )
            if row.sync_seq in seen_seqs:
                raise ValidationError(
                    f"Peer {peer_id} returned duplicate global sync_seq={row.sync_seq} in page",
                    code="INVALID_SYNC_PAGE",
                )
            seen_seqs.add(row.sync_seq)
            if row.sync_seq > max_row_seq:
                max_row_seq = row.sync_seq

    if page.has_more:
        if batch.row_count == 0 or batch.max_seq <= since_seq:
            raise ValidationError(
                f"Peer {peer_id} returned has_more=true without forward progress "
                f"(since_seq={since_seq}, max_seq={batch.max_seq}, rows={batch.row_count})",
                code="INVALID_SYNC_PAGE",
            )
        if max_row_seq != batch.max_seq:
            raise ValidationError(
                f"Peer {peer_id} intermediate page max_seq ({batch.max_seq}) != "
                f"max row sync_seq ({max_row_seq})",
                code="INVALID_SYNC_PAGE",
            )
        if batch.max_seq >= settled_upper:
            raise ValidationError(
                f"Peer {peer_id} intermediate page (has_more=true) must have "
                f"max_seq ({batch.max_seq}) < upper_seq ({settled_upper})",
                code="INVALID_SYNC_PAGE",
            )
    elif batch.max_seq != settled_upper:
        raise ValidationError(
            f"Peer {peer_id} final pull page max_seq ({batch.max_seq}) != "
            f"upper_seq ({settled_upper})",
            code="INVALID_SYNC_PAGE",
        )

    return settled_upper


def validate_push_ack(
    ack: PushAck,
    *,
    peer_id: InstanceId,
    prev_pushed_seq: int,
    sent_max_seq: int,
    host_seq_floor: int,
) -> bool:
    """Validate a PushAck strictly against sent batch bounds and monotonic host sequence floor.

    Returns True if the ack implies the client must run another pull round (`need_repull`).
    """
    if ack.host_instance_id != peer_id:
        raise ConflictError(
            f"Peer instance_id changed during push: expected {peer_id!r}, "
            f"got {ack.host_instance_id!r}",
            code="PEER_EPOCH_CHANGED",
        )
    if ack.acked_client_seq > sent_max_seq:
        raise ValidationError(
            f"Peer acknowledged future client seq {ack.acked_client_seq} > sent {sent_max_seq}",
            code="INVALID_PUSH_ACK",
        )
    if ack.acked_client_seq < sent_max_seq:
        raise ValidationError(
            f"Peer partially acknowledged client seq {ack.acked_client_seq} < sent {sent_max_seq}",
            code="INVALID_PUSH_ACK",
        )
    if ack.acked_client_seq <= prev_pushed_seq:
        raise ValidationError(
            f"Peer acknowledged non-advancing client seq {ack.acked_client_seq} "
            f"<= last_pushed_seq {prev_pushed_seq}",
            code="INVALID_PUSH_ACK",
        )
    if ack.host_current_seq < host_seq_floor:
        raise ConflictError(
            f"Peer {peer_id} host_current_seq ({ack.host_current_seq}) regressed "
            f"below floor ({host_seq_floor})",
            code="PEER_SEQ_REGRESSED",
        )
    expected_host_seq = host_seq_floor + ack.mutated
    if expected_host_seq > SQLITE_INT64_MAX:
        raise ValidationError(
            "Host seq arithmetic overflow in PushAck",
            code="INVALID_PUSH_ACK",
        )
    if ack.host_current_seq < expected_host_seq:
        raise ValidationError(
            f"Peer {peer_id} host_current_seq ({ack.host_current_seq}) < "
            f"expected floor + mutated ({expected_host_seq})",
            code="INVALID_PUSH_ACK",
        )
    return ack.requires_repull or ack.host_current_seq > expected_host_seq


class SyncEngine:
    """Table-agnostic application coordinator for peer-to-peer incremental & chunked blob sync.

    Contains zero HTTP/network/SQLite imports and zero business-context coupling.
    Top-layer adapters/sync/ exposes host handlers and implements SyncTransportPort
    (e.g. LAN HTTP/mDNS or future encrypted object relay).
    """

    def __init__(
        self,
        *,
        store: SyncStorePort,
        uow: UnitOfWork,
        clock: ClockPort,
        blobs: SyncBlobPort | None = None,
        pre_sync_hooks: Sequence[PreSyncHookPort] = (),
        post_sync_hooks: Sequence[PostSyncHookPort] = (),
        max_blob_bytes: int = DEFAULT_MAX_BLOB_BYTES,
        blob_chunk_bytes: int = DEFAULT_BLOB_CHUNK_BYTES,
        max_chunk_bytes: int = MAX_BLOB_CHUNK_BYTES,
        max_clock_skew_seconds: int | None = DEFAULT_MAX_CLOCK_SKEW_SECONDS,
        pull_page_max_bytes: int = DEFAULT_CHANGES_PAGE_BYTES,
        push_batch_max_bytes: int = DEFAULT_CHANGES_PAGE_BYTES,
        max_pull_pages_per_round: int = MAX_PULL_PAGES_PER_ROUND,
        max_push_pages_per_round: int = MAX_PUSH_PAGES_PER_ROUND,
        local_role: SyncRole = "windows_primary",
        coordinator: SyncChannelCoordinatorPort | None = None,
    ) -> None:
        if isinstance(max_blob_bytes, bool) or max_blob_bytes < 1:
            raise ValueError(f"max_blob_bytes must be int >= 1, got {max_blob_bytes!r}")
        if isinstance(max_chunk_bytes, bool) or max_chunk_bytes < 1:
            raise ValueError(f"max_chunk_bytes must be int >= 1, got {max_chunk_bytes!r}")
        if (
            isinstance(blob_chunk_bytes, bool)
            or blob_chunk_bytes < 1
            or blob_chunk_bytes > max_chunk_bytes
        ):
            raise ValueError(
                f"blob_chunk_bytes must be int in [1, {max_chunk_bytes}], got {blob_chunk_bytes!r}"
            )
        if max_clock_skew_seconds is not None and (
            isinstance(max_clock_skew_seconds, bool) or max_clock_skew_seconds < 0
        ):
            raise ValueError(
                f"max_clock_skew_seconds must be int >= 0 or None, got {max_clock_skew_seconds!r}"
            )
        if isinstance(pull_page_max_bytes, bool) or pull_page_max_bytes < 1:
            raise ValueError(f"pull_page_max_bytes must be int >= 1, got {pull_page_max_bytes!r}")
        if isinstance(push_batch_max_bytes, bool) or push_batch_max_bytes < 1:
            raise ValueError(f"push_batch_max_bytes must be int >= 1, got {push_batch_max_bytes!r}")
        if isinstance(max_pull_pages_per_round, bool) or max_pull_pages_per_round < 1:
            raise ValueError(
                f"max_pull_pages_per_round must be int >= 1, got {max_pull_pages_per_round!r}"
            )
        if isinstance(max_push_pages_per_round, bool) or max_push_pages_per_round < 1:
            raise ValueError(
                f"max_push_pages_per_round must be int >= 1, got {max_push_pages_per_round!r}"
            )
        self._store = store
        self._uow = uow
        self._clock = clock
        self._blobs = blobs
        self._pre_sync_hooks = tuple(pre_sync_hooks)
        self._post_sync_hooks = tuple(post_sync_hooks)
        self._max_blob_bytes = max_blob_bytes
        self._blob_chunk_bytes = blob_chunk_bytes
        self._max_chunk_bytes = max_chunk_bytes
        self._max_clock_skew_seconds = max_clock_skew_seconds
        self._pull_page_max_bytes = pull_page_max_bytes
        self._push_batch_max_bytes = push_batch_max_bytes
        self._max_pull_pages_per_round = max_pull_pages_per_round
        self._max_push_pages_per_round = max_push_pages_per_round
        self._local_role: SyncRole = local_role
        self._coordinator = coordinator
        self._sync_lock = threading.Lock()

    @property
    def instance_id(self) -> InstanceId:
        return self._store.instance_id

    @property
    def blob_chunk_bytes(self) -> int:
        return self._blob_chunk_bytes

    @property
    def max_chunk_bytes(self) -> int:
        return self._max_chunk_bytes

    def _run_pre_sync_hooks(self) -> None:
        for hook in self._pre_sync_hooks:
            hook.before_sync_read()

    def _run_post_sync_hooks(
        self,
        changed_keys_by_table: Mapping[str, frozenset[str]],
    ) -> bool:
        if not changed_keys_by_table or not self._post_sync_hooks:
            return False
        mutated = False
        for hook in self._post_sync_hooks:
            if hook.on_sync_applied(changed_keys_by_table):
                mutated = True
        return mutated

    def _require_active_blob_size(
        self,
        raw_sha256: Sha256Hex,
    ) -> tuple[SyncBlobPort, Sha256Hex, int]:
        try:
            checked = validate_sha256(str(raw_sha256))
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_SHA256") from exc
        blobs = self._blobs
        if blobs is None:
            raise ValidationError("Blob store is not configured on this sync engine")
        active_sizes = self._store.active_blob_sizes()
        expected_sizes = active_sizes.get(checked)
        if expected_sizes is None:
            raise ValidationError(
                f"Refusing to access unreferenced or inactive blob: {checked}",
                code="UNREFERENCED_BLOB",
            )
        expected = _resolve_expected_blob_size(checked, expected_sizes, self._max_blob_bytes)
        return blobs, checked, expected

    # ---- Host-side handlers (called by adapters/sync/) ----

    def hello(self) -> SyncHello:
        return SyncHello(
            instance_id=self._store.instance_id,
            protocol_version=SYNC_PROTOCOL_VERSION,
            current_sync_seq=self._store.current_sync_seq(),
            server_time_utc=format_utc_us(self._clock.now_utc()),
            registered_tables=tuple(sorted(self._store.registered_tables)),
        )

    def handle_pull(
        self,
        peer_instance_id: InstanceId,
        since_seq: int,
        *,
        upper_seq: int | None = None,
        max_bytes: int | None = None,
    ) -> SyncChangesPage:
        checked_peer = _validate_peer_id(
            peer_instance_id,
            self._store.instance_id,
            label="peer_instance_id",
        )
        checked_seq = _validate_seq(since_seq, "since_seq")
        checked_upper: int | None = None
        if upper_seq is not None:
            checked_upper = _validate_seq(upper_seq, "upper_seq")
        effective_max_bytes = self._pull_page_max_bytes if max_bytes is None else max_bytes
        if isinstance(effective_max_bytes, bool) or effective_max_bytes < 1:
            raise ValidationError(
                f"max_bytes must be a positive int, got {effective_max_bytes!r}",
                code="INVALID_PAGE_LIMIT",
            )
        # Run pre-sync hooks once per round (when upper_seq is absent on the opening pull page);
        # continuation pages carry the fixed upper_seq and skip redundant full-vault rescans.
        if checked_upper is None:
            self._run_pre_sync_hooks()
        return self._store.get_changes_page(
            checked_seq,
            checked_peer,
            upper_seq=checked_upper,
            max_bytes=effective_max_bytes,
            publish_role=self._local_role,
        )

    def handle_push(
        self,
        batch: SyncChangesBatch,
        *,
        before_commit: Callable[[], AbstractContextManager[None]] | None = None,
    ) -> PushAck:
        _validate_peer_id(
            batch.from_instance_id,
            self._store.instance_id,
            label="from_instance_id",
        )
        apply_context = SyncApplyContext.for_lan_push(
            peer_instance_id=batch.from_instance_id,
            trusted_role="mobile_client",
            creation_proofs=batch.creation_proofs,
            dependency_hints=batch.dependency_hints,
        )
        result = self._store.apply_batch(
            batch,
            advance_pull_cursor=False,
            apply_context=apply_context,
            before_commit=before_commit,
        )
        hook_mutated = self._run_post_sync_hooks(result.changed_keys_by_table)
        # Re-read seq after post-sync hooks as defense-in-depth so hook-generated local
        # writes immediately surface via host_current_seq and requires_repull.
        post_seq = self._store.current_sync_seq()
        seq_mutated = post_seq > result.local_sync_seq
        return PushAck(
            host_instance_id=self._store.instance_id,
            acked_client_seq=batch.max_seq,
            mutated=result.mutated,
            host_current_seq=post_seq,
            requires_repull=(result.generated_local_merges > 0 or hook_mutated or seq_mutated),
        )

    def missing_blobs(self, sha256_list: Sequence[Sha256Hex]) -> list[Sha256Hex]:
        try:
            checked = sorted({validate_sha256(str(s)) for s in sha256_list})
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_SHA256") from exc
        if self._blobs is None:
            return []
        active = self._store.active_blob_sizes()
        missing: list[Sha256Hex] = []
        for sha in checked:
            expected_sizes = active.get(sha)
            if expected_sizes is None:
                continue
            expected_size = _resolve_expected_blob_size(sha, expected_sizes, self._max_blob_bytes)
            if not self._blobs.has_verified(sha, expected_size=expected_size):
                missing.append(sha)
        return missing

    def read_blob_chunk(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        length: int,
    ) -> BlobChunk | None:
        """Serve an integrity-verified byte slice ONLY if actively referenced and verified intact."""
        try:
            checked = validate_sha256(str(sha256))
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_SHA256") from exc
        checked_offset = _validate_seq(offset, "offset")
        checked_length = _validate_seq(length, "length")
        if checked_length < 1 or checked_length > self._max_chunk_bytes:
            raise ValidationError(
                f"Chunk length must be in [1, {self._max_chunk_bytes}], got {length!r}",
                code="BLOB_CHUNK_TOO_LARGE",
            )
        if self._blobs is None:
            return None
        active_sizes = self._store.active_blob_sizes()
        expected_sizes = active_sizes.get(checked)
        if expected_sizes is None:
            return None
        expected_size = _resolve_expected_blob_size(checked, expected_sizes, self._max_blob_bytes)
        if checked_offset > expected_size:
            raise ValidationError(
                f"Chunk offset {checked_offset} exceeds blob size {expected_size}",
                code="BLOB_OFFSET_OUT_OF_RANGE",
            )
        data = self._blobs.read_verified_chunk(
            checked,
            offset=checked_offset,
            length=checked_length,
            expected_size=expected_size,
        )
        if data is None:
            return None
        eof = checked_offset + len(data) == expected_size
        return BlobChunk(
            sha256=checked,
            offset=checked_offset,
            total_size=expected_size,
            data=data,
            eof=eof,
        )

    def blob_upload_offset(self, sha256: Sha256Hex) -> int:
        """Return resumable upload byte offset on host for an actively referenced blob.

        Returns `expected_size` ONLY when the on-disk target passes full size + SHA-256
        verification; missing, truncated, or same-length corrupted targets fall through to
        `.partial/` so a healthy peer can upload and atomically heal the blob.
        """
        blobs, checked, expected_size = self._require_active_blob_size(sha256)
        if blobs.has_verified(checked, expected_size=expected_size):
            return expected_size
        return blobs.reset_partial_if_oversized(checked, expected_size=expected_size)

    def prepare_blob_chunk_upload(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        content_length: int | None = None,
    ) -> int:
        """Validate blob reference, offset, and optional Content-Length BEFORE reading stream."""
        _blobs, checked, expected_size = self._require_active_blob_size(sha256)
        checked_offset = _validate_seq(offset, "offset")
        if checked_offset > expected_size:
            raise ValidationError(
                f"Chunk offset {checked_offset} exceeds expected blob size {expected_size} "
                f"for {checked}",
                code="BLOB_OFFSET_OUT_OF_RANGE",
            )
        if content_length is not None:
            checked_len = _validate_seq(content_length, "content_length")
            if checked_len == 0:
                raise ValidationError(
                    f"Chunk data must be non-empty for {checked}",
                    code="BLOB_CHUNK_EMPTY",
                )
            if checked_len > self._max_chunk_bytes:
                raise ValidationError(
                    f"Chunk size {checked_len} exceeds limit {self._max_chunk_bytes}",
                    code="BLOB_CHUNK_TOO_LARGE",
                )
            if checked_offset + checked_len > expected_size:
                raise DataIntegrityError(
                    f"Chunk end {checked_offset + checked_len} exceeds expected size "
                    f"{expected_size} for {checked}",
                    code="BLOB_SIZE_MISMATCH",
                )
        return expected_size

    def store_blob_chunk(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        data: bytes | bytearray,
    ) -> int:
        """Stage one contiguous upload chunk for an actively referenced blob."""
        blobs, checked, expected_size = self._require_active_blob_size(sha256)
        checked_offset = _validate_seq(offset, "offset")
        if not data:
            raise ValidationError(
                f"Chunk data must be non-empty for {checked}",
                code="BLOB_CHUNK_EMPTY",
            )
        if len(data) > self._max_chunk_bytes:
            raise ValidationError(
                f"Chunk size {len(data)} exceeds limit {self._max_chunk_bytes}",
                code="BLOB_CHUNK_TOO_LARGE",
            )
        return blobs.write_chunk(
            checked,
            offset=checked_offset,
            data=bytes(data) if isinstance(data, bytearray) else data,
            expected_total_size=expected_size,
        )

    def finalize_blob_upload(
        self,
        sha256: Sha256Hex,
        *,
        commit_permit_factory: Callable[[], AbstractContextManager[None]] | None = None,
    ) -> Sha256Hex:
        """Delegate atomic verification and self-healing commit to the blob store."""
        blobs, checked, expected_size = self._require_active_blob_size(sha256)
        return blobs.finalize_partial(
            checked,
            expected_total_size=expected_size,
            commit_permit_factory=commit_permit_factory,
        )

    def _acquire_transport_session(self, transport: SyncTransportPort) -> bool:
        acquire_fn = getattr(transport, "acquire_session", None)
        if callable(acquire_fn):
            return acquire_fn() is not None
        return False

    def _heartbeat_transport_session(self, transport: SyncTransportPort, active: bool) -> None:
        if not active:
            return
        hb_fn = getattr(transport, "heartbeat_session", None)
        if callable(hb_fn):
            hb_fn()

    def _release_transport_session(self, transport: SyncTransportPort, active: bool) -> None:
        if not active:
            return
        rel_fn = getattr(transport, "release_session", None)
        if callable(rel_fn):
            with suppress(Exception):
                rel_fn()

    # ---- Initiator-side bidirectional Pull -> Merge -> Hooks -> Push -> Resumable Blobs ----

    def sync_with(
        self,
        transport: SyncTransportPort,
        *,
        max_rounds: int = 3,
        sync_blobs: bool = True,
        peer_role: SyncRole = "windows_primary",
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
            coord_ctx: AbstractContextManager[object] = (
                self._coordinator.lan_client_lease(f"lan-client:{self._store.instance_id}")
                if self._coordinator is not None
                else nullcontext()
            )
            with coord_ctx:
                session_active = self._acquire_transport_session(transport)
                try:
                    return self._sync_with_locked(
                        transport,
                        max_rounds=checked_rounds,
                        sync_blobs=sync_blobs,
                        peer_role=peer_role,
                        session_active=session_active,
                    )
                finally:
                    self._release_transport_session(transport, session_active)
        finally:
            self._sync_lock.release()

    def sync_blobs_with(self, transport: SyncTransportPort) -> BlobSyncSummary:
        """Run a standalone resumable chunked blob transfer pass decoupled from metadata sync."""
        if not self._sync_lock.acquire(blocking=False):
            raise ConflictError(
                "A sync session is already in progress on this engine",
                code="SYNC_IN_PROGRESS",
            )
        try:
            coord_ctx: AbstractContextManager[object] = (
                self._coordinator.lan_client_lease(f"lan-client-blobs:{self._store.instance_id}")
                if self._coordinator is not None
                else nullcontext()
            )
            with coord_ctx:
                session_active = self._acquire_transport_session(transport)
                try:
                    return self._sync_blobs_locked(transport, session_active=session_active)
                finally:
                    self._release_transport_session(transport, session_active)
        finally:
            self._sync_lock.release()

    def _sync_with_locked(
        self,
        transport: SyncTransportPort,
        *,
        max_rounds: int,
        sync_blobs: bool,
        peer_role: SyncRole,
        session_active: bool = False,
    ) -> SyncSummary:
        peer_hello = transport.hello()
        if peer_hello.protocol_version != SYNC_PROTOCOL_VERSION:
            raise ValidationError(
                f"Unsupported peer sync protocol_version={peer_hello.protocol_version} "
                f"(expected {SYNC_PROTOCOL_VERSION}); please upgrade both Windows and iOS clients",
                code="UNSUPPORTED_SYNC_PROTOCOL",
            )
        peer_id = _validate_peer_id(
            peer_hello.instance_id,
            self._store.instance_id,
            label="peer instance_id",
        )
        if self._max_clock_skew_seconds is not None:
            local_now = format_utc_us(self._clock.now_utc())
            if utc_abs_diff_exceeds(
                local_now,
                peer_hello.server_time_utc,
                self._max_clock_skew_seconds,
            ):
                raise ConflictError(
                    f"Clock skew between local ({local_now}) and peer {peer_id} "
                    f"({peer_hello.server_time_utc}) exceeds {self._max_clock_skew_seconds}s; "
                    f"refusing sync to prevent HLC poisoning",
                    code="CLOCK_SKEW_TOO_LARGE",
                )
        local_tables = frozenset(self._store.registered_tables)
        peer_tables = frozenset(peer_hello.registered_tables)
        if peer_tables != local_tables:
            local_only = sorted(local_tables - peer_tables)
            peer_only = sorted(peer_tables - local_tables)
            raise ConflictError(
                f"Sync table schema mismatch with peer {peer_id}: "
                f"local_only={local_only}, peer_only={peer_only}",
                code="SYNC_TABLES_MISMATCH",
            )

        initial_cursor = self._store.get_cursor(peer_id)
        if peer_hello.current_sync_seq < initial_cursor.last_pulled_seq:
            raise ConflictError(
                f"Peer {peer_id} sync_seq regressed from {initial_cursor.last_pulled_seq} "
                f"to {peer_hello.current_sync_seq} without rotating instance_id",
                code="PEER_SEQ_REGRESSED",
            )

        self._run_pre_sync_hooks()

        rounds = 0
        pull_pages = 0
        push_pages = 0
        pulled_rows = 0
        local_mutated = 0
        pushed_rows = 0
        remote_mutated = 0
        all_changed: dict[str, set[str]] = {}
        pending_changed: dict[str, set[str]] = {}
        converged = False
        stop_reason: SyncStopReason = "round_limit"
        observed_host_seq_floor = peer_hello.current_sync_seq

        def _flush_pending_post_hooks() -> None:
            if pending_changed:
                snapshot = _freeze_changed_map(pending_changed)
                pending_changed.clear()
                self._run_post_sync_hooks(snapshot)

        try:
            for _ in range(max_rounds):
                self._heartbeat_transport_session(transport, session_active)
                rounds += 1
                round_upper_seq: int | None = None
                pull_finished = False

                for _ in range(self._max_pull_pages_per_round):
                    cursor = self._store.get_cursor(peer_id)
                    page = transport.pull_changes(
                        self._store.instance_id,
                        cursor.last_pulled_seq,
                        upper_seq=round_upper_seq,
                        max_bytes=self._pull_page_max_bytes,
                    )
                    round_upper_seq = validate_pull_page_in_context(
                        page,
                        peer_id=peer_id,
                        since_seq=cursor.last_pulled_seq,
                        expected_upper_seq=round_upper_seq,
                        observed_host_seq_floor=observed_host_seq_floor,
                    )
                    batch = page.batch
                    pull_pages += 1
                    pulled_rows += batch.row_count
                    observed_host_seq_floor = page.current_seq
                    pull_context = SyncApplyContext.for_lan_pull(
                        peer_instance_id=peer_id,
                        trusted_role=peer_role,
                        creation_proofs=batch.creation_proofs,
                        dependency_hints=batch.dependency_hints,
                    )
                    apply_res = self._store.apply_batch(
                        batch,
                        advance_pull_cursor=True,
                        apply_context=pull_context,
                    )
                    local_mutated += apply_res.mutated
                    _merge_changed_keys(all_changed, apply_res.changed_keys_by_table)
                    _merge_changed_keys(pending_changed, apply_res.changed_keys_by_table)

                    if (
                        sum(len(keys) for keys in pending_changed.values())
                        >= _POST_HOOK_FLUSH_KEY_THRESHOLD
                    ):
                        _flush_pending_post_hooks()

                    if not page.has_more:
                        pull_finished = True
                        break

                # Flush post-sync hooks BEFORE exiting on page limit or constructing Push batches.
                _flush_pending_post_hooks()

                if not pull_finished or round_upper_seq is None:
                    converged = False
                    stop_reason = "pull_page_limit"
                    break

                host_seq_floor = observed_host_seq_floor
                need_repull = observed_host_seq_floor > round_upper_seq
                local_upper_seq = self._store.current_sync_seq()
                push_finished = False

                for _ in range(self._max_push_pages_per_round):
                    push_cursor = self._store.get_cursor(peer_id)
                    push_page = self._store.get_changes_page(
                        push_cursor.last_pushed_seq,
                        peer_id,
                        upper_seq=local_upper_seq,
                        max_bytes=self._push_batch_max_bytes,
                        for_push=True,
                        publish_role=self._local_role,
                    )
                    push_batch = push_page.batch
                    if push_batch.row_count == 0:
                        if push_batch.max_seq > push_cursor.last_pushed_seq:
                            with self._uow.transaction():
                                self._store.advance_pushed_seq(peer_id, push_batch.max_seq)
                        push_finished = True
                        break

                    push_pages += 1
                    pushed_rows += push_batch.row_count
                    ack = transport.push_changes(push_batch)
                    ack_needs_repull = validate_push_ack(
                        ack,
                        peer_id=peer_id,
                        prev_pushed_seq=push_cursor.last_pushed_seq,
                        sent_max_seq=push_batch.max_seq,
                        host_seq_floor=host_seq_floor,
                    )

                    remote_mutated += ack.mutated
                    with self._uow.transaction():
                        self._store.advance_pushed_seq(peer_id, ack.acked_client_seq)

                    # CRITICAL (Quint-verified invariant): NEVER optimistically advance
                    # last_pulled_seq from push ack; only pull_changes advances it.
                    if ack_needs_repull:
                        need_repull = True
                    host_seq_floor = ack.host_current_seq
                    observed_host_seq_floor = ack.host_current_seq

                    if not push_page.has_more:
                        push_finished = True
                        break

                if not push_finished:
                    converged = False
                    stop_reason = "push_page_limit"
                    break

                if self._store.current_sync_seq() > local_upper_seq:
                    need_repull = True

                if need_repull:
                    converged = False
                    stop_reason = "round_limit"
                    continue
                converged = True
                stop_reason = "converged"
                break
        finally:
            _flush_pending_post_hooks()

        run_blobs = sync_blobs and stop_reason not in {"pull_page_limit", "push_page_limit"}
        blob_summary = self._sync_blobs_locked(transport) if run_blobs else BlobSyncSummary()
        return SyncSummary(
            peer_instance_id=peer_id,
            rounds=rounds,
            pulled_rows=pulled_rows,
            local_mutated=local_mutated,
            pushed_rows=pushed_rows,
            remote_mutated=remote_mutated,
            blobs_downloaded=blob_summary.blobs_downloaded,
            blobs_uploaded=blob_summary.blobs_uploaded,
            bytes_downloaded=blob_summary.bytes_downloaded,
            bytes_uploaded=blob_summary.bytes_uploaded,
            blobs_skipped_missing=blob_summary.blobs_skipped_missing,
            pull_pages=pull_pages,
            push_pages=push_pages,
            stop_reason=stop_reason,
            changed_keys_by_table=_freeze_changed_map(all_changed),
            converged=converged,
        )

    def _download_blob_resumable(
        self,
        blobs: SyncBlobPort,
        transport: SyncTransportPort,
        sha: Sha256Hex,
        expected_size: int,
    ) -> tuple[bool, int]:
        bytes_downloaded = 0
        for attempt in range(2):
            offset = blobs.reset_partial_if_oversized(sha, expected_size=expected_size)
            started_resumed = offset > 0

            if expected_size == 0:
                chunk = transport.download_blob_chunk(
                    sha,
                    offset=0,
                    length=self._blob_chunk_bytes,
                )
                if chunk is None:
                    return False, bytes_downloaded
                if (
                    chunk.sha256 != sha
                    or chunk.offset != 0
                    or chunk.total_size != 0
                    or chunk.data != b""
                ):
                    blobs.abort_partial(sha)
                    raise DataIntegrityError(
                        f"Peer sent invalid empty-blob chunk for {sha}",
                        code="BLOB_SIZE_MISMATCH",
                    )
                blobs.finalize_partial(sha, expected_total_size=0)
                return True, bytes_downloaded

            while offset < expected_size:
                chunk = transport.download_blob_chunk(
                    sha,
                    offset=offset,
                    length=self._blob_chunk_bytes,
                )
                if chunk is None:
                    return False, bytes_downloaded
                if (
                    chunk.sha256 != sha
                    or chunk.offset != offset
                    or chunk.total_size != expected_size
                    or len(chunk.data) > self._max_chunk_bytes
                    or not chunk.data
                ):
                    blobs.abort_partial(sha)
                    raise DataIntegrityError(
                        f"Invalid blob chunk from peer for {sha} at offset={offset} "
                        f"(got offset={chunk.offset}, total={chunk.total_size}, "
                        f"len={len(chunk.data)})",
                        code="BLOB_CHUNK_INVALID",
                    )
                try:
                    new_offset = blobs.write_chunk(
                        sha,
                        offset=offset,
                        data=chunk.data,
                        expected_total_size=expected_size,
                    )
                except DataIntegrityError:
                    blobs.abort_partial(sha)
                    raise
                bytes_downloaded += len(chunk.data)
                offset = new_offset
                if chunk.eof and offset != expected_size:
                    blobs.abort_partial(sha)
                    raise DataIntegrityError(
                        f"Premature EOF for blob {sha}: received {offset} != {expected_size}",
                        code="BLOB_SIZE_MISMATCH",
                    )

            try:
                blobs.finalize_partial(sha, expected_total_size=expected_size)
                return True, bytes_downloaded
            except DataIntegrityError as exc:
                # If a stale/corrupt pre-existing .part prefix poisoned a resumed download,
                # finalize_partial has cleaned `.part`; retry ONCE from offset 0.
                if (
                    attempt == 0
                    and started_resumed
                    and exc.code in {"BLOB_HASH_MISMATCH", "BLOB_SIZE_MISMATCH"}
                ):
                    continue
                raise

        return False, bytes_downloaded  # pragma: no cover

    def _upload_blob_resumable(
        self,
        blobs: SyncBlobPort,
        transport: SyncTransportPort,
        sha: Sha256Hex,
        expected_size: int,
    ) -> tuple[bool, int]:
        bytes_uploaded = 0
        for attempt in range(2):
            remote_offset = transport.blob_upload_offset(sha)
            if (
                isinstance(remote_offset, bool)
                or remote_offset < 0
                or remote_offset > expected_size
            ):
                raise DataIntegrityError(
                    f"Peer returned invalid upload offset {remote_offset} for {sha} "
                    f"(expected 0..{expected_size})",
                    code="BLOB_OFFSET_OUT_OF_RANGE",
                )
            started_resumed = remote_offset > 0

            while remote_offset < expected_size:
                data = blobs.read_verified_chunk(
                    sha,
                    offset=remote_offset,
                    length=self._blob_chunk_bytes,
                    expected_size=expected_size,
                )
                if data is None or not data:
                    return False, bytes_uploaded
                acked_offset = transport.upload_blob_chunk(sha, offset=remote_offset, data=data)
                expected_next = remote_offset + len(data)
                if acked_offset != expected_next:
                    raise DataIntegrityError(
                        f"Peer acknowledged offset {acked_offset} != expected {expected_next} "
                        f"for {sha}",
                        code="BLOB_OFFSET_MISMATCH",
                    )
                bytes_uploaded += len(data)
                remote_offset = acked_offset

            try:
                transport.finalize_blob_upload(sha)
                return True, bytes_uploaded
            except DataIntegrityError as exc:
                # If host had a corrupt pre-existing .part prefix, host cleaned it on finalize;
                # retry ONCE from offset 0 before surfacing the error.
                if (
                    attempt == 0
                    and started_resumed
                    and exc.code in {"BLOB_HASH_MISMATCH", "BLOB_SIZE_MISMATCH"}
                ):
                    continue
                raise

        return False, bytes_uploaded  # pragma: no cover

    def _sync_blobs_locked(
        self,
        transport: SyncTransportPort,
        *,
        session_active: bool = False,
    ) -> BlobSyncSummary:
        blobs = self._blobs
        if blobs is None:
            return BlobSyncSummary()

        active_sizes = self._store.active_blob_sizes()
        active_hashes = sorted(active_sizes.keys())
        expected_by_sha: dict[Sha256Hex, int] = {}
        needed: list[tuple[Sha256Hex, int]] = []
        verified_local: set[Sha256Hex] = set()

        for sha in active_hashes:
            expected_size = _resolve_expected_blob_size(
                sha,
                active_sizes[sha],
                self._max_blob_bytes,
            )
            expected_by_sha[sha] = expected_size
            if blobs.has_verified(sha, expected_size=expected_size):
                verified_local.add(sha)
            else:
                needed.append((sha, expected_size))

        blobs_downloaded = 0
        blobs_skipped_missing = 0
        bytes_downloaded = 0
        for sha, expected_size in needed:
            self._heartbeat_transport_session(transport, session_active)
            completed, count = self._download_blob_resumable(blobs, transport, sha, expected_size)
            bytes_downloaded += count
            if completed:
                blobs_downloaded += 1
                verified_local.add(sha)
            else:
                blobs_skipped_missing += 1

        local_present = sorted(verified_local)
        offered = verified_local
        raw_missing: list[Sha256Hex] = []
        for idx in range(0, len(local_present), MAX_MISSING_BLOBS_BATCH):
            batch = local_present[idx : idx + MAX_MISSING_BLOBS_BATCH]
            raw_missing.extend(transport.missing_blobs(batch))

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

        blobs_uploaded = 0
        bytes_uploaded = 0
        for sha in sorted(validated_missing):
            self._heartbeat_transport_session(transport, session_active)
            expected_size = expected_by_sha[sha]
            completed, count = self._upload_blob_resumable(blobs, transport, sha, expected_size)
            bytes_uploaded += count
            if completed:
                blobs_uploaded += 1

        return BlobSyncSummary(
            blobs_downloaded=blobs_downloaded,
            blobs_uploaded=blobs_uploaded,
            bytes_downloaded=bytes_downloaded,
            bytes_uploaded=bytes_uploaded,
            blobs_skipped_missing=blobs_skipped_missing,
        )
