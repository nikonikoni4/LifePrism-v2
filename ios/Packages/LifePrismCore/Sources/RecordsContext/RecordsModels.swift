import Foundation
import LifePrismShared

public enum RecordFieldKind: String, Sendable, Equatable, Codable, CaseIterable {
    case text
    case integer
    case float
}

public struct NewRecordFieldSpec: Sendable, Equatable {
    public let displayName: String
    public let kind: RecordFieldKind
    public let unit: String
    public let highlight: Bool

    public init(
        displayName: String,
        kind: RecordFieldKind = .text,
        unit: String = "",
        highlight: Bool = false
    ) {
        self.displayName = displayName
        self.kind = kind
        self.unit = unit
        self.highlight = highlight
    }
}

/// Generates a deterministic cross-platform `field_key` matching Windows `Editors.tsx` (`TypeManager`).
public func makeRecordFieldKey(
    displayName: String,
    kind: RecordFieldKind,
    used: inout Set<String>
) -> String {
    let lower = displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    var slug = ""
    var prevUnderscore = false
    for scalar in lower.unicodeScalars {
        let v = scalar.value
        let isAsciiAlnum = (v >= 97 && v <= 122) || (v >= 48 && v <= 57)
        if isAsciiAlnum {
            slug.unicodeScalars.append(scalar)
            prevUnderscore = false
        } else if !slug.isEmpty && !prevUnderscore {
            slug.append("_")
            prevUnderscore = true
        }
    }
    while slug.hasSuffix("_") {
        slug.removeLast()
    }
    let ascii = String(slug.prefix(48))
    let startsWithAsciiLower = ascii.utf8.first.map { $0 >= 97 && $0 <= 122 } ?? false
    let base = (startsWithAsciiLower && ascii != "constructor" && ascii != "prototype")
        ? ascii
        : kind.rawValue
    var key = base
    var suffix = 2
    while used.contains(key) {
        key = "\(base)_\(suffix)"
        suffix += 1
    }
    used.insert(key)
    return key
}

public enum RecordSourceKind: String, Sendable, Equatable, Codable, CaseIterable {
    case manual
    case external
}

public enum RecordFieldValue: Sendable, Equatable {
    case string(String)
    case int(Int64)
    case double(Double)

    public func toJSONValue() -> JSONValue {
        switch self {
        case .string(let s): return .string(s)
        case .int(let i): return .int(i)
        case .double(let d): return .double(d == 0.0 ? 0.0 : d)
        }
    }

    public static func fromJSONValue(_ val: JSONValue) throws -> RecordFieldValue {
        switch val {
        case .string(let s):
            return .string(s)
        case .int(let i):
            guard i >= -9_007_199_254_740_991 && i <= 9_007_199_254_740_991 else {
                throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Record integer field exceeds JS safe integer range")
            }
            return .int(i)
        case .double(let d):
            guard d.isFinite else {
                throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Record float field must be finite")
            }
            return .double(d == 0.0 ? 0.0 : d)
        default:
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Record field value must be string, integer, or finite float")
        }
    }

    public static func == (lhs: RecordFieldValue, rhs: RecordFieldValue) -> Bool {
        switch (lhs, rhs) {
        case (.string(let a), .string(let b)):
            return utf8Equal(a, b)
        case (.int(let a), .int(let b)):
            return a == b
        case (.double(let a), .double(let b)):
            let na = a == 0.0 ? 0.0 : a
            let nb = b == 0.0 ? 0.0 : b
            return na.bitPattern == nb.bitPattern
        default:
            return false
        }
    }
}

private func isValidRecordFieldKey(_ key: String) -> Bool {
    if key == "constructor" || key == "prototype" { return false }
    let bytes = Array(key.utf8)
    guard !bytes.isEmpty && bytes.count <= 64 else { return false }
    guard bytes[0] >= 97 && bytes[0] <= 122 else { return false }
    for b in bytes {
        let ok = (b >= 97 && b <= 122) || (b >= 48 && b <= 57) || b == 95
        if !ok { return false }
    }
    return true
}

private func isValidRecordIcon(_ icon: String) -> Bool {
    let bytes = Array(icon.utf8)
    guard !bytes.isEmpty && bytes.count <= 32 else { return false }
    return bytes.allSatisfy { ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) }
}

