import Foundation
import LifePrismInfra
import LifePrismShared

/// Application service for standalone bidirectional Time Blocks (时段记录).
public final class TimeBlockService: @unchecked Sendable {
    public let db: SqliteDatabase
    public let repo: SqliteTimeBlockRepository

    public var instanceId: String { db.instanceId }

    public init(db: SqliteDatabase, repo: SqliteTimeBlockRepository? = nil) {
        self.db = db
        self.repo = repo ?? SqliteTimeBlockRepository(db: db)
    }

    public func listBlocks(startUtc: String, endUtc: String) throws -> [TimeBlock] {
        let startUs = try parseUtcMicros(startUtc)
        let endUs = try parseUtcMicros(endUtc)
        guard endUs > startUs else {
            throw SyncCoreError.validation(
                code: "INVALID_TIME_BLOCK_QUERY",
                detail: "end_utc must be strictly greater than start_utc"
            )
        }
        return try db.inRead {
            try repo.listOverlapping(startUtc: startUtc, endUtc: endUtc)
        }
    }

    public func listBlocks(
        dateString: String,
        timeZone: TimeZone = .autoupdatingCurrent
    ) throws -> [TimeBlock] {
        let bounds = try localDayUtcBounds(dateString: dateString, timeZone: timeZone)
        return try listBlocks(startUtc: bounds.startUtc, endUtc: bounds.endUtc)
    }

    public func listActiveDateKeys(
        year: Int,
        month: Int,
        timeZone: TimeZone = .autoupdatingCurrent
    ) throws -> Set<String> {
        guard year >= 1 && year <= 9999 && month >= 1 && month <= 12 else { return [] }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        guard let monthStart = cal.date(from: DateComponents(year: year, month: month, day: 1, hour: 0, minute: 0, second: 0)),
              let nextMonthStart = cal.date(byAdding: .month, value: 1, to: monthStart)
        else { return [] }

        let monthStartUs = Int64((monthStart.timeIntervalSince1970 * 1_000_000.0).rounded())
        let monthEndUs = Int64((nextMonthStart.timeIntervalSince1970 * 1_000_000.0).rounded())
        let rows = try db.inRead {
            try repo.listOverlapping(
                startUtc: formatUtcMicros(monthStartUs),
                endUtc: formatUtcMicros(monthEndUs)
            )
        }

        var keys = Set<String>()
        for row in rows {
            let sUs = max(monthStartUs, try parseUtcMicros(row.startedAt))
            let eUs = min(monthEndUs, try parseUtcMicros(row.endedAt))
            guard eUs > sUs else { continue }
            var cursor = Date(timeIntervalSince1970: Double(sUs) / 1_000_000.0)
            let endDate = Date(timeIntervalSince1970: Double(max(sUs, eUs - 1_000)) / 1_000_000.0)
            let endKey = todayLocalDateString(date: endDate, timeZone: timeZone)
            var guardCount = 0
            while guardCount < 40 {
                let dayKey = todayLocalDateString(date: cursor, timeZone: timeZone)
                keys.insert(dayKey)
                if dayKey >= endKey { break }
                guard let nextDay = cal.date(byAdding: .day, value: 1, to: cursor) else { break }
                cursor = nextDay
                guardCount += 1
            }
        }
        return keys
    }

    public func getBlock(id: String) throws -> TimeBlock? {
        let checkedId = try requireIdentifier(id, label: "block_id")
        return try db.inRead {
            guard let existing = try repo.fetchBlock(id: checkedId), !existing.isDeleted else {
                return nil
            }
            return existing
        }
    }

    public func getBlockSnapshot(id: String) throws -> VersionSnapshot<TimeBlock> {
        let checkedId = try requireIdentifier(id, label: "block_id")
        return try db.inRead {
            let existing = try repo.fetchBlock(id: checkedId)
            return try Self.makeSnapshot(id: checkedId, existing: existing, instanceId: instanceId)
        }
    }

    public func countActive() throws -> Int {
        try db.inRead { try repo.countActive() }
    }

    @discardableResult
    public func createBlock(
        content: String,
        startedAt: String,
        endedAt: String,
        color: String = TimeBlockValidationConstants.defaultColorHex,
        blockId: String? = nil
    ) throws -> TimeBlock {
        let cleanContent = try normalizeTimeBlockContent(content)
        let cleanColor = try normalizeTimeBlockColor(color)
        let startUs = try parseUtcMicros(startedAt)
        let endUs = try parseUtcMicros(endedAt)
        guard endUs > startUs else {
            throw SyncCoreError.validation(
                code: "INVALID_TIME_BLOCK_RANGE",
                detail: "ended_at must be strictly greater than started_at"
            )
        }
        let resolvedId = try blockId.map { try requireIdentifier($0, label: "id") } ?? UUIDv7Generator.shared.next()

        return try db.inTransaction {
            let now = formatUtcMicros(db.clock.nowUtcMicros())
            let seq = try db.nextSyncSeq()
            let item = try TimeBlock(
                id: resolvedId,
                content: cleanContent,
                startedAt: startedAt,
                endedAt: endedAt,
                color: cleanColor,
                createdAt: now,
                updatedAt: now,
                updatedBy: instanceId,
                deletedAt: nil,
                receivedFromPeer: nil,
                syncSeq: seq
            )
            try repo.upsertBlock(item)
            return item
        }
    }

