import Foundation
import LifePrismInfra
import LifePrismShared
import MediaContext
import RecordsContext
import ValuesContext

public struct RecordRow: Sendable, Identifiable {
    public var id: String { item.id }
    public let item: CustomRecordDisplayItem
    public let media: [MediaAttachment]
    public let date: Date
    public let day: String
    public var record: CustomRecord { item.record }
    public var type: CustomRecordType? { item.type }

    public func matches(_ query: String) -> Bool {
        query.isEmpty || record.contentMd.localizedCaseInsensitiveContains(query)
            || record.fields.values.contains {
                if case .string(let value) = $0 { return value.localizedCaseInsensitiveContains(query) }
                return false
            } || media.contains { $0.transcriptText?.localizedCaseInsensitiveContains(query) == true }
    }
}

public struct RecordWorkspace: Sendable {
    public let instanceId: String
    public let types: [CustomRecordType]
    public let rows: [RecordRow]
    public let counts: [String: Int]
    public let snapshots: [String]
}

public struct RecordDraft: Sendable {
    public let instanceId: String
    public let original: RecordRow?
    public var type: CustomRecordType
    public var date: Date
    public var content: String
    public var snapshot: String
    public var values: [String: String]
    public var attachments: [AttachmentEdit]

    public init(instanceId: String, type: CustomRecordType, original: RecordRow? = nil, date: Date = Date()) {
        self.instanceId = instanceId
        self.original = original
        self.type = type
        self.date = original?.date ?? date
        content = original?.record.contentMd ?? ""
        snapshot = original?.record.valueSnapshot ?? ""
        values = original?.record.fields.mapValues(\.displayText) ?? [:]
        attachments = original?.media.map { .keep($0.id) } ?? []
    }

    public func fields() throws -> [String: RecordFieldValue] {
        var result = original?.record.fields ?? [:]
        for field in type.fields where field.active {
            let raw = values[field.id] ?? ""
            if result[field.id]?.displayText == raw { continue }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { result.removeValue(forKey: field.id); continue }
            let parsed: RecordFieldValue?
            switch field.kind {
            case .text: parsed = .string(normalizeLF(raw))
            case .integer: parsed = Int64(text).map(RecordFieldValue.int)
            case .float: parsed = Double(text).map(RecordFieldValue.double)
            }
            guard let parsed, field.accepts(parsed) else {
                let kind = field.kind == .integer ? "整数" : "数值"
                throw SyncCoreError.validation(code: "INVALID_FIELD", detail: "「\(field.displayName)」需要填写有效的\(kind)。")
            }
            result[field.id] = parsed
        }
        return result
    }
}

public extension AppContainer {
    func recordWorkspace() throws -> RecordWorkspace {
        try db.inRead {
            let types = try records.listTypes()
            let attachments = try media.repo.listActive(ownerType: "custom_record")
            let grouped = Dictionary(grouping: attachments, by: \.ownerId)
            var counts: [String: Int] = [:]
            let rows = try records.listRecords().map { item in
                counts[item.record.typeId, default: 0] += 1
                let micros = try parseUtcMicros(item.record.occurredAt)
                let date = Date(timeIntervalSince1970: Double(micros) / 1_000_000)
                return RecordRow(item: item, media: grouped[item.id] ?? [], date: date, day: todayLocalDateString(date: date))
            }
            let keywords = (try? values.getUniverse(seedDefaults: false).values.map { $0.value.keyword }) ?? []
            let active = (try? commitments.listCommitments(status: .active).map(\.content)) ?? []
            return RecordWorkspace(instanceId: instanceId, types: types, rows: rows, counts: counts,
                                   snapshots: (keywords + active).filter { !$0.isEmpty })
        }
    }

    @discardableResult
    func saveRecord(_ draft: RecordDraft) throws -> CustomRecord {
        let fields = try draft.fields()
        guard !fields.isEmpty || !draft.attachments.isEmpty || !draft.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SyncCoreError.validation(code: "EMPTY_RECORD", detail: "请填写正文、字段或添加媒体。")
        }
        return try db.inTransaction {
            guard instanceId == draft.instanceId,
                  let current = try records.repo.fetchType(id: draft.type.id),
                  current == draft.type, !current.isDeleted, !current.archived, current.sourceKind == .manual else {
                throw SyncCoreError.validation(code: "SCHEMA_CHANGED", detail: "记录类型已变化，请重新打开记录。")
            }
            let time = formatUtcMicros(Int64((draft.date.timeIntervalSince1970 * 1_000_000).rounded()))
            let saved: CustomRecord
            if let old = draft.original {
                guard old.item.canEdit, old.record.typeId == current.id else {
                    throw SyncCoreError.validation(code: "READ_ONLY", detail: "这条记录只能查看。")
                }
                saved = try records.updateManualRecord(
                    id: old.id, occurredAt: draft.date == old.date ? nil : time, contentMd: draft.content,
                    valueSnapshot: draft.snapshot, fields: fields,
                    expected: .active(instanceId: draft.instanceId, syncSeq: old.record.syncSeq)
                )
            } else {
                saved = try records.createManualRecord(typeId: current.id, occurredAt: time, contentMd: draft.content,
                                                       valueSnapshot: draft.snapshot, fields: fields)
            }
            try media.replaceAttachments(ownerType: "custom_record", ownerId: saved.id,
                                         original: draft.original?.media ?? [], edits: draft.attachments)
            return saved
        }
    }

    func deleteRecord(_ row: RecordRow, instanceId: String) throws {
        try db.inTransaction {
            guard row.item.canDelete else {
                throw SyncCoreError.validation(code: "READ_ONLY", detail: "外部导入记录只能查看。")
            }
            _ = try records.deleteManualRecord(id: row.id, expected: .active(instanceId: instanceId, syncSeq: row.record.syncSeq))
            try media.replaceAttachments(ownerType: "custom_record", ownerId: row.id, original: row.media, edits: [])
        }
    }
}
