import Foundation
import LifePrismInfra
import LifePrismShared

public final class DiarySyncAdapter: SqliteSyncTableAdapterProtocol {
    public let tableName: String = "diary"
    public let applyOrder: Int = 10

    public init() {}

    public func openChangesCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String
    ) throws -> SqliteQueryCursor<SyncRow> {
        try db.openCursor(
            """
            SELECT date, content_md, content_hash, word_count, dot_actor, dot_seq, version_json,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM diary
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]
        ) { try SqliteDiaryRepository.mapDiaryRow($0).toSyncRow() }
    }

    public func validateRow(_ row: SyncRow) throws {
        _ = try DiaryEntry.fromSyncRow(row)
    }

    public func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        let repo = SqliteDiaryRepository(db: db)
        let remote = try DiaryEntry.fromSyncRow(row)
        let local = try repo.fetchDiary(date: remote.date)
        let outcome = try mergeDiary(local: local, remote: remote, peerInstanceId: peerInstanceId)

        var mutated = 0
        var generated = 0
        var changed: [String: Set<String>] = [:]

        if outcome.changed {
            let seq = try nextSyncSeq()
            try repo.upsertDiary(try outcome.row.with(syncSeq: seq))
            mutated += 1
            if outcome.row.receivedFromPeer == nil {
                generated += 1
            }
            changed[tableName, default: []].insert(outcome.row.date)
        }
        if let conflict = outcome.conflictCopy {
            if !(try repo.conflictExists(id: conflict.id)) {
                let cseq = try nextSyncSeq()
                try repo.upsertConflict(try conflict.with(receivedFromPeer: .some(nil), syncSeq: cseq))
                mutated += 1
                generated += 1
                changed["diary_conflict_copies", default: []].insert(conflict.id)
            }
        }
        return TableApplyOutcome(
            mutated: mutated,
            generatedLocalMerges: generated,
            changedKeysByTable: changed
        )
    }
}

public final class DiaryConflictSyncAdapter: SqliteSyncTableAdapterProtocol {
    public let tableName: String = "diary_conflict_copies"
    public let applyOrder: Int = 20

    public init() {}

    public func openChangesCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String
    ) throws -> SqliteQueryCursor<SyncRow> {
        try db.openCursor(
            """
            SELECT id, diary_date, content_md, content_hash, source_device, source_updated_at,
                   resolved_at, created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM diary_conflict_copies
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]
        ) { try SqliteDiaryRepository.mapConflictRow($0).toSyncRow() }
    }

    public func validateRow(_ row: SyncRow) throws {
        _ = try DiaryConflictCopy.fromSyncRow(row)
    }

    public func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        let repo = SqliteDiaryRepository(db: db)
        let remoteEntity = try DiaryConflictCopy.fromSyncRow(row)
        let remoteRow = try remoteEntity.toSyncRow()
        let localRow = try repo.fetchConflict(id: remoteEntity.id).map { try $0.toSyncRow() }
        let (mergedRow, changed) = try mergeLwwRow(
            local: localRow,
            remote: remoteRow,
            peerInstanceId: peerInstanceId,
            extraRank: { diaryConflictExtraRank($0) }
        )
        guard changed else { return TableApplyOutcome() }
        let seq = try nextSyncSeq()
        let mergedEntity = try DiaryConflictCopy.fromSyncRow(mergedRow).with(syncSeq: seq)
        try repo.upsertConflict(mergedEntity)
        return TableApplyOutcome(
            mutated: 1,
            generatedLocalMerges: mergedEntity.receivedFromPeer == nil ? 1 : 0,
            changedKeysByTable: [tableName: [mergedEntity.id]]
        )
    }
}
