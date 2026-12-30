from __future__ import annotations

import struct
from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass, field
from typing import Any, Literal, Protocol, cast, runtime_checkable

from lifeprism.contexts.sync.domain.models import BatchApplyResult, SyncChangesPage
from lifeprism.contexts.sync.domain.s3_models import (
    LPB2_HEADER_LEN,
    LPB2_MAGIC,
    LPB2_MAX_BLOB_BYTES,
    LPB2_PLAIN_CHUNK_SIZE,
    LPB2_RESERVED_BYTES,
    LPB2_TAG_LEN,
    LPE2_MAX_ENVELOPE_LEN,
    S3_SNAPSHOT_MAX_PARTS,
    S3_SNAPSHOT_PART_FORMAT,
    S3_SNAPSHOT_PART_MAX_PLAIN_BYTES,
    FrozenSlotHead,
    RosterCheckpoint,
    S3CapabilityReport,
    S3Config,
    S3CryptoError,
    S3RecoveryProofKind,
    S3TrustError,
    SnapshotAuthorizedRef,
    SnapshotCoveredCheckpoint,
    SnapshotMeta,
    SnapshotRequiredBlob,
    parse_strict_control_json,
    require_hex32,
    require_hex64,
    require_strict_int,
    validate_rel_key,
)
from lifeprism.contexts.sync.domain.s3_ports import BinaryReaderPort, BinaryWriterPort
from lifeprism.shared import (
    InstanceId,
    MobileTypeCreationProof,
    RecordTypeDependencyHint,
    Sha256Hex,
    SyncRole,
    SyncRow,
    SyncScalar,
    UtcTimestamp,
    ValidationError,
    canonical_json_value,
    parse_utc_us,
    require_identifier,
    require_sqlite_non_neg_int,
    sha256_text,
    validate_sha256,
)

S3_CONTROL_MAX_GET_BYTES = 4 * 1024 * 1024  # 4 MiB hard cap for control objects
S3_SEGMENT_MAX_GET_BYTES = LPE2_MAX_ENVELOPE_LEN  # 20 MiB hard cap for segment envelopes
S3_SEGMENT_SOFT_BUDGET_BYTES = 4 * 1024 * 1024  # 4 MiB target soft budget per S3 segment
S3_SINGLE_PUT_BLOB_LIMIT_BYTES = (
    8 * 1024 * 1024
)  # <= 8 MiB cipher -> PutObject; > 8 MiB -> Multipart
S3_MULTIPART_CHUNKS_PER_PART = 2  # Part 1 = 48 + 2*(4 MiB + 16), other non-last = 2*(4 MiB + 16)
S3_DOWNLOAD_RANGE_STEP_BYTES = 4 * 1024 * 1024  # 4 MiB download Range step
S3_MANIFEST_RECENT_COMMITS_WINDOW = 32

S3InitState = Literal[
    "UNCONFIGURED",
    "VAULT_PREPARED",
    "VAULT_CREATED",
    "ROSTER_PREPARED",
    "ROSTER_CREATED",
    "READY",
]
S3BackupStatus = Literal[
    "unconfigured",
    "metadata_published",
    "blobs_pending",
    "blobs_verified",
    "backup_complete",
    "halted",
]
S3WalKind = Literal["data", "metadata_only"]
S3WalState = Literal[
    "PREPARED",
    "UPLOADING_BLOBS",
    "UPLOADING_SEGMENTS",
    "COMMITTING_MANIFEST",
    "CONFIRMED",
    "HALTED",
    "ABANDONED",
]
S3ObservedHeadKind = Literal["none", "manifest", "final_checkpoint", "snapshot"]
S3BlobDirection = Literal["upload", "download"]
S3BlobPartition = Literal["media", "session_snapshot"]
S3BlobTaskState = Literal[
    "pending", "in_progress", "verified", "installed", "failed", "corrupt", "obsolete"
]
S3HandoverFreezeState = Literal[
    "none", "preparing_retirement", "frozen_for_retirement", "preparing_handover"
]
S3RestorePhase = Literal["idle", "awaiting_snapshot", "snapshot_applied_catching_up"]
S3SnapshotPublishIntentState = Literal[
    "PREPARED",
    "UPLOADING_PARTS",
    "UPLOADING_META",
    "COMMITTING_LATEST",
    "CONFIRMED",
    "HALTED",
    "ABANDONED",
]
S3HandoverIntentState = Literal[
    "PREPARED",
    "ROSTER_COMMITTED",
    "RESTORING",
    "COMPLETED",
    "SUPERSEDED",
    "ABORTED",
]
S3HandoverMode = Literal["normal", "emergency_revoke"]
S3HandoverRestoreMode = Literal["empty", "non_empty_merge"]
S3KeyStoreMigrationState = Literal["COPIED_VERIFIED", "CLEANUP_PENDING", "DONE"]
S3BlobPinOwnerKind = Literal["wal_staging", "wal", "business_row", "snapshot"]
S3BlobPinState = Literal["active", "released"]
BlobInstallOutcome = Literal["installed", "deferred", "obsolete"]
SideEffectReconcileStatus = Literal["completed", "deferred", "failed"]
BackupVerifyMode = Literal["certify", "patrol"]

VALID_BLOB_PARTITIONS: frozenset[str] = frozenset({"media", "session_snapshot"})
VALID_HANDOVER_FREEZE_STATES: frozenset[str] = frozenset(
    {"none", "preparing_retirement", "frozen_for_retirement", "preparing_handover"}
)
VALID_RESTORE_PHASES: frozenset[str] = frozenset(
    {"idle", "awaiting_snapshot", "snapshot_applied_catching_up"}
)


def compute_bucket_fingerprint(config: S3Config) -> Sha256Hex:
    """Deterministic 64-hex fingerprint binding endpoint, region, bucket, prefix & addressing."""
    canonical = canonical_json_value(
        {
            "addressing_style": config.addressing_style,
            "bucket": config.bucket,
            "endpoint": config.endpoint,
            "prefix": config.prefix,
            "region": config.region,
        }
    )
    return sha256_text(canonical)


def compute_registered_tables_hash(registered_tables: Sequence[str] | frozenset[str]) -> Sha256Hex:
    """Deterministic 64-hex digest binding the exact sorted set of registered sync tables."""
    return sha256_text(canonical_json_value(sorted(set(registered_tables))))


def expected_lpb2_ciphertext_size(plain_size: int) -> int:
    """Exact byte length of an LPB2 encrypted stream for a given plaintext size."""
    checked = require_sqlite_non_neg_int(plain_size, "plain_size")
    chunk_count = (
        1 if checked == 0 else (checked + LPB2_PLAIN_CHUNK_SIZE - 1) // LPB2_PLAIN_CHUNK_SIZE
    )
    return LPB2_HEADER_LEN + checked + chunk_count * LPB2_TAG_LEN


def compute_lpb2_chunk_count(plain_size: int) -> int:
    checked = require_sqlite_non_neg_int(plain_size, "plain_size")
    return 1 if checked == 0 else (checked + LPB2_PLAIN_CHUNK_SIZE - 1) // LPB2_PLAIN_CHUNK_SIZE


def parse_lpb2_header_bytes(header_bytes: bytes) -> tuple[int, int, bytes, bytes]:
    """Parse a 48-byte LPB2 header into `(plain_chunk_size, plain_size, blob_salt, nonce_prefix)`."""
    if len(header_bytes) != LPB2_HEADER_LEN:
        raise S3CryptoError("Invalid LPB2 header length", code="INVALID_LPB2")
    if header_bytes[:4] != LPB2_MAGIC:
        raise S3CryptoError("Invalid LPB2 magic", code="INVALID_LPB2")
    plain_chunk_size, plain_size = struct.unpack(">IQ", header_bytes[4:16])
    if plain_chunk_size != LPB2_PLAIN_CHUNK_SIZE:
        raise S3CryptoError("Invalid LPB2 plain_chunk_size", code="INVALID_LPB2")
    if not (0 <= plain_size <= LPB2_MAX_BLOB_BYTES):
        raise S3CryptoError("LPB2 plain_size out of range", code="INVALID_LPB2")
    if header_bytes[40:48] != LPB2_RESERVED_BYTES:
        raise S3CryptoError("Non-zero reserved bytes in LPB2 header", code="INVALID_LPB2")
    return plain_chunk_size, plain_size, header_bytes[16:32], header_bytes[32:40]


def device_manifest_rel_key(slot_id: str) -> str:
    require_hex32(slot_id, "slot_id")
    return f"devices/{slot_id}/manifest.lpe"


def device_segment_rel_key(slot_id: str, commit_id: str) -> str:
    require_hex32(slot_id, "slot_id")
    require_identifier(commit_id, "commit_id")
    return f"devices/{slot_id}/segments/{commit_id}.lpe"


# ---------------------------------------------------------------------------
# Segment & Manifest Cryptographic Payloads
# ---------------------------------------------------------------------------


@dataclass(frozen=True, slots=True)
class S3RequiredBlobDecl:
    """Explicit-partition blob declaration carried inside a segment payload."""

    partition: S3BlobPartition
    sha256: Sha256Hex
    size_bytes: int
    ref_version: str

    def __post_init__(self) -> None:
        if self.partition not in VALID_BLOB_PARTITIONS:
            raise S3TrustError(
                f"Invalid blob partition: {self.partition!r}", code="INVALID_SEGMENT"
            )
        require_hex64(str(self.sha256), "required_blob.sha256")
        require_sqlite_non_neg_int(self.size_bytes, "required_blob.size_bytes")
        if not self.ref_version.strip():
            raise S3TrustError(
                "required_blob.ref_version must be non-empty", code="INVALID_SEGMENT"
            )

    def to_dict(self) -> dict[str, object]:
        return {
            "partition": self.partition,
            "ref_version": self.ref_version,
            "sha256": str(self.sha256),
            "size_bytes": self.size_bytes,
        }

    @classmethod
    def from_dict(cls, data: Mapping[str, object]) -> S3RequiredBlobDecl:
        if set(data.keys()) != {"partition", "sha256", "size_bytes", "ref_version"}:
            raise S3TrustError("Unexpected fields in required_blobs entry", code="INVALID_SEGMENT")
        part = data["partition"]
        sha = data["sha256"]
        ref_ver = data["ref_version"]
        if not isinstance(part, str) or not isinstance(sha, str) or not isinstance(ref_ver, str):
            raise S3TrustError(
                "Invalid field types in required_blobs entry", code="INVALID_SEGMENT"
            )
        if part not in VALID_BLOB_PARTITIONS:
            raise S3TrustError(f"Invalid blob partition {part!r}", code="INVALID_SEGMENT")
        return cls(
            partition=cast(S3BlobPartition, part),
            sha256=require_hex64(sha, "sha256"),
            size_bytes=require_strict_int(data["size_bytes"], "size_bytes"),
            ref_version=ref_ver,
        )


