import Foundation
import LifePrismInfra
import LifePrismShared

public final class SqliteDiaryRepository: @unchecked Sendable {
    public let db: SqliteDatabase

    public init(db: SqliteDatabase) {
        self.db = db
    }

    public func fetchDiary(date: String) throws -> DiaryEntry? {
        try db.queryOne(
            """
            SELECT date, content_md, content_hash, word_count, dot_actor, dot_seq, version_json,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM diary WHERE date = ?
            """,
            params: [.text(try validateLocalDate(date))]
        ) { try Self.mapDiaryRow($0) }
    }

    public func listActiveDiaries() throws -> [DiaryEntry] {
        try db.queryAll(
            """
            SELECT date, content_md, content_hash, word_count, dot_actor, dot_seq, version_json,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM diary
            WHERE deleted_at IS NULL
            ORDER BY date DESC
            """
        ) { try Self.mapDiaryRow($0) }
    }

    public func listActiveDiaries(startDate: String, endDate: String) throws -> [DiaryEntry] {
        try db.queryAll(
            """
            SELECT date, content_md, content_hash, word_count, dot_actor, dot_seq, version_json,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM diary
            WHERE deleted_at IS NULL AND date >= ? AND date <= ?
            ORDER BY date DESC
            """,
            params: [.text(try validateLocalDate(startDate)), .text(try validateLocalDate(endDate))]
        ) { try Self.mapDiaryRow($0) }
    }

    public func upsertDiary(_ row: DiaryEntry) throws {
        try db.execute(
            """
            INSERT INTO diary(
                date, content_md, content_hash, word_count, dot_actor, dot_seq, version_json,
                created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(date) DO UPDATE SET
                content_md = excluded.content_md,
                content_hash = excluded.content_hash,
                word_count = excluded.word_count,
                dot_actor = excluded.dot_actor,
                dot_seq = excluded.dot_seq,
                version_json = excluded.version_json,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            params: [
                .text(row.date),
                .text(row.contentMd),
                .text(row.contentHash),
                .int(row.wordCount),
                .text(row.dotActor),
                .int(row.dotSeq),
                .text(row.vv.toJSONString()),
                .text(row.createdAt),
                .text(row.updatedAt),
                .text(row.updatedBy),
                row.deletedAt.map { .text($0) } ?? .null,
                row.receivedFromPeer.map { .text($0) } ?? .null,
                .int(row.syncSeq),
            ]
        )
    }

    public func fetchConflict(id: String) throws -> DiaryConflictCopy? {
        try db.queryOne(
            """
            SELECT id, diary_date, content_md, content_hash, source_device, source_updated_at,
                   resolved_at, created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM diary_conflict_copies WHERE id = ?
            """,
            params: [.text(id)]
        ) { try Self.mapConflictRow($0) }
    }

    public func conflictExists(id: String) throws -> Bool {
        try db.queryOne(
            "SELECT 1 FROM diary_conflict_copies WHERE id = ?",
            params: [.text(id)]
        ) { _ in true } ?? false
    }

    public func listConflicts(diaryDate: String? = nil, includeResolved: Bool = false) throws -> [DiaryConflictCopy] {
        var sql = """
        SELECT id, diary_date, content_md, content_hash, source_device, source_updated_at,
               resolved_at, created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
        FROM diary_conflict_copies
        WHERE deleted_at IS NULL
        """
        var params: [SqliteValue] = []
        if let diaryDate = diaryDate {
            sql += " AND diary_date = ?"
            params.append(.text(try validateLocalDate(diaryDate)))
        }
        if !includeResolved {
            sql += " AND resolved_at IS NULL"
        }
        sql += " ORDER BY diary_date DESC, source_updated_at DESC"
        return try db.queryAll(sql, params: params) { try Self.mapConflictRow($0) }
    }

    public func upsertConflict(_ row: DiaryConflictCopy) throws {
        try db.execute(
            """
            INSERT INTO diary_conflict_copies(
                id, diary_date, content_md, content_hash, source_device, source_updated_at,
                resolved_at, created_at, updated_at, updated_by, deleted_at,
                received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                diary_date = excluded.diary_date,
                content_md = excluded.content_md,
                content_hash = excluded.content_hash,
                source_device = excluded.source_device,
                source_updated_at = excluded.source_updated_at,
                resolved_at = excluded.resolved_at,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            params: [
                .text(row.id),
                .text(row.diaryDate),
                .text(row.contentMd),
                .text(row.contentHash),
                .text(row.sourceDevice),
                .text(row.sourceUpdatedAt),
                row.resolvedAt.map { .text($0) } ?? .null,
                .text(row.createdAt),
                .text(row.updatedAt),
                .text(row.updatedBy),
                row.deletedAt.map { .text($0) } ?? .null,
                row.receivedFromPeer.map { .text($0) } ?? .null,
                .int(row.syncSeq),
            ]
        )
    }

    public static func mapDiaryRow(_ stmt: SqliteStatement) throws -> DiaryEntry {
        try DiaryEntry(
            date: stmt.text(0),
            contentMd: stmt.text(1),
            contentHash: stmt.text(2),
            wordCount: stmt.int64(3),
            dotActor: stmt.text(4),
            dotSeq: stmt.int64(5),
            vv: try VersionVector.fromJSONString(stmt.text(6)),
            createdAt: stmt.text(7),
            updatedAt: stmt.text(8),
            updatedBy: stmt.text(9),
            deletedAt: stmt.optionalText(10),
            receivedFromPeer: stmt.optionalText(11),
            syncSeq: stmt.int64(12)
        )
    }

    public static func mapConflictRow(_ stmt: SqliteStatement) throws -> DiaryConflictCopy {
        try DiaryConflictCopy(
            id: stmt.text(0),
            diaryDate: stmt.text(1),
            contentMd: stmt.text(2),
            contentHash: stmt.text(3),
            sourceDevice: stmt.text(4),
            sourceUpdatedAt: stmt.text(5),
            resolvedAt: stmt.optionalText(6),
            createdAt: stmt.text(7),
            updatedAt: stmt.text(8),
            updatedBy: stmt.text(9),
            deletedAt: stmt.optionalText(10),
            receivedFromPeer: stmt.optionalText(11),
            syncSeq: stmt.int64(12)
        )
    }
}
