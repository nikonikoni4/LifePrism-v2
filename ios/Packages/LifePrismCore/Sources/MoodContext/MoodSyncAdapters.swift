import Foundation
import LifePrismInfra
import LifePrismShared

public final class MoodEntrySyncAdapter: SqliteSyncTableAdapterProtocol {
    public let tableName: String = "mood_entries"
    public let applyOrder: Int = 30

    public init() {}

    public func openChangesCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String
    ) throws -> SqliteQueryCursor<SyncRow> {
        try db.openCursor(
            """
            SELECT id, score, mood_words_json, factors_json, content, occurred_at,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM mood_entries
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]
        ) { try SqliteMoodRepository.mapEntry($0).toSyncRow() }
    }

    public func validateRow(_ row: SyncRow) throws {
        _ = try MoodEntry.fromSyncRow(row)
    }

    public func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        let repo = SqliteMoodRepository(db: db)
        let remote = try MoodEntry.fromSyncRow(row)
        let remoteRow = try remote.toSyncRow()
        let localRow = try repo.fetchEntry(id: remote.id).map { try $0.toSyncRow() }
        let (mergedRow, changed) = try mergeLwwRow(local: localRow, remote: remoteRow, peerInstanceId: peerInstanceId)
        guard changed else { return TableApplyOutcome() }
        let seq = try nextSyncSeq()
        let saved = try MoodEntry.fromSyncRow(mergedRow).with(syncSeq: seq)
        try repo.upsertEntry(saved)
        return TableApplyOutcome(
            mutated: 1,
            generatedLocalMerges: saved.receivedFromPeer == nil ? 1 : 0,
            changedKeysByTable: [tableName: [saved.id]]
        )
    }
}

public final class MoodWordSyncAdapter: SqliteSyncTableAdapterProtocol {
    public let tableName: String = "mood_words"
    public let applyOrder: Int = 31

    public init() {}

    public func openChangesCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String
    ) throws -> SqliteQueryCursor<SyncRow> {
        try db.openCursor(
            """
            SELECT id, name, icon, color, suggested_score, sort_order,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM mood_words
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]
        ) { try SqliteMoodRepository.mapWord($0).toSyncRow() }
    }

    public func validateRow(_ row: SyncRow) throws {
        _ = try MoodWord.fromSyncRow(row)
    }

    public func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        let repo = SqliteMoodRepository(db: db)
        let remote = try MoodWord.fromSyncRow(row)
        let remoteRow = try remote.toSyncRow()
        let localRow = try repo.fetchWord(id: remote.id).map { try $0.toSyncRow() }
        let (mergedRow, changed) = try mergeLwwRow(local: localRow, remote: remoteRow, peerInstanceId: peerInstanceId)
        guard changed else { return TableApplyOutcome() }
        let seq = try nextSyncSeq()
        let saved = try MoodWord.fromSyncRow(mergedRow).with(syncSeq: seq)
        try repo.upsertWord(saved)
        return TableApplyOutcome(
            mutated: 1,
            generatedLocalMerges: saved.receivedFromPeer == nil ? 1 : 0,
            changedKeysByTable: [tableName: [saved.id]]
        )
    }
}

public final class MoodFactorSyncAdapter: SqliteSyncTableAdapterProtocol {
    public let tableName: String = "mood_factors"
    public let applyOrder: Int = 32

    public init() {}

    public func openChangesCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String
    ) throws -> SqliteQueryCursor<SyncRow> {
        try db.openCursor(
            """
            SELECT id, name, sort_order,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM mood_factors
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]
        ) { try SqliteMoodRepository.mapFactor($0).toSyncRow() }
    }

    public func validateRow(_ row: SyncRow) throws {
        _ = try MoodFactor.fromSyncRow(row)
    }

    public func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        let repo = SqliteMoodRepository(db: db)
        let remote = try MoodFactor.fromSyncRow(row)
        let remoteRow = try remote.toSyncRow()
        let localRow = try repo.fetchFactor(id: remote.id).map { try $0.toSyncRow() }
        let (mergedRow, changed) = try mergeLwwRow(local: localRow, remote: remoteRow, peerInstanceId: peerInstanceId)
        guard changed else { return TableApplyOutcome() }
        let seq = try nextSyncSeq()
        let saved = try MoodFactor.fromSyncRow(mergedRow).with(syncSeq: seq)
        try repo.upsertFactor(saved)
        return TableApplyOutcome(
            mutated: 1,
            generatedLocalMerges: saved.receivedFromPeer == nil ? 1 : 0,
            changedKeysByTable: [tableName: [saved.id]]
        )
    }
}