@dataclass(frozen=True, slots=True)
class S3AcceptedCreationWire:
    """Wire representation of a Windows-accepted mobile type creation record in S3 segments."""

    type_pk: str
    creator_instance_id: InstanceId
    event_digest: Sha256Hex
    accepted_at: UtcTimestamp

    def __post_init__(self) -> None:
        require_identifier(self.type_pk, "type_pk")
        require_identifier(str(self.creator_instance_id), "creator_instance_id")
        require_hex64(str(self.event_digest), "event_digest")
        parse_utc_us(self.accepted_at)

    def to_dict(self) -> dict[str, object]:
        return {
            "accepted_at": str(self.accepted_at),
            "creator_instance_id": str(self.creator_instance_id),
            "event_digest": str(self.event_digest),
            "type_pk": self.type_pk,
        }

    @classmethod
    def from_dict(cls, data: Mapping[str, object]) -> S3AcceptedCreationWire:
        if set(data.keys()) != {"type_pk", "creator_instance_id", "event_digest", "accepted_at"}:
            raise S3TrustError(
                "Unexpected fields in accepted_mobile_type_creations", code="INVALID_SEGMENT"
            )
        tpk = data["type_pk"]
        cid = data["creator_instance_id"]
        dig = data["event_digest"]
        acc = data["accepted_at"]
        if (
            not isinstance(tpk, str)
            or not isinstance(cid, str)
            or not isinstance(dig, str)
            or not isinstance(acc, str)
        ):
            raise S3TrustError(
                "Invalid field types in accepted_mobile_type_creations", code="INVALID_SEGMENT"
            )
        return cls(
            type_pk=tpk,
            creator_instance_id=InstanceId(cid),
            event_digest=require_hex64(dig, "event_digest"),
            accepted_at=UtcTimestamp(acc),
        )


@dataclass(frozen=True, slots=True)
class SegmentSummaryRef:
    """Recent-commit summary embedded in DeviceManifestPayload binding cipher & plain digests."""

    commit_id: str
    rel_key: str
    commit_digest: Sha256Hex
    ciphertext_sha256: Sha256Hex
    ciphertext_size: int
    plain_sha256: Sha256Hex
    plain_size: int
    from_seq_exclusive: int
    through_seq: int
    prev_commit_id: str | None
    prev_commit_digest: Sha256Hex | None

    def __post_init__(self) -> None:
        require_identifier(self.commit_id, "commit_id")
        validate_rel_key(self.rel_key)
        require_hex64(str(self.commit_digest), "commit_digest")
        require_hex64(str(self.ciphertext_sha256), "ciphertext_sha256")
        require_hex64(str(self.plain_sha256), "plain_sha256")
        cs = require_strict_int(self.ciphertext_size, "ciphertext_size")
        ps = require_strict_int(self.plain_size, "plain_size")
        if cs < 1 or cs > LPE2_MAX_ENVELOPE_LEN or ps < 0:
            raise S3TrustError("Segment summary sizes out of bounds", code="INVALID_MANIFEST")
        fs = require_strict_int(self.from_seq_exclusive, "from_seq_exclusive")
        ts = require_strict_int(self.through_seq, "through_seq")
        if not (0 <= fs < ts):
            raise S3TrustError(
                f"Segment summary range ({fs}, {ts}] must satisfy 0 <= from < through",
                code="INVALID_MANIFEST",
            )
        if (self.prev_commit_id is None) != (self.prev_commit_digest is None):
            raise S3TrustError("Unpaired prev_commit fields in summary", code="INVALID_MANIFEST")
        if fs == 0 and self.prev_commit_id is not None:
            raise S3TrustError(
                "Genesis segment summary must have prev=None", code="INVALID_MANIFEST"
            )
        if fs >= 1 and self.prev_commit_id is None:
            raise S3TrustError("Non-genesis segment summary requires prev", code="INVALID_MANIFEST")
        if self.prev_commit_id is not None and self.prev_commit_digest is not None:
            require_identifier(self.prev_commit_id, "prev_commit_id")
            require_hex64(str(self.prev_commit_digest), "prev_commit_digest")

    def to_dict(self) -> dict[str, object]:
        return {
            "ciphertext_sha256": str(self.ciphertext_sha256),
            "ciphertext_size": self.ciphertext_size,
            "commit_digest": str(self.commit_digest),
            "commit_id": self.commit_id,
            "from_seq_exclusive": self.from_seq_exclusive,
            "plain_sha256": str(self.plain_sha256),
            "plain_size": self.plain_size,
            "prev_commit_digest": (
                str(self.prev_commit_digest) if self.prev_commit_digest is not None else None
            ),
            "prev_commit_id": self.prev_commit_id,
            "rel_key": self.rel_key,
            "through_seq": self.through_seq,
        }

    @classmethod
    def from_dict(cls, data: Mapping[str, object]) -> SegmentSummaryRef:
        expected = {
            "commit_id",
            "rel_key",
            "commit_digest",
            "ciphertext_sha256",
            "ciphertext_size",
            "plain_sha256",
            "plain_size",
            "from_seq_exclusive",
            "through_seq",
            "prev_commit_id",
            "prev_commit_digest",
        }
        if set(data.keys()) != expected:
            raise S3TrustError("Unexpected fields in SegmentSummaryRef", code="INVALID_MANIFEST")
        cid = data["commit_id"]
        rkey = data["rel_key"]
        cdig = data["commit_digest"]
        csha = data["ciphertext_sha256"]
        psha = data["plain_sha256"]
        prev_id = data["prev_commit_id"]
        prev_dig = data["prev_commit_digest"]
        if (
            not isinstance(cid, str)
            or not isinstance(rkey, str)
            or not isinstance(cdig, str)
            or not isinstance(csha, str)
            or not isinstance(psha, str)
            or (prev_id is not None and not isinstance(prev_id, str))
            or (prev_dig is not None and not isinstance(prev_dig, str))
        ):
            raise S3TrustError("Invalid field types in SegmentSummaryRef", code="INVALID_MANIFEST")
        return cls(
            commit_id=cid,
            rel_key=rkey,
            commit_digest=require_hex64(cdig, "commit_digest"),
            ciphertext_sha256=require_hex64(csha, "ciphertext_sha256"),
            ciphertext_size=require_strict_int(data["ciphertext_size"], "ciphertext_size"),
            plain_sha256=require_hex64(psha, "plain_sha256"),
            plain_size=require_strict_int(data["plain_size"], "plain_size"),
            from_seq_exclusive=require_strict_int(data["from_seq_exclusive"], "from_seq_exclusive"),
            through_seq=require_strict_int(data["through_seq"], "through_seq"),
            prev_commit_id=prev_id,
            prev_commit_digest=(
                require_hex64(prev_dig, "prev_commit_digest") if prev_dig is not None else None
            ),
        )


def _sync_row_to_dict(row: SyncRow) -> dict[str, object]:
    return {
        "created_at": str(row.created_at),
        "deleted_at": str(row.deleted_at) if row.deleted_at is not None else None,
        "payload": dict(row.payload),
        "pk": row.pk,
        "received_from_peer": (
            str(row.received_from_peer) if row.received_from_peer is not None else None
        ),
        "sync_seq": row.sync_seq,
        "table": row.table,
        "updated_at": str(row.updated_at),
        "updated_by": str(row.updated_by),
    }


def _sync_row_from_dict(table_name: str, data: Mapping[str, object]) -> SyncRow:
    expected = {
        "table",
        "pk",
        "payload",
        "created_at",
        "updated_at",
        "updated_by",
        "deleted_at",
        "received_from_peer",
        "sync_seq",
    }
    if set(data.keys()) != expected:
        raise S3TrustError("Unexpected fields in segment SyncRow", code="INVALID_SEGMENT")
    tbl = data["table"]
    pk = data["pk"]
    payload = data["payload"]
    cat = data["created_at"]
    uat = data["updated_at"]
    uby = data["updated_by"]
    dat = data["deleted_at"]
    rfp = data["received_from_peer"]
    if (
        not isinstance(tbl, str)
        or tbl != table_name
        or not isinstance(pk, str)
        or not isinstance(payload, dict)
        or not isinstance(cat, str)
        or not isinstance(uat, str)
        or not isinstance(uby, str)
        or (dat is not None and not isinstance(dat, str))
        or (rfp is not None and not isinstance(rfp, str))
    ):
        raise S3TrustError("Invalid field types in segment SyncRow", code="INVALID_SEGMENT")
    clean_payload: dict[str, SyncScalar] = {}
    for k, v in cast(dict[object, object], payload).items():
        if not isinstance(k, str):
            raise S3TrustError("Non-string key in SyncRow payload", code="INVALID_SEGMENT")
        if v is not None and not isinstance(v, (bool, int, float, str)):
            raise S3TrustError("Invalid scalar type in SyncRow payload", code="INVALID_SEGMENT")
        clean_payload[k] = v
    try:
        return SyncRow(
            table=tbl,
            pk=pk,
            payload=clean_payload,
            created_at=UtcTimestamp(cat),
            updated_at=UtcTimestamp(uat),
            updated_by=InstanceId(uby),
            deleted_at=UtcTimestamp(dat) if dat is not None else None,
            received_from_peer=InstanceId(rfp) if rfp is not None else None,
            sync_seq=require_strict_int(data["sync_seq"], "sync_seq"),
        )
    except (ValueError, ValidationError) as exc:
        raise S3TrustError(f"Malformed SyncRow in segment: {exc}", code="INVALID_SEGMENT") from exc


def _proof_to_dict(proof: MobileTypeCreationProof) -> dict[str, object]:
    return {
        "creator_instance_id": str(proof.creator_instance_id),
        "event_digest": str(proof.event_digest),
        "type_pk": proof.type_pk,
    }


def _proof_from_dict(data: Mapping[str, object]) -> MobileTypeCreationProof:
    if set(data.keys()) != {"type_pk", "creator_instance_id", "event_digest"}:
        raise S3TrustError("Unexpected fields in creation_proof", code="INVALID_SEGMENT")
    tpk, cid, dig = data["type_pk"], data["creator_instance_id"], data["event_digest"]
    if not isinstance(tpk, str) or not isinstance(cid, str) or not isinstance(dig, str):
        raise S3TrustError("Invalid field types in creation_proof", code="INVALID_SEGMENT")
    return MobileTypeCreationProof(
        type_pk=tpk,
        creator_instance_id=InstanceId(cid),
        event_digest=require_hex64(dig, "event_digest"),
    )


