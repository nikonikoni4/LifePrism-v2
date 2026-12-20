import Foundation
import LifePrismInfra
import LifePrismShared

public final class SqliteValuesRepository: @unchecked Sendable {
    public let db: SqliteDatabase

    public init(db: SqliteDatabase) {
        self.db = db
    }

    // MARK: - Core Values

    public func countAllValues() throws -> Int64 {
        try db.queryOne("SELECT COUNT(*) FROM core_values") { $0.int64(0) } ?? 0
    }

    public func fetchValue(id: String) throws -> CoreValue? {
        try db.queryOne(
            """
            SELECT id, roman, keyword, english, essence, accent, halo_rgb,
                   world_x, world_y, world_z, mobile_x, mobile_y, sort_order,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM core_values WHERE id = ?
            """,
            params: [.text(id)]
        ) { try Self.mapCoreValue($0) }
    }

    public func listValues(includeDeleted: Bool = false) throws -> [CoreValue] {
        var sql = """
        SELECT id, roman, keyword, english, essence, accent, halo_rgb,
               world_x, world_y, world_z, mobile_x, mobile_y, sort_order,
               created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
        FROM core_values
        """
        if !includeDeleted { sql += " WHERE deleted_at IS NULL" }
        sql += " ORDER BY sort_order ASC, created_at ASC, id ASC"
        return try db.queryAll(sql) { try Self.mapCoreValue($0) }
    }

