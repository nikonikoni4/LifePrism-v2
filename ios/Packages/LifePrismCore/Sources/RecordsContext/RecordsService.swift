import Foundation
import LifePrismInfra
import LifePrismShared

public final class RecordsService: @unchecked Sendable {
    public let db: SqliteDatabase
    public let repo: SqliteRecordsRepository

    public var instanceId: String { db.instanceId }

    public init(db: SqliteDatabase, repo: SqliteRecordsRepository? = nil) {
        self.db = db
        self.repo = repo ?? SqliteRecordsRepository(db: db)
    }

    public func listTypes(includeArchived: Bool = true) throws -> [CustomRecordType] {
        try db.inRead {
            try repo.listTypes(includeArchived: includeArchived, includeDeleted: false)
        }
    }

    public func listRecords(
        typeId: String? = nil,
        sourceKind: RecordSourceKind? = nil,
        startTime: String? = nil,
        endTime: String? = nil
    ) throws -> [CustomRecordDisplayItem] {
        try db.inRead {
            let allTypes = try repo.listTypes(includeArchived: true, includeDeleted: true)
            let typeMap = Dictionary(uniqueKeysWithValues: allTypes.map { ($0.id, $0) })
            let records = try repo.listRecords(
                typeId: typeId,
                sourceKind: sourceKind,
                startTime: startTime,
                endTime: endTime,
                includeDeleted: false
            )
            return records.map { rec in
                CustomRecordDisplayItem(record: rec, type: typeMap[rec.typeId])
            }
        }
    }

    public func getRecordSnapshot(id: String) throws -> VersionSnapshot<CustomRecord> {
        let checkedId = try requireIdentifier(id, label: "custom_record_id")
        return try db.inRead {
            guard let existing = try repo.fetchRecord(id: checkedId) else {
                return try VersionSnapshot(
                    resourceType: "custom_record",
                    resourceId: checkedId,
                    instanceId: instanceId,
                    state: .absent,
                    syncSeq: 0
                )
            }
            if existing.isDeleted {
                return try VersionSnapshot(
                    resourceType: "custom_record",
                    resourceId: checkedId,
                    instanceId: instanceId,
                    state: .deleted,
                    syncSeq: existing.syncSeq,
                    deletedAt: existing.deletedAt
                )
            }
            return try VersionSnapshot(
                resourceType: "custom_record",
                resourceId: checkedId,
                instanceId: instanceId,
                state: .active,
                syncSeq: existing.syncSeq,
                latest: existing
            )
        }
    }

    @discardableResult
    public func createManualRecord(
        typeId: String,
        occurredAt: String? = nil,
        contentMd: String = "",
        valueSnapshot: String = "",
        fields: [String: RecordFieldValue] = [:],
        recordId: String? = nil
    ) throws -> CustomRecord {
        try db.inTransaction {
            guard let schema = try repo.fetchType(id: typeId), !schema.isDeleted else {
                throw SyncCoreError.validation(code: "RECORD_TYPE_UNAVAILABLE", detail: "Custom record type '\(typeId)' does not exist or was deleted")
            }
            guard !schema.archived else {
                throw SyncCoreError.validation(code: "RECORD_TYPE_ARCHIVED", detail: "Archived record type cannot accept new entries")
            }
            guard schema.sourceKind == .manual else {
                throw SyncCoreError.validation(code: "EXTERNAL_RECORD_READ_ONLY", detail: "External record types are read-only on mobile")
            }
            let nowUs = db.clock.nowUtcMicros()
            let ts = formatUtcMicros(nowUs)
            let occ = occurredAt ?? ts
            let id = try recordId.map { try requireIdentifier($0, label: "record_id") } ?? UUIDv7Generator.shared.next()
            let candidate = try CustomRecord(
                id: id,
                typeId: schema.id,
                sourceKind: .manual,
                occurredAt: occ,
                contentMd: normalizeLF(contentMd),
                valueSnapshot: valueSnapshot,
                fields: fields,
                createdAt: ts,
                updatedAt: ts,
                updatedBy: instanceId,
                syncSeq: 0
            )
            try candidate.validateFields(against: schema, previous: nil)
            let seq = try db.nextSyncSeq()
            let saved = try candidate.with(syncSeq: seq)
            try repo.upsertRecord(saved)
            return saved
        }
    }

