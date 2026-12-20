import Foundation
import LifePrismShared

/// OCP extension point implemented by each bounded context so `SyncContext` never imports any business context.
public protocol SqliteSyncTableAdapterProtocol: Sendable {
    var tableName: String { get }
    var applyOrder: Int { get }

    func openChangesCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String
    ) throws -> SqliteQueryCursor<SyncRow>

    func validateRow(_ row: SyncRow) throws

    func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome
}

/// OCP extension point for any context whose synced rows reference immutable content-addressed blobs.
public protocol SqliteBlobReferenceProviderProtocol: Sendable {
    func activeBlobSizes(db: SqliteDatabase) throws -> [String: Set<Int64>]
}

/// Post-commit hook invoked after `SqliteSyncStore.applyBatch` commits changes (e.g. installing chat JSONL snapshots).
public protocol SqliteSyncPostHookProtocol: Sendable {
    func onSyncApplied(db: SqliteDatabase, changedKeysByTable: [String: Set<String>]) throws -> Bool
}
