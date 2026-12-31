import Foundation
import LifePrismInfra
import LifePrismShared

// MARK: - Phase 3 WAL Constants & Pure Helpers

public enum S3WalConstants {
    public static let vaultHeaderRelKey = "vault.json"
    public static let s3SchemaVersion: Int64 = 2
    public static let controlMaxGetBytes: Int64 = 4 * 1024 * 1024
    public static let segmentMaxGetBytes: Int64 = Int64(S3CryptoConstants.lpe2MaxEnvelopeLen)
    public static let segmentSoftBudgetBytes: Int = 4 * 1024 * 1024
    public static let singlePutBlobLimitBytes: Int64 = 8 * 1024 * 1024
    public static let multipartChunksPerPart: Int = 2
    public static let downloadRangeStepBytes: Int64 = 4 * 1024 * 1024
    public static let manifestRecentCommitsWindow: Int = 32
}

public enum S3InitState: String, Sendable, Codable, Equatable {
    case unconfigured = "UNCONFIGURED"
    case vaultPrepared = "VAULT_PREPARED"
    case vaultCreated = "VAULT_CREATED"
    case rosterPrepared = "ROSTER_PREPARED"
    case rosterCreated = "ROSTER_CREATED"
    case ready = "READY"
}

public enum S3BackupStatus: String, Sendable, Codable, Equatable {
    case unconfigured
    case metadataPublished = "metadata_published"
    case blobsPending = "blobs_pending"
    case blobsVerified = "blobs_verified"
    case backupComplete = "backup_complete"
    case halted
}

public enum S3WalKind: String, Sendable, Codable, Equatable {
    case data
    case metadataOnly = "metadata_only"
}

public enum S3WalState: String, Sendable, Codable, Equatable {
    case prepared = "PREPARED"
    case uploadingBlobs = "UPLOADING_BLOBS"
    case uploadingSegments = "UPLOADING_SEGMENTS"
    case committingManifest = "COMMITTING_MANIFEST"
    case confirmed = "CONFIRMED"
    case halted = "HALTED"
    case abandoned = "ABANDONED"
}

public enum S3ObservedHeadKind: String, Sendable, Codable, Equatable {
    case none
    case manifest
    case finalCheckpoint = "final_checkpoint"
    case snapshot
}

public enum S3BlobDirection: String, Sendable, Codable, Equatable {
    case upload
    case download
}

public enum S3BlobTaskState: String, Sendable, Codable, Equatable {
    case pending
    case inProgress = "in_progress"
    case verified
    case installed
    case failed
    case corrupt
    case obsolete
}

public enum S3RecoveryProofKind: String, Sendable, Codable, Equatable {
    case genesisChain = "genesis_chain"
    case snapshotBaseline = "snapshot_baseline"
}

public enum S3HandoverFreezeState: String, Sendable, Codable, Equatable {
    case none
    case preparingRetirement = "preparing_retirement"
    case frozenForRetirement = "frozen_for_retirement"
    case preparingHandover = "preparing_handover"
}

public enum S3RestorePhase: String, Sendable, Codable, Equatable {
    case idle
    case awaitingSnapshot = "awaiting_snapshot"
    case snapshotAppliedCatchingUp = "snapshot_applied_catching_up"
}

public enum S3HandoverMode: String, Sendable, Codable, Equatable {
    case normal
    case emergencyRevoke = "emergency_revoke"
}

public enum S3HandoverIntentState: String, Sendable, Codable, Equatable {
    case prepared = "PREPARED"
    case rosterCommitted = "ROSTER_COMMITTED"
    case restoring = "RESTORING"
    case completed = "COMPLETED"
    case superseded = "SUPERSEDED"
    case aborted = "ABORTED"
}

public enum S3BlobPinOwnerKind: String, Sendable, Codable, Equatable {
    case walStaging = "wal_staging"
    case wal
    case businessRow = "business_row"
    case snapshot
}

public enum S3BlobPinState: String, Sendable, Codable, Equatable {
    case active
    case released
}

public enum SideEffectReconcileStatus: String, Sendable, Codable, Equatable {
    case completed
    case deferred
    case failed
}

public enum BackupVerifyMode: String, Sendable, Codable, Equatable {
    case certify
    case patrol
}

public func computeBucketFingerprint(_ config: S3Config) throws -> String {
    let obj: JSONValue = .object([
        (key: "addressing_style", value: .string(config.addressingStyle.rawValue)),
        (key: "bucket", value: .string(config.bucket)),
        (key: "endpoint", value: .string(config.endpoint)),
        (key: "prefix", value: .string(config.prefix)),
        (key: "region", value: .string(config.region)),
    ])
    return sha256Hex(try CanonicalJSON.encodeValue(obj))
}

public func computeRegisteredTablesHash(_ tables: [String]) throws -> String {
    let unique = Array(Set(tables)).sorted(by: utf8LessThan)
    return sha256Hex(CanonicalJSON.encodeStringArray(unique))
}

public func computeLpb2ChunkCount(plainSize: Int64) throws -> Int64 {
    guard plainSize >= 0 && plainSize <= S3CryptoConstants.lpb2MaxBlobBytes else {
        throw SyncCoreError.dataIntegrity(code: "LPB2_SIZE_LIMIT", detail: "plainSize out of range")
    }
    let pcs = Int64(S3CryptoConstants.lpb2PlainChunkSize)
    return plainSize == 0 ? 1 : (plainSize + pcs - 1) / pcs
}

public func expectedLpb2CiphertextSize(plainSize: Int64) throws -> Int64 {
    let chunks = try computeLpb2ChunkCount(plainSize: plainSize)
    return Int64(S3CryptoConstants.lpb2HeaderLen) + plainSize + chunks * Int64(S3CryptoConstants.lpb2TagLen)
}

public func parseLpb2HeaderBytes(_ headerBytes: Data) throws -> (plainChunkSize: UInt32, plainSize: Int64, blobSalt: Data, noncePrefix: Data) {
    guard headerBytes.count == S3CryptoConstants.lpb2HeaderLen else {
        throw SyncCoreError.dataIntegrity(code: "INVALID_LPB2", detail: "Invalid LPB2 header length")
    }
    guard headerBytes.prefix(4) == S3CryptoConstants.lpb2Magic else {
        throw SyncCoreError.dataIntegrity(code: "INVALID_LPB2", detail: "Invalid LPB2 magic")
    }
    let bytes = Array(headerBytes)
    let pcs: UInt32 = (UInt32(bytes[4]) << 24) | (UInt32(bytes[5]) << 16) | (UInt32(bytes[6]) << 8) | UInt32(bytes[7])
    guard pcs == S3CryptoConstants.lpb2PlainChunkSize else {
        throw SyncCoreError.dataIntegrity(code: "INVALID_LPB2", detail: "Invalid LPB2 plain_chunk_size")
    }
    var psU64: UInt64 = 0
    for i in 8..<16 {
        psU64 = (psU64 << 8) | UInt64(bytes[i])
    }
    guard psU64 <= UInt64(S3CryptoConstants.lpb2MaxBlobBytes) else {
        throw SyncCoreError.dataIntegrity(code: "INVALID_LPB2", detail: "LPB2 plain_size out of range")
    }
    guard Data(bytes[40..<48]) == S3CryptoConstants.lpb2ReservedBytes else {
        throw SyncCoreError.dataIntegrity(code: "INVALID_LPB2", detail: "Non-zero reserved bytes in LPB2 header")
    }
    return (pcs, Int64(psU64), Data(bytes[16..<32]), Data(bytes[32..<40]))
}

public func deviceManifestRelKey(slotId: String) throws -> String {
    let checked = try requireHex32(slotId, field: "slot_id")
    return "devices/\(checked)/manifest.lpe"
}

public func deviceSegmentRelKey(slotId: String, commitId: String) throws -> String {
    let checked = try requireHex32(slotId, field: "slot_id")
    let cid = try requireIdentifier(commitId, label: "commit_id")
    return "devices/\(checked)/segments/\(cid).lpe"
}

// MARK: - Streaming Binary Reader/Writer Helpers

public final class FileBinaryReader: BinaryReaderPort {
    private let fh: FileHandle
    private var closed = false

    public init(url: URL) throws {
        do {
            self.fh = try FileHandle(forReadingFrom: url)
        } catch {
            throw SyncCoreError.storage(detail: "Failed opening file for reading: \(error)")
        }
    }

    public func read(maxBytes: Int) throws -> Data {
        guard maxBytes > 0, !closed else { return Data() }
        do {
            return (try fh.read(upToCount: maxBytes)) ?? Data()
        } catch {
            throw SyncCoreError.storage(detail: "Failed reading from file: \(error)")
        }
    }

    public func close() {
        guard !closed else { return }
        closed = true
        try? fh.close()
    }

    deinit {
        close()
    }
}

public final class FileBinaryWriter: BinaryWriterPort {
    private let fh: FileHandle
    private var closed = false
    public private(set) var bytesWritten: Int64 = 0

    public init(url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard fm.createFile(atPath: url.path, contents: nil) else {
            throw SyncCoreError.storage(detail: "Failed creating file for writing: \(url.lastPathComponent)")
        }
        do {
            self.fh = try FileHandle(forWritingTo: url)
        } catch {
            throw SyncCoreError.storage(detail: "Failed opening file for writing: \(error)")
        }
    }

    public func write(_ data: Data) throws {
        guard !closed else {
            throw SyncCoreError.storage(detail: "Attempted write to closed FileBinaryWriter")
        }
        guard !data.isEmpty else { return }
        do {
            try fh.write(contentsOf: data)
            bytesWritten += Int64(data.count)
        } catch {
            throw SyncCoreError.storage(detail: "Failed writing to file: \(error)")
        }
    }

    public func synchronizeAndClose() throws {
        guard !closed else { return }
        closed = true
        try fh.synchronize()
        try fh.close()
    }

    public func close() {
        guard !closed else { return }
        closed = true
        try? fh.close()
    }

    deinit {
        close()
    }
}

public final class CountingNullWriter: BinaryWriterPort {
    public private(set) var bytesWritten: Int64 = 0
    public init() {}
    public func write(_ data: Data) throws {
        bytesWritten += Int64(data.count)
    }
}

// MARK: - Strict Control JSON Helpers

private func walRequireFields(_ obj: [String: StrictJSONValue], expected: Set<String>, code: String) throws {
    guard Set(obj.keys) == expected else {
        throw SyncCoreError.dataIntegrity(code: code, detail: "Unexpected fields in S3 payload")
    }
}