    @discardableResult
    public func updateManualRecord(
        id: String,
        occurredAt: String? = nil,
        contentMd: String? = nil,
        valueSnapshot: String? = nil,
        fields: [String: RecordFieldValue]? = nil,
        expected: ExpectedVersion? = nil
    ) throws -> CustomRecord {
        let checkedId = try requireIdentifier(id, label: "custom_record_id")
        return try db.inTransaction {
            let existing = try repo.fetchRecord(id: checkedId)
            if let expected = expected {
                let snap: VersionSnapshot<CustomRecord>
                if let e = existing {
                    snap = try VersionSnapshot(
                        resourceType: "custom_record",
                        resourceId: checkedId,
                        instanceId: instanceId,
                        state: e.isDeleted ? .deleted : .active,
                        syncSeq: e.syncSeq,
                        deletedAt: e.deletedAt,
                        latest: e.isDeleted ? nil : e
                    )
                } else {
                    snap = try VersionSnapshot(
                        resourceType: "custom_record",
                        resourceId: checkedId,
                        instanceId: instanceId,
                        state: .absent,
                        syncSeq: 0
                    )
                }
                try verifyExpectedVersion(expected: expected, actual: snap) { .row(try $0.toSyncRow()) }
            }
            guard let existing = existing, !existing.isDeleted else {
                throw SyncCoreError.notFound(code: "NOT_FOUND", detail: "Custom record not found: \(checkedId)")
            }
            guard existing.sourceKind == .manual else {
                throw SyncCoreError.validation(code: "EXTERNAL_RECORD_READ_ONLY", detail: "External records are read-only on mobile")
            }
            guard let schema = try repo.fetchType(id: existing.typeId), !schema.isDeleted else {
                throw SyncCoreError.validation(code: "RECORD_TYPE_DELETED", detail: "Records whose type was deleted are read-only (view or delete only)")
            }
            let ts = try hlcNext(nowUs: db.clock.nowUtcMicros(), prev: existing.updatedAt)
            let candidate = try existing.with(
                occurredAt: occurredAt,
                contentMd: contentMd.map { normalizeLF($0) },
                valueSnapshot: valueSnapshot,
                fields: fields,
                updatedAt: ts,
                updatedBy: instanceId,
                receivedFromPeer: .some(nil)
            )
            try candidate.validateFields(against: schema, previous: existing)
            let seq = try db.nextSyncSeq()
            let saved = try candidate.with(syncSeq: seq)
            try repo.upsertRecord(saved)
            return saved
        }
    }

    /// Decision A3: Manual records can ALWAYS be deleted on mobile, even if their type was soft-deleted on Windows.
    @discardableResult
    public func deleteManualRecord(id: String, expected: ExpectedVersion? = nil) throws -> DeleteResult {
        let checkedId = try requireIdentifier(id, label: "custom_record_id")
        return try db.inTransaction {
            let existing = try repo.fetchRecord(id: checkedId)
            if let expected = expected {
                let snap: VersionSnapshot<CustomRecord>
                if let e = existing {
                    snap = try VersionSnapshot(
                        resourceType: "custom_record",
                        resourceId: checkedId,
                        instanceId: instanceId,
                        state: e.isDeleted ? .deleted : .active,
                        syncSeq: e.syncSeq,
                        deletedAt: e.deletedAt,
                        latest: e.isDeleted ? nil : e
                    )
                } else {
                    snap = try VersionSnapshot(
                        resourceType: "custom_record",
                        resourceId: checkedId,
                        instanceId: instanceId,
                        state: .absent,
                        syncSeq: 0
                    )
                }
                try verifyExpectedVersion(expected: expected, actual: snap) { .row(try $0.toSyncRow()) }
            }
            guard let existing = existing, !existing.isDeleted else {
                return DeleteResult(
                    deleted: false,
                    instanceId: instanceId,
                    resourceState: existing == nil ? .absent : .deleted,
                    syncSeq: existing?.syncSeq ?? 0,
                    deletedAt: existing?.deletedAt
                )
            }
            guard existing.sourceKind == .manual else {
                throw SyncCoreError.validation(code: "EXTERNAL_RECORD_READ_ONLY", detail: "External records are read-only on mobile")
            }
            let ts = try hlcNext(nowUs: db.clock.nowUtcMicros(), prev: existing.updatedAt)
            let seq = try db.nextSyncSeq()
            let deleted = try existing.with(
                updatedAt: ts,
                updatedBy: instanceId,
                deletedAt: .some(ts),
                receivedFromPeer: .some(nil),
                syncSeq: seq
            )
            try repo.upsertRecord(deleted)
            return DeleteResult(
                deleted: true,
                instanceId: instanceId,
                resourceState: .deleted,
                syncSeq: seq,
                deletedAt: ts
            )
        }
    }
}
