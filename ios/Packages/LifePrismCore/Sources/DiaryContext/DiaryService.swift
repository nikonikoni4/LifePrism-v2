import Foundation
import LifePrismInfra
import LifePrismShared

public final class DiaryService: @unchecked Sendable {
    public let db: SqliteDatabase
    public let repo: SqliteDiaryRepository

    public var instanceId: String { db.instanceId }

    public init(db: SqliteDatabase, repo: SqliteDiaryRepository? = nil) {
        self.db = db
        self.repo = repo ?? SqliteDiaryRepository(db: db)
    }

    private func makeSnapshot(date: String, existing: DiaryEntry?) throws -> DiaryVersionSnapshot {
        guard let existing = existing else {
            return try DiaryVersionSnapshot(
                resourceType: "diary",
                resourceId: date,
                instanceId: instanceId,
                state: .absent,
                syncSeq: 0,
                deletedAt: nil,
                latest: nil
            )
        }
        if existing.isDeleted {
            return try DiaryVersionSnapshot(
                resourceType: "diary",
                resourceId: date,
                instanceId: instanceId,
                state: .deleted,
                syncSeq: existing.syncSeq,
                deletedAt: existing.deletedAt,
                latest: nil
            )
        }
        return try DiaryVersionSnapshot(
            resourceType: "diary",
            resourceId: date,
            instanceId: instanceId,
            state: .active,
            syncSeq: existing.syncSeq,
            deletedAt: nil,
            latest: existing
        )
    }

    public func getDiarySnapshot(date: String) throws -> DiaryVersionSnapshot {
        let checkedDate = try validateLocalDate(date)
        return try db.inRead {
            let existing = try repo.fetchDiary(date: checkedDate)
            return try makeSnapshot(date: checkedDate, existing: existing)
        }
    }

    public func getDiary(date: String) throws -> DiaryEntry? {
        let checkedDate = try validateLocalDate(date)
        return try db.inRead {
            guard let entry = try repo.fetchDiary(date: checkedDate), !entry.isDeleted else { return nil }
            return entry
        }
    }

    public func listActiveDiaries() throws -> [DiaryEntry] {
        try db.inRead {
            try repo.listActiveDiaries()
        }
    }

    public func listActiveDiaries(startDate: String, endDate: String) throws -> [DiaryEntry] {
        try db.inRead {
            try repo.listActiveDiaries(startDate: startDate, endDate: endDate)
        }
    }

    @discardableResult
    public func saveDiary(
        date: String,
        contentMd: String,
        expected: ExpectedVersion
    ) throws -> DiaryEntry {
        let checkedDate = try validateLocalDate(date)
        return try db.inTransaction {
            let existing = try repo.fetchDiary(date: checkedDate)
            let actual = try makeSnapshot(date: checkedDate, existing: existing)
            try verifyExpectedDiaryVersion(expected: expected, actual: actual)

            let normalized = normalizeDiaryContent(contentMd)
            if let existing = existing, !existing.isDeleted, utf8Equal(existing.contentMd, normalized) {
                return existing
            }
            let nowUs = db.clock.nowUtcMicros()
            let updated: DiaryEntry
            if let existing = existing {
                updated = try existing.edited(contentMd: normalized, nowUs: nowUs, actor: instanceId)
            } else {
                updated = try DiaryEntry.create(
                    diaryDate: checkedDate,
                    contentMd: normalized,
                    nowUs: nowUs,
                    actor: instanceId
                )
            }
            let seq = try db.nextSyncSeq()
            let saved = try updated.with(syncSeq: seq)
            try repo.upsertDiary(saved)
            return saved
        }
    }

    @discardableResult
    public func deleteDiary(date: String, expected: ExpectedVersion) throws -> DiaryDeleteResult {
        let checkedDate = try validateLocalDate(date)
        return try db.inTransaction {
            let existing = try repo.fetchDiary(date: checkedDate)
            let actual = try makeSnapshot(date: checkedDate, existing: existing)
            try verifyExpectedDiaryVersion(expected: expected, actual: actual)

            guard let existing = existing, !existing.isDeleted else {
                return DiaryDeleteResult(
                    deleted: false,
                    instanceId: instanceId,
                    resourceState: actual.state,
                    syncSeq: actual.syncSeq,
                    deletedAt: actual.deletedAt
                )
            }
            let deleted = try existing.softDeleted(nowUs: db.clock.nowUtcMicros(), actor: instanceId)
            let seq = try db.nextSyncSeq()
            let saved = try deleted.with(syncSeq: seq)
            try repo.upsertDiary(saved)
            return DiaryDeleteResult(
                deleted: true,
                instanceId: instanceId,
                resourceState: .deleted,
                syncSeq: seq,
                deletedAt: saved.deletedAt
            )
        }
    }

    public func listConflicts(diaryDate: String? = nil, includeResolved: Bool = false) throws -> [DiaryConflictCopy] {
        try db.inRead {
            try repo.listConflicts(diaryDate: diaryDate, includeResolved: includeResolved)
        }
    }

    @discardableResult
    public func resolveConflict(id: String) throws -> DiaryConflictCopy {
        try db.inTransaction {
            guard let existing = try repo.fetchConflict(id: id) else {
                throw SyncCoreError.notFound(code: "NOT_FOUND", detail: "Conflict copy not found: \(id)")
            }
            if existing.isResolved { return existing }
            let resolved = try existing.resolved(nowUs: db.clock.nowUtcMicros(), actor: instanceId)
            let seq = try db.nextSyncSeq()
            let saved = try resolved.with(syncSeq: seq)
            try repo.upsertConflict(saved)
            return saved
        }
    }
}