    public func upsertValue(_ value: CoreValue) throws {
        try db.execute(
            """
            INSERT INTO core_values(
                id, roman, keyword, english, essence, accent, halo_rgb,
                world_x, world_y, world_z, mobile_x, mobile_y, sort_order,
                created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                roman = excluded.roman,
                keyword = excluded.keyword,
                english = excluded.english,
                essence = excluded.essence,
                accent = excluded.accent,
                halo_rgb = excluded.halo_rgb,
                world_x = excluded.world_x,
                world_y = excluded.world_y,
                world_z = excluded.world_z,
                mobile_x = excluded.mobile_x,
                mobile_y = excluded.mobile_y,
                sort_order = excluded.sort_order,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            params: [
                .text(value.id), .text(value.roman), .text(value.keyword), .text(value.english),
                .text(value.essence), .text(value.accent), .text(value.haloRgb),
                .double(value.worldX), .double(value.worldY), .double(value.worldZ),
                .double(value.mobileX), .double(value.mobileY), .int(value.sortOrder),
                .text(value.createdAt), .text(value.updatedAt), .text(value.updatedBy),
                value.deletedAt.map { .text($0) } ?? .null,
                value.receivedFromPeer.map { .text($0) } ?? .null,
                .int(value.syncSeq),
            ]
        )
    }

    // MARK: - Value Scenarios

    public func fetchScenario(id: String) throws -> ValueScenario? {
        try db.queryOne(
            """
            SELECT id, value_id, kind, context, commitment, practice, quadrant, sort_order,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM value_scenarios WHERE id = ?
            """,
            params: [.text(id)]
        ) { try Self.mapScenario($0) }
    }

    public func listScenarios(valueId: String? = nil, includeDeleted: Bool = false) throws -> [ValueScenario] {
        var sql = """
        SELECT id, value_id, kind, context, commitment, practice, quadrant, sort_order,
               created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
        FROM value_scenarios WHERE 1=1
        """
        var params: [SqliteValue] = []
        if !includeDeleted { sql += " AND deleted_at IS NULL" }
        if let valueId = valueId {
            sql += " AND value_id = ?"
            params.append(.text(valueId))
        }
        sql += " ORDER BY sort_order ASC, created_at ASC, id ASC"
        return try db.queryAll(sql, params: params) { try Self.mapScenario($0) }
    }

    public func upsertScenario(_ sc: ValueScenario) throws {
        try db.execute(
            """
            INSERT INTO value_scenarios(
                id, value_id, kind, context, commitment, practice, quadrant, sort_order,
                created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                value_id = excluded.value_id,
                kind = excluded.kind,
                context = excluded.context,
                commitment = excluded.commitment,
                practice = excluded.practice,
                quadrant = excluded.quadrant,
                sort_order = excluded.sort_order,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            params: [
                .text(sc.id), .text(sc.valueId), .text(sc.kind.rawValue),
                .text(sc.context), .text(sc.commitment), .text(sc.practice),
                .int(sc.quadrant), .int(sc.sortOrder),
                .text(sc.createdAt), .text(sc.updatedAt), .text(sc.updatedBy),
                sc.deletedAt.map { .text($0) } ?? .null,
                sc.receivedFromPeer.map { .text($0) } ?? .null,
                .int(sc.syncSeq),
            ]
        )
    }

    // MARK: - Value Filaments

    public func fetchFilament(id: String) throws -> ValueFilament? {
        try db.queryOne(
            """
            SELECT id, from_value_id, to_value_id, tension,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM value_filaments WHERE id = ?
            """,
            params: [.text(id)]
        ) { try Self.mapFilament($0) }
    }

    public func listFilaments(includeDeleted: Bool = false) throws -> [ValueFilament] {
        var sql = """
        SELECT id, from_value_id, to_value_id, tension,
               created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
        FROM value_filaments
        """
        if !includeDeleted { sql += " WHERE deleted_at IS NULL" }
        sql += " ORDER BY created_at ASC, id ASC"
        return try db.queryAll(sql) { try Self.mapFilament($0) }
    }

    public func upsertFilament(_ fil: ValueFilament) throws {
        try db.execute(
            """
            INSERT INTO value_filaments(
                id, from_value_id, to_value_id, tension,
                created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                from_value_id = excluded.from_value_id,
                to_value_id = excluded.to_value_id,
                tension = excluded.tension,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            params: [
                .text(fil.id), .text(fil.fromValueId), .text(fil.toValueId), .double(fil.tension),
                .text(fil.createdAt), .text(fil.updatedAt), .text(fil.updatedBy),
                fil.deletedAt.map { .text($0) } ?? .null,
                fil.receivedFromPeer.map { .text($0) } ?? .null,
                .int(fil.syncSeq),
            ]
        )
    }

    // MARK: - Commitments

    public func fetchCommitment(id: String) throws -> Commitment? {
        try db.queryOne(
            """
            SELECT id, content, value_label, status, status_note,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM commitments WHERE id = ?
            """,
            params: [.text(id)]
        ) { try Self.mapCommitment($0) }
    }

    public func listCommitments(status: CommitmentStatus? = nil, includeDeleted: Bool = false) throws -> [Commitment] {
        var sql = """
        SELECT id, content, value_label, status, status_note,
               created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
        FROM commitments WHERE 1=1
        """
        var params: [SqliteValue] = []
        if !includeDeleted { sql += " AND deleted_at IS NULL" }
        if let status = status {
            sql += " AND status = ?"
            params.append(.text(status.rawValue))
        }
        sql += " ORDER BY updated_at DESC, id DESC"
        return try db.queryAll(sql, params: params) { try Self.mapCommitment($0) }
    }

    public func upsertCommitment(_ cmt: Commitment) throws {
        try db.execute(
            """
            INSERT INTO commitments(
                id, content, value_label, status, status_note,
                created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                content = excluded.content,
                value_label = excluded.value_label,
                status = excluded.status,
                status_note = excluded.status_note,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            params: [
                .text(cmt.id), .text(cmt.content), .text(cmt.valueLabel),
                .text(cmt.status.rawValue), .text(cmt.statusNote),
                .text(cmt.createdAt), .text(cmt.updatedAt), .text(cmt.updatedBy),
                cmt.deletedAt.map { .text($0) } ?? .null,
                cmt.receivedFromPeer.map { .text($0) } ?? .null,
                .int(cmt.syncSeq),
            ]
        )
    }

    // MARK: - Row Mappers

    public static func mapCoreValue(_ stmt: SqliteStatement) throws -> CoreValue {
        try CoreValue(
            id: stmt.text(0),
            roman: stmt.text(1),
            keyword: stmt.text(2),
            english: stmt.text(3),
            essence: stmt.text(4),
            accent: stmt.text(5),
            haloRgb: stmt.text(6),
            worldX: stmt.double(7),
            worldY: stmt.double(8),
            worldZ: stmt.double(9),
            mobileX: stmt.double(10),
            mobileY: stmt.double(11),
            sortOrder: stmt.int64(12),
            createdAt: stmt.text(13),
            updatedAt: stmt.text(14),
            updatedBy: stmt.text(15),
            deletedAt: stmt.optionalText(16),
            receivedFromPeer: stmt.optionalText(17),
            syncSeq: stmt.int64(18)
        )
    }

    public static func mapScenario(_ stmt: SqliteStatement) throws -> ValueScenario {
        guard let kind = ScenarioKind(rawValue: stmt.text(2)) else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SCENARIO_KIND", detail: "Invalid scenario kind in SQLite")
        }
        return try ValueScenario(
            id: stmt.text(0),
            valueId: stmt.text(1),
            kind: kind,
            context: stmt.text(3),
            commitment: stmt.text(4),
            practice: stmt.text(5),
            quadrant: stmt.int64(6),
            sortOrder: stmt.int64(7),
            createdAt: stmt.text(8),
            updatedAt: stmt.text(9),
            updatedBy: stmt.text(10),
            deletedAt: stmt.optionalText(11),
            receivedFromPeer: stmt.optionalText(12),
            syncSeq: stmt.int64(13)
        )
    }

    public static func mapFilament(_ stmt: SqliteStatement) throws -> ValueFilament {
        try ValueFilament(
            id: stmt.text(0),
            fromValueId: stmt.text(1),
            toValueId: stmt.text(2),
            tension: stmt.double(3),
            createdAt: stmt.text(4),
            updatedAt: stmt.text(5),
            updatedBy: stmt.text(6),
            deletedAt: stmt.optionalText(7),
            receivedFromPeer: stmt.optionalText(8),
            syncSeq: stmt.int64(9)
        )
    }

    public static func mapCommitment(_ stmt: SqliteStatement) throws -> Commitment {
        guard let status = CommitmentStatus(rawValue: stmt.text(3)) else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_COMMITMENT_STATUS", detail: "Invalid commitment status in SQLite")
        }
        return try Commitment(
            id: stmt.text(0),
            content: stmt.text(1),
            valueLabel: stmt.text(2),
            status: status,
            statusNote: stmt.text(4),
            createdAt: stmt.text(5),
            updatedAt: stmt.text(6),
            updatedBy: stmt.text(7),
            deletedAt: stmt.optionalText(8),
            receivedFromPeer: stmt.optionalText(9),
            syncSeq: stmt.int64(10)
        )
    }
}