def _hint_to_dict(hint: RecordTypeDependencyHint) -> dict[str, object]:
    return {
        "depends_on_pk": hint.depends_on_pk,
        "depends_on_table": hint.depends_on_table,
        "pk": hint.pk,
        "table": hint.table,
        "type_deleted_at": (
            str(hint.type_deleted_at) if hint.type_deleted_at is not None else None
        ),
        "type_schema_digest": str(hint.type_schema_digest),
        "type_updated_at": str(hint.type_updated_at),
        "type_updated_by": str(hint.type_updated_by),
    }


def _hint_from_dict(data: Mapping[str, object]) -> RecordTypeDependencyHint:
    expected = {
        "table",
        "pk",
        "depends_on_table",
        "depends_on_pk",
        "type_updated_at",
        "type_deleted_at",
        "type_updated_by",
        "type_schema_digest",
    }
    if set(data.keys()) != expected:
        raise S3TrustError("Unexpected fields in dependency_hint", code="INVALID_SEGMENT")
    tbl = data["table"]
    pk = data["pk"]
    dtbl = data["depends_on_table"]
    dpk = data["depends_on_pk"]
    tuat = data["type_updated_at"]
    tdat = data["type_deleted_at"]
    tuby = data["type_updated_by"]
    tdig = data["type_schema_digest"]
    if (
        not isinstance(tbl, str)
        or not isinstance(pk, str)
        or not isinstance(dtbl, str)
        or not isinstance(dpk, str)
        or not isinstance(tuat, str)
        or (tdat is not None and not isinstance(tdat, str))
        or not isinstance(tuby, str)
        or not isinstance(tdig, str)
    ):
        raise S3TrustError("Invalid field types in dependency_hint", code="INVALID_SEGMENT")
    return RecordTypeDependencyHint(
        table=tbl,
        pk=pk,
        depends_on_table=dtbl,
        depends_on_pk=dpk,
        type_updated_at=UtcTimestamp(tuat),
        type_deleted_at=UtcTimestamp(tdat) if tdat is not None else None,
        type_updated_by=InstanceId(tuby),
        type_schema_digest=require_hex64(tdig, "type_schema_digest"),
    )


@dataclass(frozen=True, slots=True)
class DeviceSegmentPayload:
    """Canonical plaintext payload inside `devices/<slot_id>/segments/<commit_id>.lpe`."""

    vault_id: str
    slot_id: str
    instance_id: InstanceId
    primary_term: int | None
    protocol_version: int
    schema_version: int
    registered_tables_hash: Sha256Hex
    commit_id: str
    prev_commit_id: str | None
    prev_commit_digest: Sha256Hex | None
    from_seq_exclusive: int
    through_seq: int
    tables: Mapping[str, tuple[SyncRow, ...]]
    creation_proofs: tuple[MobileTypeCreationProof, ...] = ()
    dependency_hints: tuple[RecordTypeDependencyHint, ...] = ()
    accepted_mobile_type_creations: tuple[S3AcceptedCreationWire, ...] = ()
    required_blobs: tuple[S3RequiredBlobDecl, ...] = ()

    def __post_init__(self) -> None:
        require_hex32(self.vault_id, "segment.vault_id")
        require_hex32(self.slot_id, "segment.slot_id")
        require_identifier(str(self.instance_id), "segment.instance_id")
        if self.primary_term is not None:
            pt = require_strict_int(self.primary_term, "segment.primary_term")
            if pt < 1:
                raise S3TrustError("segment.primary_term must be >= 1", code="INVALID_SEGMENT")
        pv = require_strict_int(self.protocol_version, "segment.protocol_version")
        sv = require_strict_int(self.schema_version, "segment.schema_version")
        if pv < 1 or sv < 1:
            raise S3TrustError("segment versions must be >= 1", code="INVALID_SEGMENT")
        require_hex64(str(self.registered_tables_hash), "segment.registered_tables_hash")
        require_identifier(self.commit_id, "segment.commit_id")
        fs = require_strict_int(self.from_seq_exclusive, "segment.from_seq_exclusive")
        ts = require_strict_int(self.through_seq, "segment.through_seq")
        if not (0 <= fs < ts):
            raise S3TrustError(
                f"Segment coverage ({fs}, {ts}] must satisfy 0 <= from < through",
                code="INVALID_SEGMENT",
            )
        if (self.prev_commit_id is None) != (self.prev_commit_digest is None):
            raise S3TrustError(
                "Segment prev_commit_id/digest must be paired", code="INVALID_SEGMENT"
            )
        if fs == 0 and self.prev_commit_id is not None:
            raise S3TrustError("Genesis segment must have prev_commit=None", code="INVALID_SEGMENT")
        if fs >= 1 and self.prev_commit_id is None:
            raise S3TrustError("Non-genesis segment requires prev_commit", code="INVALID_SEGMENT")
        if self.prev_commit_id is not None and self.prev_commit_digest is not None:
            require_identifier(self.prev_commit_id, "segment.prev_commit_id")
            require_hex64(str(self.prev_commit_digest), "segment.prev_commit_digest")

        # Enforce every row satisfies from_seq_exclusive < row.sync_seq <= through_seq and unique seq.
        seen_seqs: set[int] = set()
        for tbl_name, rows in self.tables.items():
            require_identifier(tbl_name, "segment.table")
            for row in rows:
                if row.table != tbl_name:
                    raise S3TrustError(
                        f"Row table {row.table!r} mismatches key {tbl_name!r}",
                        code="INVALID_SEGMENT",
                    )
                if not (fs < row.sync_seq <= ts):
                    raise S3TrustError(
                        f"Row ({row.table}, {row.pk}) sync_seq={row.sync_seq} outside ({fs}, {ts}]",
                        code="INVALID_SEGMENT",
                    )
                if row.sync_seq in seen_seqs:
                    raise S3TrustError(
                        f"Duplicate global sync_seq={row.sync_seq} inside segment {self.commit_id}",
                        code="INVALID_SEGMENT",
                    )
                seen_seqs.add(row.sync_seq)

    def to_dict(self) -> dict[str, object]:
        sorted_tables: dict[str, object] = {}
        for tbl in sorted(self.tables.keys()):
            rows = self.tables[tbl]
            if rows:
                sorted_tables[tbl] = [_sync_row_to_dict(r) for r in rows]
        return {
            "accepted_mobile_type_creations": [
                a.to_dict() for a in self.accepted_mobile_type_creations
            ],
            "commit_id": self.commit_id,
            "creation_proofs": [_proof_to_dict(p) for p in self.creation_proofs],
            "dependency_hints": [_hint_to_dict(h) for h in self.dependency_hints],
            "from_seq_exclusive": self.from_seq_exclusive,
            "instance_id": str(self.instance_id),
            "prev_commit_digest": (
                str(self.prev_commit_digest) if self.prev_commit_digest is not None else None
            ),
            "prev_commit_id": self.prev_commit_id,
            "primary_term": self.primary_term,
            "protocol_version": self.protocol_version,
            "registered_tables_hash": str(self.registered_tables_hash),
            "required_blobs": [b.to_dict() for b in self.required_blobs],
            "schema_version": self.schema_version,
            "slot_id": self.slot_id,
            "tables": sorted_tables,
            "through_seq": self.through_seq,
            "vault_id": self.vault_id,
        }

    def to_canonical_bytes(self) -> bytes:
        return canonical_json_value(self.to_dict()).encode("utf-8")

    @classmethod
    def from_bytes(cls, raw: bytes) -> DeviceSegmentPayload:
        data = parse_strict_control_json(raw)
        return cls.from_dict(data)

    @classmethod
    def from_dict(cls, data: Mapping[str, object]) -> DeviceSegmentPayload:
        expected = {
            "vault_id",
            "slot_id",
            "instance_id",
            "primary_term",
            "protocol_version",
            "schema_version",
            "registered_tables_hash",
            "commit_id",
            "prev_commit_id",
            "prev_commit_digest",
            "from_seq_exclusive",
            "through_seq",
            "tables",
            "creation_proofs",
            "dependency_hints",
            "accepted_mobile_type_creations",
            "required_blobs",
        }
        if set(data.keys()) != expected:
            raise S3TrustError("Unexpected fields in DeviceSegmentPayload", code="INVALID_SEGMENT")
        vid = data["vault_id"]
        sid = data["slot_id"]
        iid = data["instance_id"]
        rth = data["registered_tables_hash"]
        cid = data["commit_id"]
        prev_id = data["prev_commit_id"]
        prev_dig = data["prev_commit_digest"]
        raw_tables = data["tables"]
        raw_proofs = data["creation_proofs"]
        raw_hints = data["dependency_hints"]
        raw_acc = data["accepted_mobile_type_creations"]
        raw_blobs = data["required_blobs"]
        if (
            not isinstance(vid, str)
            or not isinstance(sid, str)
            or not isinstance(iid, str)
            or not isinstance(rth, str)
            or not isinstance(cid, str)
            or (prev_id is not None and not isinstance(prev_id, str))
            or (prev_dig is not None and not isinstance(prev_dig, str))
            or not isinstance(raw_tables, dict)
            or not isinstance(raw_proofs, list)
            or not isinstance(raw_hints, list)
            or not isinstance(raw_acc, list)
            or not isinstance(raw_blobs, list)
        ):
            raise S3TrustError(
                "Invalid field types in DeviceSegmentPayload", code="INVALID_SEGMENT"
            )

        pt_raw = data["primary_term"]
        pt = require_strict_int(pt_raw, "primary_term") if pt_raw is not None else None

        tables_parsed: dict[str, tuple[SyncRow, ...]] = {}
        for tbl_name, raw_rows in cast(dict[object, object], raw_tables).items():
            if not isinstance(tbl_name, str) or not isinstance(raw_rows, list):
                raise S3TrustError("Invalid tables map in segment", code="INVALID_SEGMENT")
            parsed_rows: list[SyncRow] = []
            for item in cast(list[object], raw_rows):
                if not isinstance(item, Mapping):
                    raise S3TrustError("Invalid row entry in segment", code="INVALID_SEGMENT")
                parsed_rows.append(_sync_row_from_dict(tbl_name, cast(Mapping[str, object], item)))
            if parsed_rows:
                tables_parsed[tbl_name] = tuple(parsed_rows)

        proofs: list[MobileTypeCreationProof] = []
        for item in cast(list[object], raw_proofs):
            if not isinstance(item, Mapping):
                raise S3TrustError("Invalid proof in segment", code="INVALID_SEGMENT")
            proofs.append(_proof_from_dict(cast(Mapping[str, object], item)))

        hints: list[RecordTypeDependencyHint] = []
        for item in cast(list[object], raw_hints):
            if not isinstance(item, Mapping):
                raise S3TrustError("Invalid hint in segment", code="INVALID_SEGMENT")
            hints.append(_hint_from_dict(cast(Mapping[str, object], item)))

        accepted: list[S3AcceptedCreationWire] = []
        for item in cast(list[object], raw_acc):
            if not isinstance(item, Mapping):
                raise S3TrustError("Invalid accepted creation in segment", code="INVALID_SEGMENT")
            accepted.append(S3AcceptedCreationWire.from_dict(cast(Mapping[str, object], item)))

        blobs: list[S3RequiredBlobDecl] = []
        for item in cast(list[object], raw_blobs):
            if not isinstance(item, Mapping):
                raise S3TrustError("Invalid required_blob in segment", code="INVALID_SEGMENT")
            blobs.append(S3RequiredBlobDecl.from_dict(cast(Mapping[str, object], item)))

        return cls(
            vault_id=vid,
            slot_id=sid,
            instance_id=InstanceId(iid),
            primary_term=pt,
            protocol_version=require_strict_int(data["protocol_version"], "protocol_version"),
            schema_version=require_strict_int(data["schema_version"], "schema_version"),
            registered_tables_hash=require_hex64(rth, "registered_tables_hash"),
            commit_id=cid,
            prev_commit_id=prev_id,
            prev_commit_digest=(
                require_hex64(prev_dig, "prev_commit_digest") if prev_dig is not None else None
            ),
            from_seq_exclusive=require_strict_int(data["from_seq_exclusive"], "from_seq_exclusive"),
            through_seq=require_strict_int(data["through_seq"], "through_seq"),
            tables=tables_parsed,
            creation_proofs=tuple(proofs),
            dependency_hints=tuple(hints),
            accepted_mobile_type_creations=tuple(accepted),
            required_blobs=tuple(blobs),
        )


