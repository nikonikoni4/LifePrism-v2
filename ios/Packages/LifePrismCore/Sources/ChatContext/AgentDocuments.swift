import Foundation
import LifePrismInfra
import LifePrismShared

public struct AgentDocument: Sendable, Equatable, Identifiable {
    public let id: String
    public let text: String
    public let revision: Int64
}

/// Sync only the shared prompt. Historical conflict copies never enter a request.
public final class AgentDocuments: SqliteSyncTableAdapterProtocol, Sendable {
    public let tableName = "agent_documents"
    public let applyOrder = 61
    private let db: SqliteDatabase
    private static let active = "AGENTS.md"
    private static let columns = "id,content_md,version_json,created_at,updated_at,updated_by,deleted_at,received_from_peer,sync_seq"

    public init(db: SqliteDatabase) { self.db = db }

    private static func map(_ stmt: SqliteStatement) throws -> SyncRow {
        try SyncRow(table: "agent_documents", pk: stmt.text(0),
                    payload: [("content_md", .string(stmt.text(1))), ("version_json", .string(stmt.text(2)))],
                    createdAt: stmt.text(3), updatedAt: stmt.text(4), updatedBy: stmt.text(5),
                    deletedAt: stmt.optionalText(6), receivedFromPeer: stmt.optionalText(7), syncSeq: stmt.int64(8))
    }

    private static func fetch(_ db: SqliteDatabase, _ id: String) throws -> SyncRow? {
        try db.queryOne("SELECT \(columns) FROM agent_documents WHERE id=?", params: [.text(id)], map: map)
    }

    private static func store(_ db: SqliteDatabase, _ row: SyncRow) throws {
        let (text, version) = try payload(row)
        try db.execute("""
            INSERT INTO agent_documents (\(columns)) VALUES (?,?,?,?,?,?,NULL,?,?)
            ON CONFLICT(id) DO UPDATE SET content_md=excluded.content_md,version_json=excluded.version_json,
            created_at=excluded.created_at,updated_at=excluded.updated_at,updated_by=excluded.updated_by,
            received_from_peer=excluded.received_from_peer,sync_seq=excluded.sync_seq
            """, params: [.text(row.pk), .text(text), .text(version.toJSONString()), .text(row.createdAt),
                          .text(row.updatedAt), .text(row.updatedBy), row.receivedFromPeer.map(SqliteValue.text) ?? .null,
                          .int(row.syncSeq)])
    }

