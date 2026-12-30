import Foundation
import LifePrismInfra
import LifePrismShared

public final class RecordsService: @unchecked Sendable {
    public let db: SqliteDatabase
    public let repo: SqliteRecordsRepository

    public var instanceId: String { db.instanceId }

    private func validateSyncWireBudget(
        _ candidate: CustomRecord
    ) throws {
        let bytes = try candidate.toSyncRow().estimatedWireBytes()
        guard bytes > SyncProtocolConstants.maxCustomRecordWireBytes else { return }
        throw SyncCoreError.validation(
            code: "RECORD_SYNC_PAYLOAD_TOO_LARGE",
            detail: "记录内容过大（ID \(candidate.id)），编码后约 \(bytes) 字节，"
                + "保存上限为 \(SyncProtocolConstants.maxCustomRecordWireBytes) 字节。"
                + "请缩小字段或正文后重新保存。删除会保留原内容，无法保证恢复同步。"
        )
    }

    public init(db: SqliteDatabase, repo: SqliteRecordsRepository? = nil) {
        self.db = db
        self.repo = repo ?? SqliteRecordsRepository(db: db)
    }

    public func listTypes(includeArchived: Bool = true) throws -> [CustomRecordType] {
        try db.inRead {
            try repo.listTypes(includeArchived: includeArchived, includeDeleted: false)
        }
    }

    /// Creates a brand-new active manual custom record type (with optional initial fields).
    /// Existing types and their schemas remain Windows-authoritative and cannot be edited on iOS.
    @discardableResult
    public func createManualType(
        name: String,
        description: String = "",
        icon: String = "NotebookPen",
        color: String = "#437765",
        fields: [NewRecordFieldSpec] = [],
        typeId: String? = nil
    ) throws -> CustomRecordType {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, trimmedName.unicodeScalars.count <= 60 else {
            throw SyncCoreError.validation(
                code: "INVALID_RECORD_TYPE",
                detail: "请填写 1 至 60 字的类型名称。"
            )
        }
        let trimmedDescription = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedDescription.unicodeScalars.count <= 500 else {
            throw SyncCoreError.validation(
                code: "INVALID_RECORD_TYPE",
                detail: "简短说明不能超过 500 个字。"
            )
        }
        guard CustomRecordType.supportedIcons.contains(icon) else {
            throw SyncCoreError.validation(
                code: "INVALID_RECORD_TYPE",
                detail: "不支持的记录类型图标。"
            )
        }
        let normalizedColor = color.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidHexColor(normalizedColor, requireLowercase: false) else {
            throw SyncCoreError.validation(
                code: "INVALID_RECORD_TYPE",
                detail: "强调色格式无效。"
            )
        }

        let resolvedId: String
        if let customId = typeId {
            let checked = try validateCanonicalUUIDv7(customId, code: "INVALID_RECORD_TYPE")
            resolvedId = checked
        } else {
            resolvedId = UUIDv7Generator.shared.next()
        }

        var usedKeys = Set<String>()
        var seenNames = Set<String>()
        var builtFields: [RecordField] = []
        var highlightCount = 0
        for (index, spec) in fields.enumerated() {
            let fieldName = spec.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fieldName.isEmpty, fieldName.unicodeScalars.count <= 60 else {
                throw SyncCoreError.validation(
                    code: "INVALID_RECORD_FIELD",
                    detail: "请填写第 \(index + 1) 个字段的名称，且不超过 60 字。"
                )
            }
            guard !seenNames.contains(fieldName) else {
                throw SyncCoreError.validation(
                    code: "INVALID_RECORD_FIELD",
                    detail: "字段名称「\(fieldName)」重复，请修改。"
                )
            }
            seenNames.insert(fieldName)
            let fieldUnit = spec.kind == .text ? "" : spec.unit.trimmingCharacters(in: .whitespacesAndNewlines)
            guard fieldUnit.unicodeScalars.count <= 20 else {
                throw SyncCoreError.validation(
                    code: "INVALID_RECORD_FIELD",
                    detail: "字段「\(fieldName)」的单位不能超过 20 字。"
                )
            }
            if spec.highlight {
                highlightCount += 1
                guard highlightCount <= 2 else {
                    throw SyncCoreError.validation(
                        code: "INVALID_RECORD_FIELD",
                        detail: "最多只能选择 2 个重点字段。"
                    )
                }
            }
            let key = makeRecordFieldKey(displayName: fieldName, kind: spec.kind, used: &usedKeys)
            builtFields.append(
                try RecordField(
                    fieldKey: key,
                    displayName: fieldName,
                    kind: spec.kind,
                    unit: fieldUnit,
                    active: true,
                    highlight: spec.highlight
                )
            )
        }

        return try db.inTransaction {
            guard try repo.fetchType(id: resolvedId) == nil else {
                throw SyncCoreError.validation(
                    code: "RECORD_TYPE_EXISTS",
                    detail: "已有相同标识的记录类型。"
                )
            }
            let existing = try repo.listTypes(includeArchived: true, includeDeleted: false)
            if existing.contains(where: {
                $0.sourceKind == .manual
                    && $0.name.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedName
            }) {
                throw SyncCoreError.validation(
                    code: "DUPLICATE_RECORD_TYPE_NAME",
                    detail: "已有同名记录类型，请换一个名称。"
                )
            }
            let maxSort = existing.map(\.sortOrder).max() ?? -1
            let nextSort = min(max(0, maxSort + 1), 2_147_483_647)
            let ts = formatUtcMicros(db.clock.nowUtcMicros())
            let seq = try db.nextSyncSeq()
            let saved = try CustomRecordType(
                id: resolvedId,
                name: trimmedName,
                description: trimmedDescription,
                icon: icon,
                color: normalizedColor,
                sourceKind: .manual,
                archived: false,
                sortOrder: nextSort,
                fields: builtFields,
                createdAt: ts,
                updatedAt: ts,
                updatedBy: instanceId,
                deletedAt: nil,
                receivedFromPeer: nil,
                syncSeq: seq
            )
            try repo.upsertType(saved)
            _ = try recordMobileTypeCreation(db: db, type: saved)
            return saved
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
            try validateSyncWireBudget(candidate)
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
            try validateSyncWireBudget(candidate)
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
            // A tombstone uses the space reserved on save. The sync page still
            // enforces its hard limit for legacy rows that were already too big.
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
