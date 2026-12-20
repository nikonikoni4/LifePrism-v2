import Foundation
import LifePrismShared

public enum ScenarioKind: String, Sendable, Equatable, Codable, CaseIterable {
    case situation
    case role
}

public enum CommitmentStatus: String, Sendable, Equatable, Codable, CaseIterable {
    case active
    case completed
    case archived
}

public func normalizeValueHexColor(_ value: String, field: String = "accent") throws -> String {
    let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard isValidHexColor(cleaned, requireLowercase: false) else {
        throw SyncCoreError.validation(
            code: "INVALID_COLOR",
            detail: "\(field) must be a 7-char hex color like #2B4C6F, got '\(value)'"
        )
    }
    return cleaned.uppercased()
}

public func hexToHaloRgb(_ hexColor: String) throws -> String {
    let cleaned = try normalizeValueHexColor(hexColor)
    let start = cleaned.index(after: cleaned.startIndex)
    let rEnd = cleaned.index(start, offsetBy: 2)
    let gEnd = cleaned.index(rEnd, offsetBy: 2)
    let r = Int(cleaned[start..<rEnd], radix: 16) ?? 0
    let g = Int(cleaned[rEnd..<gEnd], radix: 16) ?? 0
    let b = Int(cleaned[gEnd...], radix: 16) ?? 0
    return "\(r), \(g), \(b)"
}

public func normalizeHaloRgb(_ value: String, fallbackHex: String = "#2B4C6F") throws -> String {
    let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
    if cleaned.isEmpty {
        return try hexToHaloRgb(fallbackHex)
    }
    guard cleaned.unicodeScalars.count <= 32 else {
        throw SyncCoreError.validation(code: "INVALID_HALO_RGB", detail: "halo_rgb must be at most 32 characters")
    }
    return cleaned
}

private func extractFiniteDouble(_ scalar: SyncScalar?, field: String) throws -> Double {
    switch scalar {
    case .double(let d) where d.isFinite:
        return d == 0.0 ? 0.0 : d
    case .int(let i):
        return Double(i)
    default:
        throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "\(field) must be a finite number")
    }
}

public struct CoreValue: Sendable, Equatable, Identifiable {
    public let id: String
    public let roman: String
    public let keyword: String
    public let english: String
    public let essence: String
    public let accent: String
    public let haloRgb: String
    public let worldX: Double
    public let worldY: Double
    public let worldZ: Double
    public let mobileX: Double
    public let mobileY: Double
    public let sortOrder: Int64
    public let createdAt: String
    public let updatedAt: String
    public let updatedBy: String
    public let deletedAt: String?
    public let receivedFromPeer: String?
    public let syncSeq: Int64

    public var isDeleted: Bool { deletedAt != nil }