@dataclass(frozen=True, slots=True)
class DeviceManifestPayload:
    """Canonical plaintext payload inside `devices/<slot_id>/manifest.lpe`."""

    vault_id: str
    slot_id: str
    instance_id: InstanceId
    primary_term: int | None
    protocol_version: int
    schema_version: int
    registered_tables_hash: Sha256Hex
    manifest_generation: int
    device_name: str
    through_seq: int
    last_commit_id: str | None
    last_commit_digest: Sha256Hex | None
    recent_commits: tuple[SegmentSummaryRef, ...] = ()

    def __post_init__(self) -> None:
        require_hex32(self.vault_id, "manifest.vault_id")
        require_hex32(self.slot_id, "manifest.slot_id")
        require_identifier(str(self.instance_id), "manifest.instance_id")
        if (
            self.primary_term is not None
            and require_strict_int(self.primary_term, "manifest.primary_term") < 1
        ):
            raise S3TrustError("manifest.primary_term must be >= 1", code="INVALID_MANIFEST")
        pv = require_strict_int(self.protocol_version, "manifest.protocol_version")
        sv = require_strict_int(self.schema_version, "manifest.schema_version")
        if pv < 1 or sv < 1:
            raise S3TrustError("manifest versions must be >= 1", code="INVALID_MANIFEST")
        require_hex64(str(self.registered_tables_hash), "manifest.registered_tables_hash")
        mg = require_strict_int(self.manifest_generation, "manifest.manifest_generation")
        if mg < 1:
            raise S3TrustError("manifest_generation must be >= 1", code="INVALID_MANIFEST")
        if not self.device_name.strip():
            raise S3TrustError("manifest.device_name must be non-empty", code="INVALID_MANIFEST")
        ts = require_strict_int(self.through_seq, "manifest.through_seq")
        if ts < 0:
            raise S3TrustError("manifest.through_seq must be >= 0", code="INVALID_MANIFEST")
        if ts == 0:
            if (
                self.last_commit_id is not None
                or self.last_commit_digest is not None
                or len(self.recent_commits) > 0
            ):
                raise S3TrustError(
                    "Empty-head manifest (through_seq=0) must have null commit head and empty recent_commits",
                    code="INVALID_MANIFEST",
                )
        else:
            if self.last_commit_id is None or self.last_commit_digest is None:
                raise S3TrustError(
                    "Non-empty manifest (through_seq>=1) requires last_commit_id and last_commit_digest",
                    code="INVALID_MANIFEST",
                )
            require_identifier(self.last_commit_id, "manifest.last_commit_id")
            require_hex64(str(self.last_commit_digest), "manifest.last_commit_digest")
            if len(self.recent_commits) > S3_MANIFEST_RECENT_COMMITS_WINDOW:
                raise S3TrustError(
                    f"recent_commits exceeds window of {S3_MANIFEST_RECENT_COMMITS_WINDOW}",
                    code="INVALID_MANIFEST",
                )
            if self.recent_commits:
                for idx in range(1, len(self.recent_commits)):
                    prev_ref = self.recent_commits[idx - 1]
                    cur_ref = self.recent_commits[idx]
                    if (
                        cur_ref.prev_commit_id != prev_ref.commit_id
                        or cur_ref.prev_commit_digest != prev_ref.commit_digest
                        or cur_ref.from_seq_exclusive != prev_ref.through_seq
                    ):
                        raise S3TrustError(
                            "Non-contiguous recent_commits chain in manifest",
                            code="INVALID_MANIFEST",
                        )
                tail = self.recent_commits[-1]
                if (
                    tail.commit_id != self.last_commit_id
                    or tail.commit_digest != self.last_commit_digest
                    or tail.through_seq != self.through_seq
                ):
                    raise S3TrustError(
                        "Manifest recent_commits tail mismatches manifest chain head",
                        code="INVALID_MANIFEST",
                    )

    def to_dict(self) -> dict[str, object]:
        return {
            "device_name": self.device_name,
            "instance_id": str(self.instance_id),
            "last_commit_digest": (
                str(self.last_commit_digest) if self.last_commit_digest is not None else None
            ),
            "last_commit_id": self.last_commit_id,
            "manifest_generation": self.manifest_generation,
            "primary_term": self.primary_term,
            "protocol_version": self.protocol_version,
            "recent_commits": [r.to_dict() for r in self.recent_commits],
            "registered_tables_hash": str(self.registered_tables_hash),
            "schema_version": self.schema_version,
            "slot_id": self.slot_id,
            "through_seq": self.through_seq,
            "vault_id": self.vault_id,
        }

    def to_canonical_bytes(self) -> bytes:
        return canonical_json_value(self.to_dict()).encode("utf-8")

    @classmethod
    def from_bytes(cls, raw: bytes) -> DeviceManifestPayload:
        return cls.from_dict(parse_strict_control_json(raw))

    @classmethod
    def from_dict(cls, data: Mapping[str, object]) -> DeviceManifestPayload:
        expected = {
            "vault_id",
            "slot_id",
            "instance_id",
            "primary_term",
            "protocol_version",
            "schema_version",
            "registered_tables_hash",
            "manifest_generation",
            "device_name",
            "through_seq",
            "last_commit_id",
            "last_commit_digest",
            "recent_commits",
        }
        if set(data.keys()) != expected:
            raise S3TrustError(
                "Unexpected fields in DeviceManifestPayload", code="INVALID_MANIFEST"
            )
        vid = data["vault_id"]
        sid = data["slot_id"]
        iid = data["instance_id"]
        rth = data["registered_tables_hash"]
        dname = data["device_name"]
        lcid = data["last_commit_id"]
        lcdig = data["last_commit_digest"]
        raw_rc = data["recent_commits"]
        if (
            not isinstance(vid, str)
            or not isinstance(sid, str)
            or not isinstance(iid, str)
            or not isinstance(rth, str)
            or not isinstance(dname, str)
            or (lcid is not None and not isinstance(lcid, str))
            or (lcdig is not None and not isinstance(lcdig, str))
            or not isinstance(raw_rc, list)
        ):
            raise S3TrustError(
                "Invalid field types in DeviceManifestPayload", code="INVALID_MANIFEST"
            )
        pt_raw = data["primary_term"]
        pt = require_strict_int(pt_raw, "primary_term") if pt_raw is not None else None
        recent: list[SegmentSummaryRef] = []
        for item in cast(list[object], raw_rc):
            if not isinstance(item, Mapping):
                raise S3TrustError("Invalid recent_commits entry", code="INVALID_MANIFEST")
            recent.append(SegmentSummaryRef.from_dict(cast(Mapping[str, object], item)))
        return cls(
            vault_id=vid,
            slot_id=sid,
            instance_id=InstanceId(iid),
            primary_term=pt,
            protocol_version=require_strict_int(data["protocol_version"], "protocol_version"),
            schema_version=require_strict_int(data["schema_version"], "schema_version"),
            registered_tables_hash=require_hex64(rth, "registered_tables_hash"),
            manifest_generation=require_strict_int(
                data["manifest_generation"], "manifest_generation"
            ),
            device_name=dname,
            through_seq=require_strict_int(data["through_seq"], "through_seq"),
            last_commit_id=lcid,
            last_commit_digest=(
                require_hex64(lcdig, "last_commit_digest") if lcdig is not None else None
            ),
            recent_commits=tuple(recent),
        )


