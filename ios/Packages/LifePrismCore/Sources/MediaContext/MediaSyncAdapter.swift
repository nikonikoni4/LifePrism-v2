import Foundation
import LifePrismInfra
import LifePrismShared

public final class MediaSyncAdapter: SqliteSyncTableAdapterProtocol, SqliteBlobReferenceProviderProtocol {
    public let tableName: String = "media_attachments"
    public let applyOrder: Int = 50

    public init() {}

    public func openChangesCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String
    ) throws -> SqliteQueryCursor<SyncRow> {
        try db.openCursor(
            """
            SELECT id, owner_type, owner_id, sha256, media_kind, ext, mime_type, size_bytes,
                   sort_order, transcript_text, created_at, updated_at, updated_by, deleted_at,
                   received_from_peer, sync_seq
            FROM media_attachments
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]
        ) { try SqliteMediaRepository.mapRow($0).toSyncRow() }
    }

    public func validateRow(_ row: SyncRow) throws {
        _ = try MediaAttachment.fromSyncRow(row)
    }

    public func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        let repo = SqliteMediaRepository(db: db)
        let remoteEntity = try MediaAttachment.fromSyncRow(row)
        let remoteRow = try remoteEntity.toSyncRow()
        let localRow = try repo.fetch(id: remoteEntity.id).map { try $0.toSyncRow() }
        let (mergedRow, changed) = try mergeLwwRow(
            local: localRow,
            remote: remoteRow,
            peerInstanceId: peerInstanceId
        )
        guard changed else { return TableApplyOutcome() }
        let seq = try nextSyncSeq()
        let mergedEntity = try MediaAttachment.fromSyncRow(mergedRow).with(syncSeq: seq)
        try repo.upsert(mergedEntity)
        return TableApplyOutcome(
            mutated: 1,
            generatedLocalMerges: mergedEntity.receivedFromPeer == nil ? 1 : 0,
            changedKeysByTable: [tableName: [mergedEntity.id]]
        )
    }

    public func activeBlobSizes(db: SqliteDatabase) throws -> [String: Set<Int64>] {
        let pairs: [(String, Int64)] = try db.queryAll(
            """
            SELECT DISTINCT sha256, size_bytes
            FROM media_attachments
            WHERE deleted_at IS NULL
            ORDER BY sha256 ASC, size_bytes ASC
            """
        ) { stmt in
            (try validateSha256(stmt.text(0)), stmt.int64(1))
        }
        var grouped: [String: Set<Int64>] = [:]
        for (sha, size) in pairs {
            grouped[sha, default: []].insert(size)
        }
        return grouped
    }
}