public struct RecordField: Sendable, Equatable, Identifiable {
    public var id: String { fieldKey }
    public let fieldKey: String
    public let displayName: String
    public let kind: RecordFieldKind
    public let unit: String
    public let active: Bool
    public let highlight: Bool

    public init(
        fieldKey: String,
        displayName: String,
        kind: RecordFieldKind,
        unit: String,
        active: Bool,
        highlight: Bool
    ) throws {
        guard isValidRecordFieldKey(fieldKey) else {
            throw SyncCoreError.validation(code: "INVALID_RECORD_FIELD", detail: "Invalid field_key '\(fieldKey)'")
        }
        guard !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              displayName.unicodeScalars.count <= 60
        else {
            throw SyncCoreError.validation(code: "INVALID_RECORD_FIELD", detail: "Invalid display_name")
        }
        guard unit.unicodeScalars.count <= 20, (kind != .text || unit.isEmpty) else {
            throw SyncCoreError.validation(code: "INVALID_RECORD_FIELD", detail: "Invalid unit for field '\(fieldKey)'")
        }
        guard active || !highlight else {
            throw SyncCoreError.validation(code: "INVALID_RECORD_FIELD", detail: "Inactive field cannot be highlighted")
        }
        self.fieldKey = fieldKey
        self.displayName = displayName
        self.kind = kind
        self.unit = unit
        self.active = active
        self.highlight = highlight
    }

    public func accepts(_ value: RecordFieldValue) -> Bool {
        switch kind {
        case .text:
            if case .string(let s) = value {
                return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return false
        case .integer:
            if case .int(let i) = value {
                return i >= -9_007_199_254_740_991 && i <= 9_007_199_254_740_991
            }
            return false
        case .float:
            switch value {
            case .int(let i):
                return i >= -9_007_199_254_740_991 && i <= 9_007_199_254_740_991
            case .double(let d):
                return d.isFinite
            case .string:
                return false
            }
        }
    }

    public func toJSONValue() -> JSONValue {
        .object([
            (key: "active", value: .bool(active)),
            (key: "display_name", value: .string(displayName)),
            (key: "field_key", value: .string(fieldKey)),
            (key: "highlight", value: .bool(highlight)),
            (key: "kind", value: .string(kind.rawValue)),
            (key: "unit", value: .string(unit)),
        ])
    }

    public static func fromJSONValue(_ val: JSONValue) throws -> RecordField {
        guard case .object(let pairs) = val else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "RecordField must be a JSON object")
        }
        var dict: [String: JSONValue] = [:]
        for (k, v) in pairs { dict[k] = v }
        let expected: Set<String> = ["field_key", "display_name", "kind", "unit", "active", "highlight"]
        guard Set(dict.keys) == expected,
              case .string(let fieldKey) = dict["field_key"],
              case .string(let displayName) = dict["display_name"],
              case .string(let rawKind) = dict["kind"],
              let kind = RecordFieldKind(rawValue: rawKind),
              case .string(let unit) = dict["unit"],
              case .bool(let active) = dict["active"],
              case .bool(let highlight) = dict["highlight"]
        else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid RecordField JSON structure")
        }
        return try RecordField(
            fieldKey: fieldKey,
            displayName: displayName,
            kind: kind,
            unit: unit,
            active: active,
            highlight: highlight
        )
    }
}

public struct CustomRecordType: Sendable, Equatable, Identifiable {
    public static let supportedIcons: [String] = [
        "NotebookPen",
        "BookOpen",
        "Footprints",
        "Coffee",
        "Scale",
        "Heart",
        "Wallet",
        "Camera",
        "Leaf",
    ]

    public let id: String
    public let name: String
    public let description: String
    public let icon: String
    public let color: String
    public let sourceKind: RecordSourceKind
    public let archived: Bool
    public let sortOrder: Int64
    public let fields: [RecordField]
    public let createdAt: String
    public let updatedAt: String
    public let updatedBy: String
    public let deletedAt: String?
    public let receivedFromPeer: String?
    public let syncSeq: Int64

    public var isDeleted: Bool { deletedAt != nil }

