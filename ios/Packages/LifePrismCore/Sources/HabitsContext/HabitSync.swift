import Foundation
import LifePrismShared
import LifePrismInfra

struct Profile: Codable, Equatable {
    var name, icon, cue, minimum, motivation: String
}

struct Plan: Codable, Equatable {
    var level: Int
    var days: [Int]
    var frequency, reason: String
    static let presets = ["daily": Array(1...7), "workdays": Array(1...5), "weekend": [6,7]]
}

struct ChainBody: Codable, Equatable {
    var name, anchor, reminder: String
    var steps: [String]
}

struct HabitDay: Codable { var done: Int }
struct HabitZone: Codable { var zone: String }

func invalid(_ text: String = "习惯记录格式无效") -> SyncCoreError {
    .validation(code: "INVALID_HABIT", detail: text)
}

enum HabitFact {
    case zone(String)
    case profile(String, Profile)
    case plan(String, String, Plan)
    case day(String, String, Bool)
    case chain(String, ChainBody)
    case removed

    init(_ row: SyncRow) throws {
        guard row.table == "habit_facts", row.payloadKeySet == ["body"],
              case .string(let raw) = row.payloadValue(for: "body"), raw.unicodeScalars.count <= 16384 else { throw invalid() }
        let data = Data(raw.utf8)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw invalid() }
        let parts = row.pk.components(separatedBy: ":")
        let decoder = JSONDecoder()
        func decode<T: Codable>(_ type: T.Type, _ keys: Set<String>) throws -> T {
            guard Set(object.keys) == keys else { throw invalid() }
            return try decoder.decode(type, from: data)
        }
        func valid(_ text: String, _ size: Int) -> Bool {
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.unicodeScalars.count <= size
        }
        if row.pk == "zone", row.deletedAt == nil {
            let zone = try decode(HabitZone.self, ["zone"]).zone
            guard TimeZone(identifier: zone) != nil else { throw invalid() }
            self = .zone(zone)
            return
        }
        guard parts.count >= 2, UUID(uuidString: parts[1])?.uuidString.lowercased() == parts[1] else { throw invalid() }
        let id = parts[1]
        if row.deletedAt != nil {
            guard parts.count == 2, ["profile","chain"].contains(parts[0]), object.isEmpty else { throw invalid() }
            self = .removed
            return
        }
        switch (parts[0], parts.count) {
        case ("profile", 2):
            let p = try decode(Profile.self, ["name","icon","cue","minimum","motivation"])
            guard valid(p.name, 80), valid(p.icon, 32), p.minimum.unicodeScalars.count <= 200,
                  p.cue.unicodeScalars.count <= 200, p.motivation.unicodeScalars.count <= 500 else { throw invalid("请检查习惯名称和描述长度") }
            self = .profile(id, p)
        case ("day", 3):
            let mark = try decode(HabitDay.self, ["done"])
            guard (0...1).contains(mark.done) else { throw invalid() }
            self = .day(id, try validateLocalDate(parts[2]), mark.done == 1)
        case ("plan", 3):
            let p = try decode(Plan.self, ["days","level","reason","frequency"])
            guard (0...4).contains(p.level), !p.days.isEmpty, p.days == Set(p.days).sorted(),
                  p.days.allSatisfy({ (1...7).contains($0) }),
                  p.frequency == "custom" || Plan.presets[p.frequency] == p.days,
                  ["create","adjust","pause","resume","restart"].contains(p.reason) else { throw invalid() }
            self = .plan(id, try validateLocalDate(parts[2]), p)
        case ("chain", 2):
            let c = try decode(ChainBody.self, ["name","anchor","reminder","steps"])
            guard valid(c.name, 80), valid(c.anchor, 100), (1...50).contains(c.steps.count),
                  Set(c.steps).count == c.steps.count,
                  c.steps.allSatisfy({ UUID(uuidString: $0)?.uuidString.lowercased() == $0 }),
                  c.reminder.isEmpty || c.reminder.range(of: #"^(?:[01][0-9]|2[0-3]):[0-5][0-9]$"#, options: .regularExpression) != nil
            else { throw invalid("请检查锚点和习惯步骤") }
            self = .chain(id, c)
        default: throw invalid()
        }
    }
}