@dataclass(frozen=True, slots=True)
class SnapshotPartPayload:
    """Canonical plaintext payload inside `snapshots/terms/<term>/<snapshot_id>/parts/<idx:06d>.lpe` (v2)."""

    vault_id: str
    primary_term: int
    snapshot_id: str
    part_index: int
    part_count: int
    tables: Mapping[str, tuple[SyncRow, ...]]
    accepted_mobile_type_creations: tuple[S3AcceptedCreationWire, ...] = ()
    required_blobs: tuple[SnapshotRequiredBlob, ...] = ()
    format: str = S3_SNAPSHOT_PART_FORMAT

    def __post_init__(self) -> None:
        if self.format != S3_SNAPSHOT_PART_FORMAT:
            raise S3TrustError(
                f"Unsupported SnapshotPartPayload format: {self.format!r}",
                code="INVALID_SNAPSHOT_PART",
            )
        require_hex32(self.vault_id, "snapshot_part.vault_id")
        pt = require_strict_int(self.primary_term, "snapshot_part.primary_term")
        if pt < 1:
            raise S3TrustError(
                "snapshot_part.primary_term must be >= 1", code="INVALID_SNAPSHOT_PART"
            )
        require_identifier(self.snapshot_id, "snapshot_part.snapshot_id")
        idx = require_strict_int(self.part_index, "snapshot_part.part_index")
        cnt = require_strict_int(self.part_count, "snapshot_part.part_count")
        if cnt < 1 or cnt > S3_SNAPSHOT_MAX_PARTS or not (0 <= idx < cnt):
            raise S3TrustError(
                f"snapshot_part index/count ({idx}/{cnt}) out of bounds",
                code="INVALID_SNAPSHOT_PART",
            )
        for tbl_name, rows in self.tables.items():
            require_identifier(tbl_name, "snapshot_part.table")
            for row in rows:
                if row.table != tbl_name:
                    raise S3TrustError(
                        f"Snapshot row table {row.table!r} mismatches key {tbl_name!r}",
                        code="INVALID_SNAPSHOT_PART",
                    )

    def to_dict(self) -> dict[str, object]:
        sorted_tables: dict[str, object] = {}
        for tbl in sorted(self.tables.keys()):
            rows = self.tables[tbl]
            if rows:
                sorted_tables[tbl] = [_sync_row_to_dict(r) for r in rows]
        return {
            "accepted_mobile_type_creations": [
                a.to_dict() for a in self.accepted_mobile_type_creations
            ],
            "format": self.format,
            "part_count": self.part_count,
            "part_index": self.part_index,
            "primary_term": self.primary_term,
            "required_blobs": [b.to_dict() for b in self.required_blobs],
            "snapshot_id": self.snapshot_id,
            "tables": sorted_tables,
            "vault_id": self.vault_id,
        }

    def to_canonical_bytes(self) -> bytes:
        raw = canonical_json_value(self.to_dict()).encode("utf-8")
        if len(raw) > S3_SNAPSHOT_PART_MAX_PLAIN_BYTES:
            raise S3TrustError(
                f"Snapshot part plaintext {len(raw)} exceeds hard ceiling",
                code="SNAPSHOT_TOO_LARGE",
            )
        return raw

    @classmethod
    def from_bytes(cls, raw: bytes) -> SnapshotPartPayload:
        if len(raw) > S3_SNAPSHOT_PART_MAX_PLAIN_BYTES:
            raise S3TrustError(
                "Snapshot part plaintext exceeds hard ceiling", code="SNAPSHOT_TOO_LARGE"
            )
        return cls.from_dict(parse_strict_control_json(raw))

    @classmethod
    def from_dict(cls, data: Mapping[str, object]) -> SnapshotPartPayload:
        expected = {
            "format",
            "vault_id",
            "primary_term",
            "snapshot_id",
            "part_index",
            "part_count",
            "tables",
            "accepted_mobile_type_creations",
            "required_blobs",
        }
        if set(data.keys()) != expected:
            raise S3TrustError(
                "Unexpected fields in SnapshotPartPayload", code="INVALID_SNAPSHOT_PART"
            )
        fmt = data["format"]
        vid = data["vault_id"]
        sid = data["snapshot_id"]
        raw_tables = data["tables"]
        raw_acc = data["accepted_mobile_type_creations"]
        raw_blobs = data["required_blobs"]
        if (
            not isinstance(fmt, str)
            or not isinstance(vid, str)
            or not isinstance(sid, str)
            or not isinstance(raw_tables, dict)
            or not isinstance(raw_acc, list)
            or not isinstance(raw_blobs, list)
        ):
            raise S3TrustError(
                "Invalid field types in SnapshotPartPayload", code="INVALID_SNAPSHOT_PART"
            )
        tables_parsed: dict[str, tuple[SyncRow, ...]] = {}
        for tbl_name, raw_rows in cast(dict[object, object], raw_tables).items():
            if not isinstance(tbl_name, str) or not isinstance(raw_rows, list):
                raise S3TrustError(
                    "Invalid tables map in snapshot part", code="INVALID_SNAPSHOT_PART"
                )
            parsed_rows: list[SyncRow] = []
            for item in cast(list[object], raw_rows):
                if not isinstance(item, Mapping):
                    raise S3TrustError(
                        "Invalid row entry in snapshot part", code="INVALID_SNAPSHOT_PART"
                    )
                parsed_rows.append(_sync_row_from_dict(tbl_name, cast(Mapping[str, object], item)))
            if parsed_rows:
                tables_parsed[tbl_name] = tuple(parsed_rows)
        accepted: list[S3AcceptedCreationWire] = []
        for item in cast(list[object], raw_acc):
            if not isinstance(item, Mapping):
                raise S3TrustError(
                    "Invalid accepted entry in snapshot part", code="INVALID_SNAPSHOT_PART"
                )
            accepted.append(S3AcceptedCreationWire.from_dict(cast(Mapping[str, object], item)))
        blobs: list[SnapshotRequiredBlob] = []
        for item in cast(list[object], raw_blobs):
            if not isinstance(item, Mapping):
                raise S3TrustError(
                    "Invalid required_blob in snapshot part", code="INVALID_SNAPSHOT_PART"
                )
            blobs.append(SnapshotRequiredBlob.from_dict(cast(Mapping[str, object], item)))
        return cls(
            format=fmt,
            vault_id=vid,
            primary_term=require_strict_int(data["primary_term"], "primary_term"),
            snapshot_id=sid,
            part_index=require_strict_int(data["part_index"], "part_index"),
            part_count=require_strict_int(data["part_count"], "part_count"),
            tables=tables_parsed,
            accepted_mobile_type_creations=tuple(accepted),
            required_blobs=tuple(blobs),
        )


# ---------------------------------------------------------------------------
# Local State Records, Key Material, Receipts & Reports
# ---------------------------------------------------------------------------


@dataclass(frozen=True, slots=True)
class S3KeyMaterial:
    """Operational secret key bundle stored exclusively in S3KeyStorePort (NEVER admin_seed_32b)."""

    vault_id: str
    rdk_32b: bytes
    admin_pubkey_32b: bytes
    local_slot_id: str | None = None
    device_seed_32b: bytes | None = None
    device_pubkey_32b: bytes | None = None

    def __post_init__(self) -> None:
        require_hex32(self.vault_id, "key_material.vault_id")
        if len(self.rdk_32b) != 32:
            raise S3TrustError("rdk_32b must be 32 bytes", code="INVALID_KEY_MATERIAL")
        if len(self.admin_pubkey_32b) != 32:
            raise S3TrustError("admin_pubkey_32b must be 32 bytes", code="INVALID_KEY_MATERIAL")
        if self.local_slot_id is not None:
            require_hex32(self.local_slot_id, "key_material.local_slot_id")
        if self.device_seed_32b is not None and len(self.device_seed_32b) != 32:
            raise S3TrustError("device_seed_32b must be 32 bytes", code="INVALID_KEY_MATERIAL")
        if self.device_pubkey_32b is not None and len(self.device_pubkey_32b) != 32:
            raise S3TrustError("device_pubkey_32b must be 32 bytes", code="INVALID_KEY_MATERIAL")


@dataclass(frozen=True, slots=True)
class S3SyncStateRecord:
    config_revision: int
    bucket_fingerprint: Sha256Hex | None
    vault_id: str | None
    local_slot_id: str | None
    local_role: SyncRole
    primary_term: int
    init_state: S3InitState
    key_ref: str | None
    local_last_pushed_seq: int
    local_manifest_generation: int
    local_manifest_etag: str | None
    local_manifest_bytes_sha256: Sha256Hex | None
    local_last_commit_id: str | None
    local_last_commit_digest: Sha256Hex | None
    local_device_name_synced: str | None
    windows_primary_first_published: bool
    frozen_init_vault_rel_path: str | None
    frozen_init_vault_sha256: Sha256Hex | None
    frozen_init_roster_rel_path: str | None
    frozen_init_roster_sha256: Sha256Hex | None
    frozen_init_roster_digest: Sha256Hex | None
    frozen_init_roster_etag: str | None
    read_only_restore_only: bool
    probe_config_revision: int | None
    probe_bucket_fingerprint: Sha256Hex | None
    last_capability_probe_at: UtcTimestamp | None
    capability_report_json: str | None
    remote_halt_reason: str | None
    backup_status: S3BackupStatus
    updated_at: UtcTimestamp
    handover_freeze_state: S3HandoverFreezeState = "none"
    handover_freeze_ticket_json: str | None = None


@dataclass(frozen=True, slots=True)
class S3DeviceCursorRecord:
    vault_id: str
    slot_id: str
    instance_id: InstanceId
    observed_head_kind: S3ObservedHeadKind
    observed_manifest_etag: str | None
    observed_manifest_generation: int
    observed_manifest_digest: Sha256Hex | None
    observed_through_seq: int
    observed_commit_id: str | None
    observed_commit_digest: Sha256Hex | None
    cached_manifest_json: str | None
    applied_through_seq: int
    applied_commit_id: str | None
    applied_commit_digest: Sha256Hex | None
    device_name_cached: str | None
    updated_at: UtcTimestamp
    frozen_manifest_generation: int | None = None
    frozen_manifest_digest: Sha256Hex | None = None


@dataclass(frozen=True, slots=True)
class S3WalSegmentEntry:
    commit_id: str
    rel_key: str
    frozen_seg_rel_path: str
    seg_bytes_sha256: Sha256Hex
    ciphertext_size: int
    plain_sha256: Sha256Hex
    plain_size: int
    commit_digest: Sha256Hex
    from_seq_exclusive: int
    through_seq: int
    prev_commit_id: str | None
    prev_commit_digest: Sha256Hex | None

    def to_dict(self) -> dict[str, object]:
        return {
            "ciphertext_size": self.ciphertext_size,
            "commit_digest": str(self.commit_digest),
            "commit_id": self.commit_id,
            "from_seq_exclusive": self.from_seq_exclusive,
            "frozen_seg_rel_path": self.frozen_seg_rel_path,
            "plain_sha256": str(self.plain_sha256),
            "plain_size": self.plain_size,
            "prev_commit_digest": (
                str(self.prev_commit_digest) if self.prev_commit_digest is not None else None
            ),
            "prev_commit_id": self.prev_commit_id,
            "rel_key": self.rel_key,
            "seg_bytes_sha256": str(self.seg_bytes_sha256),
            "through_seq": self.through_seq,
        }

    @classmethod
    def from_dict(cls, data: Mapping[str, object]) -> S3WalSegmentEntry:
        prev_id = data["prev_commit_id"]
        prev_dig = data["prev_commit_digest"]
        return cls(
            commit_id=str(data["commit_id"]),
            rel_key=str(data["rel_key"]),
            frozen_seg_rel_path=str(data["frozen_seg_rel_path"]),
            seg_bytes_sha256=require_hex64(str(data["seg_bytes_sha256"]), "seg_bytes_sha256"),
            ciphertext_size=require_strict_int(data["ciphertext_size"], "ciphertext_size"),
            plain_sha256=require_hex64(str(data["plain_sha256"]), "plain_sha256"),
            plain_size=require_strict_int(data["plain_size"], "plain_size"),
            commit_digest=require_hex64(str(data["commit_digest"]), "commit_digest"),
            from_seq_exclusive=require_strict_int(data["from_seq_exclusive"], "from_seq_exclusive"),
            through_seq=require_strict_int(data["through_seq"], "through_seq"),
            prev_commit_id=str(prev_id) if prev_id is not None else None,
            prev_commit_digest=(
                require_hex64(str(prev_dig), "prev_commit_digest") if prev_dig is not None else None
            ),
        )


