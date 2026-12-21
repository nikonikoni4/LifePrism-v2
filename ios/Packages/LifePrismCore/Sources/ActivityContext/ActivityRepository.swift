import Foundation
import LifePrismInfra
import LifePrismShared

public final class SqliteActivityRepository: @unchecked Sendable {
    public let db: SqliteDatabase

    public init(db: SqliteDatabase) {
        self.db = db
    }

    public func fetchWindowActivity(id: String) throws -> WindowActivity? {
        try db.queryOne(
            """
            SELECT id, app, title, started_at, ended_at,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM window_activity WHERE id = ?
            """,
            params: [.text(id)]
        ) { try Self.mapWindowActivity($0) }
    }

    public func listOverlappingActivity(startUtc: String, endUtc: String) throws -> [WindowActivity] {
        try db.queryAll(
            """
            SELECT id, app, title, started_at, ended_at,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM window_activity
            WHERE deleted_at IS NULL AND ended_at > ? AND started_at < ?
            ORDER BY started_at ASC, id ASC
            """,
            params: [.text(startUtc), .text(endUtc)]
        ) { try Self.mapWindowActivity($0) }
    }

    public func hasAnyWindowActivity() throws -> Bool {
        let marker: Int64? = try db.queryOne(
            "SELECT 1 FROM window_activity WHERE deleted_at IS NULL LIMIT 1"
        ) { $0.int64(0) }
        return marker != nil
    }

    public func upsertWindowActivity(_ item: WindowActivity) throws {
        try db.execute(
            """
            INSERT INTO window_activity(
                id, app, title, started_at, ended_at,
                created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                app = excluded.app,
                title = excluded.title,
                started_at = excluded.started_at,
                ended_at = excluded.ended_at,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            params: [
                .text(item.id), .text(item.app), .text(item.title),
                .text(item.startedAt), .text(item.endedAt),
                .text(item.createdAt), .text(item.updatedAt), .text(item.updatedBy),
                item.deletedAt.map { .text($0) } ?? .null,
                item.receivedFromPeer.map { .text($0) } ?? .null,
                .int(item.syncSeq),
            ]
        )
    }

    public func fetchCategory(id: String) throws -> ActivityCategory? {
        try db.queryOne(
            """
            SELECT id, parent_id, name, color,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM activity_categories WHERE id = ?
            """,
            params: [.text(id)]
        ) { try Self.mapCategory($0) }
    }

    /// Deterministic ordering matching Windows `ActivityReview.categories()` (`created_at ASC, id ASC`).
    /// iOS NEVER locally seeds `activity_categories`.
    public func listCategories(includeDeleted: Bool = false) throws -> [ActivityCategory] {
        var sql = """
        SELECT id, parent_id, name, color,
               created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
        FROM activity_categories
        """
        if !includeDeleted { sql += " WHERE deleted_at IS NULL" }
        sql += " ORDER BY created_at ASC, id ASC"
        return try db.queryAll(sql) { try Self.mapCategory($0) }
    }

    public func upsertCategory(_ cat: ActivityCategory) throws {
        try db.execute(
            """
            INSERT INTO activity_categories(
                id, parent_id, name, color,
                created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                parent_id = excluded.parent_id,
                name = excluded.name,
                color = excluded.color,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            params: [
                .text(cat.id), cat.parentId.map { .text($0) } ?? .null,
                .text(cat.name), .text(cat.color),
                .text(cat.createdAt), .text(cat.updatedAt), .text(cat.updatedBy),
                cat.deletedAt.map { .text($0) } ?? .null,
                cat.receivedFromPeer.map { .text($0) } ?? .null,
                .int(cat.syncSeq),
            ]
        )
    }

    public func fetchLabel(id: String) throws -> ActivityLabel? {
        try db.queryOne(
            """
            SELECT id, category_id, subcategory_id, source,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM activity_labels WHERE id = ?
            """,
            params: [.text(id)]
        ) { try Self.mapLabel($0) }
    }

    public func listActiveLabels() throws -> [ActivityLabel] {
        try db.queryAll(
            """
            SELECT id, category_id, subcategory_id, source,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM activity_labels
            WHERE deleted_at IS NULL
            """
        ) { try Self.mapLabel($0) }
    }

    public func upsertLabel(_ label: ActivityLabel) throws {
        try db.execute(
            """
            INSERT INTO activity_labels(
                id, category_id, subcategory_id, source,
                created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                category_id = excluded.category_id,
                subcategory_id = excluded.subcategory_id,
                source = excluded.source,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            params: [
                .text(label.id), .text(label.categoryId),
                label.subcategoryId.map { .text($0) } ?? .null,
                .text(label.source.rawValue),
                .text(label.createdAt), .text(label.updatedAt), .text(label.updatedBy),
                label.deletedAt.map { .text($0) } ?? .null,
                label.receivedFromPeer.map { .text($0) } ?? .null,
                .int(label.syncSeq),
            ]
        )
    }

    public static func mapWindowActivity(_ stmt: SqliteStatement) throws -> WindowActivity {
        try WindowActivity(
            id: stmt.text(0),
            app: stmt.text(1),
            title: stmt.text(2),
            startedAt: stmt.text(3),
            endedAt: stmt.text(4),
            createdAt: stmt.text(5),
            updatedAt: stmt.text(6),
            updatedBy: stmt.text(7),
            deletedAt: stmt.optionalText(8),
            receivedFromPeer: stmt.optionalText(9),
            syncSeq: stmt.int64(10)
        )
    }

    public static func mapCategory(_ stmt: SqliteStatement) throws -> ActivityCategory {
        try ActivityCategory(
            id: stmt.text(0),
            parentId: stmt.optionalText(1),
            name: stmt.text(2),
            color: stmt.text(3),
            createdAt: stmt.text(4),
            updatedAt: stmt.text(5),
            updatedBy: stmt.text(6),
            deletedAt: stmt.optionalText(7),
            receivedFromPeer: stmt.optionalText(8),
            syncSeq: stmt.int64(9)
        )
    }

    public static func mapLabel(_ stmt: SqliteStatement) throws -> ActivityLabel {
        guard let source = ActivityLabelSource(rawValue: stmt.text(3)) else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_ACTIVITY_LABEL", detail: "Unknown activity_labels.source")
        }
        return try ActivityLabel(
            id: stmt.text(0),
            categoryId: stmt.text(1),
            subcategoryId: stmt.optionalText(2),
            source: source,
            createdAt: stmt.text(4),
            updatedAt: stmt.text(5),
            updatedBy: stmt.text(6),
            deletedAt: stmt.optionalText(7),
            receivedFromPeer: stmt.optionalText(8),
            syncSeq: stmt.int64(9)
        )
    }
}
