import Foundation
import LifePrismInfra
import LifePrismShared

public final class CustomRecordTypeSyncAdapter: SqliteSyncTableAdapterProtocol {
    public let tableName: String = "custom_record_types"
    public let applyOrder: Int = 47

    public init() {}

    public func openChangesCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String
    ) throws -> SqliteQueryCursor<SyncRow> {
        try db.openCursor(
            """
            SELECT id, name, description, icon, color, source_kind, archived, sort_order, fields_json,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM custom_record_types
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]
        ) { try SqliteRecordsRepository.mapType($0).toSyncRow() }
    }

    public func validateRow(_ row: SyncRow) throws {
        _ = try CustomRecordType.fromSyncRow(row)
    }

    public func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        let repo = SqliteRecordsRepository(db: db)
        let remote = try CustomRecordType.fromSyncRow(row)
        let remoteRow = try remote.toSyncRow()
        let localRow = try repo.fetchType(id: remote.id).map { try $0.toSyncRow() }
        let (mergedRow, changed) = try mergeLwwRow(local: localRow, remote: remoteRow, peerInstanceId: peerInstanceId)
        guard changed else { return TableApplyOutcome() }
        let seq = try nextSyncSeq()
        let saved = try CustomRecordType.fromSyncRow(mergedRow).with(syncSeq: seq)
        try repo.upsertType(saved)
        return TableApplyOutcome(
            mutated: 1,
            generatedLocalMerges: saved.receivedFromPeer == nil ? 1 : 0,
            changedKeysByTable: [tableName: [saved.id]]
        )
    }
}

public final class CustomRecordSyncAdapter: SqliteSyncTableAdapterProtocol {
    public let tableName: String = "custom_records"
    public let applyOrder: Int = 48

    public init() {}

    public func openChangesCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String
    ) throws -> SqliteQueryCursor<SyncRow> {
        try db.openCursor(
            """
            SELECT id, type_id, source_kind, occurred_at, content_md, value_snapshot, fields_json,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM custom_records
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]
        ) { try SqliteRecordsRepository.mapRecord($0).toSyncRow() }
    }

    public func validateRow(_ row: SyncRow) throws {
        _ = try CustomRecord.fromSyncRow(row)
    }

    public func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        let repo = SqliteRecordsRepository(db: db)
        let remote = try CustomRecord.fromSyncRow(row)
        // Re-encode through domain model so fields_json is guaranteed canonical RFC 8785 JCS.
        let remoteRow = try remote.toSyncRow()
        let localRow = try repo.fetchRecord(id: remote.id).map { try $0.toSyncRow() }
        let (mergedRow, changed) = try mergeLwwRow(local: localRow, remote: remoteRow, peerInstanceId: peerInstanceId)
        guard changed else { return TableApplyOutcome() }
        let seq = try nextSyncSeq()
        let saved = try CustomRecord.fromSyncRow(mergedRow).with(syncSeq: seq)
        try repo.upsertRecord(saved)
        return TableApplyOutcome(
            mutated: 1,
            generatedLocalMerges: saved.receivedFromPeer == nil ? 1 : 0,
            changedKeysByTable: [tableName: [saved.id]]
        )
    }
}