@dataclass(frozen=True, slots=True)
class S3OutboxWalRecord:
    wal_id: str
    vault_id: str
    bucket_fingerprint: Sha256Hex
    slot_id: str
    primary_term: int
    wal_kind: S3WalKind
    is_initial_manifest: bool
    expected_manifest_etag: str | None
    expected_manifest_bytes_sha256: Sha256Hex | None
    expected_manifest_generation: int
    target_manifest_generation: int
    prev_commit_id: str | None
    prev_commit_digest: Sha256Hex | None
    target_commit_id: str | None
    target_commit_digest: Sha256Hex | None
    from_seq_exclusive: int
    through_seq_inclusive: int
    frozen_device_name: str
    frozen_manifest_rel_path: str
    frozen_manifest_bytes_sha256: Sha256Hex
    segments: tuple[S3WalSegmentEntry, ...]
    required_blobs: tuple[S3RequiredBlobDecl, ...]
    state: S3WalState
    created_at: UtcTimestamp
    updated_at: UtcTimestamp


@dataclass(frozen=True, slots=True)
class S3BlobTaskRecord:
    task_id: str
    vault_id: str
    bucket_fingerprint: Sha256Hex
    direction: S3BlobDirection
    partition: S3BlobPartition
    plain_sha256: Sha256Hex
    expected_size: int
    blinded_rel_key: str
    source_verified_sha256: Sha256Hex | None
    upload_id: str | None
    lpb2_header_b64: str | None
    part_layout_json: str | None
    uploaded_parts_json: str
    remote_etag: str | None
    staged_rel_path: str | None
    bytes_transferred: int
    state: S3BlobTaskState
    last_error: str | None
    created_at: UtcTimestamp
    updated_at: UtcTimestamp


@dataclass(frozen=True, slots=True)
class S3UploadedBlobRecord:
    vault_id: str
    bucket_fingerprint: Sha256Hex
    partition: S3BlobPartition
    plain_sha256: Sha256Hex
    blinded_rel_key: str
    plain_size: int
    ciphertext_size: int
    remote_etag: str
    full_verified: bool
    full_verified_at: UtcTimestamp | None
    last_verified_at: UtcTimestamp


@dataclass(frozen=True, slots=True)
class S3BackupVerificationRecord:
    verification_id: str
    vault_id: str
    bucket_fingerprint: Sha256Hex
    roster_generation: int
    roster_digest: Sha256Hex
    checkpoint_kind: Literal["commit", "snapshot"]
    checkpoint_id: str
    commit_digest: Sha256Hex
    slot_checkpoints_json: str
    history_segments_verified: int
    history_chain_complete: bool
    required_blobs_digest: Sha256Hex
    required_blob_count: int
    verified_blob_count: int
    missing_blob_count: int
    corrupt_blob_count: int
    missing_blobs_json: str
    is_complete: bool
    invalidation_reason: str | None
    verified_at: UtcTimestamp
    recovery_proof_kind: S3RecoveryProofKind = "genesis_chain"
    snapshot_baseline_ref_json: str | None = None


@dataclass(frozen=True, slots=True)
class S3RestoreStateRecord:
    phase: S3RestorePhase
    vault_id: str | None
    bucket_fingerprint: Sha256Hex | None
    snapshot_term: int | None
    snapshot_id: str | None
    snapshot_meta_digest: Sha256Hex | None
    started_at: UtcTimestamp | None
    updated_at: UtcTimestamp


@dataclass(frozen=True, slots=True)
class S3SnapshotStateRecord:
    vault_id: str
    bucket_fingerprint: Sha256Hex
    last_published_term: int | None
    last_published_snapshot_id: str | None
    last_published_meta_digest: Sha256Hex | None
    last_published_latest_etag: str | None
    last_published_local_seq: int | None
    last_published_at: UtcTimestamp | None
    last_restored_term: int | None
    last_restored_snapshot_id: str | None
    last_restored_meta_digest: Sha256Hex | None
    last_restored_at: UtcTimestamp | None
    updated_at: UtcTimestamp


@dataclass(frozen=True, slots=True)
class S3FrozenSnapshotPartEntry:
    index: int
    rel_key: str
    frozen_rel_path: str
    plain_size: int
    plain_sha256: Sha256Hex
    ciphertext_size: int
    ciphertext_sha256: Sha256Hex

    def to_dict(self) -> dict[str, object]:
        return {
            "ciphertext_sha256": str(self.ciphertext_sha256),
            "ciphertext_size": self.ciphertext_size,
            "frozen_rel_path": self.frozen_rel_path,
            "index": self.index,
            "plain_sha256": str(self.plain_sha256),
            "plain_size": self.plain_size,
            "rel_key": self.rel_key,
        }

    @classmethod
    def from_dict(cls, data: Mapping[str, object]) -> S3FrozenSnapshotPartEntry:
        return cls(
            index=require_strict_int(data["index"], "index"),
            rel_key=str(data["rel_key"]),
            frozen_rel_path=str(data["frozen_rel_path"]),
            plain_size=require_strict_int(data["plain_size"], "plain_size"),
            plain_sha256=require_hex64(str(data["plain_sha256"]), "plain_sha256"),
            ciphertext_size=require_strict_int(data["ciphertext_size"], "ciphertext_size"),
            ciphertext_sha256=require_hex64(str(data["ciphertext_sha256"]), "ciphertext_sha256"),
        )


@dataclass(frozen=True, slots=True)
class S3SnapshotPublishIntentRecord:
    intent_id: str
    vault_id: str
    bucket_fingerprint: Sha256Hex
    primary_term: int
    snapshot_id: str
    roster_generation: int
    roster_digest: Sha256Hex
    expected_current_term_latest_etag: str | None
    prev_snapshot_ref: SnapshotAuthorizedRef | None
    target_meta_digest: Sha256Hex
    target_local_seq: int
    frozen_dir_rel_path: str
    frozen_parts: tuple[S3FrozenSnapshotPartEntry, ...]
    frozen_meta_sha256: Sha256Hex
    frozen_latest_sha256: Sha256Hex
    state: S3SnapshotPublishIntentState
    created_at: UtcTimestamp
    updated_at: UtcTimestamp


@dataclass(frozen=True, slots=True)
class S3HandoverIntentRecord:
    intent_id: str
    vault_id: str
    bucket_fingerprint: Sha256Hex
    config_revision: int
    initiator_instance_id: InstanceId
    mode: S3HandoverMode
    restore_mode: S3HandoverRestoreMode
    pre_merge_backup_id: str | None
    from_slot_id: str
    to_slot_id: str
    from_term: int
    to_term: int
    expected_prev_roster_generation: int
    expected_prev_roster_digest: Sha256Hex
    expected_prev_roster_etag: str
    target_roster_generation: int
    target_roster_digest: Sha256Hex
    frozen_next_roster_rel_path: str
    frozen_next_roster_sha256: Sha256Hex
    key_ref: str
    state: S3HandoverIntentState
    created_at: UtcTimestamp
    updated_at: UtcTimestamp


@dataclass(frozen=True, slots=True)
class PreMergeSafetyBackupReceipt:
    """Structured verifiable receipt proving a pre-merge safety backup matches the current DB."""

    backup_id: str
    backup_dir_rel_path: str
    source_instance_id: InstanceId
    frozen_sync_seq: int
    db_sha256: Sha256Hex
    manifest_sha256: Sha256Hex
    created_at: UtcTimestamp
    blob_files_digest: Sha256Hex | None = None
    blob_count: int | None = None

    def __post_init__(self) -> None:
        require_identifier(self.backup_id, "backup_id")
        if not self.backup_dir_rel_path.strip():
            raise ValidationError("backup_dir_rel_path must be non-empty", code="INVALID_RECEIPT")
        require_identifier(str(self.source_instance_id), "source_instance_id")
        require_sqlite_non_neg_int(self.frozen_sync_seq, "frozen_sync_seq")
        validate_sha256(str(self.db_sha256))
        validate_sha256(str(self.manifest_sha256))
        parse_utc_us(self.created_at)
        if self.blob_files_digest is not None:
            validate_sha256(str(self.blob_files_digest))
        if self.blob_count is not None:
            require_sqlite_non_neg_int(self.blob_count, "blob_count")


@dataclass(frozen=True, slots=True)
class S3SnapshotPublishReport:
    snapshot_ref: SnapshotAuthorizedRef
    part_count: int
    total_rows: int
    required_blob_count: int
    latest_etag: str
    reconciled_existing_intent: bool = False


@dataclass(frozen=True, slots=True)
class S3SnapshotRestoreReport:
    snapshot_ref: SnapshotAuthorizedRef | None
    rows_applied: int
    delta_segments_applied: int
    blobs_downloaded: int
    blobs_installed: int
    blobs_deferred: int
    restore_completed: bool
    incomplete_reason: str | None = None


@dataclass(frozen=True, slots=True)
class S3HandoverReport:
    mode: S3HandoverMode
    from_slot_id: str
    to_slot_id: str
    from_term: int
    to_term: int
    roster_generation: int
    roster_digest: Sha256Hex
    old_primary_final_head: FrozenSlotHead | None
    old_primary_final_snapshot_ref: SnapshotAuthorizedRef | None
    restore_report: S3SnapshotRestoreReport | None
    status: Literal["completed", "superseded", "restoring_pending"]
    security_advisories: tuple[str, ...] = ()


@dataclass(frozen=True, slots=True)
class S3DivergenceRejoinReport:
    rebuild_id: str
    quarantine_archive_rel_path: str
    quarantined_row_count: int
    restored_own_slot: bool
    local_slot_id: str | None
    restored_manifest_generation: int
    current_sync_seq: int
    restore_report: S3SnapshotRestoreReport


@dataclass(frozen=True, slots=True)
class SnapshotCopyCaptureResult:
    """Consistent lock-free backup snapshot capture plus all 7 in-copy safety checks."""

    vault_id: str
    bucket_fingerprint: Sha256Hex
    local_slot_id: str
    primary_term: int
    roster_generation: int
    roster_digest: Sha256Hex
    local_sync_seq: int
    local_device_name: str
    local_manifest_generation: int
    local_manifest_etag: str | None
    local_last_commit_id: str | None
    local_last_commit_digest: Sha256Hex | None
    tables: Mapping[str, tuple[SyncRow, ...]]
    accepted_creations: tuple[S3AcceptedCreationWire, ...]
    required_blobs: tuple[SnapshotRequiredBlob, ...]
    covered_checkpoints: tuple[SnapshotCoveredCheckpoint, ...]
    total_row_count: int
    snapshot_copy_rel_path: str