private func walRequireString(_ obj: [String: StrictJSONValue], _ key: String, code: String) throws -> String {
    guard case .string(let s) = obj[key] else {
        throw SyncCoreError.dataIntegrity(code: code, detail: "Field '\(key)' must be string")
    }
    return s
}

private func walRequireOptionalString(_ obj: [String: StrictJSONValue], _ key: String, code: String) throws -> String? {
    guard let val = obj[key] else {
        throw SyncCoreError.dataIntegrity(code: code, detail: "Missing field '\(key)'")
    }
    switch val {
    case .null: return nil
    case .string(let s): return s
    default:
        throw SyncCoreError.dataIntegrity(code: code, detail: "Field '\(key)' must be string or null")
    }
}

private func walRequireInt(_ obj: [String: StrictJSONValue], _ key: String, code: String) throws -> Int64 {
    guard case .int(let i) = obj[key] else {
        throw SyncCoreError.dataIntegrity(code: code, detail: "Field '\(key)' must be exact integer")
    }
    return i
}

private func walRequireOptionalInt(_ obj: [String: StrictJSONValue], _ key: String, code: String) throws -> Int64? {
    guard let val = obj[key] else {
        throw SyncCoreError.dataIntegrity(code: code, detail: "Missing field '\(key)'")
    }
    switch val {
    case .null: return nil
    case .int(let i): return i
    default:
        throw SyncCoreError.dataIntegrity(code: code, detail: "Field '\(key)' must be integer or null")
    }
}

// MARK: - Segment & Manifest Cryptographic Payloads

public struct S3RequiredBlobDecl: Sendable, Equatable, Codable, Hashable {
    public let partition: BlobPartition
    public let sha256: String
    public let sizeBytes: Int64
    public let refVersion: String

    enum CodingKeys: String, CodingKey {
        case partition
        case sha256
        case sizeBytes = "size_bytes"
        case refVersion = "ref_version"
    }

    public init(partition: BlobPartition, sha256: String, sizeBytes: Int64, refVersion: String) throws {
        self.partition = partition
        self.sha256 = try validateSha256(sha256, code: "INVALID_SEGMENT")
        guard sizeBytes >= 0 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "required_blob.size_bytes must be >= 0")
        }
        guard !refVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "required_blob.ref_version must be non-empty")
        }
        self.sizeBytes = sizeBytes
        self.refVersion = refVersion
    }

    public func toJSONValue() -> JSONValue {
        .object([
            (key: "partition", value: .string(partition.rawValue)),
            (key: "ref_version", value: .string(refVersion)),
            (key: "sha256", value: .string(sha256)),
            (key: "size_bytes", value: .int(sizeBytes)),
        ])
    }

    public static func fromStrictObject(_ obj: [String: StrictJSONValue]) throws -> S3RequiredBlobDecl {
        try walRequireFields(obj, expected: ["partition", "sha256", "size_bytes", "ref_version"], code: "INVALID_SEGMENT")
        let partRaw = try walRequireString(obj, "partition", code: "INVALID_SEGMENT")
        guard let part = BlobPartition(rawValue: partRaw) else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "Invalid blob partition '\(partRaw)'")
        }
        return try S3RequiredBlobDecl(
            partition: part,
            sha256: try walRequireString(obj, "sha256", code: "INVALID_SEGMENT"),
            sizeBytes: try walRequireInt(obj, "size_bytes", code: "INVALID_SEGMENT"),
            refVersion: try walRequireString(obj, "ref_version", code: "INVALID_SEGMENT")
        )
    }
}

public struct S3AcceptedCreationWire: Sendable, Equatable, Codable {
    public let typePk: String
    public let creatorInstanceId: String
    public let eventDigest: String
    public let acceptedAt: String

    enum CodingKeys: String, CodingKey {
        case typePk = "type_pk"
        case creatorInstanceId = "creator_instance_id"
        case eventDigest = "event_digest"
        case acceptedAt = "accepted_at"
    }

    public init(typePk: String, creatorInstanceId: String, eventDigest: String, acceptedAt: String) throws {
        self.typePk = try requireIdentifier(typePk, label: "type_pk")
        self.creatorInstanceId = try requireIdentifier(creatorInstanceId, label: "creator_instance_id")
        self.eventDigest = try validateSha256(eventDigest, code: "INVALID_SEGMENT")
        _ = try parseUtcMicros(acceptedAt)
        self.acceptedAt = acceptedAt
    }

    public func toJSONValue() -> JSONValue {
        .object([
            (key: "accepted_at", value: .string(acceptedAt)),
            (key: "creator_instance_id", value: .string(creatorInstanceId)),
            (key: "event_digest", value: .string(eventDigest)),
            (key: "type_pk", value: .string(typePk)),
        ])
    }

    public static func fromStrictObject(_ obj: [String: StrictJSONValue]) throws -> S3AcceptedCreationWire {
        try walRequireFields(
            obj,
            expected: ["type_pk", "creator_instance_id", "event_digest", "accepted_at"],
            code: "INVALID_SEGMENT"
        )
        return try S3AcceptedCreationWire(
            typePk: try walRequireString(obj, "type_pk", code: "INVALID_SEGMENT"),
            creatorInstanceId: try walRequireString(obj, "creator_instance_id", code: "INVALID_SEGMENT"),
            eventDigest: try walRequireString(obj, "event_digest", code: "INVALID_SEGMENT"),
            acceptedAt: try walRequireString(obj, "accepted_at", code: "INVALID_SEGMENT")
        )
    }
}

public struct SegmentSummaryRef: Sendable, Equatable {
    public let commitId: String
    public let relKey: String
    public let commitDigest: String
    public let ciphertextSha256: String
    public let ciphertextSize: Int64
    public let plainSha256: String
    public let plainSize: Int64
    public let fromSeqExclusive: Int64
    public let throughSeq: Int64
    public let prevCommitId: String?
    public let prevCommitDigest: String?

    public init(
        commitId: String,
        relKey: String,
        commitDigest: String,
        ciphertextSha256: String,
        ciphertextSize: Int64,
        plainSha256: String,
        plainSize: Int64,
        fromSeqExclusive: Int64,
        throughSeq: Int64,
        prevCommitId: String?,
        prevCommitDigest: String?
    ) throws {
        self.commitId = try requireIdentifier(commitId, label: "commit_id")
        _ = try validateS3RelKey(relKey)
        self.relKey = relKey
        self.commitDigest = try validateSha256(commitDigest, code: "INVALID_MANIFEST")
        self.ciphertextSha256 = try validateSha256(ciphertextSha256, code: "INVALID_MANIFEST")
        self.plainSha256 = try validateSha256(plainSha256, code: "INVALID_MANIFEST")
        guard ciphertextSize >= 1 && ciphertextSize <= Int64(S3CryptoConstants.lpe2MaxEnvelopeLen) && plainSize >= 0 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_MANIFEST", detail: "SegmentSummaryRef sizes out of bounds")
        }
        guard fromSeqExclusive >= 0 && fromSeqExclusive < throughSeq else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_MANIFEST", detail: "SegmentSummaryRef range invalid")
        }
        guard (prevCommitId == nil) == (prevCommitDigest == nil) else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_MANIFEST", detail: "Unpaired prev_commit in SegmentSummaryRef")
        }
        if fromSeqExclusive == 0 {
            guard prevCommitId == nil else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_MANIFEST", detail: "Genesis SegmentSummaryRef must have nil prev")
            }
        } else {
            guard prevCommitId != nil else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_MANIFEST", detail: "Non-genesis SegmentSummaryRef requires prev")
            }
        }
        self.ciphertextSize = ciphertextSize
        self.plainSize = plainSize
        self.fromSeqExclusive = fromSeqExclusive
        self.throughSeq = throughSeq
        self.prevCommitId = try prevCommitId.map { try requireIdentifier($0, label: "prev_commit_id") }
        self.prevCommitDigest = try prevCommitDigest.map { try validateSha256($0, code: "INVALID_MANIFEST") }
    }

    public func toJSONValue() -> JSONValue {
        .object([
            (key: "ciphertext_sha256", value: .string(ciphertextSha256)),
            (key: "ciphertext_size", value: .int(ciphertextSize)),
            (key: "commit_digest", value: .string(commitDigest)),
            (key: "commit_id", value: .string(commitId)),
            (key: "from_seq_exclusive", value: .int(fromSeqExclusive)),
            (key: "plain_sha256", value: .string(plainSha256)),
            (key: "plain_size", value: .int(plainSize)),
            (key: "prev_commit_digest", value: prevCommitDigest.map { .string($0) } ?? .null),
            (key: "prev_commit_id", value: prevCommitId.map { .string($0) } ?? .null),
            (key: "rel_key", value: .string(relKey)),
            (key: "through_seq", value: .int(throughSeq)),
        ])
    }

    public static func fromStrictObject(_ obj: [String: StrictJSONValue]) throws -> SegmentSummaryRef {
        try walRequireFields(
            obj,
            expected: [
                "commit_id", "rel_key", "commit_digest", "ciphertext_sha256",
                "ciphertext_size", "plain_sha256", "plain_size",
                "from_seq_exclusive", "through_seq", "prev_commit_id", "prev_commit_digest",
            ],
            code: "INVALID_MANIFEST"
        )
        return try SegmentSummaryRef(
            commitId: try walRequireString(obj, "commit_id", code: "INVALID_MANIFEST"),
            relKey: try walRequireString(obj, "rel_key", code: "INVALID_MANIFEST"),
            commitDigest: try walRequireString(obj, "commit_digest", code: "INVALID_MANIFEST"),
            ciphertextSha256: try walRequireString(obj, "ciphertext_sha256", code: "INVALID_MANIFEST"),
            ciphertextSize: try walRequireInt(obj, "ciphertext_size", code: "INVALID_MANIFEST"),
            plainSha256: try walRequireString(obj, "plain_sha256", code: "INVALID_MANIFEST"),
            plainSize: try walRequireInt(obj, "plain_size", code: "INVALID_MANIFEST"),
            fromSeqExclusive: try walRequireInt(obj, "from_seq_exclusive", code: "INVALID_MANIFEST"),
            throughSeq: try walRequireInt(obj, "through_seq", code: "INVALID_MANIFEST"),
            prevCommitId: try walRequireOptionalString(obj, "prev_commit_id", code: "INVALID_MANIFEST"),
            prevCommitDigest: try walRequireOptionalString(obj, "prev_commit_digest", code: "INVALID_MANIFEST")
        )
    }
}