struct HabitRows {
    let db: SqliteDatabase
    static let columns = "id,body,created_at,updated_at,updated_by,deleted_at,received_from_peer,sync_seq"
    static func row(_ s: SqliteStatement) throws -> SyncRow {
        try SyncRow(table: "habit_facts", pk: s.text(0), payload: [("body", .string(s.text(1)))],
                    createdAt: s.text(2), updatedAt: s.text(3), updatedBy: s.text(4),
                    deletedAt: s.optionalText(5), receivedFromPeer: s.optionalText(6), syncSeq: s.int64(7))
    }
    func fetch(_ key: String) throws -> SyncRow? {
        try db.queryOne("SELECT \(Self.columns) FROM habit_facts WHERE id=?", params: [.text(key)], map: Self.row)
    }
    func store(_ r: SyncRow) throws {
        guard case .string(let body) = r.payloadValue(for: "body") else { throw invalid() }
        try db.execute("""
        INSERT INTO habit_facts(id,body,created_at,updated_at,updated_by,deleted_at,received_from_peer,sync_seq)
        VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET body=excluded.body,created_at=excluded.created_at,
        updated_at=excluded.updated_at,updated_by=excluded.updated_by,deleted_at=excluded.deleted_at,
        received_from_peer=excluded.received_from_peer,sync_seq=excluded.sync_seq
        """, params: [.text(r.pk),.text(body),.text(r.createdAt),.text(r.updatedAt),.text(r.updatedBy),
                      r.deletedAt.map(SqliteValue.text) ?? .null,r.receivedFromPeer.map(SqliteValue.text) ?? .null,.int(r.syncSeq)])
    }
    func write<T: Encodable>(_ key: String, _ body: T, deleting: Bool = false) throws {
        let old = try fetch(key)
        let stamp = try hlcNext(nowUs: db.clock.nowUtcMicros(), prev: old?.updatedAt)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let raw = String(decoding: try encoder.encode(body), as: UTF8.self)
        let row = try SyncRow(table: "habit_facts", pk: key, payload: [("body", .string(raw))],
                              createdAt: old?.createdAt ?? stamp, updatedAt: stamp, updatedBy: db.instanceId,
                              deletedAt: deleting ? stamp : nil, receivedFromPeer: nil, syncSeq: db.nextSyncSeq())
        _ = try HabitFact(row)
        try store(row)
    }
    func delete(_ key: String) throws { try write(key, [String:String](), deleting: true) }
}

public final class HabitSyncAdapter: SqliteSyncTableAdapterProtocol {
    public let tableName = "habit_facts"
    public let applyOrder = 53
    public init() {}
    public func openChangesCursor(db: SqliteDatabase, sinceSeq: Int64, upperSeq: Int64, targetPeerId: String) throws -> SqliteQueryCursor<SyncRow> {
        try db.openCursor("""
        SELECT \(HabitRows.columns) FROM habit_facts WHERE sync_seq > ? AND sync_seq <= ?
        AND (received_from_peer IS NULL OR received_from_peer != ?) ORDER BY sync_seq
        """, params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)], map: HabitRows.row)
    }
    public func validateRow(_ row: SyncRow) throws {
        do { _ = try HabitFact(row) } catch { throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid habit fact") }
    }
    public func applyRow(db: SqliteDatabase, row: SyncRow, peerInstanceId: String, nextSyncSeq: () throws -> Int64) throws -> TableApplyOutcome {
        try validateRow(row)
        let rows = HabitRows(db: db)
        let (merged, changed) = try mergeLwwRow(local: rows.fetch(row.pk), remote: row, peerInstanceId: peerInstanceId)
        guard changed else { return TableApplyOutcome() }
        try rows.store(merged.with(syncSeq: nextSyncSeq()))
        return TableApplyOutcome(mutated: 1, generatedLocalMerges: merged.receivedFromPeer == nil ? 1 : 0,
                                 changedKeysByTable: [tableName: [row.pk]])
    }
}