@dataclass(frozen=True, slots=True)
class SnapshotRestoreVerificationSummary:
    total_rows: int
    accepted_creations_count: int
    required_blob_count: int
    required_blobs_digest: Sha256Hex
    part_count: int


@runtime_checkable
class S3SnapshotRestoreVerifierSession(Protocol):
    """Isolated Pass-1 ciphertext-staged snapshot verifier backed by temp `verify_index.db`."""

    @property
    def staging_rel_dir(self) -> str: ...

    def stage_part_ciphertext(self, part_index: int, envelope_bytes: bytes) -> str: ...

    def read_staged_part_ciphertext(self, part_index: int) -> bytes: ...

    def record_verified_part(self, part_index: int, payload: SnapshotPartPayload) -> None: ...

    def finalize_and_verify_meta(
        self,
        *,
        meta: SnapshotMeta,
        registered_tables: frozenset[str],
    ) -> SnapshotRestoreVerificationSummary: ...

    def close_and_cleanup(self) -> None: ...


@dataclass(frozen=True, slots=True)
class SideEffectReconcileReport:
    status: SideEffectReconcileStatus
    remaining_count: int
    deferred_count: int = 0
    failed_count: int = 0
    running_sessions_count: int = 0
    detail: str = ""


@dataclass(frozen=True, slots=True)
class S3PublishReport:
    published: bool
    wal_id: str | None = None
    wal_kind: S3WalKind | None = None
    segments_uploaded: int = 0
    blobs_uploaded: int = 0
    manifest_generation: int = 0
    through_seq: int = 0
    reconciled_existing_wal: bool = False


@dataclass(frozen=True, slots=True)
class S3PullReport:
    roster_generation: int
    segments_applied: int = 0
    rows_mutated: int = 0
    blobs_downloaded: int = 0
    blobs_installed: int = 0
    blobs_deferred: int = 0
    pure_renames_observed: int = 0


@dataclass(frozen=True, slots=True)
class S3SyncReport:
    pull: S3PullReport
    publish: S3PublishReport | None
    backup_status: S3BackupStatus


@dataclass(frozen=True, slots=True)
class S3BackupVerificationReport:
    verification: S3BackupVerificationRecord
    backup_status: S3BackupStatus
    side_effects: SideEffectReconcileReport = field(
        default_factory=lambda: SideEffectReconcileReport(status="completed", remaining_count=0)
    )


# ---------------------------------------------------------------------------
# Pure Domain Ports (zero pathlib/os/sqlite3/network imports)
# ---------------------------------------------------------------------------


@runtime_checkable
class S3KeyStorePort(Protocol):
    """Durable secret key storage port (OS Keyring/Keychain or encrypted local file)."""

    def save(self, key_ref: str, material: S3KeyMaterial) -> None: ...

    def load(self, key_ref: str) -> S3KeyMaterial | None: ...

    def delete(self, key_ref: str) -> None: ...


@runtime_checkable
class PreMergeBackupVerifierPort(Protocol):
    """Verifies on-disk pre-merge safety backup bundles before non-empty vault joins."""

    def verify_receipt(
        self,
        receipt: PreMergeSafetyBackupReceipt,
        *,
        expected_instance_id: InstanceId,
        expected_sync_seq: int,
    ) -> None: ...


@runtime_checkable
class S3WalFileStagingPort(Protocol):
    """Isolated `.s3-wal/` and `.s3-partial/` file operations accessed via relative paths."""

    def write_frozen_file(self, rel_path: str, data: bytes) -> Sha256Hex: ...

    def read_frozen_file(self, rel_path: str) -> bytes | None: ...

    def verify_frozen_file(self, rel_path: str, expected_sha256: Sha256Hex) -> bool: ...

    def remove_wal_dir(self, rel_dir: str) -> None: ...

    def stat_partial_file(self, rel_path: str) -> int: ...

    def append_partial_bytes(self, rel_path: str, data: bytes) -> int: ...

    def truncate_partial_file(self, rel_path: str, size: int) -> None: ...

    def delete_partial_file(self, rel_path: str) -> None: ...

    def open_partial_reader(self, rel_path: str) -> Any: ...

    def open_partial_writer(self, rel_path: str) -> Any: ...


@runtime_checkable
class S3PartitionBlobStorePort(Protocol):
    """Explicit-partition blob access for S3 upload reading, verification, and download install."""

    def has_verified_in_partition(
        self,
        partition: S3BlobPartition,
        sha256: Sha256Hex,
        *,
        expected_size: int | None = None,
    ) -> bool: ...

    def open_verified_source_reader(
        self,
        partition: S3BlobPartition,
        sha256: Sha256Hex,
        *,
        expected_size: int,
    ) -> Any | None: ...

    def read_verified_source_slice(
        self,
        partition: S3BlobPartition,
        sha256: Sha256Hex,
        *,
        expected_size: int,
        offset: int,
        length: int,
    ) -> bytes | None: ...

    def install_staged_partial(
        self,
        *,
        partition: S3BlobPartition,
        staged_rel_path: str,
        expected_sha256: Sha256Hex,
        expected_size: int,
        ref_version: str | None = None,
    ) -> BlobInstallOutcome: ...

    def validate_session_snapshot_partial(self, staged_rel_path: str) -> None: ...


@runtime_checkable
class RuntimeSideEffectReconcilerPort(Protocol):
    """Runtime-safe online side-effect reconciler (NEVER invokes offline startup recover())."""

    def count_running_sessions(self) -> int: ...

    def reconcile_online(self) -> SideEffectReconcileReport: ...

    def run_post_sync_hooks(self, changed_keys_by_table: Mapping[str, frozenset[str]]) -> bool: ...


@runtime_checkable
class S3DeviceProfilePort(Protocol):
    """Narrow local/known device name port consumed by ObjectSyncEngine."""

    def get_local_device_name(self) -> str: ...

    def record_s3_device_name(
        self,
        *,
        vault_id: str,
        instance_id: InstanceId,
        device_name: str,
        role: SyncRole,
    ) -> None: ...


@dataclass(frozen=True, slots=True)
class PublishSegmentSlice:
    """One bounded publish page extracted from a dedicated read-only MVCC snapshot."""

    from_seq_exclusive: int
    through_seq: int
    page: SyncChangesPage
    accepted_creations: tuple[S3AcceptedCreationWire, ...]
    required_blobs: tuple[S3RequiredBlobDecl, ...]


@dataclass(frozen=True, slots=True)
class PublishSnapshotBundle:
    """Consistent read-only snapshot capture for zero-write-lock WAL freezing."""

    upper_seq: int
    slices: tuple[PublishSegmentSlice, ...]
    all_required_blobs: tuple[S3RequiredBlobDecl, ...]