func syncRowToJSONValue(_ row: SyncRow) -> JSONValue {
    let payloadPairs: [(key: String, value: JSONValue)] = row.payloadEntries.map {
        (key: $0.key, value: $0.value.toJSONValue())
    }
    return .object([
        (key: "created_at", value: .string(row.createdAt)),
        (key: "deleted_at", value: row.deletedAt.map { .string($0) } ?? .null),
        (key: "payload", value: .object(payloadPairs)),
        (key: "pk", value: .string(row.pk)),
        (key: "received_from_peer", value: row.receivedFromPeer.map { .string($0) } ?? .null),
        (key: "sync_seq", value: .int(row.syncSeq)),
        (key: "table", value: .string(row.table)),
        (key: "updated_at", value: .string(row.updatedAt)),
        (key: "updated_by", value: .string(row.updatedBy)),
    ])
}

private func syncRowFromStrictObject(tableName: String, _ obj: [String: StrictJSONValue]) throws -> SyncRow {
    try walRequireFields(
        obj,
        expected: [
            "table", "pk", "payload", "created_at", "updated_at",
            "updated_by", "deleted_at", "received_from_peer", "sync_seq",
        ],
        code: "INVALID_SEGMENT"
    )
    let tbl = try walRequireString(obj, "table", code: "INVALID_SEGMENT")
    guard utf8Equal(tbl, tableName) else {
        throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "Row table '\(tbl)' mismatches '\(tableName)'")
    }
    guard case .object(let rawPayload) = obj["payload"] else {
        throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "Row payload must be object")
    }
    var payloadDict: [String: SyncScalar] = [:]
    for (k, v) in rawPayload {
        switch v {
        case .null: payloadDict[k] = .null
        case .bool(let b): payloadDict[k] = .bool(b)
        case .int(let i): payloadDict[k] = .int(i)
        case .double(let d): payloadDict[k] = .double(d)
        case .string(let s): payloadDict[k] = .string(s)
        case .array, .object:
            throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "Non-scalar value in SyncRow payload")
        }
    }
    return try SyncRow(
        table: tbl,
        pk: try walRequireString(obj, "pk", code: "INVALID_SEGMENT"),
        payloadDict: payloadDict,
        createdAt: try walRequireString(obj, "created_at", code: "INVALID_SEGMENT"),
        updatedAt: try walRequireString(obj, "updated_at", code: "INVALID_SEGMENT"),
        updatedBy: try walRequireString(obj, "updated_by", code: "INVALID_SEGMENT"),
        deletedAt: try walRequireOptionalString(obj, "deleted_at", code: "INVALID_SEGMENT"),
        receivedFromPeer: try walRequireOptionalString(obj, "received_from_peer", code: "INVALID_SEGMENT"),
        syncSeq: try walRequireInt(obj, "sync_seq", code: "INVALID_SEGMENT")
    )
}

private func proofToJSONValue(_ proof: MobileTypeCreationProof) -> JSONValue {
    .object([
        (key: "creator_instance_id", value: .string(proof.creatorInstanceId)),
        (key: "event_digest", value: .string(proof.eventDigest)),
        (key: "type_pk", value: .string(proof.typePk)),
    ])
}

private func proofFromStrictObject(_ obj: [String: StrictJSONValue]) throws -> MobileTypeCreationProof {
    try walRequireFields(obj, expected: ["type_pk", "creator_instance_id", "event_digest"], code: "INVALID_SEGMENT")
    return try MobileTypeCreationProof(
        typePk: try walRequireString(obj, "type_pk", code: "INVALID_SEGMENT"),
        creatorInstanceId: try walRequireString(obj, "creator_instance_id", code: "INVALID_SEGMENT"),
        eventDigest: try walRequireString(obj, "event_digest", code: "INVALID_SEGMENT")
    )
}

private func hintToJSONValue(_ hint: RecordTypeDependencyHint) -> JSONValue {
    .object([
        (key: "depends_on_pk", value: .string(hint.dependsOnPk)),
        (key: "depends_on_table", value: .string(hint.dependsOnTable)),
        (key: "pk", value: .string(hint.pk)),
        (key: "table", value: .string(hint.table)),
        (key: "type_deleted_at", value: hint.typeDeletedAt.map { .string($0) } ?? .null),
        (key: "type_schema_digest", value: .string(hint.typeSchemaDigest)),
        (key: "type_updated_at", value: .string(hint.typeUpdatedAt)),
        (key: "type_updated_by", value: .string(hint.typeUpdatedBy)),
    ])
}

private func hintFromStrictObject(_ obj: [String: StrictJSONValue]) throws -> RecordTypeDependencyHint {
    try walRequireFields(
        obj,
        expected: [
            "table", "pk", "depends_on_table", "depends_on_pk",
            "type_updated_at", "type_deleted_at", "type_updated_by", "type_schema_digest",
        ],
        code: "INVALID_SEGMENT"
    )
    return try RecordTypeDependencyHint(
        table: try walRequireString(obj, "table", code: "INVALID_SEGMENT"),
        pk: try walRequireString(obj, "pk", code: "INVALID_SEGMENT"),
        dependsOnTable: try walRequireString(obj, "depends_on_table", code: "INVALID_SEGMENT"),
        dependsOnPk: try walRequireString(obj, "depends_on_pk", code: "INVALID_SEGMENT"),
        typeUpdatedAt: try walRequireString(obj, "type_updated_at", code: "INVALID_SEGMENT"),
        typeDeletedAt: try walRequireOptionalString(obj, "type_deleted_at", code: "INVALID_SEGMENT"),
        typeUpdatedBy: try walRequireString(obj, "type_updated_by", code: "INVALID_SEGMENT"),
        typeSchemaDigest: try walRequireString(obj, "type_schema_digest", code: "INVALID_SEGMENT")
    )
}

public struct DeviceSegmentPayload: Sendable, Equatable {
    public let vaultId: String
    public let slotId: String
    public let instanceId: String
    public let primaryTerm: Int64?
    public let protocolVersion: Int64
    public let schemaVersion: Int64
    public let registeredTablesHash: String
    public let commitId: String
    public let prevCommitId: String?
    public let prevCommitDigest: String?
    public let fromSeqExclusive: Int64
    public let throughSeq: Int64
    public let tables: [String: [SyncRow]]
    public let creationProofs: [MobileTypeCreationProof]
    public let dependencyHints: [RecordTypeDependencyHint]
    public let acceptedMobileTypeCreations: [S3AcceptedCreationWire]
    public let requiredBlobs: [S3RequiredBlobDecl]