    private static func payload(_ row: SyncRow) throws -> (String, VersionVector) {
        guard row.table == "agent_documents", row.deletedAt == nil, row.payloadKeySet == ["content_md", "version_json"],
              case .string(let text) = row.payloadValue(for: "content_md"),
              case .string(let raw) = row.payloadValue(for: "version_json"),
              row.pk == active || row.pk == sha256Hex(text),
              !text.utf8.contains(0), !text.utf8.contains(13), text.unicodeScalars.count <= 32768,
              let version = try? VersionVector.fromJSONString(raw), utf8Equal(version.toJSONString(), raw),
              version.counter(for: row.updatedBy) > 0 else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid agent document")
        }
        return (text, version)
    }

    public func current() throws -> AgentDocument {
        guard let row = try Self.fetch(db, Self.active) else {
            return AgentDocument(id: Self.active, text: "", revision: 0)
        }
        return AgentDocument(id: row.pk, text: try Self.payload(row).0, revision: row.syncSeq)
    }

    public func conflicts() throws -> [AgentDocument] {
        try db.queryAll("SELECT id,content_md,sync_seq FROM agent_documents WHERE id<>? ORDER BY updated_at DESC",
                        params: [.text(Self.active)]) {
            AgentDocument(id: $0.text(0), text: $0.text(1), revision: $0.int64(2))
        }
    }

    @discardableResult
    public func save(_ raw: String, expected: Int64) throws -> AgentDocument {
        let text = normalizeLF(raw)
        guard !text.utf8.contains(0), text.unicodeScalars.count <= 32768 else {
            throw SyncCoreError.validation(code: "INVALID_AGENT_DOCUMENT", detail: "自定义提示词不能含空字节或超过 32768 个字符。")
        }
        return try db.inTransaction {
            let previous = try Self.fetch(db, Self.active)
            guard (previous?.syncSeq ?? 0) == expected else {
                throw SyncCoreError.conflict(code: "AGENT_DOCUMENT_CHANGED", detail: "自定义提示词已更新，请重新核对。")
            }
            let (old, version) = try previous.map(Self.payload) ?? ("", VersionVector.empty)
            if utf8Equal(text, old) { return try current() }
            let next = try version.incrementing(actor: db.instanceId)
            let stamp = try hlcNext(nowUs: db.clock.nowUtcMicros(), prev: previous?.updatedAt)
            let row = try SyncRow(table: tableName, pk: Self.active,
                                  payload: [("content_md", .string(text)), ("version_json", .string(next.toJSONString()))],
                                  createdAt: previous?.createdAt ?? stamp, updatedAt: stamp,
                                  updatedBy: db.instanceId, syncSeq: db.nextSyncSeq())
            try Self.store(db, row)
            return AgentDocument(id: row.pk, text: text, revision: row.syncSeq)
        }
    }

    public func validateRow(_ row: SyncRow) throws { _ = try Self.payload(row) }

    public func openChangesCursor(db: SqliteDatabase, sinceSeq: Int64, upperSeq: Int64,
                                  targetPeerId: String) throws -> SqliteQueryCursor<SyncRow> {
        try db.openCursor("""
            SELECT \(Self.columns) FROM agent_documents WHERE sync_seq>? AND sync_seq<=?
              AND (received_from_peer IS NULL OR received_from_peer!=?) ORDER BY sync_seq
            """, params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]) { try Self.map($0) }
    }

    public func applyRow(db: SqliteDatabase, row: SyncRow, peerInstanceId: String,
                         nextSyncSeq: () throws -> Int64) throws -> TableApplyOutcome {
        let (incoming, b) = try Self.payload(row)
        let local = try Self.fetch(db, row.pk)
        var (winner, changed) = try mergeLwwRow(local: local, remote: row, peerInstanceId: peerInstanceId)
        var keys = Set<String>()
        var generated = 0
        if row.pk == Self.active, let local {
            let (existing, a) = try Self.payload(local)
            let (text, version) = try Self.payload(winner)
            if !a.isLessThanOrEqual(to: b), !b.isLessThanOrEqual(to: a), !utf8Equal(existing, incoming) {
                let loser = utf8Equal(text, incoming) ? local : row
                let id = sha256Hex(try Self.payload(loser).0)
                if try Self.fetch(db, id) == nil {
                    let copy = try SyncRow(table: tableName, pk: id, payload: loser.payloadEntries.map { ($0.key, $0.value) },
                                           createdAt: loser.createdAt, updatedAt: loser.updatedAt, updatedBy: loser.updatedBy,
                                           syncSeq: nextSyncSeq())
                    try Self.store(db, copy)
                    keys.insert(id)
                    generated += 1
                }
            }
            let joined = a.merging(b)
            if version != joined {
                winner = try winner.with(payload: [("content_md", .string(text)), ("version_json", .string(joined.toJSONString()))],
                                         receivedFromPeer: .some(nil))
                changed = true
            }
        }
        if changed {
            try Self.store(db, winner.with(syncSeq: nextSyncSeq()))
            keys.insert(row.pk)
            if winner.receivedFromPeer == nil { generated += 1 }
        }
        if keys.isEmpty { return TableApplyOutcome() }
        return TableApplyOutcome(mutated: keys.count, generatedLocalMerges: generated, changedKeysByTable: [tableName: keys])
    }
}
