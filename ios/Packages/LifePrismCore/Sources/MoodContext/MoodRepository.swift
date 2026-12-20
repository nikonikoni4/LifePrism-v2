import Foundation
import LifePrismInfra
import LifePrismShared

public final class SqliteMoodRepository: @unchecked Sendable {
    public let db: SqliteDatabase

    public init(db: SqliteDatabase) {
        self.db = db
    }

    // MARK: - Mood Entries

    public func fetchEntry(id: String) throws -> MoodEntry? {
        try db.queryOne(
            """
            SELECT id, score, mood_words_json, factors_json, content, occurred_at,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM mood_entries WHERE id = ?
            """,
            params: [.text(id)]
        ) { try Self.mapEntry($0) }
    }

    public func listEntries(startTime: String? = nil, endTime: String? = nil, includeDeleted: Bool = false) throws -> [MoodEntry] {
        var sql = """
        SELECT id, score, mood_words_json, factors_json, content, occurred_at,
               created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
        FROM mood_entries WHERE 1=1
        """
        var params: [SqliteValue] = []
        if !includeDeleted {
            sql += " AND deleted_at IS NULL"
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
        return try db.queryAll(sql, params: params) { try Self.mapEntry($0) }
    }

    public func upsertEntry(_ entry: MoodEntry) throws {
        try db.execute(
            """
            INSERT INTO mood_entries(
                id, score, mood_words_json, factors_json, content, occurred_at,
                created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                score = excluded.score,
                mood_words_json = excluded.mood_words_json,
                factors_json = excluded.factors_json,
                content = excluded.content,
                occurred_at = excluded.occurred_at,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            params: [
                .text(entry.id),
                .int(entry.score),
                .text(entry.moodWordsJSON),
                .text(entry.factorsJSON),
                .text(entry.content),
                .text(entry.occurredAt),
                .text(entry.createdAt),
                .text(entry.updatedAt),
                .text(entry.updatedBy),
                entry.deletedAt.map { .text($0) } ?? .null,
                entry.receivedFromPeer.map { .text($0) } ?? .null,
                .int(entry.syncSeq),
            ]
        )
    }

    // MARK: - Mood Words

    public func fetchWord(id: String) throws -> MoodWord? {
        try db.queryOne(
            """
            SELECT id, name, icon, color, suggested_score, sort_order,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM mood_words WHERE id = ?
            """,
            params: [.text(id)]
        ) { try Self.mapWord($0) }
    }

    public func countAllWords() throws -> Int64 {
        try db.queryOne("SELECT COUNT(*) FROM mood_words") { $0.int64(0) } ?? 0
    }

    public func listWords(includeDeleted: Bool = false) throws -> [MoodWord] {
        var sql = """
        SELECT id, name, icon, color, suggested_score, sort_order,
               created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
        FROM mood_words
        """
        if !includeDeleted {
            sql += " WHERE deleted_at IS NULL"
        }
        sql += " ORDER BY sort_order ASC, created_at ASC, id ASC"
        return try db.queryAll(sql) { try Self.mapWord($0) }
    }

    public func upsertWord(_ word: MoodWord) throws {
        try db.execute(
            """
            INSERT INTO mood_words(
                id, name, icon, color, suggested_score, sort_order,
                created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                icon = excluded.icon,
                color = excluded.color,
                suggested_score = excluded.suggested_score,
                sort_order = excluded.sort_order,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            params: [
                .text(word.id),
                .text(word.name),
                .text(word.icon),
                .text(word.color),
                .int(word.suggestedScore),
                .int(word.sortOrder),
                .text(word.createdAt),
                .text(word.updatedAt),
                .text(word.updatedBy),
                word.deletedAt.map { .text($0) } ?? .null,
                word.receivedFromPeer.map { .text($0) } ?? .null,
                .int(word.syncSeq),
            ]
        )
    }

    // MARK: - Mood Factors

    public func fetchFactor(id: String) throws -> MoodFactor? {
        try db.queryOne(
            """
            SELECT id, name, sort_order,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM mood_factors WHERE id = ?
            """,
            params: [.text(id)]
        ) { try Self.mapFactor($0) }
    }

    public func countAllFactors() throws -> Int64 {
        try db.queryOne("SELECT COUNT(*) FROM mood_factors") { $0.int64(0) } ?? 0
    }

    public func listFactors(includeDeleted: Bool = false) throws -> [MoodFactor] {
        var sql = """
        SELECT id, name, sort_order,
               created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
        FROM mood_factors
        """
        if !includeDeleted {
            sql += " WHERE deleted_at IS NULL"
        }
        sql += " ORDER BY sort_order ASC, created_at ASC, id ASC"
        return try db.queryAll(sql) { try Self.mapFactor($0) }
    }

    public func upsertFactor(_ factor: MoodFactor) throws {
        try db.execute(
            """
            INSERT INTO mood_factors(
                id, name, sort_order,
                created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                sort_order = excluded.sort_order,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            params: [
                .text(factor.id),
                .text(factor.name),
                .int(factor.sortOrder),
                .text(factor.createdAt),
                .text(factor.updatedAt),
                .text(factor.updatedBy),
                factor.deletedAt.map { .text($0) } ?? .null,
                factor.receivedFromPeer.map { .text($0) } ?? .null,
                .int(factor.syncSeq),
            ]
        )
    }

    // MARK: - Statement Mappers

    public static func mapEntry(_ stmt: SqliteStatement) throws -> MoodEntry {
        try MoodEntry(
            id: stmt.text(0),
            score: stmt.int64(1),
            moodWords: try parseMoodTagsJSON(stmt.text(2), label: "mood_words_json"),
            factors: try parseMoodTagsJSON(stmt.text(3), label: "factors_json"),
            content: stmt.text(4),
            occurredAt: stmt.text(5),
            createdAt: stmt.text(6),
            updatedAt: stmt.text(7),
            updatedBy: stmt.text(8),
            deletedAt: stmt.optionalText(9),
            receivedFromPeer: stmt.optionalText(10),
            syncSeq: stmt.int64(11)
        )
    }

    public static func mapWord(_ stmt: SqliteStatement) throws -> MoodWord {
        try MoodWord(
            id: stmt.text(0),
            name: stmt.text(1),
            icon: stmt.text(2),
            color: stmt.text(3),
            suggestedScore: stmt.int64(4),
            sortOrder: stmt.int64(5),
            createdAt: stmt.text(6),
            updatedAt: stmt.text(7),
            updatedBy: stmt.text(8),
            deletedAt: stmt.optionalText(9),
            receivedFromPeer: stmt.optionalText(10),
            syncSeq: stmt.int64(11)
        )
    }

    public static func mapFactor(_ stmt: SqliteStatement) throws -> MoodFactor {
        try MoodFactor(
            id: stmt.text(0),
            name: stmt.text(1),
            sortOrder: stmt.int64(2),
            createdAt: stmt.text(3),
            updatedAt: stmt.text(4),
            updatedBy: stmt.text(5),
            deletedAt: stmt.optionalText(6),
            receivedFromPeer: stmt.optionalText(7),
            syncSeq: stmt.int64(8)
        )
    }
}