    public init(
        id: String,
        name: String,
        description: String,
        icon: String,
        color: String,
        sourceKind: RecordSourceKind,
        archived: Bool,
        sortOrder: Int64,
        fields: [RecordField],
        createdAt: String,
        updatedAt: String,
        updatedBy: String,
        deletedAt: String? = nil,
        receivedFromPeer: String? = nil,
        syncSeq: Int64 = 0
    ) throws {
        self.id = try requireIdentifier(id, label: "CustomRecordType id")
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.unicodeScalars.count <= 60
        else {
            throw SyncCoreError.validation(code: "INVALID_RECORD_TYPE", detail: "Type name must be 1..60 chars")
        }
        guard description.unicodeScalars.count <= 500, isValidRecordIcon(icon) else {
            throw SyncCoreError.validation(code: "INVALID_RECORD_TYPE", detail: "Invalid type description or icon")
        }
        guard isValidHexColor(color, requireLowercase: false) else {
            throw SyncCoreError.validation(code: "INVALID_RECORD_TYPE", detail: "Invalid type color '\(color)'")
        }
        guard sortOrder >= 0 && sortOrder <= 2_147_483_647, syncSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_RECORD_TYPE", detail: "Invalid sort_order or sync_seq")
        }
        let uniqueKeys = Set(fields.map(\.fieldKey))
        guard uniqueKeys.count == fields.count else {
            throw SyncCoreError.validation(code: "INVALID_RECORD_TYPE", detail: "Duplicate field_key in type '\(id)'")
        }
        let activeDisplayNames = fields.filter(\.active).map { $0.displayName.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard Set(activeDisplayNames).count == activeDisplayNames.count else {
            throw SyncCoreError.validation(code: "INVALID_RECORD_TYPE", detail: "Duplicate active display_name in type '\(id)'")
        }
        guard fields.filter(\.highlight).count <= 2 else {
            throw SyncCoreError.validation(code: "INVALID_RECORD_TYPE", detail: "At most 2 fields can be highlighted")
        }
        _ = try parseUtcMicros(createdAt)
        _ = try parseUtcMicros(updatedAt)
        if let deletedAt = deletedAt { _ = try parseUtcMicros(deletedAt) }
        self.updatedBy = try requireIdentifier(updatedBy, label: "CustomRecordType updated_by")
        if let receivedFromPeer = receivedFromPeer {
            _ = try requireIdentifier(receivedFromPeer, label: "CustomRecordType received_from_peer")
        }
        self.name = name
        self.description = description
        self.icon = icon
        self.color = color
        self.sourceKind = sourceKind
        self.archived = archived
        self.sortOrder = sortOrder
        self.fields = fields
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.receivedFromPeer = receivedFromPeer
        self.syncSeq = syncSeq
    }

    public func encodeFieldsJSON() throws -> String {
        try CanonicalJSON.encodeValue(.array(fields.map { $0.toJSONValue() }))
    }

    public func with(syncSeq: Int64) throws -> CustomRecordType {
        try CustomRecordType(
            id: id,
            name: name,
            description: description,
            icon: icon,
            color: color,
            sourceKind: sourceKind,
            archived: archived,
            sortOrder: sortOrder,
            fields: fields,
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt,
            receivedFromPeer: receivedFromPeer,
            syncSeq: syncSeq
        )
    }

    public func toSyncRow() throws -> SyncRow {
        try SyncRow(
            table: "custom_record_types",
            pk: id,
            payload: [
                ("archived", .int(archived ? 1 : 0)),
                ("color", .string(color)),
                ("description", .string(description)),
                ("fields_json", .string(try encodeFieldsJSON())),
                ("icon", .string(icon)),
                ("name", .string(name)),
                ("sort_order", .int(sortOrder)),
                ("source_kind", .string(sourceKind.rawValue)),
            ],
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt,
            receivedFromPeer: receivedFromPeer,
            syncSeq: syncSeq
        )
    }

    private static let expectedKeys: Set<String> = [
        "name", "description", "icon", "color", "source_kind", "archived", "sort_order", "fields_json",
    ]

