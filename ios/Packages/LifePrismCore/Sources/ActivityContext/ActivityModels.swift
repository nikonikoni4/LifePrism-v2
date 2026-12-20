import Foundation
import LifePrismShared

public enum ActivityLabelSource: String, Sendable, Equatable, Codable, CaseIterable {
    case model
    case cache
    case manual
}

public struct WindowActivity: Sendable, Equatable, Identifiable {
    public let id: String
    public let app: String
    public let title: String
    public let startedAt: String
    public let endedAt: String
    public let createdAt: String
    public let updatedAt: String
    public let updatedBy: String
    public let deletedAt: String?
    public let receivedFromPeer: String?
    public let syncSeq: Int64

    public var isDeleted: Bool { deletedAt != nil }

    public init(
        id: String,
        app: String,
        title: String,
        startedAt: String,
        endedAt: String,
        createdAt: String,
        updatedAt: String,
        updatedBy: String,
        deletedAt: String? = nil,
        receivedFromPeer: String? = nil,
        syncSeq: Int64 = 0
    ) throws {
        self.id = try requireIdentifier(id, label: "WindowActivity id")
        guard !app.isEmpty && app.unicodeScalars.count <= 260, !app.utf8.contains(0) else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid window_activity.app")
        }
        guard title.unicodeScalars.count <= 4096, !title.utf8.contains(0) else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid window_activity.title")
        }
        let startUs = try parseUtcMicros(startedAt)
        let endUs = try parseUtcMicros(endedAt)
        guard endUs > startUs else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "window_activity ended_at must be > started_at")
        }
        _ = try parseUtcMicros(createdAt)
        _ = try parseUtcMicros(updatedAt)
        if let deletedAt = deletedAt { _ = try parseUtcMicros(deletedAt) }
        self.updatedBy = try requireIdentifier(updatedBy, label: "WindowActivity updated_by")
        if let receivedFromPeer = receivedFromPeer {
            _ = try requireIdentifier(receivedFromPeer, label: "WindowActivity received_from_peer")
        }
        guard syncSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "sync_seq must be >= 0")
        }
        self.app = app
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.receivedFromPeer = receivedFromPeer
        self.syncSeq = syncSeq
    }

    public func with(syncSeq: Int64) throws -> WindowActivity {
        try WindowActivity(
            id: id,
            app: app,
            title: title,
            startedAt: startedAt,
            endedAt: endedAt,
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
            table: "window_activity",
            pk: id,
            payload: [
                ("app", .string(app)),
                ("ended_at", .string(endedAt)),
                ("started_at", .string(startedAt)),
                ("title", .string(title)),
            ],
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt,
            receivedFromPeer: receivedFromPeer,
            syncSeq: syncSeq
        )
    }

    private static let expectedKeys: Set<String> = ["app", "title", "started_at", "ended_at"]

    public static func fromSyncRow(_ row: SyncRow) throws -> WindowActivity {
        guard utf8Equal(row.table, "window_activity"), row.payloadKeySet == expectedKeys else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "window_activity SyncRow schema mismatch")
        }
        guard case .string(let app) = row.payloadValue(for: "app"),
              case .string(let title) = row.payloadValue(for: "title"),
              case .string(let startedAt) = row.payloadValue(for: "started_at"),
              case .string(let endedAt) = row.payloadValue(for: "ended_at")
        else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid scalar types in window_activity SyncRow")
        }
        return try WindowActivity(
            id: row.pk,
            app: app,
            title: title,
            startedAt: startedAt,
            endedAt: endedAt,
            createdAt: row.createdAt,
            updatedAt: row.updatedAt,
            updatedBy: row.updatedBy,
            deletedAt: row.deletedAt,
            receivedFromPeer: row.receivedFromPeer,
            syncSeq: row.syncSeq
        )
    }
}

public struct ActivityCategory: Sendable, Equatable, Identifiable {
    public let id: String
    public let parentId: String?
    public let name: String
    public let color: String
    public let createdAt: String
    public let updatedAt: String
    public let updatedBy: String
    public let deletedAt: String?
    public let receivedFromPeer: String?
    public let syncSeq: Int64

    public var isDeleted: Bool { deletedAt != nil }