@runtime_checkable
class S3EngineBackendPort(Protocol):
    """Pure persistence/transaction port bridging ObjectSyncEngine to SQLite without sqlite3 imports."""

    @property
    def instance_id(self) -> InstanceId: ...

    @property
    def registered_tables(self) -> frozenset[str]: ...

    def current_sync_seq(self) -> int: ...

    def get_state(self) -> S3SyncStateRecord | None: ...

    def configure_bucket(self, config: S3Config, *, local_role: SyncRole) -> S3SyncStateRecord: ...

    def record_capability_probe(
        self,
        *,
        config_revision: int,
        bucket_fingerprint: Sha256Hex,
        report: S3CapabilityReport,
    ) -> S3SyncStateRecord: ...

    def save_vault_prepared(
        self,
        *,
        vault_id: str,
        local_slot_id: str,
        local_role: SyncRole,
        key_ref: str,
        frozen_init_vault_rel_path: str,
        frozen_init_vault_sha256: Sha256Hex,
    ) -> S3SyncStateRecord: ...

    def mark_vault_created(self, *, vault_id: str) -> S3SyncStateRecord: ...

    def save_roster_prepared(
        self,
        *,
        vault_id: str,
        frozen_init_roster_rel_path: str,
        frozen_init_roster_sha256: Sha256Hex,
        frozen_init_roster_digest: Sha256Hex,
    ) -> S3SyncStateRecord: ...

    def mark_roster_created(self, *, vault_id: str, roster_etag: str) -> S3SyncStateRecord: ...

    def complete_init_ready_atomic(
        self,
        *,
        vault_id: str,
        checkpoint: RosterCheckpoint,
        roster_etag: str | None,
        local_role: SyncRole,
    ) -> S3SyncStateRecord: ...

    def complete_join_ready_atomic(
        self,
        *,
        vault_id: str,
        local_slot_id: str | None,
        local_role: SyncRole,
        primary_term: int,
        key_ref: str,
        read_only_restore_only: bool,
        checkpoint: RosterCheckpoint,
        roster_etag: str | None,
        restore_mode: bool,
    ) -> S3SyncStateRecord: ...

    def clear_restoring_bootstrap_state(self) -> None: ...

    def get_bootstrap_state(self) -> str | None: ...

    def get_restore_state(self) -> S3RestoreStateRecord | None: ...

    def set_restore_state_atomic(
        self,
        *,
        phase: S3RestorePhase,
        vault_id: str | None = None,
        bucket_fingerprint: Sha256Hex | None = None,
        snapshot_ref: SnapshotAuthorizedRef | None = None,
    ) -> S3RestoreStateRecord: ...

    def set_handover_freeze_state(
        self,
        freeze_state: S3HandoverFreezeState,
        *,
        ticket_json: str | None = None,
    ) -> S3SyncStateRecord: ...

    def get_snapshot_state(self, vault_id: str) -> S3SnapshotStateRecord | None: ...

    def get_active_snapshot_publish_intent(
        self, vault_id: str
    ) -> S3SnapshotPublishIntentRecord | None: ...

    def register_snapshot_publish_intent_atomic(
        self,
        intent: S3SnapshotPublishIntentRecord,
    ) -> S3SnapshotPublishIntentRecord: ...

    def update_snapshot_publish_intent_state(
        self,
        intent_id: str,
        state: S3SnapshotPublishIntentState,
    ) -> None: ...

    def confirm_snapshot_publish_intent_atomic(
        self,
        *,
        intent: S3SnapshotPublishIntentRecord,
        latest_etag: str,
    ) -> S3SnapshotStateRecord: ...

    def capture_lock_free_snapshot_copy(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        expected_roster_generation: int,
        expected_roster_digest: Sha256Hex,
        expected_primary_term: int,
        expected_local_slot_id: str,
        expected_local_device_name: str,
        expected_local_manifest_digest: Sha256Hex | None,
        roster_entries_by_slot: Mapping[str, Any],
        timeout_seconds: float = 30.0,
        max_restarts: int = 10,
    ) -> SnapshotCopyCaptureResult: ...

    def cleanup_snapshot_copy_file(self, rel_path: str) -> None: ...

    def begin_snapshot_restore_verification(
        self,
        *,
        vault_id: str,
        snapshot_id: str,
    ) -> S3SnapshotRestoreVerifierSession: ...

    def apply_staged_snapshot_atomic(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        signer_slot_id: str,
        signer_instance_id: InstanceId,
        meta: SnapshotMeta,
        meta_digest: Sha256Hex,
        local_slot_id: str | None,
        decrypt_part_fn: Callable[[int], SnapshotPartPayload],
        blinded_key_fn: Callable[[Sha256Hex], str],
        restore_mode: bool,
        advance_restore_state: bool = True,
    ) -> BatchApplyResult: ...

    def count_unresolved_deferred(self) -> int: ...

    def reconcile_download_tasks_with_active_refs(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        blinded_key_fn: Callable[[Sha256Hex], str],
    ) -> int: ...

    def evaluate_restore_completion_atomic(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        all_slots_caught_up: bool,
        side_effects_completed: bool,
        running_sessions_count: int,
        download_blobs_enabled: bool,
    ) -> tuple[bool, str | None]: ...

    def get_active_handover_intent(self, vault_id: str) -> S3HandoverIntentRecord | None: ...

    def register_handover_intent_atomic(
        self,
        intent: S3HandoverIntentRecord,
    ) -> S3HandoverIntentRecord: ...

    def update_handover_intent_state(
        self,
        intent_id: str,
        state: S3HandoverIntentState,
    ) -> None: ...

    def bind_new_primary_after_handover_roster_atomic(
        self,
        *,
        intent: S3HandoverIntentRecord,
        checkpoint: RosterCheckpoint,
        roster_etag: str | None,
        restore_mode: bool,
    ) -> S3SyncStateRecord: ...

    def complete_handover_intent_atomic(
        self,
        *,
        intent_id: str,
        vault_id: str,
        local_role: SyncRole,
    ) -> S3SyncStateRecord: ...

    def recover_incomplete_freeze_on_startup(self) -> tuple[bool, list[str]]: ...

    def run_isolated_divergence_rebuild(
        self,
        *,
        pre_merge_receipt: PreMergeSafetyBackupReceipt,
        rebuild_executor: Callable[
            ..., tuple[S3SnapshotRestoreReport, RosterCheckpoint, str | None]
        ],
        replacement_slot_id: str | None = None,
        replacement_device_seed_32b: bytes | None = None,
        replacement_device_pubkey_32b: bytes | None = None,
        verify_own_slot_remote_fn: Callable[
            [RosterCheckpoint, str, InstanceId],
            tuple[
                bool,
                int,
                str | None,
                Sha256Hex | None,
                int,
                str | None,
                Sha256Hex | None,
                str | None,
            ],
        ],
    ) -> S3DivergenceRejoinReport: ...

    def set_remote_halt(self, reason: str, *, halt_wal_id: str | None = None) -> None: ...

    def reset_halted_state_for_rejoin(self) -> list[str]: ...

    def get_roster_checkpoint(
        self, vault_id: str
    ) -> tuple[RosterCheckpoint, str | None] | None: ...

    def save_roster_checkpoint(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        checkpoint: RosterCheckpoint,
        roster_etag: str | None,
    ) -> None: ...

    def get_device_cursor(self, vault_id: str, slot_id: str) -> S3DeviceCursorRecord | None: ...

    def list_device_cursors(self, vault_id: str) -> list[S3DeviceCursorRecord]: ...

    def save_observed_manifest(
        self,
        *,
        vault_id: str,
        slot_id: str,
        instance_id: InstanceId,
        manifest_etag: str,
        manifest_generation: int,
        manifest_digest: Sha256Hex,
        through_seq: int,
        last_commit_id: str | None,
        last_commit_digest: Sha256Hex | None,
        cached_manifest_json: str,
        device_name: str,
    ) -> S3DeviceCursorRecord: ...

    def save_observed_final_checkpoint(
        self,
        *,
        vault_id: str,
        slot_id: str,
        instance_id: InstanceId,
        through_seq: int,
        last_commit_id: str | None,
        last_commit_digest: Sha256Hex | None,
        frozen_manifest_generation: int | None = None,
        frozen_manifest_digest: Sha256Hex | None = None,
        device_name: str | None = None,
    ) -> S3DeviceCursorRecord: ...

    def get_active_wal(self, vault_id: str, slot_id: str) -> S3OutboxWalRecord | None: ...

    def capture_publish_snapshot(
        self,
        *,
        vault_id: str,
        since_seq: int,
        publish_role: SyncRole,
        segment_soft_budget_bytes: int,
    ) -> PublishSnapshotBundle: ...

    def acquire_wal_staging_pins(
        self,
        *,
        vault_id: str,
        wal_id: str,
        blobs: Sequence[S3RequiredBlobDecl],
    ) -> None: ...

    def release_wal_staging_pins(self, *, vault_id: str, wal_id: str) -> None: ...

    def cleanup_orphan_wal_staging_pins(self, vault_id: str) -> int: ...

    def register_prepared_wal_atomic(
        self,
        *,
        wal: S3OutboxWalRecord,
        blinded_keys_by_sha: Mapping[Sha256Hex, str],
        expected_pushed_seq: int,
        expected_manifest_generation: int,
        expected_manifest_etag: str | None,
    ) -> S3OutboxWalRecord: ...

    def update_wal_state(self, wal_id: str, state: S3WalState) -> None: ...

    def confirm_wal_atomic(
        self,
        *,
        wal: S3OutboxWalRecord,
        remote_etag: str,
        halt_reason_after: str | None = None,
    ) -> S3SyncStateRecord: ...

    def extract_blob_refs_from_row(self, row: SyncRow) -> tuple[S3RequiredBlobDecl, ...]: ...

    def active_blob_refs(self) -> tuple[S3RequiredBlobDecl, ...]: ...

    def apply_remote_segment_atomic(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        slot_id: str,
        signer_instance_id: InstanceId,
        trusted_role: SyncRole,
        segment: DeviceSegmentPayload,
        commit_digest: Sha256Hex,
        blinded_key_fn: Callable[[Sha256Hex], str],
        restore_mode: bool = False,
    ) -> BatchApplyResult: ...

    def drain_deferred_rows(
        self,
        *,
        depends_on_filter: Mapping[str, frozenset[str]] | None = None,
    ) -> BatchApplyResult: ...

    def get_blob_task(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        direction: S3BlobDirection,
        partition: S3BlobPartition,
        plain_sha256: Sha256Hex,
    ) -> S3BlobTaskRecord | None: ...

    def list_blob_tasks(
        self,
        vault_id: str,
        *,
        direction: S3BlobDirection | None = None,
        states: Sequence[S3BlobTaskState] | None = None,
    ) -> list[S3BlobTaskRecord]: ...

    def update_blob_task(
        self,
        task_id: str,
        *,
        state: S3BlobTaskState | None = None,
        source_verified_sha256: Sha256Hex | object | None = ...,
        upload_id: str | object | None = ...,
        lpb2_header_b64: str | object | None = ...,
        part_layout_json: str | object | None = ...,
        uploaded_parts_json: str | None = None,
        remote_etag: str | object | None = ...,
        staged_rel_path: str | object | None = ...,
        bytes_transferred: int | None = None,
        last_error: str | object | None = ...,
    ) -> None: ...

    def release_download_pins_for_blob(
        self,
        *,
        vault_id: str,
        partition: S3BlobPartition,
        plain_sha256: Sha256Hex,
    ) -> None: ...

    def upsert_uploaded_blob(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        partition: S3BlobPartition,
        plain_sha256: Sha256Hex,
        blinded_rel_key: str,
        plain_size: int,
        ciphertext_size: int,
        remote_etag: str,
        full_verified: bool,
    ) -> None: ...

    def get_uploaded_blob(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        partition: S3BlobPartition,
        plain_sha256: Sha256Hex,
    ) -> S3UploadedBlobRecord | None: ...

    def finalize_backup_verification_atomic(
        self,
        *,
        vault_id: str,
        bucket_fingerprint: Sha256Hex,
        mode: BackupVerifyMode,
        start_seq: int,
        roster_generation: int,
        roster_digest: Sha256Hex,
        active_primary_slot_id: str,
        checkpoint_kind: Literal["commit", "snapshot"],
        checkpoint_id: str,
        commit_digest: Sha256Hex,
        slot_checkpoints_json: str,
        recovery_proof_kind: S3RecoveryProofKind,
        snapshot_baseline_ref_json: str | None,
        history_segments_verified: int,
        history_chain_complete: bool,
        frozen_required_blobs_digest: Sha256Hex,
        required_blob_count: int,
        verified_blob_count: int,
        missing_blob_count: int,
        corrupt_blob_count: int,
        missing_blobs_json: str,
        unconsumed_remote_commits: bool,
        remote_drifted_during_verify: bool,
        side_effects_report: SideEffectReconcileReport,
        running_sessions_now: int,
        failure_reason: str | None,
    ) -> tuple[S3BackupVerificationRecord, S3BackupStatus]: ...

    def get_latest_backup_verification(
        self, vault_id: str
    ) -> S3BackupVerificationRecord | None: ...

    def update_backup_status(self, status: S3BackupStatus) -> None: ...


class S3BlobWriterSink(Protocol):
    def write(self, data: bytes, /) -> int: ...


def make_counting_null_writer() -> BinaryWriterPort:
    class _NullWriter:
        def write(self, data: bytes, /) -> int:
            return len(data)

    return _NullWriter()


def make_bytes_reader(data: bytes) -> BinaryReaderPort:
    class _BytesReader:
        def __init__(self, buf: bytes) -> None:
            self._buf = buf
            self._pos = 0

        def read(self, size: int = -1, /) -> bytes:
            if self._pos >= len(self._buf):
                return b""
            if size < 0:
                chunk = self._buf[self._pos :]
                self._pos = len(self._buf)
                return chunk
            end = min(len(self._buf), self._pos + size)
            chunk = self._buf[self._pos : end]
            self._pos = end
            return chunk

    return _BytesReader(data)


def make_callback_writer(fn: Callable[[bytes], None]) -> BinaryWriterPort:
    class _CallbackWriter:
        def write(self, data: bytes, /) -> int:
            fn(data)
            return len(data)

    return _CallbackWriter()