    public static func fromSyncRow(_ row: SyncRow) throws -> CustomRecordType {
        guard utf8Equal(row.table, "custom_record_types"), row.payloadKeySet == expectedKeys else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "custom_record_types SyncRow schema mismatch")
        }
        guard case .string(let name) = row.payloadValue(for: "name"),
              case .string(let description) = row.payloadValue(for: "description"),
              case .string(let icon) = row.payloadValue(for: "icon"),
              case .string(let color) = row.payloadValue(for: "color"),
              case .string(let rawSource) = row.payloadValue(for: "source_kind"),
              let sourceKind = RecordSourceKind(rawValue: rawSource),
              case .int(let rawArchived) = row.payloadValue(for: "archived"),
              (rawArchived == 0 || rawArchived == 1),
              case .int(let sortOrder) = row.payloadValue(for: "sort_order"),
              case .string(let rawFields) = row.payloadValue(for: "fields_json")
        else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid scalar types in custom_record_types SyncRow")
        }
        let parsed = try CanonicalJSON.decodeValue(from: rawFields)
        guard case .array(let items) = parsed else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "custom_record_types.fields_json must be array")
        }
        let decodedFields = try items.map { try RecordField.fromJSONValue($0) }
        do {
            return try CustomRecordType(
                id: row.pk,
                name: name,
                description: description,
                icon: icon,
                color: color,
                sourceKind: sourceKind,
                archived: rawArchived == 1,
                sortOrder: sortOrder,
                fields: decodedFields,
                createdAt: row.createdAt,
                updatedAt: row.updatedAt,
                updatedBy: row.updatedBy,
                deletedAt: row.deletedAt,
                receivedFromPeer: row.receivedFromPeer,
                syncSeq: row.syncSeq
            )
        } catch let err as SyncCoreError {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: err.detail)
        }
    }
}

public struct CustomRecord: Sendable, Equatable, Identifiable {
    public let id: String
    public let typeId: String
    public let sourceKind: RecordSourceKind
    public let occurredAt: String
    public let contentMd: String
    public let valueSnapshot: String
    public let fields: [String: RecordFieldValue]
    public let createdAt: String
    public let updatedAt: String
    public let updatedBy: String
    public let deletedAt: String?
    public let receivedFromPeer: String?
    public let syncSeq: Int64

    public var isDeleted: Bool { deletedAt != nil }

