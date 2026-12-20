import Foundation
import LifePrismInfra
import LifePrismShared

public final class CoreValueSyncAdapter: SqliteSyncTableAdapterProtocol {
    public let tableName: String = "core_values"
    public let applyOrder: Int = 40

    public init() {}

    public func openChangesCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String
    ) throws -> SqliteQueryCursor<SyncRow> {
        try db.openCursor(
            """
            SELECT id, roman, keyword, english, essence, accent, halo_rgb,
                   world_x, world_y, world_z, mobile_x, mobile_y, sort_order,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM core_values
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]
        ) { try SqliteValuesRepository.mapCoreValue($0).toSyncRow() }
    }

    public func validateRow(_ row: SyncRow) throws {
        _ = try CoreValue.fromSyncRow(row)
    }

    public func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        let repo = SqliteValuesRepository(db: db)
        let remote = try CoreValue.fromSyncRow(row)
        let remoteRow = try remote.toSyncRow()
        let localRow = try repo.fetchValue(id: remote.id).map { try $0.toSyncRow() }
        let (mergedRow, changed) = try mergeLwwRow(local: localRow, remote: remoteRow, peerInstanceId: peerInstanceId)
        guard changed else { return TableApplyOutcome() }
        let seq = try nextSyncSeq()
        let saved = try CoreValue.fromSyncRow(mergedRow).with(syncSeq: seq)
        try repo.upsertValue(saved)
        return TableApplyOutcome(
            mutated: 1,
            generatedLocalMerges: saved.receivedFromPeer == nil ? 1 : 0,
            changedKeysByTable: [tableName: [saved.id]]
        )
    }
}

public final class ValueScenarioSyncAdapter: SqliteSyncTableAdapterProtocol {
    public let tableName: String = "value_scenarios"
    public let applyOrder: Int = 42

    public init() {}

    public func openChangesCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String
    ) throws -> SqliteQueryCursor<SyncRow> {
        try db.openCursor(
            """
            SELECT id, value_id, kind, context, commitment, practice, quadrant, sort_order,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM value_scenarios
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]
        ) { try SqliteValuesRepository.mapScenario($0).toSyncRow() }
    }

    public func validateRow(_ row: SyncRow) throws {
        _ = try ValueScenario.fromSyncRow(row)
    }

    public func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        let repo = SqliteValuesRepository(db: db)
        let remote = try ValueScenario.fromSyncRow(row)
        let remoteRow = try remote.toSyncRow()
        let localRow = try repo.fetchScenario(id: remote.id).map { try $0.toSyncRow() }
        let (mergedRow, changed) = try mergeLwwRow(local: localRow, remote: remoteRow, peerInstanceId: peerInstanceId)
        guard changed else { return TableApplyOutcome() }
        let seq = try nextSyncSeq()
        let saved = try ValueScenario.fromSyncRow(mergedRow).with(syncSeq: seq)
        try repo.upsertScenario(saved)
        return TableApplyOutcome(
            mutated: 1,
            generatedLocalMerges: saved.receivedFromPeer == nil ? 1 : 0,
            changedKeysByTable: [tableName: [saved.id]]
        )
    }
}

public final class ValueFilamentSyncAdapter: SqliteSyncTableAdapterProtocol {
    public let tableName: String = "value_filaments"
    public let applyOrder: Int = 44

    public init() {}

    public func openChangesCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String
    ) throws -> SqliteQueryCursor<SyncRow> {
        try db.openCursor(
            """
            SELECT id, from_value_id, to_value_id, tension,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM value_filaments
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]
        ) { try SqliteValuesRepository.mapFilament($0).toSyncRow() }
    }

    public func validateRow(_ row: SyncRow) throws {
        _ = try ValueFilament.fromSyncRow(row)
    }

    public func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        let repo = SqliteValuesRepository(db: db)
        let remote = try ValueFilament.fromSyncRow(row)
        let remoteRow = try remote.toSyncRow()
        let localRow = try repo.fetchFilament(id: remote.id).map { try $0.toSyncRow() }
        let (mergedRow, changed) = try mergeLwwRow(local: localRow, remote: remoteRow, peerInstanceId: peerInstanceId)
        guard changed else { return TableApplyOutcome() }
        let seq = try nextSyncSeq()
        let saved = try ValueFilament.fromSyncRow(mergedRow).with(syncSeq: seq)
        try repo.upsertFilament(saved)
        return TableApplyOutcome(
            mutated: 1,
            generatedLocalMerges: saved.receivedFromPeer == nil ? 1 : 0,
            changedKeysByTable: [tableName: [saved.id]]
        )
    }
}

public final class CommitmentSyncAdapter: SqliteSyncTableAdapterProtocol {
    public let tableName: String = "commitments"
    public let applyOrder: Int = 46

    public init() {}

    public func openChangesCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String
    ) throws -> SqliteQueryCursor<SyncRow> {
        try db.openCursor(
            """
            SELECT id, content, value_label, status, status_note,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM commitments
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]
        ) { try SqliteValuesRepository.mapCommitment($0).toSyncRow() }
    }

    public func validateRow(_ row: SyncRow) throws {
        _ = try Commitment.fromSyncRow(row)
    }

    public func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        let repo = SqliteValuesRepository(db: db)
        let remote = try Commitment.fromSyncRow(row)
        let remoteRow = try remote.toSyncRow()
        let localRow = try repo.fetchCommitment(id: remote.id).map { try $0.toSyncRow() }
        let (mergedRow, changed) = try mergeLwwRow(local: localRow, remote: remoteRow, peerInstanceId: peerInstanceId)
        guard changed else { return TableApplyOutcome() }
        let seq = try nextSyncSeq()
        let saved = try Commitment.fromSyncRow(mergedRow).with(syncSeq: seq)
        try repo.upsertCommitment(saved)
        return TableApplyOutcome(
            mutated: 1,
            generatedLocalMerges: saved.receivedFromPeer == nil ? 1 : 0,
            changedKeysByTable: [tableName: [saved.id]]
        )
    }
}