    public init(
        id: String,
        roman: String,
        keyword: String,
        english: String,
        essence: String,
        accent: String,
        haloRgb: String,
        worldX: Double,
        worldY: Double,
        worldZ: Double,
        mobileX: Double,
        mobileY: Double,
        sortOrder: Int64,
        createdAt: String,
        updatedAt: String,
        updatedBy: String,
        deletedAt: String? = nil,
        receivedFromPeer: String? = nil,
        syncSeq: Int64 = 0
    ) throws {
        self.id = try requireIdentifier(id, label: "CoreValue id")
        guard roman.unicodeScalars.count <= 16 else {
            throw SyncCoreError.validation(code: "INVALID_ROMAN", detail: "roman must be at most 16 characters")
        }
        let trimmedKw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKw.isEmpty, utf8Equal(trimmedKw, keyword), trimmedKw.unicodeScalars.count <= 32 else {
            throw SyncCoreError.validation(code: "INVALID_KEYWORD", detail: "keyword must be trimmed and 1..32 characters")
        }
        guard english.unicodeScalars.count <= 48 else {
            throw SyncCoreError.validation(code: "INVALID_ENGLISH", detail: "english must be at most 48 characters")
        }
        guard essence.unicodeScalars.count <= 400 else {
            throw SyncCoreError.validation(code: "INVALID_ESSENCE", detail: "essence must be at most 400 characters")
        }
        guard isValidHexColor(accent, requireLowercase: false) else {
            throw SyncCoreError.validation(code: "INVALID_COLOR", detail: "accent must be #RRGGBB")
        }
        _ = try normalizeHaloRgb(haloRgb, fallbackHex: accent)
        guard worldX.isFinite, worldY.isFinite, worldZ.isFinite, mobileX.isFinite, mobileY.isFinite else {
            throw SyncCoreError.validation(code: "INVALID_NUMBER", detail: "CoreValue spatial coordinates must be finite")
        }
        guard sortOrder >= 0, syncSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_SORT_ORDER", detail: "sort_order and sync_seq must be >= 0")
        }
        _ = try parseUtcMicros(createdAt)
        _ = try parseUtcMicros(updatedAt)
        if let deletedAt = deletedAt { _ = try parseUtcMicros(deletedAt) }
        self.updatedBy = try requireIdentifier(updatedBy, label: "CoreValue updated_by")
        if let receivedFromPeer = receivedFromPeer {
            _ = try requireIdentifier(receivedFromPeer, label: "CoreValue received_from_peer")
        }
        self.roman = roman
        self.keyword = keyword
        self.english = english
        self.essence = essence
        self.accent = accent
        self.haloRgb = haloRgb
        self.worldX = worldX == 0.0 ? 0.0 : worldX
        self.worldY = worldY == 0.0 ? 0.0 : worldY
        self.worldZ = worldZ == 0.0 ? 0.0 : worldZ
        self.mobileX = mobileX == 0.0 ? 0.0 : mobileX
        self.mobileY = mobileY == 0.0 ? 0.0 : mobileY
        self.sortOrder = sortOrder
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.receivedFromPeer = receivedFromPeer
        self.syncSeq = syncSeq
    }

    public func with(
        roman: String? = nil,
        keyword: String? = nil,
        english: String? = nil,
        essence: String? = nil,
        accent: String? = nil,
        haloRgb: String? = nil,
        worldX: Double? = nil,
        worldY: Double? = nil,
        worldZ: Double? = nil,
        mobileX: Double? = nil,
        mobileY: Double? = nil,
        sortOrder: Int64? = nil,
        updatedAt: String? = nil,
        updatedBy: String? = nil,
        deletedAt: String?? = nil,
        receivedFromPeer: String?? = nil,
        syncSeq: Int64? = nil
    ) throws -> CoreValue {
        try CoreValue(
            id: id,
            roman: roman ?? self.roman,
            keyword: keyword ?? self.keyword,
            english: english ?? self.english,
            essence: essence ?? self.essence,
            accent: accent ?? self.accent,
            haloRgb: haloRgb ?? self.haloRgb,
            worldX: worldX ?? self.worldX,
            worldY: worldY ?? self.worldY,
            worldZ: worldZ ?? self.worldZ,
            mobileX: mobileX ?? self.mobileX,
            mobileY: mobileY ?? self.mobileY,
            sortOrder: sortOrder ?? self.sortOrder,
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
            table: "core_values",
            pk: id,
            payload: [
                ("accent", .string(accent)),
                ("english", .string(english)),
                ("essence", .string(essence)),
                ("halo_rgb", .string(haloRgb)),
                ("keyword", .string(keyword)),
                ("mobile_x", .double(mobileX)),
                ("mobile_y", .double(mobileY)),
                ("roman", .string(roman)),
                ("sort_order", .int(sortOrder)),
                ("world_x", .double(worldX)),
                ("world_y", .double(worldY)),
                ("world_z", .double(worldZ)),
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
        "roman", "keyword", "english", "essence", "accent", "halo_rgb",
        "world_x", "world_y", "world_z", "mobile_x", "mobile_y", "sort_order",
    ]

    public static func fromSyncRow(_ row: SyncRow) throws -> CoreValue {
        guard utf8Equal(row.table, "core_values"), row.payloadKeySet == expectedKeys else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "core_values SyncRow schema mismatch")
        }
        guard case .string(let roman) = row.payloadValue(for: "roman"),
              case .string(let keyword) = row.payloadValue(for: "keyword"),
              case .string(let english) = row.payloadValue(for: "english"),
              case .string(let essence) = row.payloadValue(for: "essence"),
              case .string(let accent) = row.payloadValue(for: "accent"),
              case .string(let haloRgb) = row.payloadValue(for: "halo_rgb"),
              case .int(let sortOrder) = row.payloadValue(for: "sort_order")
        else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid scalar types in core_values SyncRow")
        }
        let wx = try extractFiniteDouble(row.payloadValue(for: "world_x"), field: "world_x")
        let wy = try extractFiniteDouble(row.payloadValue(for: "world_y"), field: "world_y")
        let wz = try extractFiniteDouble(row.payloadValue(for: "world_z"), field: "world_z")
        let mx = try extractFiniteDouble(row.payloadValue(for: "mobile_x"), field: "mobile_x")
        let my = try extractFiniteDouble(row.payloadValue(for: "mobile_y"), field: "mobile_y")
        do {
            return try CoreValue(
                id: row.pk,
                roman: roman,
                keyword: keyword,
                english: english,
                essence: essence,
                accent: accent,
                haloRgb: haloRgb,
                worldX: wx,
                worldY: wy,
                worldZ: wz,
                mobileX: mx,
                mobileY: my,
                sortOrder: sortOrder,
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

public struct ValueScenario: Sendable, Equatable, Identifiable {
    public let id: String
    public let valueId: String
    public let kind: ScenarioKind
    public let context: String
    public let commitment: String
    public let practice: String
    public let quadrant: Int64
    public let sortOrder: Int64
    public let createdAt: String
    public let updatedAt: String
    public let updatedBy: String
    public let deletedAt: String?
    public let receivedFromPeer: String?
    public let syncSeq: Int64

    public var isDeleted: Bool { deletedAt != nil }

    public init(
        id: String,
        valueId: String,
        kind: ScenarioKind,
        context: String,
        commitment: String,
        practice: String,
        quadrant: Int64,
        sortOrder: Int64,
        createdAt: String,
        updatedAt: String,
        updatedBy: String,
        deletedAt: String? = nil,
        receivedFromPeer: String? = nil,
        syncSeq: Int64 = 0
    ) throws {
        self.id = try requireIdentifier(id, label: "ValueScenario id")
        self.valueId = try requireIdentifier(valueId, label: "ValueScenario value_id")
        self.kind = kind
        let trimmedCtx = context.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCtx.isEmpty, utf8Equal(trimmedCtx, context), trimmedCtx.unicodeScalars.count <= 200 else {
            throw SyncCoreError.validation(code: "INVALID_CONTEXT", detail: "context must be trimmed and 1..200 chars")
        }
        let trimmedCmt = commitment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCmt.isEmpty, utf8Equal(trimmedCmt, commitment), trimmedCmt.unicodeScalars.count <= 400 else {
            throw SyncCoreError.validation(code: "INVALID_COMMITMENT", detail: "commitment must be trimmed and 1..400 chars")
        }
        guard practice.unicodeScalars.count <= 1000 else {
            throw SyncCoreError.validation(code: "INVALID_PRACTICE", detail: "practice must be <= 1000 chars")
        }
        guard quadrant >= 0 && quadrant <= 3 else {
            throw SyncCoreError.validation(code: "INVALID_QUADRANT", detail: "quadrant must be 0..3")
        }
        guard sortOrder >= 0, syncSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_SORT_ORDER", detail: "sort_order and sync_seq must be >= 0")
        }
        _ = try parseUtcMicros(createdAt)
        _ = try parseUtcMicros(updatedAt)
        if let deletedAt = deletedAt { _ = try parseUtcMicros(deletedAt) }
        self.updatedBy = try requireIdentifier(updatedBy, label: "ValueScenario updated_by")
        if let receivedFromPeer = receivedFromPeer {
            _ = try requireIdentifier(receivedFromPeer, label: "ValueScenario received_from_peer")
        }
        self.context = context
        self.commitment = commitment
        self.practice = practice
        self.quadrant = quadrant
        self.sortOrder = sortOrder
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.receivedFromPeer = receivedFromPeer
        self.syncSeq = syncSeq
    }

    public func with(
        kind: ScenarioKind? = nil,
        context: String? = nil,
        commitment: String? = nil,
        practice: String? = nil,
        quadrant: Int64? = nil,
        sortOrder: Int64? = nil,
        updatedAt: String? = nil,
        updatedBy: String? = nil,
        deletedAt: String?? = nil,
        receivedFromPeer: String?? = nil,
        syncSeq: Int64? = nil
    ) throws -> ValueScenario {
        try ValueScenario(
            id: id,
            valueId: valueId,
            kind: kind ?? self.kind,
            context: context ?? self.context,
            commitment: commitment ?? self.commitment,
            practice: practice ?? self.practice,
            quadrant: quadrant ?? self.quadrant,
            sortOrder: sortOrder ?? self.sortOrder,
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
            table: "value_scenarios",
            pk: id,
            payload: [
                ("commitment", .string(commitment)),
                ("context", .string(context)),
                ("kind", .string(kind.rawValue)),
                ("practice", .string(practice)),
                ("quadrant", .int(quadrant)),
                ("sort_order", .int(sortOrder)),
                ("value_id", .string(valueId)),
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
        "value_id", "kind", "context", "commitment", "practice", "quadrant", "sort_order",
    ]

    public static func fromSyncRow(_ row: SyncRow) throws -> ValueScenario {
        guard utf8Equal(row.table, "value_scenarios"), row.payloadKeySet == expectedKeys else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "value_scenarios SyncRow schema mismatch")
        }
        guard case .string(let valueId) = row.payloadValue(for: "value_id"),
              case .string(let rawKind) = row.payloadValue(for: "kind"),
              let kind = ScenarioKind(rawValue: rawKind),
              case .string(let context) = row.payloadValue(for: "context"),
              case .string(let commitment) = row.payloadValue(for: "commitment"),
              case .string(let practice) = row.payloadValue(for: "practice"),
              case .int(let quadrant) = row.payloadValue(for: "quadrant"),
              case .int(let sortOrder) = row.payloadValue(for: "sort_order")
        else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid scalar types in value_scenarios SyncRow")
        }
        do {
            return try ValueScenario(
                id: row.pk,
                valueId: valueId,
                kind: kind,
                context: context,
                commitment: commitment,
                practice: practice,
                quadrant: quadrant,
                sortOrder: sortOrder,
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

public struct ValueFilament: Sendable, Equatable, Identifiable {
    public let id: String
    public let fromValueId: String
    public let toValueId: String
    public let tension: Double
    public let createdAt: String
    public let updatedAt: String
    public let updatedBy: String
    public let deletedAt: String?
    public let receivedFromPeer: String?
    public let syncSeq: Int64

    public var isDeleted: Bool { deletedAt != nil }

    public init(
        id: String,
        fromValueId: String,
        toValueId: String,
        tension: Double,
        createdAt: String,
        updatedAt: String,
        updatedBy: String,
        deletedAt: String? = nil,
        receivedFromPeer: String? = nil,
        syncSeq: Int64 = 0
    ) throws {
        self.id = try requireIdentifier(id, label: "ValueFilament id")
        self.fromValueId = try requireIdentifier(fromValueId, label: "ValueFilament from_value_id")
        self.toValueId = try requireIdentifier(toValueId, label: "ValueFilament to_value_id")
        guard !utf8Equal(fromValueId, toValueId) else {
            throw SyncCoreError.validation(code: "INVALID_FILAMENT", detail: "from_value_id and to_value_id must differ")
        }
        guard tension.isFinite && tension >= 0.0 && tension <= 1.0 else {
            throw SyncCoreError.validation(code: "INVALID_TENSION", detail: "tension must be between 0.0 and 1.0")
        }
        guard syncSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_SEQ", detail: "sync_seq must be >= 0")
        }
        _ = try parseUtcMicros(createdAt)
        _ = try parseUtcMicros(updatedAt)
        if let deletedAt = deletedAt { _ = try parseUtcMicros(deletedAt) }
        self.updatedBy = try requireIdentifier(updatedBy, label: "ValueFilament updated_by")
        if let receivedFromPeer = receivedFromPeer {
            _ = try requireIdentifier(receivedFromPeer, label: "ValueFilament received_from_peer")
        }
        self.tension = tension == 0.0 ? 0.0 : tension
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.receivedFromPeer = receivedFromPeer
        self.syncSeq = syncSeq
    }

    public func with(
        tension: Double? = nil,
        updatedAt: String? = nil,
        updatedBy: String? = nil,
        deletedAt: String?? = nil,
        receivedFromPeer: String?? = nil,
        syncSeq: Int64? = nil
    ) throws -> ValueFilament {
        try ValueFilament(
            id: id,
            fromValueId: fromValueId,
            toValueId: toValueId,
            tension: tension ?? self.tension,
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
            table: "value_filaments",
            pk: id,
            payload: [
                ("from_value_id", .string(fromValueId)),
                ("tension", .double(tension)),
                ("to_value_id", .string(toValueId)),
            ],
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt,
            receivedFromPeer: receivedFromPeer,
            syncSeq: syncSeq
        )
    }

    private static let expectedKeys: Set<String> = ["from_value_id", "to_value_id", "tension"]

    public static func fromSyncRow(_ row: SyncRow) throws -> ValueFilament {
        guard utf8Equal(row.table, "value_filaments"), row.payloadKeySet == expectedKeys else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "value_filaments SyncRow schema mismatch")
        }
        guard case .string(let fromId) = row.payloadValue(for: "from_value_id"),
              case .string(let toId) = row.payloadValue(for: "to_value_id")
        else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid scalar types in value_filaments SyncRow")
        }
        let tension = try extractFiniteDouble(row.payloadValue(for: "tension"), field: "tension")
        do {
            return try ValueFilament(
                id: row.pk,
                fromValueId: fromId,
                toValueId: toId,
                tension: tension,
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

public struct Commitment: Sendable, Equatable, Identifiable {
    public let id: String
    public let content: String
    public let valueLabel: String
    public let status: CommitmentStatus
    public let statusNote: String
    public let createdAt: String
    public let updatedAt: String
    public let updatedBy: String
    public let deletedAt: String?
    public let receivedFromPeer: String?
    public let syncSeq: Int64

    public var isDeleted: Bool { deletedAt != nil }

    public init(
        id: String,
        content: String,
        valueLabel: String,
        status: CommitmentStatus,
        statusNote: String,
        createdAt: String,
        updatedAt: String,
        updatedBy: String,
        deletedAt: String? = nil,
        receivedFromPeer: String? = nil,
        syncSeq: Int64 = 0
    ) throws {
        self.id = try requireIdentifier(id, label: "Commitment id")
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, utf8Equal(trimmed, content), trimmed.unicodeScalars.count <= 500 else {
            throw SyncCoreError.validation(code: "INVALID_COMMITMENT_CONTENT", detail: "content must be trimmed and 1..500 chars")
        }
        guard valueLabel.unicodeScalars.count <= 120 else {
            throw SyncCoreError.validation(code: "INVALID_VALUE_LABEL", detail: "value_label must be <= 120 chars")
        }
        guard statusNote.unicodeScalars.count <= 300 else {
            throw SyncCoreError.validation(code: "INVALID_STATUS_NOTE", detail: "status_note must be <= 300 chars")
        }
        guard syncSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_SEQ", detail: "sync_seq must be >= 0")
        }
        _ = try parseUtcMicros(createdAt)
        _ = try parseUtcMicros(updatedAt)
        if let deletedAt = deletedAt { _ = try parseUtcMicros(deletedAt) }
        self.updatedBy = try requireIdentifier(updatedBy, label: "Commitment updated_by")
        if let receivedFromPeer = receivedFromPeer {
            _ = try requireIdentifier(receivedFromPeer, label: "Commitment received_from_peer")
        }
        self.content = content
        self.valueLabel = valueLabel
        self.status = status
        self.statusNote = statusNote
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.receivedFromPeer = receivedFromPeer
        self.syncSeq = syncSeq
    }

    public func with(
        content: String? = nil,
        valueLabel: String? = nil,
        status: CommitmentStatus? = nil,
        statusNote: String? = nil,
        updatedAt: String? = nil,
        updatedBy: String? = nil,
        deletedAt: String?? = nil,
        receivedFromPeer: String?? = nil,
        syncSeq: Int64? = nil
    ) throws -> Commitment {
        try Commitment(
            id: id,
            content: content ?? self.content,
            valueLabel: valueLabel ?? self.valueLabel,
            status: status ?? self.status,
            statusNote: statusNote ?? self.statusNote,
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
            table: "commitments",
            pk: id,
            payload: [
                ("content", .string(content)),
                ("status", .string(status.rawValue)),
                ("status_note", .string(statusNote)),
                ("value_label", .string(valueLabel)),
            ],
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt,
            receivedFromPeer: receivedFromPeer,
            syncSeq: syncSeq
        )
    }

    private static let expectedKeys: Set<String> = ["content", "value_label", "status", "status_note"]

    public static func fromSyncRow(_ row: SyncRow) throws -> Commitment {
        guard utf8Equal(row.table, "commitments"), row.payloadKeySet == expectedKeys else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "commitments SyncRow schema mismatch")
        }
        guard case .string(let content) = row.payloadValue(for: "content"),
              case .string(let valueLabel) = row.payloadValue(for: "value_label"),
              case .string(let rawStatus) = row.payloadValue(for: "status"),
              let status = CommitmentStatus(rawValue: rawStatus),
              case .string(let statusNote) = row.payloadValue(for: "status_note")
        else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid scalar types in commitments SyncRow")
        }
        do {
            return try Commitment(
                id: row.pk,
                content: content,
                valueLabel: valueLabel,
                status: status,
                statusNote: statusNote,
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

public struct CoreValueWithScenarios: Sendable, Equatable, Identifiable {
    public var id: String { value.id }
    public let value: CoreValue
    public let scenarios: [ValueScenario]

    public init(value: CoreValue, scenarios: [ValueScenario]) {
        self.value = value
        self.scenarios = scenarios
    }
}

public struct ValueUniverseSnapshot: Sendable, Equatable {
    public let values: [CoreValueWithScenarios]
    public let filaments: [ValueFilament]

    public init(values: [CoreValueWithScenarios], filaments: [ValueFilament]) {
        self.values = values
        self.filaments = filaments
    }
}
