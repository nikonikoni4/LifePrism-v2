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
            try saveDiaryInTransaction(date: checkedDate, contentMd: contentMd, expected: expected)
        }
    }

    private func saveDiaryInTransaction(
        date: String,
        contentMd: String,
        expected: ExpectedVersion
    ) throws -> DiaryEntry {
        let existing = try repo.fetchDiary(date: date)
        let actual = try makeSnapshot(date: date, existing: existing)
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
            updated = try DiaryEntry.create(diaryDate: date, contentMd: normalized, nowUs: nowUs, actor: instanceId)
        }
        let seq = try db.nextSyncSeq()
        let saved = try updated.with(syncSeq: seq)
        try repo.upsertDiary(saved)
        return saved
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

    public func listConflictReviews(
        diaryDate: String? = nil,
        includeResolved: Bool = false
    ) throws -> [DiaryConflictReview] {
        try db.inRead {
            try repo.listConflicts(diaryDate: diaryDate, includeResolved: includeResolved).map { conflict in
                let current = try repo.fetchDiary(date: conflict.diaryDate)
                return DiaryConflictReview(
                    conflict: conflict,
                    current: current,
                    currentSnapshot: try makeSnapshot(date: conflict.diaryDate, existing: current)
                )
            }
        }
    }

    @discardableResult
    public func resolveConflict(
        id: String,
        choice: DiaryConflictResolutionChoice,
        expected: ExpectedVersion
    ) throws -> DiaryConflictResolutionResult {
        try db.inTransaction {
            guard let existingConflict = try repo.fetchConflict(id: id) else {
                throw SyncCoreError.notFound(code: "NOT_FOUND", detail: "Conflict copy not found: \(id)")
            }
            guard !existingConflict.isDeleted else {
                throw SyncCoreError.conflict(
                    code: "INVALID_TRANSITION",
                    detail: "Cannot resolve deleted diary conflict copy '\(id)'"
                )
            }

            let current = try repo.fetchDiary(date: existingConflict.diaryDate)
            let actual = try makeSnapshot(date: existingConflict.diaryDate, existing: current)
            try verifyExpectedDiaryVersion(expected: expected, actual: actual)

            let resolvedDiary: DiaryEntry?
            switch choice {
            case .keepCurrent:
                if let current, !current.isDeleted {
                    resolvedDiary = current
                } else {
                    resolvedDiary = nil
                }
            case .keepConflict:
                resolvedDiary = try saveDiaryInTransaction(
                    date: existingConflict.diaryDate,
                    contentMd: existingConflict.contentMd,
                    expected: expected
                )
            case .merge(let contentMd):
                resolvedDiary = try saveDiaryInTransaction(
                    date: existingConflict.diaryDate,
                    contentMd: contentMd,
                    expected: expected
                )
            }

            let resolved = existingConflict.isResolved
                ? existingConflict
                : try existingConflict.resolved(nowUs: db.clock.nowUtcMicros(), actor: instanceId)
            let savedConflict = existingConflict.isResolved
                ? existingConflict
                : try resolved.with(syncSeq: db.nextSyncSeq())
            if !existingConflict.isResolved {
                try repo.upsertConflict(savedConflict)
            }
            return DiaryConflictResolutionResult(diary: resolvedDiary, conflict: savedConflict)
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