    public init(
        id: String,
        typeId: String,
        sourceKind: RecordSourceKind,
        occurredAt: String,
        contentMd: String,
        valueSnapshot: String,
        fields: [String: RecordFieldValue],
        createdAt: String,
        updatedAt: String,
        updatedBy: String,
        deletedAt: String? = nil,
        receivedFromPeer: String? = nil,
        syncSeq: Int64 = 0
    ) throws {
        self.id = try requireIdentifier(id, label: "CustomRecord id")
        self.typeId = try requireIdentifier(typeId, label: "CustomRecord type_id")
        self.sourceKind = sourceKind
        _ = try parseUtcMicros(occurredAt)
        self.occurredAt = occurredAt
        guard contentMd.unicodeScalars.count <= 100_000 else {
            throw SyncCoreError.validation(code: "INVALID_RECORD", detail: "content_md exceeds 100000 chars")
        }
        guard valueSnapshot.unicodeScalars.count <= 1_000 else {
            throw SyncCoreError.validation(code: "INVALID_RECORD", detail: "value_snapshot exceeds 1000 chars")
        }
        for (key, value) in fields {
            guard isValidRecordFieldKey(key) else {
                throw SyncCoreError.validation(code: "INVALID_RECORD", detail: "Invalid record field key '\(key)'")
            }
            switch value {
            case .string: break
            case .int(let i):
                guard i >= -9_007_199_254_740_991 && i <= 9_007_199_254_740_991 else {
                    throw SyncCoreError.validation(code: "INVALID_RECORD", detail: "Integer field '\(key)' out of range")
                }
            case .double(let d):
                guard d.isFinite else {
                    throw SyncCoreError.validation(code: "INVALID_RECORD", detail: "Float field '\(key)' must be finite")
                }
            }
        }
        _ = try parseUtcMicros(createdAt)
        _ = try parseUtcMicros(updatedAt)
        if let deletedAt = deletedAt { _ = try parseUtcMicros(deletedAt) }
        self.updatedBy = try requireIdentifier(updatedBy, label: "CustomRecord updated_by")
        if let receivedFromPeer = receivedFromPeer {
            _ = try requireIdentifier(receivedFromPeer, label: "CustomRecord received_from_peer")
        }
        guard syncSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_RECORD", detail: "sync_seq must be >= 0")
        }
        self.contentMd = contentMd
        self.valueSnapshot = valueSnapshot
        self.fields = fields
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.receivedFromPeer = receivedFromPeer
        self.syncSeq = syncSeq
    }

    public func validateFields(against schema: CustomRecordType, previous: CustomRecord?) throws {
        guard schema.sourceKind == sourceKind else {
            throw SyncCoreError.validation(code: "INVALID_RECORD", detail: "Record source_kind does not match type")
        }
        let definitions = Dictionary(uniqueKeysWithValues: schema.fields.map { ($0.fieldKey, $0) })
        let oldFields = previous?.fields ?? [:]
        for (key, value) in fields {
            guard let def = definitions[key], def.accepts(value) else {
                throw SyncCoreError.validation(code: "INVALID_RECORD", detail: "Field '\(key)' value does not match type schema")
            }
            if !def.active {
                guard oldFields[key] == value else {
                    throw SyncCoreError.validation(code: "INVALID_RECORD", detail: "Inactive field '\(key)' is read-only")
                }
            }
        }
        for (key, oldVal) in oldFields {
            if definitions[key] == nil || definitions[key]?.active == false {
                guard fields[key] == oldVal else {
                    throw SyncCoreError.validation(code: "INVALID_RECORD", detail: "Historical inactive field '\(key)' must be preserved")
                }
            }
        }
    }

    public func encodeFieldsJSON() throws -> String {
        let pairs = fields.map { (key: $0.key, value: $0.value.toJSONValue()) }
        return try CanonicalJSON.encodeValue(.object(pairs))
    }

    public func with(
        occurredAt: String? = nil,
        contentMd: String? = nil,
        valueSnapshot: String? = nil,
        fields: [String: RecordFieldValue]? = nil,
        updatedAt: String? = nil,
        updatedBy: String? = nil,
        deletedAt: String?? = nil,
        receivedFromPeer: String?? = nil,
        syncSeq: Int64? = nil
    ) throws -> CustomRecord {
        try CustomRecord(
            id: id,
            typeId: typeId,
            sourceKind: sourceKind,
            occurredAt: occurredAt ?? self.occurredAt,
            contentMd: contentMd ?? self.contentMd,
            valueSnapshot: valueSnapshot ?? self.valueSnapshot,
            fields: fields ?? self.fields,
            createdAt: createdAt,
            updatedAt: updatedAt ?? self.updatedAt,
            updatedBy: updatedBy ?? self.updatedBy,
            deletedAt: deletedAt ?? self.deletedAt,
            receivedFromPeer: receivedFromPeer ?? self.receivedFromPeer,
            syncSeq: syncSeq ?? self.syncSeq
        )
    }

    public func toSyncRow() throws -> SyncRow {
        try SyncRow(
            table: "custom_records",
            pk: id,
            payload: [
                ("content_md", .string(contentMd)),
                ("fields_json", .string(try encodeFieldsJSON())),
                ("occurred_at", .string(occurredAt)),
                ("source_kind", .string(sourceKind.rawValue)),
                ("type_id", .string(typeId)),
                ("value_snapshot", .string(valueSnapshot)),
            ],
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt,
            receivedFromPeer: receivedFromPeer,
            syncSeq: syncSeq
        )
    }

    private static let expectedKeys: Set<String> = [
        "type_id", "source_kind", "occurred_at", "content_md", "value_snapshot", "fields_json",
    ]

    public static func fromSyncRow(_ row: SyncRow) throws -> CustomRecord {
        guard utf8Equal(row.table, "custom_records"), row.payloadKeySet == expectedKeys else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "custom_records SyncRow schema mismatch")
        }
        guard case .string(let typeId) = row.payloadValue(for: "type_id"),
              case .string(let rawSource) = row.payloadValue(for: "source_kind"),
              let sourceKind = RecordSourceKind(rawValue: rawSource),
              case .string(let occurredAt) = row.payloadValue(for: "occurred_at"),
              case .string(let contentMd) = row.payloadValue(for: "content_md"),
              case .string(let valueSnapshot) = row.payloadValue(for: "value_snapshot"),
              case .string(let rawFields) = row.payloadValue(for: "fields_json")
        else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid scalar types in custom_records SyncRow")
        }
        let parsed = try CanonicalJSON.decodeValue(from: rawFields)
        guard case .object(let pairs) = parsed else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "custom_records.fields_json must be JSON object")
        }
        var decodedFields: [String: RecordFieldValue] = [:]
        for (k, v) in pairs {
            decodedFields[k] = try RecordFieldValue.fromJSONValue(v)
        }
        do {
            return try CustomRecord(
                id: row.pk,
                typeId: typeId,
                sourceKind: sourceKind,
                occurredAt: occurredAt,
                contentMd: contentMd,
                valueSnapshot: valueSnapshot,
                fields: decodedFields,
                createdAt: row.createdAt,
                updatedAt: row.updatedAt,
                updatedBy: row.updatedBy,
                deletedAt: row.deletedAt,
                receivedFromPeer: row.receivedFromPeer,
                syncSeq: row.syncSeq
            )
        } catch let err as SyncCoreError {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: err.detail)
        }
    }
}

