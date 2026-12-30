import Foundation
import LifePrismShared

public enum BlobPartition: String, Sendable, Codable, Equatable, Comparable {
    case media
    case sessionSnapshot = "session_snapshot"

    public static func < (lhs: BlobPartition, rhs: BlobPartition) -> Bool {
        utf8LessThan(lhs.rawValue, rhs.rawValue)
    }
}

public enum BlobInstallOutcome: String, Sendable, Equatable {
    case installed
    case deferred
    case obsolete
}

/// Deterministic cross-device blob reference version (NEVER contains local device sync_seq).
public func makeBlobRefVersion(
    ownerTable: String,
    ownerPk: String,
    updatedAt: String,
    updatedBy: String,
    sha256: String,
    sizeBytes: Int64
) -> String {
    "\(ownerTable):\(ownerPk)|\(updatedAt)|\(updatedBy)|\(sha256)|\(sizeBytes)"
}

public struct ActiveBlobRef: Sendable, Equatable, Hashable {
    public let partition: BlobPartition
    public let sha256: String
    public let sizeBytes: Int64
    public let ownerTable: String
    public let ownerPk: String
    public let refVersion: String
    public let localSyncSeq: Int64?

    public init(
        partition: BlobPartition,
        sha256: String,
        sizeBytes: Int64,
        ownerTable: String,
        ownerPk: String,
        refVersion: String,
        localSyncSeq: Int64? = nil
    ) {
        self.partition = partition
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
        self.ownerTable = ownerTable
        self.ownerPk = ownerPk
        self.refVersion = refVersion
        self.localSyncSeq = localSyncSeq
    }
}

public struct AcceptedMobileTypeCreationRecord: Sendable, Equatable, Codable {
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

    public init(
        typePk: String,
        creatorInstanceId: String,
        eventDigest: String,
        acceptedAt: String
    ) {
        self.typePk = typePk
        self.creatorInstanceId = creatorInstanceId
        self.eventDigest = eventDigest
        self.acceptedAt = acceptedAt
    }
}

/// OCP extension point implemented by each bounded context so `SyncContext` never imports any business context.
public protocol SqliteSyncTableAdapterProtocol: Sendable {
    var tableName: String { get }
    var applyOrder: Int { get }
    var outboxPriority: SyncOutboxPriority { get }

    func openChangesCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String
    ) throws -> SqliteQueryCursor<SyncRow>

    func openSnapshotCursor(db: SqliteDatabase) throws -> SqliteQueryCursor<SyncRow>

    func openPublishCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String,
        publishRole: SyncRole
    ) throws -> SqliteQueryCursor<SyncPublishItem>

    func validateRow(_ row: SyncRow) throws

    func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome

    func applyRowWithContext(
        db: SqliteDatabase,
        row: SyncRow,
        context: SyncApplyContext,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome
}

public extension SqliteSyncTableAdapterProtocol {
    var outboxPriority: SyncOutboxPriority { .interactive }

    func openSnapshotCursor(db: SqliteDatabase) throws -> SqliteQueryCursor<SyncRow> {
        try openChangesCursor(
            db: db,
            sinceSeq: -1,
            upperSeq: Int64.max,
            targetPeerId: "__lifeprism_snapshot_export__"
        )
    }

    func openPublishCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String,
        publishRole: SyncRole
    ) throws -> SqliteQueryCursor<SyncPublishItem> {
        _ = publishRole
        return try openChangesCursor(
            db: db,
            sinceSeq: sinceSeq,
            upperSeq: upperSeq,
            targetPeerId: targetPeerId
        ).mapValues { SyncPublishItem(row: $0) }
    }

    func applyRowWithContext(
        db: SqliteDatabase,
        row: SyncRow,
        context: SyncApplyContext,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        try applyRow(
            db: db,
            row: row,
            peerInstanceId: context.channelPeerId,
            nextSyncSeq: nextSyncSeq
        )
    }
}

/// OCP extension point for any context whose synced rows reference immutable content-addressed blobs.
public protocol SqliteBlobReferenceProviderProtocol: Sendable {
    var tableName: String { get }
    var blobPartition: BlobPartition { get }

    func activeBlobSizes(db: SqliteDatabase) throws -> [String: Set<Int64>]
    func activeBlobRefs(db: SqliteDatabase) throws -> [ActiveBlobRef]
    func activeBlobRefsForPks(db: SqliteDatabase, pks: [String]) throws -> [ActiveBlobRef]
    func extractBlobRefs(from row: SyncRow) throws -> [ActiveBlobRef]
}

/// Narrow OCP registry port for `accepted_mobile_type_creations` cross-device segment export/restore.
public protocol SqliteAcceptedCreationRegistryProtocol: Sendable {
    var tableName: String { get }
    func listAcceptedForTypePks(db: SqliteDatabase, typePks: [String]) throws -> [AcceptedMobileTypeCreationRecord]
    func listAllAccepted(db: SqliteDatabase) throws -> [AcceptedMobileTypeCreationRecord]
    func restoreAcceptedInTx(db: SqliteDatabase, records: [AcceptedMobileTypeCreationRecord]) throws
}

/// Post-commit hook invoked after `SqliteSyncStore.applyBatch` commits changes (e.g. installing chat JSONL snapshots).
public protocol SqliteSyncPostHookProtocol: Sendable {
    func onSyncApplied(db: SqliteDatabase, changedKeysByTable: [String: Set<String>]) throws -> Bool
}