    @discardableResult
    public func updateBlock(
        id: String,
        content: String? = nil,
        startedAt: String? = nil,
        endedAt: String? = nil,
        color: String? = nil,
        expected: ExpectedVersion? = nil
    ) throws -> TimeBlock {
        let checkedId = try requireIdentifier(id, label: "block_id")
        let nextContent = try content.map { try normalizeTimeBlockContent($0) }
        let nextColor = try color.map { try normalizeTimeBlockColor($0) }
        if let s = startedAt { _ = try parseUtcMicros(s) }
        if let e = endedAt { _ = try parseUtcMicros(e) }

        return try db.inTransaction {
            let existing = try repo.fetchBlock(id: checkedId)
            if let expected = expected {
                let actual = try Self.makeSnapshot(id: checkedId, existing: existing, instanceId: instanceId)
                try verifyExpectedVersion(expected: expected, actual: actual) { block in
                    .row(try block.toSyncRow())
                }
            }
            guard let current = existing, !current.isDeleted else {
                throw SyncCoreError.notFound(code: "NOT_FOUND", detail: "TimeBlock not found: \(checkedId)")
            }

            let finalContent = nextContent ?? current.content
            let finalStart = startedAt ?? current.startedAt
            let finalEnd = endedAt ?? current.endedAt
            let finalColor = nextColor ?? current.color

            if utf8Equal(finalContent, current.content)
                && utf8Equal(finalStart, current.startedAt)
                && utf8Equal(finalEnd, current.endedAt)
                && utf8Equal(finalColor, current.color)
            {
                return current
            }

            let ts = try hlcNext(nowUs: db.clock.nowUtcMicros(), prev: current.updatedAt)
            let seq = try db.nextSyncSeq()
            let updated = try current.with(
                content: finalContent,
                startedAt: finalStart,
                endedAt: finalEnd,
                color: finalColor,
                updatedAt: ts,
                updatedBy: instanceId,
                receivedFromPeer: .some(nil),
                syncSeq: seq
            )
            try repo.upsertBlock(updated)
            return updated
        }
    }

    @discardableResult
    public func deleteBlock(
        id: String,
        expected: ExpectedVersion? = nil
    ) throws -> DeleteResult {
        let checkedId = try requireIdentifier(id, label: "block_id")
        return try db.inTransaction {
            let existing = try repo.fetchBlock(id: checkedId)
            if let expected = expected {
                let actual = try Self.makeSnapshot(id: checkedId, existing: existing, instanceId: instanceId)
                try verifyExpectedVersion(expected: expected, actual: actual) { block in
                    .row(try block.toSyncRow())
                }
                if let current = existing, current.isDeleted {
                    return DeleteResult(
                        deleted: false,
                        instanceId: instanceId,
                        resourceState: .deleted,
                        syncSeq: current.syncSeq,
                        deletedAt: current.deletedAt
                    )
                }
            }
            guard let current = existing, !current.isDeleted else {
                throw SyncCoreError.notFound(code: "NOT_FOUND", detail: "TimeBlock not found: \(checkedId)")
            }

            let ts = try hlcNext(nowUs: db.clock.nowUtcMicros(), prev: current.updatedAt)
            let seq = try db.nextSyncSeq()
            let deleted = try current.with(
                updatedAt: ts,
                updatedBy: instanceId,
                deletedAt: .some(ts),
                receivedFromPeer: .some(nil),
                syncSeq: seq
            )
            try repo.upsertBlock(deleted)
            return DeleteResult(
                deleted: true,
                instanceId: instanceId,
                resourceState: .deleted,
                syncSeq: seq,
                deletedAt: ts
            )
        }
    }

    private static func makeSnapshot(
        id: String,
        existing: TimeBlock?,
        instanceId: String
    ) throws -> VersionSnapshot<TimeBlock> {
        guard let existing = existing else {
            return try VersionSnapshot(
                resourceType: "time_block",
                resourceId: id,
                instanceId: instanceId,
                state: .absent,
                syncSeq: 0
            )
        }
        if let deletedAt = existing.deletedAt {
            return try VersionSnapshot(
                resourceType: "time_block",
                resourceId: id,
                instanceId: instanceId,
                state: .deleted,
                syncSeq: existing.syncSeq,
                deletedAt: deletedAt
            )
        }
        return try VersionSnapshot(
            resourceType: "time_block",
            resourceId: id,
            instanceId: instanceId,
            state: .active,
            syncSeq: existing.syncSeq,
            latest: existing
        )
    }
}