/// UI-friendly projection highlighting Decision A3 read-only fallback when a record's type was soft-deleted on Windows.
public struct CustomRecordDisplayItem: Sendable, Equatable, Identifiable {
    public var id: String { record.id }
    public let record: CustomRecord
    public let type: CustomRecordType?
    public let isDeletedTypeFallback: Bool
    public let canEdit: Bool
    public let canDelete: Bool

    public init(record: CustomRecord, type: CustomRecordType?) {
        self.record = record
        self.type = type
        let deletedFallback = (type == nil || type?.isDeleted == true)
        self.isDeletedTypeFallback = deletedFallback
        let isManual = record.sourceKind == .manual
        self.canEdit = isManual && !deletedFallback && (type?.archived == false)
        self.canDelete = isManual
    }
}

public extension StaleVersionContext {
    var latestCustomRecord: CustomRecord? {
        guard case .row(let syncRow) = latestPayload, utf8Equal(syncRow.table, "custom_records") else { return nil }
        return try? CustomRecord.fromSyncRow(syncRow)
    }
}

public enum RecordDependencyCheckStatus: Sendable, Equatable {
    case ok
    case missingType
    case staleTypeSchema
    case invalidFieldValue
    case sourceKindMismatch
}

public struct RecordDependencyCheckResult: Sendable, Equatable {
    public let status: RecordDependencyCheckStatus
    public let detail: String
    public let quarantine: Bool

    public init(status: RecordDependencyCheckStatus, detail: String = "", quarantine: Bool = false) {
        self.status = status
        self.detail = detail
        self.quarantine = quarantine
    }
}

/// Classifies sync field dependency status without mislabeling bad values as stale schema.
/// Mirrors Python `classify_record_dependency` 1:1.
public func classifyRecordDependency(
    entry: CustomRecord,
    schema: CustomRecordType?,
    localTypeRow: SyncRow? = nil,
    requiredHint: RecordTypeDependencyHint? = nil
) -> RecordDependencyCheckResult {
    guard let schema = schema else {
        return RecordDependencyCheckResult(
            status: .missingType,
            detail: "未知的记录类型",
            quarantine: false
        )
    }
    guard schema.sourceKind == entry.sourceKind else {
        return RecordDependencyCheckResult(
            status: .sourceKindMismatch,
            detail: "来源不匹配",
            quarantine: true
        )
    }

    let definitions = Dictionary(uniqueKeysWithValues: schema.fields.map { ($0.fieldKey, $0) })
    var unknownKeys: [String] = []
    for key in entry.fields.keys.sorted(by: utf8LessThan) {
        guard let value = entry.fields[key] else { continue }
        if let def = definitions[key] {
            if !def.accepts(value) {
                return RecordDependencyCheckResult(
                    status: .invalidFieldValue,
                    detail: "字段值与类型不匹配 \(key)",
                    quarantine: true
                )
            }
        } else {
            unknownKeys.append(key)
        }
    }

    if let firstMissing = unknownKeys.first {
        if let hint = requiredHint,
           let typeRow = localTypeRow,
           lwwTypeVersionReached(localTypeRow: typeRow, hint: hint)
        {
            return RecordDependencyCheckResult(
                status: .staleTypeSchema,
                detail: "类型定义已达到声明版本但仍缺少字段 \(firstMissing)",
                quarantine: true
            )
        }
        return RecordDependencyCheckResult(
            status: .staleTypeSchema,
            detail: "等待新版类型定义补齐字段 \(firstMissing)",
            quarantine: false
        )
    }

    return RecordDependencyCheckResult(status: .ok)
}