    public init(
        id: String,
        parentId: String?,
        name: String,
        color: String,
        createdAt: String,
        updatedAt: String,
        updatedBy: String,
        deletedAt: String? = nil,
        receivedFromPeer: String? = nil,
        syncSeq: Int64 = 0
    ) throws {
        self.id = try requireIdentifier(id, label: "ActivityCategory id")
        if let parentId = parentId {
            _ = try requireIdentifier(parentId, label: "ActivityCategory parent_id")
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "activity_categories.name must not be empty")
        }
        let trimmedColor = color.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedColor.isEmpty else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "activity_categories.color must not be empty")
        }
        _ = try parseUtcMicros(createdAt)
        _ = try parseUtcMicros(updatedAt)
        if let deletedAt = deletedAt { _ = try parseUtcMicros(deletedAt) }
        self.updatedBy = try requireIdentifier(updatedBy, label: "ActivityCategory updated_by")
        if let receivedFromPeer = receivedFromPeer {
            _ = try requireIdentifier(receivedFromPeer, label: "ActivityCategory received_from_peer")
        }
        guard syncSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "sync_seq must be >= 0")
        }
        self.parentId = parentId
        self.name = name
        self.color = color
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.receivedFromPeer = receivedFromPeer
        self.syncSeq = syncSeq
    }

    public func with(syncSeq: Int64) throws -> ActivityCategory {
        try ActivityCategory(
            id: id,
            parentId: parentId,
            name: name,
            color: color,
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
            table: "activity_categories",
            pk: id,
            payload: [
                ("color", .string(color)),
                ("name", .string(name)),
                ("parent_id", parentId.map { .string($0) } ?? .null),
            ],
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt,
            receivedFromPeer: receivedFromPeer,
            syncSeq: syncSeq
        )
    }

    private static let expectedKeys: Set<String> = ["name", "color", "parent_id"]

    public static func fromSyncRow(_ row: SyncRow) throws -> ActivityCategory {
        guard utf8Equal(row.table, "activity_categories"), row.payloadKeySet == expectedKeys else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "activity_categories SyncRow schema mismatch")
        }
        guard case .string(let name) = row.payloadValue(for: "name"),
              case .string(let color) = row.payloadValue(for: "color")
        else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid scalar types in activity_categories SyncRow")
        }
        let parentId: String?
        switch row.payloadValue(for: "parent_id") {
        case .null: parentId = nil
        case .string(let s): parentId = s
        default:
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "activity_categories.parent_id must be string or null")
        }
        return try ActivityCategory(
            id: row.pk,
            parentId: parentId,
            name: name,
            color: color,
            createdAt: row.createdAt,
            updatedAt: row.updatedAt,
            updatedBy: row.updatedBy,
            deletedAt: row.deletedAt,
            receivedFromPeer: row.receivedFromPeer,
            syncSeq: row.syncSeq
        )
    }
}

public struct ActivityLabel: Sendable, Equatable, Identifiable {
    public let id: String
    public let categoryId: String
    public let subcategoryId: String?
    public let source: ActivityLabelSource
    public let createdAt: String
    public let updatedAt: String
    public let updatedBy: String
    public let deletedAt: String?
    public let receivedFromPeer: String?
    public let syncSeq: Int64

    public var isDeleted: Bool { deletedAt != nil }

