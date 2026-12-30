import Foundation
import LifePrismInfra
import LifePrismShared

private struct StoredCreationRowWire: Codable {
    let table: String
    let pk: String
    let payload: [String: SyncScalar]
    let createdAt: String
    let updatedAt: String
    let updatedBy: String
    let deletedAt: String?
    let receivedFromPeer: String?
    let syncSeq: Int64

    enum CodingKeys: String, CodingKey {
        case table
        case pk
        case payload
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case updatedBy = "updated_by"
        case deletedAt = "deleted_at"
        case receivedFromPeer = "received_from_peer"
        case syncSeq = "sync_seq"
    }

    init(from row: SyncRow) {
        self.table = row.table
        self.pk = row.pk
        var dict: [String: SyncScalar] = [:]
        for entry in row.payloadEntries {
            dict[entry.key] = entry.value
        }
        self.payload = dict
        self.createdAt = row.createdAt
        self.updatedAt = row.updatedAt
        self.updatedBy = row.updatedBy
        self.deletedAt = nil
        self.receivedFromPeer = nil
        self.syncSeq = row.syncSeq
    }

    func toSyncRow(originalSyncSeq: Int64) throws -> SyncRow {
        try SyncRow(
            table: "custom_record_types",
            pk: pk,
            payloadDict: payload,
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: nil,
            receivedFromPeer: nil,
            syncSeq: originalSyncSeq
        )
    }
}

private func serializeCreationRow(_ row: SyncRow) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
    let data = try encoder.encode(StoredCreationRowWire(from: row))
    guard let str = String(data: data, encoding: .utf8) else {
        throw SyncCoreError.dataIntegrity(code: "INVALID_UTF8", detail: "Failed to encode creation row JSON")
    }
    return str
}

private func deserializeCreationRow(_ rawJson: String, originalSyncSeq: Int64) throws -> SyncRow {
    guard let data = rawJson.data(using: .utf8) else {
        throw SyncCoreError.dataIntegrity(code: "INVALID_JSON", detail: "Invalid UTF-8 in mobile_type_creations")
    }
    let decoded = try JSONDecoder().decode(StoredCreationRowWire.self, from: data)
    return try decoded.toSyncRow(originalSyncSeq: originalSyncSeq)
}

/// Persists an immutable mobile type creation event & proof inside the active transaction.
@discardableResult
public func recordMobileTypeCreation(
    db: SqliteDatabase,
    type: CustomRecordType
) throws -> MobileTypeCreationProof {
    let row = try type.toSyncRow()
    guard row.syncSeq >= 1, !row.isDeleted else {
        throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid mobile type creation row")
    }
    let digest = try computeMobileTypeCreationDigest(row)
    let rawJson = try serializeCreationRow(row)
    try db.execute(
        """
        INSERT INTO mobile_type_creations
        (type_pk, creator_instance_id, original_sync_seq, original_row_json, event_digest, created_at)
        VALUES (?, ?, ?, ?, ?, ?)
        """,
        params: [
            .text(row.pk),
            .text(row.updatedBy),
            .int(row.syncSeq),
            .text(rawJson),
            .text(digest),
            .text(row.createdAt),
        ]
    )
    return try MobileTypeCreationProof(
        typePk: row.pk,
        creatorInstanceId: row.updatedBy,
        eventDigest: digest
    )
}