    public init(
        vaultId: String,
        slotId: String,
        instanceId: String,
        primaryTerm: Int64?,
        protocolVersion: Int64,
        schemaVersion: Int64,
        registeredTablesHash: String,
        commitId: String,
        prevCommitId: String?,
        prevCommitDigest: String?,
        fromSeqExclusive: Int64,
        throughSeq: Int64,
        tables: [String: [SyncRow]],
        creationProofs: [MobileTypeCreationProof] = [],
        dependencyHints: [RecordTypeDependencyHint] = [],
        acceptedMobileTypeCreations: [S3AcceptedCreationWire] = [],
        requiredBlobs: [S3RequiredBlobDecl] = []
    ) throws {
        self.vaultId = try requireHex32(vaultId, field: "segment.vault_id")
        self.slotId = try requireHex32(slotId, field: "segment.slot_id")
        self.instanceId = try requireIdentifier(instanceId, label: "segment.instance_id")
        if let pt = primaryTerm {
            guard pt >= 1 else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "segment.primary_term must be >= 1")
            }
        }
        guard protocolVersion >= 1 && schemaVersion >= 1 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "segment versions must be >= 1")
        }
        self.primaryTerm = primaryTerm
        self.protocolVersion = protocolVersion
        self.schemaVersion = schemaVersion
        self.registeredTablesHash = try validateSha256(registeredTablesHash, code: "INVALID_SEGMENT")
        self.commitId = try requireIdentifier(commitId, label: "segment.commit_id")
        guard fromSeqExclusive >= 0 && fromSeqExclusive < throughSeq else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "Segment coverage invalid")
        }
        guard (prevCommitId == nil) == (prevCommitDigest == nil) else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "Unpaired prev_commit in segment")
        }
        if fromSeqExclusive == 0 {
            guard prevCommitId == nil else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "Genesis segment must have nil prev_commit")
            }
        } else {
            guard prevCommitId != nil else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "Non-genesis segment requires prev_commit")
            }
        }
        self.prevCommitId = try prevCommitId.map { try requireIdentifier($0, label: "segment.prev_commit_id") }
        self.prevCommitDigest = try prevCommitDigest.map { try validateSha256($0, code: "INVALID_SEGMENT") }
        self.fromSeqExclusive = fromSeqExclusive
        self.throughSeq = throughSeq

        var cleanTables: [String: [SyncRow]] = [:]
        var seenSeqs = Set<Int64>()
        for (tbl, rows) in tables {
            _ = try requireIdentifier(tbl, label: "segment.table")
            for row in rows {
                guard utf8Equal(row.table, tbl) else {
                    throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "Row table mismatch in segment")
                }
                guard row.syncSeq > fromSeqExclusive && row.syncSeq <= throughSeq else {
                    throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "Row sync_seq outside segment range")
                }
                guard seenSeqs.insert(row.syncSeq).inserted else {
                    throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "Duplicate global sync_seq inside segment")
                }
            }
            if !rows.isEmpty {
                cleanTables[tbl] = rows
            }
        }
        self.tables = cleanTables
        self.creationProofs = creationProofs
        self.dependencyHints = dependencyHints
        self.acceptedMobileTypeCreations = acceptedMobileTypeCreations
        self.requiredBlobs = requiredBlobs
    }

    public func toCanonicalBytes() throws -> Data {
        var tablePairs: [(key: String, value: JSONValue)] = []
        for tbl in tables.keys.sorted(by: utf8LessThan) {
            if let rows = tables[tbl], !rows.isEmpty {
                tablePairs.append((key: tbl, value: .array(rows.map(syncRowToJSONValue))))
            }
        }
        let obj: JSONValue = .object([
            (key: "accepted_mobile_type_creations", value: .array(acceptedMobileTypeCreations.map { $0.toJSONValue() })),
            (key: "commit_id", value: .string(commitId)),
            (key: "creation_proofs", value: .array(creationProofs.map(proofToJSONValue))),
            (key: "dependency_hints", value: .array(dependencyHints.map(hintToJSONValue))),
            (key: "from_seq_exclusive", value: .int(fromSeqExclusive)),
            (key: "instance_id", value: .string(instanceId)),
            (key: "prev_commit_digest", value: prevCommitDigest.map { .string($0) } ?? .null),
            (key: "prev_commit_id", value: prevCommitId.map { .string($0) } ?? .null),
            (key: "primary_term", value: primaryTerm.map { .int($0) } ?? .null),
            (key: "protocol_version", value: .int(protocolVersion)),
            (key: "registered_tables_hash", value: .string(registeredTablesHash)),
            (key: "required_blobs", value: .array(requiredBlobs.map { $0.toJSONValue() })),
            (key: "schema_version", value: .int(schemaVersion)),
            (key: "slot_id", value: .string(slotId)),
            (key: "tables", value: .object(tablePairs)),
            (key: "through_seq", value: .int(throughSeq)),
            (key: "vault_id", value: .string(vaultId)),
        ])
        return Data(try CanonicalJSON.encodeValue(obj).utf8)
    }

    public static func fromBytes(_ data: Data) throws -> DeviceSegmentPayload {
        let obj = try parseStrictControlJSON(data)
        try walRequireFields(
            obj,
            expected: [
                "vault_id", "slot_id", "instance_id", "primary_term",
                "protocol_version", "schema_version", "registered_tables_hash",
                "commit_id", "prev_commit_id", "prev_commit_digest",
                "from_seq_exclusive", "through_seq", "tables",
                "creation_proofs", "dependency_hints",
                "accepted_mobile_type_creations", "required_blobs",
            ],
            code: "INVALID_SEGMENT"
        )
        guard case .object(let rawTables) = obj["tables"],
              case .array(let rawProofs) = obj["creation_proofs"],
              case .array(let rawHints) = obj["dependency_hints"],
              case .array(let rawAcc) = obj["accepted_mobile_type_creations"],
              case .array(let rawBlobs) = obj["required_blobs"]
        else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "Invalid container types in DeviceSegmentPayload")
        }

        var parsedTables: [String: [SyncRow]] = [:]
        for (tbl, rawVal) in rawTables {
            guard case .array(let rawRows) = rawVal else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "Table entries must be arrays")
            }
            var rows: [SyncRow] = []
            for item in rawRows {
                guard case .object(let rowObj) = item else {
                    throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "Row entry must be object")
                }
                rows.append(try syncRowFromStrictObject(tableName: tbl, rowObj))
            }
            if !rows.isEmpty { parsedTables[tbl] = rows }
        }

        var proofs: [MobileTypeCreationProof] = []
        for item in rawProofs {
            guard case .object(let o) = item else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "Proof must be object")
            }
            proofs.append(try proofFromStrictObject(o))
        }
        var hints: [RecordTypeDependencyHint] = []
        for item in rawHints {
            guard case .object(let o) = item else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "Hint must be object")
            }
            hints.append(try hintFromStrictObject(o))
        }
        var accepted: [S3AcceptedCreationWire] = []
        for item in rawAcc {
            guard case .object(let o) = item else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "Accepted creation must be object")
            }
            accepted.append(try S3AcceptedCreationWire.fromStrictObject(o))
        }
        var blobs: [S3RequiredBlobDecl] = []
        for item in rawBlobs {
            guard case .object(let o) = item else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "Required blob must be object")
            }
            blobs.append(try S3RequiredBlobDecl.fromStrictObject(o))
        }

        return try DeviceSegmentPayload(
            vaultId: try walRequireString(obj, "vault_id", code: "INVALID_SEGMENT"),
            slotId: try walRequireString(obj, "slot_id", code: "INVALID_SEGMENT"),
            instanceId: try walRequireString(obj, "instance_id", code: "INVALID_SEGMENT"),
            primaryTerm: try walRequireOptionalInt(obj, "primary_term", code: "INVALID_SEGMENT"),
            protocolVersion: try walRequireInt(obj, "protocol_version", code: "INVALID_SEGMENT"),
            schemaVersion: try walRequireInt(obj, "schema_version", code: "INVALID_SEGMENT"),
            registeredTablesHash: try walRequireString(obj, "registered_tables_hash", code: "INVALID_SEGMENT"),
            commitId: try walRequireString(obj, "commit_id", code: "INVALID_SEGMENT"),
            prevCommitId: try walRequireOptionalString(obj, "prev_commit_id", code: "INVALID_SEGMENT"),
            prevCommitDigest: try walRequireOptionalString(obj, "prev_commit_digest", code: "INVALID_SEGMENT"),
            fromSeqExclusive: try walRequireInt(obj, "from_seq_exclusive", code: "INVALID_SEGMENT"),
            throughSeq: try walRequireInt(obj, "through_seq", code: "INVALID_SEGMENT"),
            tables: parsedTables,
            creationProofs: proofs,
            dependencyHints: hints,
            acceptedMobileTypeCreations: accepted,
            requiredBlobs: blobs
        )
    }
}

public struct DeviceManifestPayload: Sendable, Equatable {
    public let vaultId: String
    public let slotId: String
    public let instanceId: String
    public let primaryTerm: Int64?
    public let protocolVersion: Int64
    public let schemaVersion: Int64
    public let registeredTablesHash: String
    public let manifestGeneration: Int64
    public let deviceName: String
    public let throughSeq: Int64
    public let lastCommitId: String?
    public let lastCommitDigest: String?
    public let recentCommits: [SegmentSummaryRef]

    public init(
        vaultId: String,
        slotId: String,
        instanceId: String,
        primaryTerm: Int64?,
        protocolVersion: Int64,
        schemaVersion: Int64,
        registeredTablesHash: String,
        manifestGeneration: Int64,
        deviceName: String,
        throughSeq: Int64,
        lastCommitId: String?,
        lastCommitDigest: String?,
        recentCommits: [SegmentSummaryRef] = []
    ) throws {
        self.vaultId = try requireHex32(vaultId, field: "manifest.vault_id")
        self.slotId = try requireHex32(slotId, field: "manifest.slot_id")
        self.instanceId = try requireIdentifier(instanceId, label: "manifest.instance_id")
        if let pt = primaryTerm {
            guard pt >= 1 else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_MANIFEST", detail: "manifest.primary_term must be >= 1")
            }
        }
        guard protocolVersion >= 1 && schemaVersion >= 1 && manifestGeneration >= 1 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_MANIFEST", detail: "manifest versions/generation must be >= 1")
        }
        guard !deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_MANIFEST", detail: "manifest.device_name must be non-empty")
        }
        guard throughSeq >= 0 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_MANIFEST", detail: "manifest.through_seq must be >= 0")
        }
        if throughSeq == 0 {
            guard lastCommitId == nil && lastCommitDigest == nil && recentCommits.isEmpty else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_MANIFEST", detail: "Empty manifest must have null head and empty recent_commits")
            }
        } else {
            guard let lcid = lastCommitId, let lcdig = lastCommitDigest else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_MANIFEST", detail: "Non-empty manifest requires last_commit_id and last_commit_digest")
            }
            _ = try requireIdentifier(lcid, label: "manifest.last_commit_id")
            _ = try validateSha256(lcdig, code: "INVALID_MANIFEST")
            guard recentCommits.count <= S3WalConstants.manifestRecentCommitsWindow else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_MANIFEST", detail: "recent_commits exceeds window")
            }
            if !recentCommits.isEmpty {
                for idx in 1..<recentCommits.count {
                    let prev = recentCommits[idx - 1]
                    let cur = recentCommits[idx]
                    guard cur.prevCommitId == prev.commitId,
                          cur.prevCommitDigest == prev.commitDigest,
                          cur.fromSeqExclusive == prev.throughSeq
                    else {
                        throw SyncCoreError.dataIntegrity(code: "INVALID_MANIFEST", detail: "Non-contiguous recent_commits in manifest")
                    }
                }
                let tail = recentCommits[recentCommits.count - 1]
                guard tail.commitId == lcid && tail.commitDigest == lcdig && tail.throughSeq == throughSeq else {
                    throw SyncCoreError.dataIntegrity(code: "INVALID_MANIFEST", detail: "recent_commits tail mismatches manifest head")
                }
            }
        }
        self.primaryTerm = primaryTerm
        self.protocolVersion = protocolVersion
        self.schemaVersion = schemaVersion
        self.registeredTablesHash = try validateSha256(registeredTablesHash, code: "INVALID_MANIFEST")
        self.manifestGeneration = manifestGeneration
        self.deviceName = deviceName
        self.throughSeq = throughSeq
        self.lastCommitId = lastCommitId
        self.lastCommitDigest = lastCommitDigest
        self.recentCommits = recentCommits
    }

    public func toCanonicalBytes() throws -> Data {
        let obj: JSONValue = .object([
            (key: "device_name", value: .string(deviceName)),
            (key: "instance_id", value: .string(instanceId)),
            (key: "last_commit_digest", value: lastCommitDigest.map { .string($0) } ?? .null),
            (key: "last_commit_id", value: lastCommitId.map { .string($0) } ?? .null),
            (key: "manifest_generation", value: .int(manifestGeneration)),
            (key: "primary_term", value: primaryTerm.map { .int($0) } ?? .null),
            (key: "protocol_version", value: .int(protocolVersion)),
            (key: "recent_commits", value: .array(recentCommits.map { $0.toJSONValue() })),
            (key: "registered_tables_hash", value: .string(registeredTablesHash)),
            (key: "schema_version", value: .int(schemaVersion)),
            (key: "slot_id", value: .string(slotId)),
            (key: "through_seq", value: .int(throughSeq)),
            (key: "vault_id", value: .string(vaultId)),
        ])
        return Data(try CanonicalJSON.encodeValue(obj).utf8)
    }

    public static func fromBytes(_ data: Data) throws -> DeviceManifestPayload {
        let obj = try parseStrictControlJSON(data)
        try walRequireFields(
            obj,
            expected: [
                "vault_id", "slot_id", "instance_id", "primary_term",
                "protocol_version", "schema_version", "registered_tables_hash",
                "manifest_generation", "device_name", "through_seq",
                "last_commit_id", "last_commit_digest", "recent_commits",
            ],
            code: "INVALID_MANIFEST"
        )
        guard case .array(let rawRc) = obj["recent_commits"] else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_MANIFEST", detail: "recent_commits must be array")
        }
        var recent: [SegmentSummaryRef] = []
        for item in rawRc {
            guard case .object(let o) = item else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_MANIFEST", detail: "recent_commits entry must be object")
            }
            recent.append(try SegmentSummaryRef.fromStrictObject(o))
        }
        return try DeviceManifestPayload(
            vaultId: try walRequireString(obj, "vault_id", code: "INVALID_MANIFEST"),
            slotId: try walRequireString(obj, "slot_id", code: "INVALID_MANIFEST"),
            instanceId: try walRequireString(obj, "instance_id", code: "INVALID_MANIFEST"),
            primaryTerm: try walRequireOptionalInt(obj, "primary_term", code: "INVALID_MANIFEST"),
            protocolVersion: try walRequireInt(obj, "protocol_version", code: "INVALID_MANIFEST"),
            schemaVersion: try walRequireInt(obj, "schema_version", code: "INVALID_MANIFEST"),
            registeredTablesHash: try walRequireString(obj, "registered_tables_hash", code: "INVALID_MANIFEST"),
            manifestGeneration: try walRequireInt(obj, "manifest_generation", code: "INVALID_MANIFEST"),
            deviceName: try walRequireString(obj, "device_name", code: "INVALID_MANIFEST"),
            throughSeq: try walRequireInt(obj, "through_seq", code: "INVALID_MANIFEST"),
            lastCommitId: try walRequireOptionalString(obj, "last_commit_id", code: "INVALID_MANIFEST"),
            lastCommitDigest: try walRequireOptionalString(obj, "last_commit_digest", code: "INVALID_MANIFEST"),
            recentCommits: recent
        )
    }
}

