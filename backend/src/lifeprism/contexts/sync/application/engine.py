from __future__ import annotations

import threading
from collections.abc import Mapping, Sequence

from lifeprism.contexts.sync.domain import (
    DEFAULT_BLOB_CHUNK_BYTES,
    DEFAULT_MAX_BLOB_BYTES,
    DEFAULT_MAX_CLOCK_SKEW_SECONDS,
    MAX_BLOB_CHUNK_BYTES,
    MAX_SYNC_ROUNDS,
    SYNC_PROTOCOL_VERSION,
    BlobChunk,
    BlobSyncSummary,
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
    ClockPort,
    ConflictError,
    DataIntegrityError,
    InstanceId,
    Sha256Hex,
    UnitOfWork,
    ValidationError,
    format_utc_us,
    require_identifier,
    require_sqlite_non_neg_int,
    utc_abs_diff_exceeds,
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

    def handle_pull(self, peer_instance_id: InstanceId, since_seq: int) -> SyncChangesBatch:
        checked_peer = _validate_peer_id(
            peer_instance_id,
            self._store.instance_id,
            label="peer_instance_id",
        )
        checked_seq = _validate_seq(since_seq, "since_seq")
        self._run_pre_sync_hooks()
        return self._store.get_changes_since(checked_seq, checked_peer)

    def handle_push(self, batch: SyncChangesBatch) -> PushAck:
        _validate_peer_id(
            batch.from_instance_id,
            self._store.instance_id,
            label="from_instance_id",
        )
        result = self._store.apply_batch(batch, advance_pull_cursor=False)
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
            checked = [validate_sha256(str(s)) for s in sha256_list]
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_SHA256") from exc
        if self._blobs is None:
            return []
        active = self._store.active_blob_sizes()
        referenced = [s for s in checked if s in active]
        return self._blobs.missing_from(referenced)

    def read_blob_chunk(
        self,
        sha256: Sha256Hex,
        *,
        offset: int,
        length: int,
    ) -> BlobChunk | None:
        """Serve a verified byte slice ONLY if actively referenced (never expose deleted blobs)."""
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
        actual_size = self._blobs.stat_size(checked)
        if actual_size is None:
            return None
        if actual_size != expected_size:
            raise DataIntegrityError(
                f"Blob {checked} size on disk ({actual_size}) != active metadata ({expected_size})",
                code="BLOB_SIZE_MISMATCH",
            )
        if checked_offset > actual_size:
            raise ValidationError(
                f"Chunk offset {checked_offset} exceeds blob size {actual_size}",
                code="BLOB_OFFSET_OUT_OF_RANGE",
            )
        if actual_size == 0:
            return BlobChunk(sha256=checked, offset=0, total_size=0, data=b"", eof=True)

        data = self._blobs.read_chunk(checked, offset=checked_offset, length=checked_length)
        if data is None:
            return None
        eof = checked_offset + len(data) == actual_size
        return BlobChunk(
            sha256=checked,
            offset=checked_offset,
            total_size=actual_size,
            data=data,
            eof=eof,
        )

    def blob_upload_offset(self, sha256: Sha256Hex) -> int:
        """Return resumable upload byte offset on host for an actively referenced blob."""
        blobs, checked, expected_size = self._require_active_blob_size(sha256)
        actual_size = blobs.stat_size(checked)
        if actual_size is not None:
            if actual_size != expected_size:
                raise DataIntegrityError(
                    f"Existing blob {checked} size {actual_size} != expected {expected_size}",
                    code="BLOB_SIZE_MISMATCH",
                )
            return expected_size
        staged = blobs.partial_size(checked)
        if staged > expected_size:
            blobs.abort_partial(checked)
            return 0
        return staged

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

    def finalize_blob_upload(self, sha256: Sha256Hex) -> Sha256Hex:
        """Verify full staged SHA-256 and atomically commit an uploaded blob on host."""
        blobs, checked, expected_size = self._require_active_blob_size(sha256)
        actual_size = blobs.stat_size(checked)
        if actual_size is not None:
            if actual_size != expected_size:
                raise DataIntegrityError(
                    f"Existing blob {checked} size {actual_size} != expected {expected_size}",
                    code="BLOB_SIZE_MISMATCH",
                )
            blobs.abort_partial(checked)
            return checked
        return blobs.finalize_partial(checked, expected_total_size=expected_size)

    # ---- Initiator-side bidirectional Pull -> Merge -> Hooks -> Push -> Resumable Blobs ----

    def sync_with(
        self,
        transport: SyncTransportPort,
        *,
        max_rounds: int = 3,
        sync_blobs: bool = True,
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
            return self._sync_with_locked(
                transport,
                max_rounds=checked_rounds,
                sync_blobs=sync_blobs,
            )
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
            return self._sync_blobs_locked(transport)
        finally:
            self._sync_lock.release()

    def _sync_with_locked(
        self,
        transport: SyncTransportPort,
        *,
        max_rounds: int,
        sync_blobs: bool,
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
        pulled_rows = 0
        local_mutated = 0
        pushed_rows = 0
        remote_mutated = 0
        all_changed: dict[str, set[str]] = {}
        pending_changed: dict[str, set[str]] = {}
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
                _merge_changed_keys(all_changed, apply_res.changed_keys_by_table)
                _merge_changed_keys(pending_changed, apply_res.changed_keys_by_table)

                # Run post-sync hooks BEFORE constructing push_batch so any hook-generated
                # local DB mutations are pushed back to the peer in the same round.
                if pending_changed:
                    snapshot = _freeze_changed_map(pending_changed)
                    pending_changed.clear()
                    self._run_post_sync_hooks(snapshot)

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
                # host-generated concurrent merges and hook mutations are never skipped.
                expected_host_seq = pull_batch.max_seq + ack.mutated
                if ack.requires_repull or ack.host_current_seq > expected_host_seq:
                    converged = False
                    continue
                converged = True
                break
        finally:
            if pending_changed:
                self._run_post_sync_hooks(_freeze_changed_map(pending_changed))

        blob_summary = self._sync_blobs_locked(transport) if sync_blobs else BlobSyncSummary()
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
        offset = blobs.partial_size(sha)
        if offset > expected_size:
            blobs.abort_partial(sha)
            offset = 0

        bytes_downloaded = 0
        if expected_size == 0:
            chunk = transport.download_blob_chunk(
                sha,
                offset=0,
                length=self._blob_chunk_bytes,
            )
            if chunk is None:
                return False, 0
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
            return True, 0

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
                    f"(got offset={chunk.offset}, total={chunk.total_size}, len={len(chunk.data)})",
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

        blobs.finalize_partial(sha, expected_total_size=expected_size)
        return True, bytes_downloaded

    def _upload_blob_resumable(
        self,
        blobs: SyncBlobPort,
        transport: SyncTransportPort,
        sha: Sha256Hex,
        expected_size: int,
    ) -> tuple[bool, int]:
        actual_size = blobs.stat_size(sha)
        if actual_size is None:
            return False, 0
        if actual_size != expected_size:
            raise DataIntegrityError(
                f"Local blob {sha} size {actual_size} != active metadata {expected_size}",
                code="BLOB_SIZE_MISMATCH",
            )

        remote_offset = transport.blob_upload_offset(sha)
        if isinstance(remote_offset, bool) or remote_offset < 0 or remote_offset > expected_size:
            raise DataIntegrityError(
                f"Peer returned invalid upload offset {remote_offset} for {sha} "
                f"(expected 0..{expected_size})",
                code="BLOB_OFFSET_OUT_OF_RANGE",
            )

        bytes_uploaded = 0
        while remote_offset < expected_size:
            data = blobs.read_chunk(
                sha,
                offset=remote_offset,
                length=self._blob_chunk_bytes,
            )
            if data is None or not data:
                raise DataIntegrityError(
                    f"Local blob {sha} truncated during upload at offset {remote_offset}",
                    code="BLOB_SIZE_MISMATCH",
                )
            acked_offset = transport.upload_blob_chunk(sha, offset=remote_offset, data=data)
            expected_next = remote_offset + len(data)
            if acked_offset != expected_next:
                raise DataIntegrityError(
                    f"Peer acknowledged offset {acked_offset} != expected {expected_next} for {sha}",
                    code="BLOB_OFFSET_MISMATCH",
                )
            bytes_uploaded += len(data)
            remote_offset = acked_offset

        transport.finalize_blob_upload(sha)
        return True, bytes_uploaded

    def _sync_blobs_locked(self, transport: SyncTransportPort) -> BlobSyncSummary:
        blobs = self._blobs
        if blobs is None:
            return BlobSyncSummary()

        active_sizes = self._store.active_blob_sizes()
        active_hashes = sorted(active_sizes.keys())
        needed = blobs.missing_from(active_hashes)

        blobs_downloaded = 0
        bytes_downloaded = 0
        for sha in needed:
            expected_size = _resolve_expected_blob_size(
                sha,
                active_sizes[sha],
                self._max_blob_bytes,
            )
            completed, count = self._download_blob_resumable(blobs, transport, sha, expected_size)
            bytes_downloaded += count
            if completed:
                blobs_downloaded += 1

        local_present = [h for h in active_hashes if blobs.has(h)]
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

        blobs_uploaded = 0
        bytes_uploaded = 0
        for sha in sorted(validated_missing):
            expected_size = _resolve_expected_blob_size(
                sha,
                active_sizes[sha],
                self._max_blob_bytes,
            )
            completed, count = self._upload_blob_resumable(blobs, transport, sha, expected_size)
            bytes_uploaded += count
            if completed:
                blobs_uploaded += 1

        return BlobSyncSummary(
            blobs_downloaded=blobs_downloaded,
            blobs_uploaded=blobs_uploaded,
            bytes_downloaded=bytes_downloaded,
            bytes_uploaded=bytes_uploaded,
        )
