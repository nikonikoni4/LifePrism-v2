import Foundation
import LifePrismInfra
import LifePrismShared

public final class WindowActivitySyncAdapter: SqliteSyncTableAdapterProtocol {
    public let tableName: String = "window_activity"
    public let applyOrder: Int = 49
    public let outboxPriority: SyncOutboxPriority = .backgroundActivity

    public init() {}

    public func openChangesCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String
    ) throws -> SqliteQueryCursor<SyncRow> {
        try db.openCursor(
            """
            SELECT id, app, title, started_at, ended_at,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM window_activity
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]
        ) { try SqliteActivityRepository.mapWindowActivity($0).toSyncRow() }
    }

    public func openPublishCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String,
        publishRole: SyncRole
    ) throws -> SqliteQueryCursor<SyncPublishItem> {
        if publishRole == .mobileClient {
            return .empty()
        }
        return try openChangesCursor(
            db: db,
            sinceSeq: sinceSeq,
            upperSeq: upperSeq,
            targetPeerId: targetPeerId
        ).mapValues { SyncPublishItem(row: $0) }
    }

    public func validateRow(_ row: SyncRow) throws {
        _ = try WindowActivity.fromSyncRow(row)
    }

    public func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        let ctx = try SyncApplyContext.forLanPull(
            peerInstanceId: peerInstanceId,
            trustedRole: .windowsPrimary
        )
        return try applyRowWithContext(db: db, row: row, context: ctx, nextSyncSeq: nextSyncSeq)
    }

    public func applyRowWithContext(
        db: SqliteDatabase,
        row: SyncRow,
        context: SyncApplyContext,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        guard context.trustedRole == .windowsPrimary else {
            throw SyncCoreError.validation(
                code: "WINDOWS_ONLY_TABLE",
                detail: "窗口活动仅允许在 Windows 修改"
            )
        }
        let repo = SqliteActivityRepository(db: db)
        let remote = try WindowActivity.fromSyncRow(row)
        let remoteRow = try remote.toSyncRow()
        let localRow = try repo.fetchWindowActivity(id: remote.id).map { try $0.toSyncRow() }
        let (mergedRow, changed) = try mergeLwwRow(
            local: localRow,
            remote: remoteRow,
            peerInstanceId: context.channelPeerId
        )
        guard changed else { return TableApplyOutcome() }
        let seq = try nextSyncSeq()
        let saved = try WindowActivity.fromSyncRow(mergedRow).with(syncSeq: seq)
        try repo.upsertWindowActivity(saved)
        return TableApplyOutcome(
            mutated: 1,
            generatedLocalMerges: saved.receivedFromPeer == nil ? 1 : 0,
            changedKeysByTable: [tableName: [saved.id]]
        )
    }
}

public final class ActivityCategorySyncAdapter: SqliteSyncTableAdapterProtocol {
    public let tableName: String = "activity_categories"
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
            SELECT id, parent_id, name, color,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM activity_categories
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]
        ) { try SqliteActivityRepository.mapCategory($0).toSyncRow() }
    }

    public func openPublishCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String,
        publishRole: SyncRole
    ) throws -> SqliteQueryCursor<SyncPublishItem> {
        if publishRole == .mobileClient {
            return .empty()
        }
        return try openChangesCursor(
            db: db,
            sinceSeq: sinceSeq,
            upperSeq: upperSeq,
            targetPeerId: targetPeerId
        ).mapValues { SyncPublishItem(row: $0) }
    }

    public func validateRow(_ row: SyncRow) throws {
        _ = try ActivityCategory.fromSyncRow(row)
    }

    public func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        let ctx = try SyncApplyContext.forLanPull(
            peerInstanceId: peerInstanceId,
            trustedRole: .windowsPrimary
        )
        return try applyRowWithContext(db: db, row: row, context: ctx, nextSyncSeq: nextSyncSeq)
    }

    public func applyRowWithContext(
        db: SqliteDatabase,
        row: SyncRow,
        context: SyncApplyContext,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        guard context.trustedRole == .windowsPrimary else {
            throw SyncCoreError.validation(
                code: "WINDOWS_ONLY_TABLE",
                detail: "活动分类仅允许在 Windows 修改"
            )
        }
        let repo = SqliteActivityRepository(db: db)
        let remote = try ActivityCategory.fromSyncRow(row)
        let remoteRow = try remote.toSyncRow()
        let localRow = try repo.fetchCategory(id: remote.id).map { try $0.toSyncRow() }
        let (mergedRow, changed) = try mergeLwwRow(
            local: localRow,
            remote: remoteRow,
            peerInstanceId: context.channelPeerId
        )
        guard changed else { return TableApplyOutcome() }
        let seq = try nextSyncSeq()
        let saved = try ActivityCategory.fromSyncRow(mergedRow).with(syncSeq: seq)
        try repo.upsertCategory(saved)
        return TableApplyOutcome(
            mutated: 1,
            generatedLocalMerges: saved.receivedFromPeer == nil ? 1 : 0,
            changedKeysByTable: [tableName: [saved.id]]
        )
    }
}

public final class ActivityLabelSyncAdapter: SqliteSyncTableAdapterProtocol {
    public let tableName: String = "activity_labels"
    public let applyOrder: Int = 51

    public init() {}

    public func openChangesCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String
    ) throws -> SqliteQueryCursor<SyncRow> {
        try db.openCursor(
            """
            SELECT id, category_id, subcategory_id, source,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM activity_labels
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]
        ) { try SqliteActivityRepository.mapLabel($0).toSyncRow() }
    }

    public func openPublishCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String,
        publishRole: SyncRole
    ) throws -> SqliteQueryCursor<SyncPublishItem> {
        if publishRole == .mobileClient {
            return .empty()
        }
        return try openChangesCursor(
            db: db,
            sinceSeq: sinceSeq,
            upperSeq: upperSeq,
            targetPeerId: targetPeerId
        ).mapValues { SyncPublishItem(row: $0) }
    }

    public func validateRow(_ row: SyncRow) throws {
        _ = try ActivityLabel.fromSyncRow(row)
    }

    public func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        let ctx = try SyncApplyContext.forLanPull(
            peerInstanceId: peerInstanceId,
            trustedRole: .windowsPrimary
        )
        return try applyRowWithContext(db: db, row: row, context: ctx, nextSyncSeq: nextSyncSeq)
    }

    public func applyRowWithContext(
        db: SqliteDatabase,
        row: SyncRow,
        context: SyncApplyContext,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        guard context.trustedRole == .windowsPrimary else {
            throw SyncCoreError.validation(
                code: "WINDOWS_ONLY_TABLE",
                detail: "活动分类仅允许在 Windows 修改"
            )
        }
        let repo = SqliteActivityRepository(db: db)
        let remote = try ActivityLabel.fromSyncRow(row)
        let remoteRow = try remote.toSyncRow()
        let localRow = try repo.fetchLabel(id: remote.id).map { try $0.toSyncRow() }
        let (mergedRow, changed) = try mergeLwwRow(
            local: localRow,
            remote: remoteRow,
            peerInstanceId: context.channelPeerId
        )
        guard changed else { return TableApplyOutcome() }
        let seq = try nextSyncSeq()
        let saved = try ActivityLabel.fromSyncRow(mergedRow).with(syncSeq: seq)
        try repo.upsertLabel(saved)
        return TableApplyOutcome(
            mutated: 1,
            generatedLocalMerges: saved.receivedFromPeer == nil ? 1 : 0,
            changedKeysByTable: [tableName: [saved.id]]
        )
    }
}
