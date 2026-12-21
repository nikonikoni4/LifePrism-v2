import Foundation
import LifePrismShared

public enum TimeBlockValidationConstants {
    public static let maxContentChars = 200
    public static let defaultColorHex = "#fecdd3"
}

public func normalizeTimeBlockContent(_ raw: String) throws -> String {
    guard !raw.utf8.contains(0) else {
        throw SyncCoreError.validation(
            code: "INVALID_TIME_BLOCK_CONTENT",
            detail: "content must not contain NUL bytes"
        )
    }
    let normalized = normalizeLF(raw).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !normalized.isEmpty, normalized.unicodeScalars.count <= TimeBlockValidationConstants.maxContentChars else {
        throw SyncCoreError.validation(
            code: "INVALID_TIME_BLOCK_CONTENT",
            detail: "content must be trimmed and 1..\(TimeBlockValidationConstants.maxContentChars) characters"
        )
    }
    return normalized
}

public func normalizeTimeBlockColor(_ raw: String) throws -> String {
    guard !raw.utf8.contains(0) else {
        throw SyncCoreError.validation(
            code: "INVALID_TIME_BLOCK_COLOR",
            detail: "color must not contain NUL bytes"
        )
    }
    let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard isValidHexColor(cleaned, requireLowercase: true) else {
        throw SyncCoreError.validation(
            code: "INVALID_TIME_BLOCK_COLOR",
            detail: "color must be lowercase #rrggbb, got '\(raw)'"
        )
    }
    return cleaned
}

/// Standalone manual time block entity (时段记录), fully decoupled from Windows computer activity monitoring.
public struct TimeBlock: Sendable, Equatable, Identifiable {
    public let id: String
    public let content: String
    public let startedAt: String
    public let endedAt: String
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
        content: String,
        startedAt: String,
        endedAt: String,
        color: String,
        createdAt: String,
        updatedAt: String,
        updatedBy: String,
        deletedAt: String? = nil,
        receivedFromPeer: String? = nil,
        syncSeq: Int64 = 0
    ) throws {
        self.id = try requireIdentifier(id, label: "TimeBlock id")
        guard !content.utf8.contains(0), !content.utf8.contains(13) else {
            throw SyncCoreError.validation(
                code: "INVALID_TIME_BLOCK_CONTENT",
                detail: "content must use LF line endings without NUL bytes"
            )
        }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              utf8Equal(content, trimmed),
              content.unicodeScalars.count <= TimeBlockValidationConstants.maxContentChars
        else {
            throw SyncCoreError.validation(
                code: "INVALID_TIME_BLOCK_CONTENT",
                detail: "content must be trimmed and 1..\(TimeBlockValidationConstants.maxContentChars) characters"
            )
        }
        guard isValidHexColor(color, requireLowercase: true) else {
            throw SyncCoreError.validation(
                code: "INVALID_TIME_BLOCK_COLOR",
                detail: "color must match ^#[0-9a-f]{6}$, got '\(color)'"
            )
        }
        let startUs = try parseUtcMicros(startedAt)
        let endUs = try parseUtcMicros(endedAt)
        guard endUs > startUs else {
            throw SyncCoreError.validation(
                code: "INVALID_TIME_BLOCK_RANGE",
                detail: "ended_at must be strictly greater than started_at"
            )
        }
        _ = try parseUtcMicros(createdAt)
        _ = try parseUtcMicros(updatedAt)
        if let deletedAt = deletedAt { _ = try parseUtcMicros(deletedAt) }
        self.updatedBy = try requireIdentifier(updatedBy, label: "TimeBlock updated_by")
        if let receivedFromPeer = receivedFromPeer {
            _ = try requireIdentifier(receivedFromPeer, label: "TimeBlock received_from_peer")
        }
        guard syncSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_SEQ", detail: "sync_seq must be >= 0")
        }

        self.content = content
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.color = color
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.receivedFromPeer = receivedFromPeer
        self.syncSeq = syncSeq
    }

    public func with(
        content: String? = nil,
        startedAt: String? = nil,
        endedAt: String? = nil,
        color: String? = nil,
        createdAt: String? = nil,
        updatedAt: String? = nil,
        updatedBy: String? = nil,
        deletedAt: String?? = nil,
        receivedFromPeer: String?? = nil,
        syncSeq: Int64? = nil
    ) throws -> TimeBlock {
        try TimeBlock(
            id: id,
            content: content ?? self.content,
            startedAt: startedAt ?? self.startedAt,
            endedAt: endedAt ?? self.endedAt,
            color: color ?? self.color,
            createdAt: createdAt ?? self.createdAt,
            updatedAt: updatedAt ?? self.updatedAt,
            updatedBy: updatedBy ?? self.updatedBy,
            deletedAt: deletedAt ?? self.deletedAt,
            receivedFromPeer: receivedFromPeer ?? self.receivedFromPeer,
            syncSeq: syncSeq ?? self.syncSeq
        )
    }

    public func toSyncRow() throws -> SyncRow {
        try SyncRow(
            table: "time_blocks",
            pk: id,
            payload: [
                ("color", .string(color)),
                ("content", .string(content)),
                ("ended_at", .string(endedAt)),
                ("started_at", .string(startedAt)),
            ],
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt,
            receivedFromPeer: receivedFromPeer,
            syncSeq: syncSeq
        )
    }

    private static let expectedKeys: Set<String> = ["content", "started_at", "ended_at", "color"]

    public static func fromSyncRow(_ row: SyncRow) throws -> TimeBlock {
        guard utf8Equal(row.table, "time_blocks"), row.payloadKeySet == expectedKeys else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "time_blocks SyncRow schema mismatch")
        }
        guard case .string(let content) = row.payloadValue(for: "content"),
              case .string(let startedAt) = row.payloadValue(for: "started_at"),
              case .string(let endedAt) = row.payloadValue(for: "ended_at"),
              case .string(let color) = row.payloadValue(for: "color")
        else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid scalar types in time_blocks SyncRow")
        }
        return try TimeBlock(
            id: row.pk,
            content: content,
            startedAt: startedAt,
            endedAt: endedAt,
            color: color,
            createdAt: row.createdAt,
            updatedAt: row.updatedAt,
            updatedBy: row.updatedBy,
            deletedAt: row.deletedAt,
            receivedFromPeer: row.receivedFromPeer,
            syncSeq: row.syncSeq
        )
    }

    public static func == (lhs: TimeBlock, rhs: TimeBlock) -> Bool {
        utf8Equal(lhs.id, rhs.id)
            && utf8Equal(lhs.content, rhs.content)
            && utf8Equal(lhs.startedAt, rhs.startedAt)
            && utf8Equal(lhs.endedAt, rhs.endedAt)
            && utf8Equal(lhs.color, rhs.color)
            && utf8Equal(lhs.createdAt, rhs.createdAt)
            && utf8Equal(lhs.updatedAt, rhs.updatedAt)
            && utf8Equal(lhs.updatedBy, rhs.updatedBy)
            && optionalUtf8Equal(lhs.deletedAt, rhs.deletedAt)
            && optionalUtf8Equal(lhs.receivedFromPeer, rhs.receivedFromPeer)
            && lhs.syncSeq == rhs.syncSeq
    }
}

extension StaleVersionContext {
    public var latestTimeBlock: TimeBlock? {
        guard let row = latestSyncRow, utf8Equal(row.table, "time_blocks") else {
            return nil
        }
        return try? TimeBlock.fromSyncRow(row)
    }
}
