import Foundation
import LifePrismInfra
import LifePrismShared

public final class ChatSessionSyncAdapter: SqliteSyncTableAdapterProtocol, SqliteBlobReferenceProviderProtocol {
    public let tableName: String = "chat_session_files"
    public let blobPartition: BlobPartition = .sessionSnapshot
    public let applyOrder: Int = 60
    public let maxBlobBytes: Int64

    public init(maxBlobBytes: Int64 = SyncProtocolConstants.defaultMaxBlobBytes) {
        self.maxBlobBytes = maxBlobBytes
    }

    public static func fetchManifest(db: SqliteDatabase, sid: String) throws -> SyncRow? {
        try db.queryOne(
            """
            SELECT id, trace_id, sha256, size_bytes, format_version,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM chat_session_files WHERE id = ?
            """,
            params: [.text(sid)]
        ) { try mapRow($0) }
    }

    public static func saveManifest(db: SqliteDatabase, row: SyncRow) throws {
        guard case .string(let traceId) = row.payloadValue(for: "trace_id"),
              case .string(let sha256) = row.payloadValue(for: "sha256"),
              case .int(let sizeBytes) = row.payloadValue(for: "size_bytes"),
              case .int(let formatVersion) = row.payloadValue(for: "format_version")
        else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid chat_session_files payload")
        }
        try db.execute(
            """
            INSERT INTO chat_session_files(
                id, trace_id, sha256, size_bytes, format_version,
                created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                trace_id = excluded.trace_id,
                sha256 = excluded.sha256,
                size_bytes = excluded.size_bytes,
                format_version = excluded.format_version,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            params: [
                .text(row.pk), .text(traceId), .text(sha256), .int(sizeBytes), .int(formatVersion),
                .text(row.createdAt), .text(row.updatedAt), .text(row.updatedBy),
                row.deletedAt.map { .text($0) } ?? .null,
                row.receivedFromPeer.map { .text($0) } ?? .null,
                .int(row.syncSeq),
            ]
        )
    }

    public static func mapRow(_ stmt: SqliteStatement) throws -> SyncRow {
        try SyncRow(
            table: "chat_session_files",
            pk: stmt.text(0),
            payload: [
                ("format_version", .int(stmt.int64(4))),
                ("sha256", .string(stmt.text(2))),
                ("size_bytes", .int(stmt.int64(3))),
                ("trace_id", .string(stmt.text(1))),
            ],
            createdAt: stmt.text(5),
            updatedAt: stmt.text(6),
            updatedBy: stmt.text(7),
            deletedAt: stmt.optionalText(8),
            receivedFromPeer: stmt.optionalText(9),
            syncSeq: stmt.int64(10)
        )
    }

    public func openChangesCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String
    ) throws -> SqliteQueryCursor<SyncRow> {
        try db.openCursor(
            """
            SELECT id, trace_id, sha256, size_bytes, format_version,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM chat_session_files
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]
        ) { try Self.mapRow($0) }
    }

    private static let expectedKeys: Set<String> = ["trace_id", "sha256", "size_bytes", "format_version"]

    public func validateRow(_ row: SyncRow) throws {
        guard utf8Equal(row.table, tableName), row.payloadKeySet == Self.expectedKeys else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "chat_session_files schema mismatch")
        }
        if !utf8Equal(row.pk, defaultChatSessionId) {
            _ = try validateCanonicalLowercaseUUID(row.pk, code: "INVALID_SYNC_ROW")
        }
        guard case .string(let traceId) = row.payloadValue(for: "trace_id"),
              case .string(let rawSha) = row.payloadValue(for: "sha256"),
              case .int(let sizeBytes) = row.payloadValue(for: "size_bytes"),
              case .int(let formatVersion) = row.payloadValue(for: "format_version")
        else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid scalar types in chat_session_files")
        }
        _ = try validateCanonicalLowercaseUUID(traceId, code: "INVALID_SYNC_ROW")
        _ = try validateSha256(rawSha, code: "INVALID_SYNC_ROW")
        guard sizeBytes > 0 && sizeBytes <= maxBlobBytes && formatVersion == 1 else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid size_bytes or format_version in chat_session_files")
        }
    }

    public func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        try validateRow(row)
        let local = try Self.fetchManifest(db: db, sid: row.pk)
        let (winner, changed) = try mergeLwwRow(local: local, remote: row, peerInstanceId: peerInstanceId)
        guard changed else { return TableApplyOutcome() }
        let seq = try nextSyncSeq()
        try Self.saveManifest(db: db, row: try winner.with(syncSeq: seq))
        return TableApplyOutcome(
            mutated: 1,
            generatedLocalMerges: winner.receivedFromPeer == nil ? 1 : 0,
            changedKeysByTable: [tableName: [row.pk]]
        )
    }

    public func activeBlobSizes(db: SqliteDatabase) throws -> [String: Set<Int64>] {
        let pairs: [(String, Int64)] = try db.queryAll(
            """
            SELECT DISTINCT sha256, size_bytes
            FROM chat_session_files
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

    public func activeBlobRefs(db: SqliteDatabase) throws -> [ActiveBlobRef] {
        try db.queryAll(
            """
            SELECT id, sha256, size_bytes, updated_at, updated_by, sync_seq
            FROM chat_session_files
            WHERE deleted_at IS NULL
            ORDER BY id ASC
            """
        ) { stmt in
            let pk = stmt.text(0)
            let sha = try validateSha256(stmt.text(1))
            let size = stmt.int64(2)
            let updatedAt = stmt.text(3)
            let updatedBy = stmt.text(4)
            let seq = stmt.int64(5)
            return ActiveBlobRef(
                partition: .sessionSnapshot,
                sha256: sha,
                sizeBytes: size,
                ownerTable: tableName,
                ownerPk: pk,
                refVersion: makeBlobRefVersion(
                    ownerTable: tableName,
                    ownerPk: pk,
                    updatedAt: updatedAt,
                    updatedBy: updatedBy,
                    sha256: sha,
                    sizeBytes: size
                ),
                localSyncSeq: seq
            )
        }
    }

    public func activeBlobRefsForPks(db: SqliteDatabase, pks: [String]) throws -> [ActiveBlobRef] {
        let sorted = Array(Set(pks)).sorted(by: utf8LessThan)
        guard !sorted.isEmpty else { return [] }
        var out: [ActiveBlobRef] = []
        var idx = 0
        while idx < sorted.count {
            let end = min(idx + 500, sorted.count)
            let chunk = Array(sorted[idx..<end])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let rows: [ActiveBlobRef] = try db.queryAll(
                """
                SELECT id, sha256, size_bytes, updated_at, updated_by, sync_seq
                FROM chat_session_files
                WHERE deleted_at IS NULL AND id IN (\(placeholders))
                ORDER BY id ASC
                """,
                params: chunk.map { .text($0) }
            ) { stmt in
                let pk = stmt.text(0)
                let sha = try validateSha256(stmt.text(1))
                let size = stmt.int64(2)
                let updatedAt = stmt.text(3)
                let updatedBy = stmt.text(4)
                let seq = stmt.int64(5)
                return ActiveBlobRef(
                    partition: .sessionSnapshot,
                    sha256: sha,
                    sizeBytes: size,
                    ownerTable: tableName,
                    ownerPk: pk,
                    refVersion: makeBlobRefVersion(
                        ownerTable: tableName,
                        ownerPk: pk,
                        updatedAt: updatedAt,
                        updatedBy: updatedBy,
                        sha256: sha,
                        sizeBytes: size
                    ),
                    localSyncSeq: seq
                )
            }
            out.append(contentsOf: rows)
            idx = end
        }
        return out
    }

    public func extractBlobRefs(from row: SyncRow) throws -> [ActiveBlobRef] {
        guard utf8Equal(row.table, tableName), !row.isDeleted else { return [] }
        guard case .string(let rawSha) = row.payloadValue(for: "sha256"),
              case .int(let size) = row.payloadValue(for: "size_bytes"),
              size > 0
        else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid chat_session_files blob fields")
        }
        let sha = try validateSha256(rawSha, code: "INVALID_SYNC_ROW")
        return [
            ActiveBlobRef(
                partition: .sessionSnapshot,
                sha256: sha,
                sizeBytes: size,
                ownerTable: tableName,
                ownerPk: row.pk,
                refVersion: makeBlobRefVersion(
                    ownerTable: tableName,
                    ownerPk: row.pk,
                    updatedAt: row.updatedAt,
                    updatedBy: row.updatedBy,
                    sha256: sha,
                    sizeBytes: size
                ),
                localSyncSeq: row.syncSeq > 0 ? row.syncSeq : nil
            ),
        ]
    }
}
