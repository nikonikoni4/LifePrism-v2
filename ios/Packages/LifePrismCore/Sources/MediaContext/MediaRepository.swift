import Foundation
import LifePrismInfra
import LifePrismShared

public final class SqliteMediaRepository: @unchecked Sendable {
    public let db: SqliteDatabase

    public init(db: SqliteDatabase) {
        self.db = db
    }

    public func fetch(id: String) throws -> MediaAttachment? {
        try db.queryOne(
            """
            SELECT id, owner_type, owner_id, sha256, media_kind, ext, mime_type, size_bytes,
                   sort_order, transcript_text, created_at, updated_at, updated_by, deleted_at,
                   received_from_peer, sync_seq
            FROM media_attachments WHERE id = ?
            """,
            params: [.text(id)]
        ) { try Self.mapRow($0) }
    }

    public func listActive(
        ownerType: String,
        ownerId: String? = nil,
        ownerIds: [String]? = nil
    ) throws -> [MediaAttachment] {
        if let ownerIds, ownerIds.isEmpty { return [] }
        if let ownerIds, ownerIds.count > 900 {
            return try stride(from: 0, to: ownerIds.count, by: 900).reduce(into: []) { result, start in
                let end = min(start + 900, ownerIds.count)
                result += try listActive(ownerType: ownerType, ownerIds: Array(ownerIds[start..<end]))
            }
        }
        var params: [SqliteValue] = [.text(ownerType)]
        var ownerFilter = ""
        if let ownerId {
            params.append(.text(ownerId))
            ownerFilter = "AND owner_id = ?"
        } else if let ownerIds {
            let placeholders = Array(repeating: "?", count: ownerIds.count).joined(separator: ",")
            ownerFilter = "AND owner_id IN (\(placeholders))"
            params.append(contentsOf: ownerIds.map { .text($0) })
        }
        return try db.queryAll(
            """
            SELECT id, owner_type, owner_id, sha256, media_kind, ext, mime_type, size_bytes,
                   sort_order, transcript_text, created_at, updated_at, updated_by, deleted_at,
                   received_from_peer, sync_seq
            FROM media_attachments
            WHERE deleted_at IS NULL AND owner_type = ? \(ownerFilter)
            ORDER BY sort_order ASC, created_at ASC, id ASC
            """,
            params: params
        ) { try Self.mapRow($0) }
    }

    public func upsert(_ item: MediaAttachment) throws {
        try db.execute(
            """
            INSERT INTO media_attachments(
                id, owner_type, owner_id, sha256, media_kind, ext, mime_type, size_bytes,
                sort_order, transcript_text, created_at, updated_at, updated_by, deleted_at,
                received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                owner_type = excluded.owner_type,
                owner_id = excluded.owner_id,
                sha256 = excluded.sha256,
                media_kind = excluded.media_kind,
                ext = excluded.ext,
                mime_type = excluded.mime_type,
                size_bytes = excluded.size_bytes,
                sort_order = excluded.sort_order,
                transcript_text = excluded.transcript_text,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            params: [
                .text(item.id),
                .text(item.ownerType),
                .text(item.ownerId),
                .text(item.sha256),
                .text(item.mediaKind.rawValue),
                .text(item.ext),
                .text(item.mimeType),
                .int(item.sizeBytes),
                .int(item.sortOrder),
                item.transcriptText.map { .text($0) } ?? .null,
                .text(item.createdAt),
                .text(item.updatedAt),
                .text(item.updatedBy),
                item.deletedAt.map { .text($0) } ?? .null,
                item.receivedFromPeer.map { .text($0) } ?? .null,
                .int(item.syncSeq),
            ]
        )
    }

    public static func mapRow(_ stmt: SqliteStatement) throws -> MediaAttachment {
        guard let kind = MediaKind(rawValue: stmt.text(4)) else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_MEDIA_KIND", detail: "Unknown media_kind in SQLite")
        }
        return try MediaAttachment(
            id: stmt.text(0),
            ownerType: stmt.text(1),
            ownerId: stmt.text(2),
            sha256: stmt.text(3),
            mediaKind: kind,
            ext: stmt.text(5),
            mimeType: stmt.text(6),
            sizeBytes: stmt.int64(7),
            sortOrder: stmt.int64(8),
            transcriptText: stmt.optionalText(9),
            createdAt: stmt.text(10),
            updatedAt: stmt.text(11),
            updatedBy: stmt.text(12),
            deletedAt: stmt.optionalText(13),
            receivedFromPeer: stmt.optionalText(14),
            syncSeq: stmt.int64(15)
        )
    }
}