// MARK: - Snapshot Part Payload v2

public struct SnapshotPartPayload: Sendable, Equatable {
    public let format: String
    public let vaultId: String
    public let primaryTerm: Int64
    public let snapshotId: String
    public let partIndex: Int64
    public let partCount: Int64
    public let tables: [String: [SyncRow]]
    public let acceptedMobileTypeCreations: [S3AcceptedCreationWire]
    public let requiredBlobs: [SnapshotRequiredBlob]

    public init(
        vaultId: String,
        primaryTerm: Int64,
        snapshotId: String,
        partIndex: Int64,
        partCount: Int64,
        tables: [String: [SyncRow]],
        acceptedMobileTypeCreations: [S3AcceptedCreationWire] = [],
        requiredBlobs: [SnapshotRequiredBlob] = [],
        format: String = S3CryptoConstants.snapshotPartFormat
    ) throws {
        guard format == S3CryptoConstants.snapshotPartFormat else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_PART", detail: "Unsupported SnapshotPartPayload format")
        }
        self.format = format
        self.vaultId = try requireHex32(vaultId, field: "snapshot_part.vault_id")
        guard primaryTerm >= 1 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_PART", detail: "primary_term must be >= 1")
        }
        self.primaryTerm = primaryTerm
        self.snapshotId = try requireIdentifier(snapshotId, label: "snapshot_part.snapshot_id")
        guard partCount >= 1 && partCount <= S3CryptoConstants.snapshotMaxParts && partIndex >= 0 && partIndex < partCount else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_PART", detail: "part_index/part_count out of bounds")
        }
        self.partIndex = partIndex
        self.partCount = partCount
        for (tbl, rows) in tables {
            _ = try requireIdentifier(tbl, label: "snapshot_part.table")
            for row in rows {
                guard utf8Equal(row.table, tbl) else {
                    throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_PART", detail: "Row table '\(row.table)' mismatches '\(tbl)'")
                }
            }
        }
        self.tables = tables
        self.acceptedMobileTypeCreations = acceptedMobileTypeCreations
        self.requiredBlobs = requiredBlobs
    }

    public func toCanonicalBytes() throws -> Data {
        var tablePairs: [(key: String, value: JSONValue)] = []
        for tbl in tables.keys.sorted(by: utf8LessThan) {
            if let rows = tables[tbl], !rows.isEmpty {
                tablePairs.append((key: tbl, value: .array(rows.map { syncRowToJSONValue($0) })))
            }
        }
        let obj: JSONValue = .object([
            (key: "accepted_mobile_type_creations", value: .array(acceptedMobileTypeCreations.map { $0.toJSONValue() })),
            (key: "format", value: .string(format)),
            (key: "part_count", value: .int(partCount)),
            (key: "part_index", value: .int(partIndex)),
            (key: "primary_term", value: .int(primaryTerm)),
            (key: "required_blobs", value: .array(requiredBlobs.map { $0.toJSONValue() })),
            (key: "snapshot_id", value: .string(snapshotId)),
            (key: "tables", value: .object(tablePairs)),
            (key: "vault_id", value: .string(vaultId)),
        ])
        let raw = Data(try CanonicalJSON.encodeValue(obj).utf8)
        guard Int64(raw.count) <= S3CryptoConstants.snapshotPartMaxPlainBytes else {
            throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_TOO_LARGE", detail: "SnapshotPartPayload exceeds hard ceiling")
        }
        return raw
    }

    public static func fromBytes(_ data: Data) throws -> SnapshotPartPayload {
        guard Int64(data.count) <= S3CryptoConstants.snapshotPartMaxPlainBytes else {
            throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_TOO_LARGE", detail: "SnapshotPartPayload exceeds hard ceiling")
        }
        let obj = try parseStrictControlJSON(data)
        try walRequireFields(
            obj,
            expected: [
                "format", "vault_id", "primary_term", "snapshot_id",
                "part_index", "part_count", "tables",
                "accepted_mobile_type_creations", "required_blobs",
            ],
            code: "INVALID_SNAPSHOT_PART"
        )
        guard case .object(let rawTables) = obj["tables"],
              case .array(let rawAcc) = obj["accepted_mobile_type_creations"],
              case .array(let rawBlobs) = obj["required_blobs"]
        else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_PART", detail: "Invalid collections in SnapshotPartPayload")
        }
        var parsedTables: [String: [SyncRow]] = [:]
        for (tbl, val) in rawTables {
            guard case .array(let rawRows) = val else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_PART", detail: "tables[\(tbl)] must be array")
            }
            var rows: [SyncRow] = []
            for item in rawRows {
                guard case .object(let rObj) = item else {
                    throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_PART", detail: "Row entry must be object")
                }
                rows.append(try syncRowFromStrictObject(tableName: tbl, rObj))
            }
            if !rows.isEmpty { parsedTables[tbl] = rows }
        }
        var acc: [S3AcceptedCreationWire] = []
        for item in rawAcc {
            guard case .object(let aObj) = item else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_PART", detail: "accepted entry must be object")
            }
            acc.append(try S3AcceptedCreationWire.fromStrictObject(aObj))
        }
        var blobs: [SnapshotRequiredBlob] = []
        for item in rawBlobs {
            guard case .object(let bObj) = item else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_PART", detail: "required_blob must be object")
            }
            blobs.append(try SnapshotRequiredBlob.fromStrictObject(bObj))
        }
        return try SnapshotPartPayload(
            vaultId: try walRequireString(obj, "vault_id", code: "INVALID_SNAPSHOT_PART"),
            primaryTerm: try walRequireInt(obj, "primary_term", code: "INVALID_SNAPSHOT_PART"),
            snapshotId: try walRequireString(obj, "snapshot_id", code: "INVALID_SNAPSHOT_PART"),
            partIndex: try walRequireInt(obj, "part_index", code: "INVALID_SNAPSHOT_PART"),
            partCount: try walRequireInt(obj, "part_count", code: "INVALID_SNAPSHOT_PART"),
            tables: parsedTables,
            acceptedMobileTypeCreations: acc,
            requiredBlobs: blobs,
            format: try walRequireString(obj, "format", code: "INVALID_SNAPSHOT_PART")
        )
    }
}

// MARK: - Local State Records, Key Material, Receipts & Reports

public struct S3KeyMaterial: Sendable, Equatable, CustomStringConvertible {
    public let vaultId: String
    public let rdk32B: Data
    public let adminPubkey32B: Data
    public let localSlotId: String?
    public let deviceSeed32B: Data?
    public let devicePubkey32B: Data?

    public init(
        vaultId: String,
        rdk32B: Data,
        adminPubkey32B: Data,
        localSlotId: String? = nil,
        deviceSeed32B: Data? = nil,
        devicePubkey32B: Data? = nil
    ) throws {
        self.vaultId = try requireHex32(vaultId, field: "key_material.vault_id")
        guard rdk32B.count == 32 && adminPubkey32B.count == 32 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_KEY_MATERIAL", detail: "rdk and adminPubkey must be 32 bytes")
        }
        if let sid = localSlotId {
            _ = try requireHex32(sid, field: "key_material.local_slot_id")
        }
        if let ds = deviceSeed32B, ds.count != 32 {
            throw SyncCoreError.dataIntegrity(code: "INVALID_KEY_MATERIAL", detail: "deviceSeed must be 32 bytes")
        }
        if let dp = devicePubkey32B, dp.count != 32 {
            throw SyncCoreError.dataIntegrity(code: "INVALID_KEY_MATERIAL", detail: "devicePubkey must be 32 bytes")
        }
        self.rdk32B = rdk32B
        self.adminPubkey32B = adminPubkey32B
        self.localSlotId = localSlotId
        self.deviceSeed32B = deviceSeed32B
        self.devicePubkey32B = devicePubkey32B
    }

    public var description: String {
        "S3KeyMaterial(vaultId: \(vaultId), slot: \(localSlotId ?? "nil"), secrets: ***REDACTED***)"
    }
}

/// A verified paired invitation, installed in the same transaction as its device slot.
public struct S3MobileJoin: Sendable {
    public let config: S3Config
    public let report: S3CapabilityReport
    public let expectedVault: String
    public let previous: S3SyncStateRecord
    public let sequence: Int64

    public init(config: S3Config, report: S3CapabilityReport, expectedVault: String,
                previous: S3SyncStateRecord, sequence: Int64) {
        self.config = config
        self.report = report
        self.expectedVault = expectedVault
        self.previous = previous
        self.sequence = sequence
    }
}

