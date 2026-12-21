import Foundation
import LifePrismInfra
import LifePrismShared

public final class TimeBlockSyncAdapter: SqliteSyncTableAdapterProtocol {
    public let tableName: String = "time_blocks"
    public let applyOrder: Int = 52

    public init() {}

    public func openChangesCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String
    ) throws -> SqliteQueryCursor<SyncRow> {
        try db.openCursor(
            """
            SELECT id, content, started_at, ended_at, color,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM time_blocks
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]
        ) { try SqliteTimeBlockRepository.mapTimeBlock($0).toSyncRow() }
    }

    public func validateRow(_ row: SyncRow) throws {
        _ = try TimeBlock.fromSyncRow(row)
    }

    public func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        let repo = SqliteTimeBlockRepository(db: db)
        let remote = try TimeBlock.fromSyncRow(row)
        let remoteRow = try remote.toSyncRow()
        let localRow = try repo.fetchBlock(id: remote.id).map { try $0.toSyncRow() }
        let (mergedRow, changed) = try mergeLwwRow(
            local: localRow,
            remote: remoteRow,
            peerInstanceId: peerInstanceId
        )
        guard changed else { return TableApplyOutcome() }
        let seq = try nextSyncSeq()
        let saved = try TimeBlock.fromSyncRow(mergedRow).with(syncSeq: seq)
        try repo.upsertBlock(saved)
        return TableApplyOutcome(
            mutated: 1,
            generatedLocalMerges: saved.receivedFromPeer == nil ? 1 : 0,
            changedKeysByTable: [tableName: [saved.id]]
        )
    }
}