/// One-time idempotent startup backfill for legacy locally created iOS custom_record_types.
/// Runs AFTER migrations and `db.instanceId` initialization, BEFORE `SyncEngine` starts.
@discardableResult
public func backfillMobileTypeCreations(db: SqliteDatabase) throws -> Int {
    let metaKey = "mobile_type_creations_backfill_v1"
    let alreadyDone: Bool = try db.inRead {
        try db.getMeta(metaKey) != nil
    }
    if alreadyDone { return 0 }

    let localId = db.instanceId
    return try db.inTransaction {
        if try db.getMeta(metaKey) != nil { return 0 }
        let rows = try db.queryAll(
            """
            SELECT id, name, description, icon, color, source_kind, archived, sort_order, fields_json,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM custom_record_types
            WHERE source_kind = 'manual'
              AND id != 'quick-note'
              AND archived = 0
              AND deleted_at IS NULL
              AND created_at = updated_at
              AND received_from_peer IS NULL
              AND updated_by = ?
              AND sync_seq >= 1
            """,
            params: [.text(localId)]
        ) { try SqliteRecordsRepository.mapType($0) }

        var inserted = 0
        for item in rows {
            guard (try? validateCanonicalUUIDv7(item.id)) != nil else { continue }
            guard item.fields.allSatisfy(\.active) else { continue }
            let row = try item.toSyncRow()
            let digest = try computeMobileTypeCreationDigest(row)
            let rawJson = try serializeCreationRow(row)
            let exists: Bool = try db.queryOne(
                "SELECT 1 FROM mobile_type_creations WHERE type_pk = ?",
                params: [.text(row.pk)]
            ) { _ in true } ?? false
            if exists { continue }
            try db.execute(
                """
                INSERT OR IGNORE INTO mobile_type_creations
                (type_pk, creator_instance_id, original_sync_seq, original_row_json, event_digest, created_at)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                params: [
                    .text(row.pk),
                    .text(row.updatedBy),
                    .int(row.syncSeq),
                    .text(rawJson),
                    .text(digest),
                    .text(row.createdAt),
                ]
            )
            inserted += 1
        }
        try db.setMeta(metaKey, value: "1")
        return inserted
    }
}

public final class CustomRecordTypeSyncAdapter: SqliteSyncTableAdapterProtocol, SqliteAcceptedCreationRegistryProtocol {
    public let tableName: String = "custom_record_types"
    public let applyOrder: Int = 47

    public init() {}

    public func listAcceptedForTypePks(
        db: SqliteDatabase,
        typePks: [String]
    ) throws -> [AcceptedMobileTypeCreationRecord] {
        let sorted = Array(Set(typePks)).sorted(by: utf8LessThan)
        guard !sorted.isEmpty else { return [] }
        var out: [AcceptedMobileTypeCreationRecord] = []
        var idx = 0
        while idx < sorted.count {
            let end = min(idx + 500, sorted.count)
            let chunk = Array(sorted[idx..<end])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let rows: [AcceptedMobileTypeCreationRecord] = try db.queryAll(
                """
                SELECT type_pk, creator_instance_id, event_digest, accepted_at
                FROM accepted_mobile_type_creations
                WHERE type_pk IN (\(placeholders))
                ORDER BY type_pk ASC
                """,
                params: chunk.map { .text($0) }
            ) { stmt in
                AcceptedMobileTypeCreationRecord(
                    typePk: stmt.text(0),
                    creatorInstanceId: stmt.text(1),
                    eventDigest: stmt.text(2),
                    acceptedAt: stmt.text(3)
                )
            }
            out.append(contentsOf: rows)
            idx = end
        }
        return out
    }

    public func listAllAccepted(db: SqliteDatabase) throws -> [AcceptedMobileTypeCreationRecord] {
        try db.queryAll(
            """
            SELECT type_pk, creator_instance_id, event_digest, accepted_at
            FROM accepted_mobile_type_creations
            ORDER BY type_pk ASC
            """
        ) { stmt in
            AcceptedMobileTypeCreationRecord(
                typePk: stmt.text(0),
                creatorInstanceId: stmt.text(1),
                eventDigest: stmt.text(2),
                acceptedAt: stmt.text(3)
            )
        }
    }

    public func restoreAcceptedInTx(
        db: SqliteDatabase,
        records: [AcceptedMobileTypeCreationRecord]
    ) throws {
        for rec in records {
            let checkedPk = try requireIdentifier(rec.typePk, label: "accepted.type_pk")
            let checkedCreator = try requireIdentifier(rec.creatorInstanceId, label: "accepted.creator_instance_id")
            let checkedDigest = try validateSha256(rec.eventDigest, code: "INVALID_ACCEPTED_CREATION")
            _ = try parseUtcMicros(rec.acceptedAt)

            let typeExists: Bool = try db.queryOne(
                "SELECT 1 FROM custom_record_types WHERE id = ?",
                params: [.text(checkedPk)]
            ) { _ in true } ?? false
            guard typeExists else {
                throw SyncCoreError.validation(
                    code: "ORPHAN_ACCEPTED_CREATION",
                    detail: "accepted_mobile_type_creations references missing type '\(checkedPk)'"
                )
            }

            let existing: (creator: String, digest: String)? = try db.queryOne(
                """
                SELECT creator_instance_id, event_digest
                FROM accepted_mobile_type_creations
                WHERE type_pk = ?
                """,
                params: [.text(checkedPk)]
            ) { ($0.text(0), $0.text(1)) }
            if let ex = existing {
                if utf8Equal(ex.creator, checkedCreator) && utf8Equal(ex.digest, checkedDigest) {
                    continue
                }
                throw SyncCoreError.dataIntegrity(
                    code: "ACCEPTED_CREATION_CONFLICT",
                    detail: "Conflicting accepted_mobile_type_creations entry for type '\(checkedPk)'"
                )
            }

            try db.execute(
                """
                INSERT INTO accepted_mobile_type_creations
                (type_pk, creator_instance_id, event_digest, accepted_at)
                VALUES (?, ?, ?, ?)
                """,
                params: [
                    .text(checkedPk),
                    .text(checkedCreator),
                    .text(checkedDigest),
                    .text(rec.acceptedAt),
                ]
            )
        }
    }

    public func openChangesCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String
    ) throws -> SqliteQueryCursor<SyncRow> {
        try db.openCursor(
            """
            SELECT id, name, description, icon, color, source_kind, archived, sort_order, fields_json,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM custom_record_types
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]
        ) { try SqliteRecordsRepository.mapType($0).toSyncRow() }
    }

    public func openPublishCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String,
        publishRole: SyncRole
    ) throws -> SqliteQueryCursor<SyncPublishItem> {
        if publishRole == .mobileClient {
            return try db.openCursor(
                """
                SELECT type_pk, creator_instance_id, original_sync_seq, original_row_json, event_digest
                FROM mobile_type_creations
                WHERE original_sync_seq > ? AND original_sync_seq <= ?
                ORDER BY original_sync_seq ASC
                """,
                params: [.int(sinceSeq), .int(upperSeq)]
            ) { stmt in
                let typePk = stmt.text(0)
                let creatorId = stmt.text(1)
                let origSeq = stmt.int64(2)
                let rawJson = stmt.text(3)
                let digest = stmt.text(4)
                let origRow = try deserializeCreationRow(rawJson, originalSyncSeq: origSeq)
                let proof = try MobileTypeCreationProof(
                    typePk: typePk,
                    creatorInstanceId: creatorId,
                    eventDigest: digest
                )
                return SyncPublishItem(row: origRow, creationProof: proof)
            }
        }
        return try openChangesCursor(
            db: db,
            sinceSeq: sinceSeq,
            upperSeq: upperSeq,
            targetPeerId: targetPeerId
        ).mapValues { SyncPublishItem(row: $0) }
    }

    public func validateRow(_ row: SyncRow) throws {
        _ = try CustomRecordType.fromSyncRow(row)
    }

    public func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        let ctx = try SyncApplyContext.forLanPull(
            peerInstanceId: peerInstanceId,
            trustedRole: .windowsPrimary
        )
        return try applyRowWithContext(db: db, row: row, context: ctx, nextSyncSeq: nextSyncSeq)
    }

    public func applyRowWithContext(
        db: SqliteDatabase,
        row: SyncRow,
        context: SyncApplyContext,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        let repo = SqliteRecordsRepository(db: db)
        let remote = try CustomRecordType.fromSyncRow(row)
        let remoteRow = try remote.toSyncRow()
        let localModel = try repo.fetchType(id: remote.id)
        let localRow = try localModel.map { try $0.toSyncRow() }

        if context.trustedRole == .windowsPrimary {
            let (mergedRow, changed) = try mergeLwwRow(
                local: localRow,
                remote: remoteRow,
                peerInstanceId: context.channelPeerId
            )
            guard changed else { return TableApplyOutcome() }
            let seq = try nextSyncSeq()
            let saved = try CustomRecordType.fromSyncRow(mergedRow).with(syncSeq: seq)
            try repo.upsertType(saved)
            return TableApplyOutcome(
                mutated: 1,
                generatedLocalMerges: saved.receivedFromPeer == nil ? 1 : 0,
                changedKeysByTable: [tableName: [saved.id]]
            )
        }

        // trustedRole == .mobileClient: enforce strict immutable creation proof BEFORE LWW.
        guard let proof = context.creationProofs[remoteRow.pk],
              (try? validateCanonicalUUIDv7(remoteRow.pk)) != nil,
              !utf8Equal(remoteRow.pk, "quick-note"),
              utf8Equal(proof.typePk, remoteRow.pk),
              utf8Equal(proof.creatorInstanceId, remoteRow.updatedBy),
              utf8Equal(remoteRow.updatedBy, context.peerInstanceId),
              utf8Equal(remoteRow.createdAt, remoteRow.updatedAt),
              !remoteRow.isDeleted,
              remote.sourceKind == .manual,
              !remote.archived,
              remote.fields.allSatisfy(\.active)
        else {
            throw SyncCoreError.validation(
                code: "WINDOWS_ONLY_TABLE",
                detail: "移动端仅允许携带有效创建证明新建未归档的手动记录类型"
            )
        }

        let expectedDigest = try computeMobileTypeCreationDigest(remoteRow)
        guard utf8Equal(proof.eventDigest, expectedDigest) else {
            throw SyncCoreError.validation(
                code: "WINDOWS_ONLY_TABLE",
                detail: "记录类型创建证明摘要不匹配"
            )
        }

        let maybeAccepted: (creator: String, digest: String)? = try db.queryOne(
            """
            SELECT creator_instance_id, event_digest
            FROM accepted_mobile_type_creations
            WHERE type_pk = ?
            """,
            params: [.text(remoteRow.pk)]
        ) { ($0.text(0), $0.text(1)) }
        if let accepted = maybeAccepted {
            if utf8Equal(accepted.creator, proof.creatorInstanceId)
                && utf8Equal(accepted.digest, proof.eventDigest)
            {
                return TableApplyOutcome()
            }
            throw SyncCoreError.validation(
                code: "WINDOWS_ONLY_TABLE",
                detail: "已有类型定义与字段仅允许在 Windows 修改"
            )
        }

        if localModel != nil {
            throw DeferredSyncDependencyError(
                reasonCode: .unverifiedLegacyTypeCreation,
                dependsOnTable: tableName,
                dependsOnPk: remoteRow.pk,
                detail: "本地已存在未登记的记录类型 \(remoteRow.pk), 已隔离避免覆盖现有定义",
                quarantine: true
            )
        }

        let seq = try nextSyncSeq()
        let saved = try CustomRecordType.fromSyncRow(
            try remoteRow.with(receivedFromPeer: .some(context.channelPeerId))
        ).with(syncSeq: seq)
        try repo.upsertType(saved)
        let acceptedAt = context.receivedAt ?? remoteRow.updatedAt
        try db.execute(
            """
            INSERT INTO accepted_mobile_type_creations
            (type_pk, creator_instance_id, event_digest, accepted_at)
            VALUES (?, ?, ?, ?)
            """,
            params: [
                .text(remoteRow.pk),
                .text(proof.creatorInstanceId),
                .text(proof.eventDigest),
                .text(acceptedAt),
            ]
        )
        return TableApplyOutcome(
            mutated: 1,
            generatedLocalMerges: 0,
            changedKeysByTable: [tableName: [saved.id]]
        )
    }
}