public struct S3SyncStateRecord: Sendable, Equatable {
    public let configRevision: Int64
    public let bucketFingerprint: String?
    public let vaultId: String?
    public let localSlotId: String?
    public let localRole: SyncRole
    public let primaryTerm: Int64
    public let initState: S3InitState
    public let keyRef: String?
    public let localLastPushedSeq: Int64
    public let localManifestGeneration: Int64
    public let localManifestEtag: String?
    public let localManifestBytesSha256: String?
    public let localLastCommitId: String?
    public let localLastCommitDigest: String?
    public let localDeviceNameSynced: String?
    public let windowsPrimaryFirstPublished: Bool
    public let frozenInitVaultRelPath: String?
    public let frozenInitVaultSha256: String?
    public let frozenInitRosterRelPath: String?
    public let frozenInitRosterSha256: String?
    public let frozenInitRosterDigest: String?
    public let frozenInitRosterEtag: String?
    public let readOnlyRestoreOnly: Bool
    public let probeConfigRevision: Int64?
    public let probeBucketFingerprint: String?
    public let lastCapabilityProbeAt: String?
    public let capabilityReportJson: String?
    public let remoteHaltReason: String?
    public let backupStatus: S3BackupStatus
    public let updatedAt: String
    public let handoverFreezeState: S3HandoverFreezeState
    public let handoverFreezeTicketJson: String?
}

public struct S3DeviceCursorRecord: Sendable, Equatable {
    public let vaultId: String
    public let slotId: String
    public let instanceId: String
    public let observedHeadKind: S3ObservedHeadKind
    public let observedManifestEtag: String?
    public let observedManifestGeneration: Int64
    public let observedManifestDigest: String?
    public let observedThroughSeq: Int64
    public let observedCommitId: String?
    public let observedCommitDigest: String?
    public let cachedManifestJson: String?
    public let appliedThroughSeq: Int64
    public let appliedCommitId: String?
    public let appliedCommitDigest: String?
    public let deviceNameCached: String?
    public let updatedAt: String
    public let frozenManifestGeneration: Int64?
    public let frozenManifestDigest: String?
}

public struct S3WalSegmentEntry: Sendable, Equatable, Codable {
    public let commitId: String
    public let relKey: String
    public let frozenSegRelPath: String
    public let segBytesSha256: String
    public let ciphertextSize: Int64
    public let plainSha256: String
    public let plainSize: Int64
    public let commitDigest: String
    public let fromSeqExclusive: Int64
    public let throughSeq: Int64
    public let prevCommitId: String?
    public let prevCommitDigest: String?

    enum CodingKeys: String, CodingKey {
        case commitId = "commit_id"
        case relKey = "rel_key"
        case frozenSegRelPath = "frozen_seg_rel_path"
        case segBytesSha256 = "seg_bytes_sha256"
        case ciphertextSize = "ciphertext_size"
        case plainSha256 = "plain_sha256"
        case plainSize = "plain_size"
        case commitDigest = "commit_digest"
        case fromSeqExclusive = "from_seq_exclusive"
        case throughSeq = "through_seq"
        case prevCommitId = "prev_commit_id"
        case prevCommitDigest = "prev_commit_digest"
    }

    public init(
        commitId: String,
        relKey: String,
        frozenSegRelPath: String,
        segBytesSha256: String,
        ciphertextSize: Int64,
        plainSha256: String,
        plainSize: Int64,
        commitDigest: String,
        fromSeqExclusive: Int64,
        throughSeq: Int64,
        prevCommitId: String?,
        prevCommitDigest: String?
    ) {
        self.commitId = commitId
        self.relKey = relKey
        self.frozenSegRelPath = frozenSegRelPath
        self.segBytesSha256 = segBytesSha256
        self.ciphertextSize = ciphertextSize
        self.plainSha256 = plainSha256
        self.plainSize = plainSize
        self.commitDigest = commitDigest
        self.fromSeqExclusive = fromSeqExclusive
        self.throughSeq = throughSeq
        self.prevCommitId = prevCommitId
        self.prevCommitDigest = prevCommitDigest
    }
}

public struct S3OutboxWalRecord: Sendable, Equatable {
    public let walId: String
    public let vaultId: String
    public let bucketFingerprint: String
    public let slotId: String
    public let primaryTerm: Int64
    public let walKind: S3WalKind
    public let isInitialManifest: Bool
    public let expectedManifestEtag: String?
    public let expectedManifestBytesSha256: String?
    public let expectedManifestGeneration: Int64
    public let targetManifestGeneration: Int64
    public let prevCommitId: String?
    public let prevCommitDigest: String?
    public let targetCommitId: String?
    public let targetCommitDigest: String?
    public let fromSeqExclusive: Int64
    public let throughSeqInclusive: Int64
    public let frozenDeviceName: String
    public let frozenManifestRelPath: String
    public let frozenManifestBytesSha256: String
    public let segments: [S3WalSegmentEntry]
    public let requiredBlobs: [S3RequiredBlobDecl]
    public let state: S3WalState
    public let createdAt: String
    public let updatedAt: String
}

public struct S3BlobTaskRecord: Sendable, Equatable {
    public let taskId: String
    public let vaultId: String
    public let bucketFingerprint: String
    public let direction: S3BlobDirection
    public let partition: BlobPartition
    public let plainSha256: String
    public let expectedSize: Int64
    public let blindedRelKey: String
    public let sourceVerifiedSha256: String?
    public let uploadId: String?
    public let lpb2HeaderB64: String?
    public let partLayoutJson: String?
    public let uploadedPartsJson: String
    public let remoteEtag: String?
    public let stagedRelPath: String?
    public let bytesTransferred: Int64
    public let state: S3BlobTaskState
    public let lastError: String?
    public let createdAt: String
    public let updatedAt: String
}

public struct S3UploadedBlobRecord: Sendable, Equatable {
    public let vaultId: String
    public let bucketFingerprint: String
    public let partition: BlobPartition
    public let plainSha256: String
    public let blindedRelKey: String
    public let plainSize: Int64
    public let ciphertextSize: Int64
    public let remoteEtag: String
    public let fullVerified: Bool
    public let fullVerifiedAt: String?
    public let lastVerifiedAt: String
}

public struct S3BackupVerificationRecord: Sendable, Equatable {
    public let verificationId: String
    public let vaultId: String
    public let bucketFingerprint: String
    public let rosterGeneration: Int64
    public let rosterDigest: String
    public let checkpointKind: String
    public let checkpointId: String
    public let commitDigest: String
    public let slotCheckpointsJson: String
    public let recoveryProofKind: S3RecoveryProofKind
    public let snapshotBaselineRefJson: String?
    public let historySegmentsVerified: Int
    public let historyChainComplete: Bool
    public let requiredBlobsDigest: String
    public let requiredBlobCount: Int
    public let verifiedBlobCount: Int
    public let missingBlobCount: Int
    public let corruptBlobCount: Int
    public let missingBlobsJson: String
    public let isComplete: Bool
    public let invalidationReason: String?
    public let verifiedAt: String
}

public struct S3RestoreStateRecord: Sendable, Equatable {
    public let phase: S3RestorePhase
    public let vaultId: String?
    public let bucketFingerprint: String?
    public let snapshotTerm: Int64?
    public let snapshotId: String?
    public let snapshotMetaDigest: String?
    public let startedAt: String?
    public let updatedAt: String
}

public struct S3SnapshotStateRecord: Sendable, Equatable {
    public let vaultId: String
    public let bucketFingerprint: String
    public let lastPublishedTerm: Int64?
    public let lastPublishedSnapshotId: String?
    public let lastPublishedMetaDigest: String?
    public let lastPublishedLatestEtag: String?
    public let lastPublishedLocalSeq: Int64?
    public let lastPublishedAt: String?
    public let lastRestoredTerm: Int64?
    public let lastRestoredSnapshotId: String?
    public let lastRestoredMetaDigest: String?
    public let lastRestoredAt: String?
    public let updatedAt: String
}

public struct S3SnapshotRestoreReport: Sendable, Equatable {
    public let snapshotRef: SnapshotAuthorizedRef?
    public let rowsApplied: Int
    public let deltaSegmentsApplied: Int
    public let blobsDownloaded: Int
    public let blobsInstalled: Int
    public let blobsDeferred: Int
    public let restoreCompleted: Bool
    public let incompleteReason: String?

    public init(
        snapshotRef: SnapshotAuthorizedRef?,
        rowsApplied: Int,
        deltaSegmentsApplied: Int,
        blobsDownloaded: Int,
        blobsInstalled: Int,
        blobsDeferred: Int,
        restoreCompleted: Bool,
        incompleteReason: String? = nil
    ) {
        self.snapshotRef = snapshotRef
        self.rowsApplied = rowsApplied
        self.deltaSegmentsApplied = deltaSegmentsApplied
        self.blobsDownloaded = blobsDownloaded
        self.blobsInstalled = blobsInstalled
        self.blobsDeferred = blobsDeferred
        self.restoreCompleted = restoreCompleted
        self.incompleteReason = incompleteReason
    }
}

public struct S3DivergenceRejoinReport: Sendable, Equatable {
    public let rebuildId: String
    public let quarantineArchiveRelPath: String
    public let quarantinedRowCount: Int
    public let restoredOwnSlot: Bool
    public let localSlotId: String?
    public let restoredManifestGeneration: Int64
    public let currentSyncSeq: Int64
    public let restoreReport: S3SnapshotRestoreReport
}

public struct PreMergeSafetyBackupReceipt: Sendable, Equatable, Codable {
    public let backupId: String
    public let backupDirRelPath: String
    public let sourceInstanceId: String
    public let frozenSyncSeq: Int64
    public let dbSha256: String
    public let manifestSha256: String
    public let createdAt: String
    public let blobFilesDigest: String?
    public let blobCount: Int?

    enum CodingKeys: String, CodingKey {
        case backupId = "backup_id"
        case backupDirRelPath = "backup_dir_rel_path"
        case sourceInstanceId = "source_instance_id"
        case frozenSyncSeq = "frozen_sync_seq"
        case dbSha256 = "db_sha256"
        case manifestSha256 = "manifest_sha256"
        case createdAt = "created_at"
        case blobFilesDigest = "blob_files_digest"
        case blobCount = "blob_count"
    }