    public init(
        id: String,
        categoryId: String,
        subcategoryId: String?,
        source: ActivityLabelSource,
        createdAt: String,
        updatedAt: String,
        updatedBy: String,
        deletedAt: String? = nil,
        receivedFromPeer: String? = nil,
        syncSeq: Int64 = 0
    ) throws {
        self.id = try requireIdentifier(id, label: "ActivityLabel id")
        self.categoryId = try requireIdentifier(categoryId, label: "ActivityLabel category_id")
        if let subcategoryId = subcategoryId {
            _ = try requireIdentifier(subcategoryId, label: "ActivityLabel subcategory_id")
        }
        self.source = source
        _ = try parseUtcMicros(createdAt)
        _ = try parseUtcMicros(updatedAt)
        if let deletedAt = deletedAt { _ = try parseUtcMicros(deletedAt) }
        self.updatedBy = try requireIdentifier(updatedBy, label: "ActivityLabel updated_by")
        if let receivedFromPeer = receivedFromPeer {
            _ = try requireIdentifier(receivedFromPeer, label: "ActivityLabel received_from_peer")
        }
        guard syncSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "sync_seq must be >= 0")
        }
        self.subcategoryId = subcategoryId
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.receivedFromPeer = receivedFromPeer
        self.syncSeq = syncSeq
    }

    public func with(syncSeq: Int64) throws -> ActivityLabel {
        try ActivityLabel(
            id: id,
            categoryId: categoryId,
            subcategoryId: subcategoryId,
            source: source,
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
            table: "activity_labels",
            pk: id,
            payload: [
                ("category_id", .string(categoryId)),
                ("source", .string(source.rawValue)),
                ("subcategory_id", subcategoryId.map { .string($0) } ?? .null),
            ],
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt,
            receivedFromPeer: receivedFromPeer,
            syncSeq: syncSeq
        )
    }

    private static let expectedKeys: Set<String> = ["category_id", "subcategory_id", "source"]

    public static func fromSyncRow(_ row: SyncRow) throws -> ActivityLabel {
        guard utf8Equal(row.table, "activity_labels"), row.payloadKeySet == expectedKeys else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "activity_labels SyncRow schema mismatch")
        }
        guard case .string(let categoryId) = row.payloadValue(for: "category_id"),
              case .string(let rawSource) = row.payloadValue(for: "source"),
              let source = ActivityLabelSource(rawValue: rawSource)
        else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid scalar types in activity_labels SyncRow")
        }
        let subcategoryId: String?
        switch row.payloadValue(for: "subcategory_id") {
        case .null: subcategoryId = nil
        case .string(let s): subcategoryId = s
        default:
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "activity_labels.subcategory_id must be string or null")
        }
        return try ActivityLabel(
            id: row.pk,
            categoryId: categoryId,
            subcategoryId: subcategoryId,
            source: source,
            createdAt: row.createdAt,
            updatedAt: row.updatedAt,
            updatedBy: row.updatedBy,
            deletedAt: row.deletedAt,
            receivedFromPeer: row.receivedFromPeer,
            syncSeq: row.syncSeq
        )
    }
}

public struct ActivityTimelineSegment: Sendable, Equatable, Identifiable {
    public let id: String
    public let app: String
    public let title: String
    public let startedAt: String
    public let endedAt: String
    public let durationSeconds: Double
    public let categoryId: String?
    public let categoryName: String
    public let categoryColor: String
    public let subcategoryId: String?
    public let subcategoryName: String?

    public init(
        id: String,
        app: String,
        title: String,
        startedAt: String,
        endedAt: String,
        durationSeconds: Double,
        categoryId: String?,
        categoryName: String,
        categoryColor: String,
        subcategoryId: String?,
        subcategoryName: String?
    ) {
        self.id = id
        self.app = app
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationSeconds = durationSeconds
        self.categoryId = categoryId
        self.categoryName = categoryName
        self.categoryColor = categoryColor
        self.subcategoryId = subcategoryId
        self.subcategoryName = subcategoryName
    }
}

public struct CategoryDurationSummary: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let color: String
    public let durationSeconds: Double
    public let children: [SubcategoryDurationSummary]

    public init(
        id: String,
        name: String,
        color: String,
        durationSeconds: Double,
        children: [SubcategoryDurationSummary]
    ) {
        self.id = id
        self.name = name
        self.color = color
        self.durationSeconds = durationSeconds
        self.children = children
    }
}

public struct SubcategoryDurationSummary: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let color: String
    public let durationSeconds: Double

    public init(id: String, name: String, color: String, durationSeconds: Double) {
        self.id = id
        self.name = name
        self.color = color
        self.durationSeconds = durationSeconds
    }
}

public struct ActivityDailySummary: Sendable, Equatable {
    public let dateString: String
    public let totalSeconds: Double
    public let categories: [CategoryDurationSummary]
    public let topApps: [(app: String, durationSeconds: Double)]
    public let segmentCount: Int

    public static func == (lhs: ActivityDailySummary, rhs: ActivityDailySummary) -> Bool {
        guard utf8Equal(lhs.dateString, rhs.dateString),
              lhs.totalSeconds == rhs.totalSeconds,
              lhs.categories == rhs.categories,
              lhs.segmentCount == rhs.segmentCount,
              lhs.topApps.count == rhs.topApps.count
        else { return false }
        for i in 0..<lhs.topApps.count {
            if !utf8Equal(lhs.topApps[i].app, rhs.topApps[i].app)
                || lhs.topApps[i].durationSeconds != rhs.topApps[i].durationSeconds
            {
                return false
            }
        }
        return true
    }

    public init(
        dateString: String,
        totalSeconds: Double,
        categories: [CategoryDurationSummary],
        topApps: [(app: String, durationSeconds: Double)],
        segmentCount: Int
    ) {
        self.dateString = dateString
        self.totalSeconds = totalSeconds
        self.categories = categories
        self.topApps = topApps
        self.segmentCount = segmentCount
    }
}
