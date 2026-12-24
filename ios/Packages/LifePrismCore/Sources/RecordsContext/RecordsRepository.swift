import Foundation
import LifePrismInfra
import LifePrismShared

public final class SqliteRecordsRepository: @unchecked Sendable {
    public let db: SqliteDatabase

    public init(db: SqliteDatabase) {
        self.db = db
    }

    // MARK: - Custom Record Types (iOS may create new manual types; existing schema edits remain Windows-only; never seed 'quick-note')

    public func fetchType(id: String) throws -> CustomRecordType? {
        try db.queryOne(
            """
            SELECT id, name, description, icon, color, source_kind, archived, sort_order, fields_json,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM custom_record_types WHERE id = ?
            """,
            params: [.text(id)]
        ) { try Self.mapType($0) }
    }

    public func listTypes(includeArchived: Bool = true, includeDeleted: Bool = false) throws -> [CustomRecordType] {
        var sql = """
        SELECT id, name, description, icon, color, source_kind, archived, sort_order, fields_json,
               created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
        FROM custom_record_types WHERE 1=1
        """
        if !includeDeleted { sql += " AND deleted_at IS NULL" }
        if !includeArchived { sql += " AND archived = 0" }
        sql += " ORDER BY sort_order ASC, created_at ASC, id ASC"
        return try db.queryAll(sql) { try Self.mapType($0) }
    }

    public func upsertType(_ type: CustomRecordType) throws {
        try db.execute(
            """
            INSERT INTO custom_record_types(
                id, name, description, icon, color, source_kind, archived, sort_order, fields_json,
                created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                description = excluded.description,
                icon = excluded.icon,
                color = excluded.color,
                source_kind = excluded.source_kind,
                archived = excluded.archived,
                sort_order = excluded.sort_order,
                fields_json = excluded.fields_json,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            params: [
                .text(type.id), .text(type.name), .text(type.description), .text(type.icon),
                .text(type.color), .text(type.sourceKind.rawValue), .int(type.archived ? 1 : 0),
                .int(type.sortOrder), .text(try type.encodeFieldsJSON()),
                .text(type.createdAt), .text(type.updatedAt), .text(type.updatedBy),
                type.deletedAt.map { .text($0) } ?? .null,
                type.receivedFromPeer.map { .text($0) } ?? .null,
                .int(type.syncSeq),
            ]
        )
    }

    // MARK: - Custom Records

    public func fetchRecord(id: String) throws -> CustomRecord? {
        try db.queryOne(
            """
            SELECT id, type_id, source_kind, occurred_at, content_md, value_snapshot, fields_json,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM custom_records WHERE id = ?
            """,
            params: [.text(id)]
        ) { try Self.mapRecord($0) }
    }

    public func listRecords(
        typeId: String? = nil,
        sourceKind: RecordSourceKind? = nil,
        startTime: String? = nil,
        endTime: String? = nil,
        includeDeleted: Bool = false
    ) throws -> [CustomRecord] {
        var sql = """
        SELECT id, type_id, source_kind, occurred_at, content_md, value_snapshot, fields_json,
               created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
        FROM custom_records WHERE 1=1
        """
        var params: [SqliteValue] = []
        if !includeDeleted { sql += " AND deleted_at IS NULL" }
        if let typeId = typeId {
            sql += " AND type_id = ?"
            params.append(.text(typeId))
        }
        if let sourceKind = sourceKind {
            sql += " AND source_kind = ?"
            params.append(.text(sourceKind.rawValue))
        }
        if let start = startTime {
            sql += " AND occurred_at >= ?"
            params.append(.text(start))
        }
        if let end = endTime {
            sql += " AND occurred_at <= ?"
            params.append(.text(end))
        }
        sql += " ORDER BY occurred_at DESC, id DESC"
        return try db.queryAll(sql, params: params) { try Self.mapRecord($0) }
    }

    public func countRecordsByType() throws -> [String: Int] {
        let rows = try db.queryAll(
            "SELECT type_id, COUNT(*) FROM custom_records WHERE deleted_at IS NULL GROUP BY type_id"
        ) { statement in
            (statement.text(0), Int(statement.int64(1)))
        }
        return Dictionary(uniqueKeysWithValues: rows)
    }

    public func hasRecords(before startTime: String) throws -> Bool {
        try db.queryOne(
            "SELECT 1 FROM custom_records WHERE deleted_at IS NULL AND occurred_at < ? LIMIT 1",
            params: [.text(startTime)]
        ) { _ in true } ?? false
    }

    public func upsertRecord(_ record: CustomRecord) throws {
        try db.execute(
            """
            INSERT INTO custom_records(
                id, type_id, source_kind, occurred_at, content_md, value_snapshot, fields_json,
                created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                type_id = excluded.type_id,
                source_kind = excluded.source_kind,
                occurred_at = excluded.occurred_at,
                content_md = excluded.content_md,
                value_snapshot = excluded.value_snapshot,
                fields_json = excluded.fields_json,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            params: [
                .text(record.id), .text(record.typeId), .text(record.sourceKind.rawValue),
                .text(record.occurredAt), .text(record.contentMd), .text(record.valueSnapshot),
                .text(try record.encodeFieldsJSON()),
                .text(record.createdAt), .text(record.updatedAt), .text(record.updatedBy),
                record.deletedAt.map { .text($0) } ?? .null,
                record.receivedFromPeer.map { .text($0) } ?? .null,
                .int(record.syncSeq),
            ]
        )
    }

    public static func mapType(_ stmt: SqliteStatement) throws -> CustomRecordType {
        let row = try SyncRow(
            table: "custom_record_types",
            pk: stmt.text(0),
            payload: [
                ("name", .string(stmt.text(1))),
                ("description", .string(stmt.text(2))),
                ("icon", .string(stmt.text(3))),
                ("color", .string(stmt.text(4))),
                ("source_kind", .string(stmt.text(5))),
                ("archived", .int(stmt.int64(6))),
                ("sort_order", .int(stmt.int64(7))),
                ("fields_json", .string(stmt.text(8))),
            ],
            createdAt: stmt.text(9),
            updatedAt: stmt.text(10),
            updatedBy: stmt.text(11),
            deletedAt: stmt.optionalText(12),
            receivedFromPeer: stmt.optionalText(13),
            syncSeq: stmt.int64(14)
        )
        return try CustomRecordType.fromSyncRow(row)
    }

    public static func mapRecord(_ stmt: SqliteStatement) throws -> CustomRecord {
        let row = try SyncRow(
            table: "custom_records",
            pk: stmt.text(0),
            payload: [
                ("type_id", .string(stmt.text(1))),
                ("source_kind", .string(stmt.text(2))),
                ("occurred_at", .string(stmt.text(3))),
                ("content_md", .string(stmt.text(4))),
                ("value_snapshot", .string(stmt.text(5))),
                ("fields_json", .string(stmt.text(6))),
            ],
            createdAt: stmt.text(7),
            updatedAt: stmt.text(8),
            updatedBy: stmt.text(9),
            deletedAt: stmt.optionalText(10),
            receivedFromPeer: stmt.optionalText(11),
            syncSeq: stmt.int64(12)
        )
        return try CustomRecord.fromSyncRow(row)
    }
}