    public init(
        backupId: String,
        backupDirRelPath: String,
        sourceInstanceId: String,
        frozenSyncSeq: Int64,
        dbSha256: String,
        manifestSha256: String,
        createdAt: String,
        blobFilesDigest: String? = nil,
        blobCount: Int? = nil
    ) throws {
        self.backupId = try requireIdentifier(backupId, label: "backup_id")
        guard !backupDirRelPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SyncCoreError.validation(code: "INVALID_RECEIPT", detail: "backupDirRelPath must be non-empty")
        }
        self.backupDirRelPath = backupDirRelPath
        self.sourceInstanceId = try requireIdentifier(sourceInstanceId, label: "source_instance_id")
        guard frozenSyncSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_RECEIPT", detail: "frozenSyncSeq must be >= 0")
        }
        self.frozenSyncSeq = frozenSyncSeq
        self.dbSha256 = try validateSha256(dbSha256, code: "INVALID_RECEIPT")
        self.manifestSha256 = try validateSha256(manifestSha256, code: "INVALID_RECEIPT")
        _ = try parseUtcMicros(createdAt)
        self.createdAt = createdAt
        self.blobFilesDigest = try blobFilesDigest.map { try validateSha256($0, code: "INVALID_RECEIPT") }
        self.blobCount = blobCount
    }
}

public struct SideEffectReconcileReport: Sendable, Equatable {
    public let status: SideEffectReconcileStatus
    public let remainingCount: Int
    public let deferredCount: Int
    public let failedCount: Int
    public let runningSessionsCount: Int
    public let detail: String

    public init(
        status: SideEffectReconcileStatus,
        remainingCount: Int,
        deferredCount: Int = 0,
        failedCount: Int = 0,
        runningSessionsCount: Int = 0,
        detail: String = ""
    ) {
        self.status = status
        self.remainingCount = remainingCount
        self.deferredCount = deferredCount
        self.failedCount = failedCount
        self.runningSessionsCount = runningSessionsCount
        self.detail = detail
    }
}

public struct S3PublishReport: Sendable, Equatable {
    public let published: Bool
    public let walId: String?
    public let walKind: S3WalKind?
    public let segmentsUploaded: Int
    public let blobsUploaded: Int
    public let manifestGeneration: Int64
    public let throughSeq: Int64
    public let reconciledExistingWal: Bool

    public init(
        published: Bool,
        walId: String? = nil,
        walKind: S3WalKind? = nil,
        segmentsUploaded: Int = 0,
        blobsUploaded: Int = 0,
        manifestGeneration: Int64 = 0,
        throughSeq: Int64 = 0,
        reconciledExistingWal: Bool = false
    ) {
        self.published = published
        self.walId = walId
        self.walKind = walKind
        self.segmentsUploaded = segmentsUploaded
        self.blobsUploaded = blobsUploaded
        self.manifestGeneration = manifestGeneration
        self.throughSeq = throughSeq
        self.reconciledExistingWal = reconciledExistingWal
    }
}

public struct S3PullReport: Sendable, Equatable {
    public let rosterGeneration: Int64
    public let segmentsApplied: Int
    public let rowsMutated: Int
    public let blobsDownloaded: Int
    public let blobsInstalled: Int
    public let blobsDeferred: Int
    public let pureRenamesObserved: Int

    public init(
        rosterGeneration: Int64,
        segmentsApplied: Int = 0,
        rowsMutated: Int = 0,
        blobsDownloaded: Int = 0,
        blobsInstalled: Int = 0,
        blobsDeferred: Int = 0,
        pureRenamesObserved: Int = 0
    ) {
        self.rosterGeneration = rosterGeneration
        self.segmentsApplied = segmentsApplied
        self.rowsMutated = rowsMutated
        self.blobsDownloaded = blobsDownloaded
        self.blobsInstalled = blobsInstalled
        self.blobsDeferred = blobsDeferred
        self.pureRenamesObserved = pureRenamesObserved
    }
}

public struct S3SyncReport: Sendable, Equatable {
    public let pull: S3PullReport
    public let publish: S3PublishReport?
    public let backupStatus: S3BackupStatus

    public init(pull: S3PullReport, publish: S3PublishReport?, backupStatus: S3BackupStatus) {
        self.pull = pull
        self.publish = publish
        self.backupStatus = backupStatus
    }
}

public struct S3BackupVerificationReport: Sendable, Equatable {
    public let verification: S3BackupVerificationRecord
    public let backupStatus: S3BackupStatus
    public let sideEffects: SideEffectReconcileReport

    public init(
        verification: S3BackupVerificationRecord,
        backupStatus: S3BackupStatus,
        sideEffects: SideEffectReconcileReport = SideEffectReconcileReport(status: .completed, remainingCount: 0)
    ) {
        self.verification = verification
        self.backupStatus = backupStatus
        self.sideEffects = sideEffects
    }
}

public struct PublishSegmentSlice: Sendable {
    public let fromSeqExclusive: Int64
    public let throughSeq: Int64
    public let page: SyncChangesPage
    public let acceptedCreations: [S3AcceptedCreationWire]
    public let requiredBlobs: [S3RequiredBlobDecl]

    public init(
        fromSeqExclusive: Int64,
        throughSeq: Int64,
        page: SyncChangesPage,
        acceptedCreations: [S3AcceptedCreationWire] = [],
        requiredBlobs: [S3RequiredBlobDecl] = []
    ) {
        self.fromSeqExclusive = fromSeqExclusive
        self.throughSeq = throughSeq
        self.page = page
        self.acceptedCreations = acceptedCreations
        self.requiredBlobs = requiredBlobs
    }
}

public struct PublishSnapshotBundle: Sendable {
    public let upperSeq: Int64
    public let slices: [PublishSegmentSlice]
    public let allRequiredBlobs: [S3RequiredBlobDecl]

    public init(
        upperSeq: Int64,
        slices: [PublishSegmentSlice],
        allRequiredBlobs: [S3RequiredBlobDecl]
    ) {
        self.upperSeq = upperSeq
        self.slices = slices
        self.allRequiredBlobs = allRequiredBlobs
    }
}

// MARK: - Domain Ports

public protocol S3KeyStorePort: Sendable {
    func save(keyRef: String, material: S3KeyMaterial) throws
    func load(keyRef: String) throws -> S3KeyMaterial?
    func delete(keyRef: String) throws
}

public protocol PreMergeBackupVerifierPort: Sendable {
    func verifyReceipt(
        _ receipt: PreMergeSafetyBackupReceipt,
        expectedInstanceId: String,
        expectedSyncSeq: Int64
    ) throws
}

public protocol S3WalFileStagingPort: Sendable {
    func writeFrozenFile(relPath: String, data: Data) throws -> String
    func readFrozenFile(relPath: String) throws -> Data?
    func verifyFrozenFile(relPath: String, expectedSha256: String) throws -> Bool
    func resolveWalURL(relPath: String) throws -> URL
    func removePartialDir(relDir: String)
    func removeWalDir(relDir: String)
    func resolvePartialURL(relPath: String) throws -> URL
    func statPartialFile(relPath: String) throws -> Int64
    func appendPartialBytes(relPath: String, data: Data) throws -> Int64
    func truncatePartialFile(relPath: String, size: Int64) throws
    func deletePartialFile(relPath: String)
    func openPartialReader(relPath: String) throws -> FileBinaryReader
    func openPartialWriter(relPath: String) throws -> FileBinaryWriter
}

public protocol S3PartitionBlobStorePort: Sendable {
    func hasVerifiedInPartition(_ partition: BlobPartition, sha256: String, expectedSize: Int64?) throws -> Bool
    func openVerifiedSourceReader(_ partition: BlobPartition, sha256: String, expectedSize: Int64) throws -> FileBinaryReader?
    func readVerifiedSourceSlice(
        _ partition: BlobPartition,
        sha256: String,
        expectedSize: Int64,
        offset: Int64,
        length: Int
    ) throws -> Data?
    func installStagedPartial(
        partition: BlobPartition,
        stagedURL: URL,
        expectedSha256: String,
        expectedSize: Int64,
        refVersion: String?
    ) throws -> BlobInstallOutcome
    func validateSessionSnapshotPartial(stagedURL: URL) throws
}

public protocol RuntimeSideEffectReconcilerPort: Sendable {
    func countRunningSessions() -> Int
    func reconcileOnline() -> SideEffectReconcileReport
    func runPostSyncHooks(changedKeysByTable: [String: Set<String>]) throws -> Bool
}

public protocol S3DeviceProfilePort: Sendable {
    func getLocalDeviceName() throws -> String
    func recordS3DeviceName(vaultId: String, instanceId: String, deviceName: String, role: SyncRole) throws
}

public protocol S3PreSyncHookProtocol: Sendable {
    func beforeSyncRead() throws
}

public struct S3BlobTaskPatch: Sendable {
    public var state: S3BlobTaskState?
    public var sourceVerifiedSha256: String??
    public var uploadId: String??
    public var lpb2HeaderB64: String??
    public var partLayoutJson: String??
    public var uploadedPartsJson: String?
    public var remoteEtag: String??
    public var stagedRelPath: String??
    public var bytesTransferred: Int64?
    public var lastError: String??

    public init(
        state: S3BlobTaskState? = nil,
        sourceVerifiedSha256: String?? = nil,
        uploadId: String?? = nil,
        lpb2HeaderB64: String?? = nil,
        partLayoutJson: String?? = nil,
        uploadedPartsJson: String? = nil,
        remoteEtag: String?? = nil,
        stagedRelPath: String?? = nil,
        bytesTransferred: Int64? = nil,
        lastError: String?? = nil
    ) {
        self.state = state
        self.sourceVerifiedSha256 = sourceVerifiedSha256
        self.uploadId = uploadId
        self.lpb2HeaderB64 = lpb2HeaderB64
        self.partLayoutJson = partLayoutJson
        self.uploadedPartsJson = uploadedPartsJson
        self.remoteEtag = remoteEtag
        self.stagedRelPath = stagedRelPath
        self.bytesTransferred = bytesTransferred
        self.lastError = lastError
    }
}

public protocol S3SnapshotRestoreVerifierSessionProtocol: AnyObject {
    var stagingRelDir: String { get }
    func stagePartCiphertext(partIndex: Int64, envelopeBytes: Data) throws -> String
    func readStagedPartCiphertext(partIndex: Int64) throws -> Data
    func recordVerifiedPart(partIndex: Int64, payload: SnapshotPartPayload) throws
    func finalizeAndVerifyMeta(_ meta: SnapshotMeta, registeredTables: [String]) throws
    func closeAndCleanup()
}