public final class CustomRecordSyncAdapter: SqliteSyncTableAdapterProtocol {
    public let tableName: String = "custom_records"
    public let applyOrder: Int = 48

    public init() {}

    public func openChangesCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String
    ) throws -> SqliteQueryCursor<SyncRow> {
        try db.openCursor(
            """
            SELECT id, type_id, source_kind, occurred_at, content_md, value_snapshot, fields_json,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM custom_records
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """,
            params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]
        ) { try SqliteRecordsRepository.mapRecord($0).toSyncRow() }
    }

    public func openPublishCursor(
        db: SqliteDatabase,
        sinceSeq: Int64,
        upperSeq: Int64,
        targetPeerId: String,
        publishRole: SyncRole
    ) throws -> SqliteQueryCursor<SyncPublishItem> {
        let sql: String
        if publishRole == .mobileClient {
            sql = """
            SELECT id, type_id, source_kind, occurred_at, content_md, value_snapshot, fields_json,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM custom_records
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
              AND source_kind = 'manual'
            ORDER BY sync_seq ASC
            """
        } else {
            sql = """
            SELECT id, type_id, source_kind, occurred_at, content_md, value_snapshot, fields_json,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM custom_records
            WHERE sync_seq > ? AND sync_seq <= ?
              AND (received_from_peer IS NULL OR received_from_peer != ?)
            ORDER BY sync_seq ASC
            """
        }
        let repo = SqliteRecordsRepository(db: db)
        return try db.openCursor(
            sql,
            params: [.int(sinceSeq), .int(upperSeq), .text(targetPeerId)]
        ) { stmt in
            let record = try SqliteRecordsRepository.mapRecord(stmt)
            let row = try record.toSyncRow()
            var hint: RecordTypeDependencyHint? = nil
            if let typeModel = try repo.fetchType(id: record.typeId) {
                let typeRow = try typeModel.toSyncRow()
                hint = try RecordTypeDependencyHint(
                    table: "custom_records",
                    pk: record.id,
                    dependsOnTable: "custom_record_types",
                    dependsOnPk: typeModel.id,
                    typeUpdatedAt: typeRow.updatedAt,
                    typeDeletedAt: typeRow.deletedAt,
                    typeUpdatedBy: typeRow.updatedBy,
                    typeSchemaDigest: typeRow.canonicalHash()
                )
            }
            return SyncPublishItem(row: row, dependencyHint: hint)
        }
    }

    public func validateRow(_ row: SyncRow) throws {
        _ = try CustomRecord.fromSyncRow(row)
    }

    public func applyRow(
        db: SqliteDatabase,
        row: SyncRow,
        peerInstanceId: String,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        let ctx = try SyncApplyContext.forLanPull(
            peerInstanceId: peerInstanceId,
            trustedRole: .windowsPrimary
        )
        return try applyRowWithContext(db: db, row: row, context: ctx, nextSyncSeq: nextSyncSeq)
    }

    public func applyRowWithContext(
        db: SqliteDatabase,
        row: SyncRow,
        context: SyncApplyContext,
        nextSyncSeq: () throws -> Int64
    ) throws -> TableApplyOutcome {
        let repo = SqliteRecordsRepository(db: db)
        let remote = try CustomRecord.fromSyncRow(row)
        if context.trustedRole == .mobileClient && remote.sourceKind != .manual {
            throw SyncCoreError.validation(
                code: "WINDOWS_ONLY_TABLE",
                detail: "不允许从移动端修改外部导入记录"
            )
        }
        let localModel = try repo.fetchRecord(id: remote.id)
        if let previous = localModel {
            if !utf8Equal(previous.typeId, remote.typeId) || previous.sourceKind != remote.sourceKind {
                if context.isDeferredReplay {
                    throw DeferredSyncDependencyError(
                        reasonCode: .immutableFieldViolation,
                        dependsOnTable: "custom_record_types",
                        dependsOnPk: remote.typeId,
                        detail: "不能变更记录类型或来源",
                        quarantine: true
                    )
                }
                throw SyncCoreError.validation(
                    code: "IMMUTABLE_FIELD_VIOLATION",
                    detail: "不能变更记录类型"
                )
            }
        }

        let remoteRow = try remote.toSyncRow()
        let localRow = try localModel.map { try $0.toSyncRow() }
        let (mergedRow, changed) = try mergeLwwRow(
            local: localRow,
            remote: remoteRow,
            peerInstanceId: context.channelPeerId
        )
        guard changed else { return TableApplyOutcome() }

        let incoming = try CustomRecord.fromSyncRow(mergedRow)
        let schemaModel = try repo.fetchType(id: incoming.typeId)
        let requiredHint = context.dependencyHint(table: tableName, pk: remoteRow.pk)

        if mergedRow.isDeleted {
            if schemaModel == nil {
                throw DeferredSyncDependencyError(
                    reasonCode: .missingType,
                    dependsOnTable: "custom_record_types",
                    dependsOnPk: incoming.typeId,
                    detail: "未知的记录类型",
                    quarantine: false,
                    requiredHint: requiredHint
                )
            }
        } else {
            let schemaRow = try schemaModel.map { try $0.toSyncRow() }
            let dep = classifyRecordDependency(
                entry: incoming,
                schema: schemaModel,
                localTypeRow: schemaRow,
                requiredHint: requiredHint
            )
            switch dep.status {
            case .ok:
                break
            case .missingType:
                throw DeferredSyncDependencyError(
                    reasonCode: .missingType,
                    dependsOnTable: "custom_record_types",
                    dependsOnPk: incoming.typeId,
                    detail: dep.detail,
                    quarantine: false,
                    requiredHint: requiredHint
                )
            case .staleTypeSchema:
                throw DeferredSyncDependencyError(
                    reasonCode: .staleTypeSchema,
                    dependsOnTable: "custom_record_types",
                    dependsOnPk: incoming.typeId,
                    detail: dep.detail,
                    quarantine: dep.quarantine,
                    requiredHint: requiredHint
                )
            case .invalidFieldValue, .sourceKindMismatch:
                throw DeferredSyncDependencyError(
                    reasonCode: .invalidFieldValue,
                    dependsOnTable: "custom_record_types",
                    dependsOnPk: incoming.typeId,
                    detail: dep.detail,
                    quarantine: true,
                    requiredHint: requiredHint
                )
            }
        }

        let seq = try nextSyncSeq()
        let saved = try incoming.with(syncSeq: seq)
        try repo.upsertRecord(saved)
        return TableApplyOutcome(
            mutated: 1,
            generatedLocalMerges: saved.receivedFromPeer == nil ? 1 : 0,
            changedKeysByTable: [tableName: [saved.id]]
        )
    }
}
