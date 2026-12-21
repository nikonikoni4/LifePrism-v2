import Foundation
import LifePrismInfra
import LifePrismShared

public final class SqliteTimeBlockRepository: @unchecked Sendable {
    public let db: SqliteDatabase

    public init(db: SqliteDatabase) {
        self.db = db
    }

    public func fetchBlock(id: String) throws -> TimeBlock? {
        try db.queryOne(
            """
            SELECT id, content, started_at, ended_at, color,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM time_blocks
            WHERE id = ?
            """,
            params: [.text(id)]
        ) { try Self.mapTimeBlock($0) }
    }

    public func listOverlapping(startUtc: String, endUtc: String) throws -> [TimeBlock] {
        try db.queryAll(
            """
            SELECT id, content, started_at, ended_at, color,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM time_blocks
            WHERE deleted_at IS NULL
              AND ended_at > ?
              AND started_at < ?
            ORDER BY started_at ASC, id ASC
            """,
            params: [.text(startUtc), .text(endUtc)]
        ) { try Self.mapTimeBlock($0) }
    }

    public func countActive() throws -> Int {
        let count: Int64? = try db.queryOne(
            "SELECT COUNT(*) FROM time_blocks WHERE deleted_at IS NULL"
        ) { $0.int64(0) }
        return Int(count ?? 0)
    }

    public func upsertBlock(_ block: TimeBlock) throws {
        try db.execute(
            """
            INSERT INTO time_blocks (
                id, content, started_at, ended_at, color,
                created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                content = excluded.content,
                started_at = excluded.started_at,
                ended_at = excluded.ended_at,
                color = excluded.color,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            params: [
                .text(block.id),
                .text(block.content),
                .text(block.startedAt),
                .text(block.endedAt),
                .text(block.color),
                .text(block.createdAt),
                .text(block.updatedAt),
                .text(block.updatedBy),
                block.deletedAt.map { .text($0) } ?? .null,
                block.receivedFromPeer.map { .text($0) } ?? .null,
                .int(block.syncSeq),
            ]
        )
    }

    public static func mapTimeBlock(_ stmt: SqliteStatement) throws -> TimeBlock {
        try TimeBlock(
            id: stmt.text(0),
            content: stmt.text(1),
            startedAt: stmt.text(2),
            endedAt: stmt.text(3),
            color: stmt.text(4),
            createdAt: stmt.text(5),
            updatedAt: stmt.text(6),
            updatedBy: stmt.text(7),
            deletedAt: stmt.optionalText(8),
            receivedFromPeer: stmt.optionalText(9),
            syncSeq: stmt.int64(10)
        )
    }
}