public typealias IsolatedDivergenceRebuildExecutor = @Sendable (
    _ stagedDir: URL,
    _ vaultId: String,
    _ bucketFingerprint: String,
    _ seedRosterCheckpoint: RosterCheckpoint,
    _ seedRosterEtag: String?
) async throws -> (report: S3SnapshotRestoreReport, latestCheckpoint: RosterCheckpoint, latestEtag: String?)

public typealias VerifyOwnSlotRemoteFn = @Sendable (
    _ latestCheckpoint: RosterCheckpoint,
    _ oldSlotId: String,
    _ oldInstanceId: String
) async throws -> (
    stillActive: Bool,
    manifestGeneration: Int64,
    manifestEtag: String?,
    manifestBytesSha256: String?,
    throughSeq: Int64,
    lastCommitId: String?,
    lastCommitDigest: String?,
    deviceName: String?
)

public protocol S3EngineBackendPort: Sendable {
    var instanceId: String { get }
    var registeredTables: [String] { get }

    func currentSyncSeq() throws -> Int64
    func getState() throws -> S3SyncStateRecord?
    func configureBucket(_ config: S3Config, localRole: SyncRole) throws -> S3SyncStateRecord
    func recordCapabilityProbe(
        configRevision: Int64,
        bucketFingerprint: String,
        report: S3CapabilityReport
    ) throws -> S3SyncStateRecord
    func saveVaultPrepared(
        vaultId: String,
        localSlotId: String,
        localRole: SyncRole,
        keyRef: String,
        frozenInitVaultRelPath: String,
        frozenInitVaultSha256: String
    ) throws -> S3SyncStateRecord
    func markVaultCreated(vaultId: String) throws -> S3SyncStateRecord
    func saveRosterPrepared(
        vaultId: String,
        frozenInitRosterRelPath: String,
        frozenInitRosterSha256: String,
        frozenInitRosterDigest: String
    ) throws -> S3SyncStateRecord
    func markRosterCreated(vaultId: String, rosterEtag: String) throws -> S3SyncStateRecord
    func completeInitReadyAtomic(
        vaultId: String,
        checkpoint: RosterCheckpoint,
        rosterEtag: String?,
        localRole: SyncRole
    ) throws -> S3SyncStateRecord
    func completeJoinReadyAtomic(
        vaultId: String,
        localSlotId: String?,
        localRole: SyncRole,
        primaryTerm: Int64,
        keyRef: String,
        readOnlyRestoreOnly: Bool,
        checkpoint: RosterCheckpoint,
        rosterEtag: String?,
        restoreMode: Bool,
        invitation: S3MobileJoin?
    ) throws -> S3SyncStateRecord
    func clearRestoringBootstrapState() throws
    func getBootstrapState() throws -> String?
    func getRestoreState() throws -> S3RestoreStateRecord?
    func setRestoreStateAtomic(
        phase: S3RestorePhase,
        vaultId: String?,
        bucketFingerprint: String?,
        snapshotRef: SnapshotAuthorizedRef?
    ) throws -> S3RestoreStateRecord
    func setHandoverFreezeState(_ freezeState: S3HandoverFreezeState, ticketJson: String?) throws -> S3SyncStateRecord
    func getSnapshotState(vaultId: String) throws -> S3SnapshotStateRecord?
    func countUnresolvedDeferred() throws -> Int
    func beginSnapshotRestoreVerification(vaultId: String, snapshotId: String) throws -> any S3SnapshotRestoreVerifierSessionProtocol
    func applyStagedSnapshotAtomic(
        vaultId: String,
        bucketFingerprint: String,
        signerSlotId: String,
        signerInstanceId: String,
        meta: SnapshotMeta,
        metaDigest: String,
        localSlotId: String?,
        decryptPartFn: (Int64) throws -> SnapshotPartPayload,
        blindedKeyFn: (String) throws -> String,
        restoreMode: Bool,
        advanceRestoreState: Bool
    ) throws -> BatchApplyResult
    @discardableResult
    func reconcileDownloadTasksWithActiveRefs(
        vaultId: String,
        bucketFingerprint: String,
        blindedKeyFn: (String) throws -> String
    ) throws -> Int
    func evaluateRestoreCompletionAtomic(
        vaultId: String,
        bucketFingerprint: String,
        allSlotsCaughtUp: Bool,
        sideEffectsCompleted: Bool,
        runningSessionsCount: Int,
        downloadBlobsEnabled: Bool
    ) throws -> (completed: Bool, reason: String?)
    @discardableResult
    func recoverIncompleteFreezeOnStartup() throws -> (revertedFreeze: Bool, notes: [String])
    func runIsolatedDivergenceRebuild(
        preMergeReceipt: PreMergeSafetyBackupReceipt,
        rebuildExecutor: IsolatedDivergenceRebuildExecutor,
        replacementSlotId: String?,
        replacementDeviceSeed32B: Data?,
        replacementDevicePubkey32B: Data?,
        verifyOwnSlotRemoteFn: VerifyOwnSlotRemoteFn
    ) async throws -> S3DivergenceRejoinReport
    func setRemoteHalt(reason: String, haltWalId: String?) throws
    func resetHaltedStateForRejoin() throws -> [String]
    func getRosterCheckpoint(vaultId: String) throws -> (checkpoint: RosterCheckpoint, etag: String?)?
    func saveRosterCheckpoint(
        vaultId: String,
        bucketFingerprint: String,
        checkpoint: RosterCheckpoint,
        rosterEtag: String?
    ) throws
    func getDeviceCursor(vaultId: String, slotId: String) throws -> S3DeviceCursorRecord?
    func listDeviceCursors(vaultId: String) throws -> [S3DeviceCursorRecord]
    func saveObservedManifest(
        vaultId: String,
        slotId: String,
        instanceId: String,
        manifestEtag: String,
        manifestGeneration: Int64,
        manifestDigest: String,
        throughSeq: Int64,
        lastCommitId: String?,
        lastCommitDigest: String?,
        cachedManifestJson: String,
        deviceName: String
    ) throws -> S3DeviceCursorRecord
    func saveObservedFinalCheckpoint(
        vaultId: String,
        slotId: String,
        instanceId: String,
        throughSeq: Int64,
        lastCommitId: String?,
        lastCommitDigest: String?,
        frozenManifestGeneration: Int64?,
        frozenManifestDigest: String?,
        deviceName: String?
    ) throws -> S3DeviceCursorRecord
    func getActiveWal(vaultId: String, slotId: String) throws -> S3OutboxWalRecord?
    func capturePublishSnapshot(
        vaultId: String,
        sinceSeq: Int64,
        publishRole: SyncRole,
        segmentSoftBudgetBytes: Int
    ) throws -> PublishSnapshotBundle
    func acquireWalStagingPins(vaultId: String, walId: String, blobs: [S3RequiredBlobDecl]) throws
    func releaseWalStagingPins(vaultId: String, walId: String) throws
    @discardableResult
    func cleanupOrphanWalStagingPins(vaultId: String) throws -> Int
    func registerPreparedWalAtomic(
        wal: S3OutboxWalRecord,
        blindedKeysBySha: [String: String],
        expectedPushedSeq: Int64,
        expectedManifestGeneration: Int64,
        expectedManifestEtag: String?
    ) throws -> S3OutboxWalRecord
    func updateWalState(walId: String, state: S3WalState) throws
    func confirmWalAtomic(
        wal: S3OutboxWalRecord,
        remoteEtag: String,
        haltReasonAfter: String?
    ) throws -> S3SyncStateRecord
    func extractBlobRefs(from row: SyncRow) throws -> [S3RequiredBlobDecl]
    func activeBlobRefs() throws -> [S3RequiredBlobDecl]
    func applyRemoteSegmentAtomic(
        vaultId: String,
        bucketFingerprint: String,
        slotId: String,
        signerInstanceId: String,
        trustedRole: SyncRole,
        segment: DeviceSegmentPayload,
        commitDigest: String,
        blindedKeyFn: (String) throws -> String,
        restoreMode: Bool
    ) throws -> BatchApplyResult
    func drainDeferredRows(dependsOnFilter: [String: Set<String>]?) throws -> BatchApplyResult
    func getBlobTask(
        vaultId: String,
        bucketFingerprint: String,
        direction: S3BlobDirection,
        partition: BlobPartition,
        plainSha256: String
    ) throws -> S3BlobTaskRecord?
    func listBlobTasks(
        vaultId: String,
        direction: S3BlobDirection?,
        states: [S3BlobTaskState]?
    ) throws -> [S3BlobTaskRecord]
    func updateBlobTask(taskId: String, patch: S3BlobTaskPatch) throws
    func releaseDownloadPinsForBlob(vaultId: String, partition: BlobPartition, plainSha256: String) throws
    func upsertUploadedBlob(
        vaultId: String,
        bucketFingerprint: String,
        partition: BlobPartition,
        plainSha256: String,
        blindedRelKey: String,
        plainSize: Int64,
        ciphertextSize: Int64,
        remoteEtag: String,
        fullVerified: Bool
    ) throws
    func getUploadedBlob(
        vaultId: String,
        bucketFingerprint: String,
        partition: BlobPartition,
        plainSha256: String
    ) throws -> S3UploadedBlobRecord?
    func finalizeBackupVerificationAtomic(
        vaultId: String,
        bucketFingerprint: String,
        mode: BackupVerifyMode,
        startSeq: Int64,
        rosterGeneration: Int64,
        rosterDigest: String,
        activePrimarySlotId: String,
        checkpointKind: String,
        checkpointId: String,
        commitDigest: String,
        slotCheckpointsJson: String,
        recoveryProofKind: S3RecoveryProofKind,
        snapshotBaselineRefJson: String?,
        historySegmentsVerified: Int,
        historyChainComplete: Bool,
        frozenRequiredBlobsDigest: String,
        requiredBlobCount: Int,
        verifiedBlobCount: Int,
        missingBlobCount: Int,
        corruptBlobCount: Int,
        missingBlobsJson: String,
        unconsumedRemoteCommits: Bool,
        remoteDriftedDuringVerify: Bool,
        sideEffectsReport: SideEffectReconcileReport,
        runningSessionsCount: Int,
        failureReason: String?
    ) throws -> (S3BackupVerificationRecord, S3BackupStatus)
    func getLatestBackupVerification(vaultId: String) throws -> S3BackupVerificationRecord?
    func updateBackupStatus(_ status: S3BackupStatus) throws
}
