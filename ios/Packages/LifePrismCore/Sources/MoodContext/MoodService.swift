import Foundation
import LifePrismInfra
import LifePrismShared

public final class MoodService: @unchecked Sendable {
    private static let wordsSeededMetaKey = "mood_words_seeded"
    private static let factorsSeededMetaKey = "mood_factors_seeded"

    public let db: SqliteDatabase
    public let repo: SqliteMoodRepository

    public var instanceId: String { db.instanceId }

    public init(db: SqliteDatabase, repo: SqliteMoodRepository? = nil) {
        self.db = db
        self.repo = repo ?? SqliteMoodRepository(db: db)
    }

    // MARK: - Deterministic Preset Seeding

    public func ensureWordsSeeded() throws {
        let already: Bool = try db.inRead { try db.getMeta(Self.wordsSeededMetaKey) != nil }
        if already { return }
        try db.inTransaction {
            if try db.getMeta(Self.wordsSeededMetaKey) != nil { return }
            if try repo.countAllWords() == 0 {
                for spec in MoodPresets.words {
                    let word = try MoodWord.preset(
                        wordId: spec.id,
                        name: spec.name,
                        icon: spec.icon,
                        color: spec.color,
                        suggestedScore: spec.suggestedScore,
                        sortOrder: spec.sortOrder
                    )
                    try repo.upsertWord(word)
                }
            }
            try db.setMeta(Self.wordsSeededMetaKey, value: "1")
        }
    }

    public func ensureFactorsSeeded() throws {
        let already: Bool = try db.inRead { try db.getMeta(Self.factorsSeededMetaKey) != nil }
        if already { return }
        try db.inTransaction {
            if try db.getMeta(Self.factorsSeededMetaKey) != nil { return }
            if try repo.countAllFactors() == 0 {
                for spec in MoodPresets.factors {
                    let factor = try MoodFactor.preset(
                        factorId: spec.id,
                        name: spec.name,
                        sortOrder: spec.sortOrder
                    )
                    try repo.upsertFactor(factor)
                }
            }
            try db.setMeta(Self.factorsSeededMetaKey, value: "1")
        }
    }

    // MARK: - Mood Entries

    public func getEntrySnapshot(id: String) throws -> VersionSnapshot<MoodEntry> {
        let checkedId = try requireIdentifier(id, label: "mood_entry_id")
        return try db.inRead {
            guard let existing = try repo.fetchEntry(id: checkedId) else {
                return try VersionSnapshot(
                    resourceType: "mood_entry",
                    resourceId: checkedId,
                    instanceId: instanceId,
                    state: .absent,
                    syncSeq: 0
                )
            }
            if existing.isDeleted {
                return try VersionSnapshot(
                    resourceType: "mood_entry",
                    resourceId: checkedId,
                    instanceId: instanceId,
                    state: .deleted,
                    syncSeq: existing.syncSeq,
                    deletedAt: existing.deletedAt
                )
            }
            return try VersionSnapshot(
                resourceType: "mood_entry",
                resourceId: checkedId,
                instanceId: instanceId,
                state: .active,
                syncSeq: existing.syncSeq,
                latest: existing
            )
        }
    }

    public func listEntries(
        startTime: String? = nil,
        endTime: String? = nil,
        keyword: String? = nil,
        moodWord: String? = nil,
        factor: String? = nil
    ) throws -> [MoodEntry] {
        if let start = startTime { _ = try parseUtcMicros(start) }
        if let end = endTime { _ = try parseUtcMicros(end) }
        if let start = startTime, let end = endTime, utf8Compare(start, end) > 0 {
            throw SyncCoreError.validation(code: "INVALID_MOOD_QUERY", detail: "startTime must be <= endTime")
        }
        let cleanKeyword = keyword?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let cleanWord = moodWord?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanFactor = factor?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let items = try db.inRead {
            try repo.listEntries(startTime: startTime, endTime: endTime, includeDeleted: false)
        }
        if cleanKeyword.isEmpty && cleanWord.isEmpty && cleanFactor.isEmpty {
            return items
        }
        return items.filter { entry in
            if !cleanWord.isEmpty && !entry.moodWords.contains(where: { utf8Equal($0, cleanWord) }) {
                return false
            }
            if !cleanFactor.isEmpty && !entry.factors.contains(where: { utf8Equal($0, cleanFactor) }) {
                return false
            }
            if !cleanKeyword.isEmpty {
                let hit = entry.content.lowercased().contains(cleanKeyword)
                    || entry.moodWords.contains { $0.lowercased().contains(cleanKeyword) }
                    || entry.factors.contains { $0.lowercased().contains(cleanKeyword) }
                if !hit { return false }
            }
            return true
        }
    }

    @discardableResult
    public func createEntry(
        score: Int64,
        moodWords: [String] = [],
        factors: [String] = [],
        content: String = "",
        occurredAt: String? = nil,
        entryId: String? = nil
    ) throws -> MoodEntry {
        try db.inTransaction {
            let entry = try MoodEntry.create(
                score: score,
                moodWords: moodWords,
                factors: factors,
                content: content,
                occurredAt: occurredAt,
                nowUs: db.clock.nowUtcMicros(),
                actor: instanceId,
                entryId: entryId
            )
            let seq = try db.nextSyncSeq()
            let saved = try entry.with(syncSeq: seq)
            try repo.upsertEntry(saved)
            return saved
        }
    }

    @discardableResult
    public func updateEntry(
        id: String,
        score: Int64? = nil,
        moodWords: [String]? = nil,
        factors: [String]? = nil,
        content: String? = nil,
        occurredAt: String? = nil,
        expected: ExpectedVersion? = nil
    ) throws -> MoodEntry {
        let checkedId = try requireIdentifier(id, label: "mood_entry_id")
        return try db.inTransaction {
            let existing = try repo.fetchEntry(id: checkedId)
            if let expected = expected {
                let snap: VersionSnapshot<MoodEntry>
                if let e = existing {
                    snap = try VersionSnapshot(
                        resourceType: "mood_entry",
                        resourceId: checkedId,
                        instanceId: instanceId,
                        state: e.isDeleted ? .deleted : .active,
                        syncSeq: e.syncSeq,
                        deletedAt: e.deletedAt,
                        latest: e.isDeleted ? nil : e
                    )
                } else {
                    snap = try VersionSnapshot(
                        resourceType: "mood_entry",
                        resourceId: checkedId,
                        instanceId: instanceId,
                        state: .absent,
                        syncSeq: 0
                    )
                }
                try verifyExpectedVersion(expected: expected, actual: snap) { .row(try $0.toSyncRow()) }
            }
            guard let existing = existing, !existing.isDeleted else {
                throw SyncCoreError.notFound(code: "NOT_FOUND", detail: "Mood entry not found: \(checkedId)")
            }
            let updated = try existing.updated(
                score: score,
                moodWords: moodWords,
                factors: factors,
                content: content,
                occurredAt: occurredAt,
                nowUs: db.clock.nowUtcMicros(),
                actor: instanceId
            )
            if updated == existing { return existing }
            let seq = try db.nextSyncSeq()
            let saved = try updated.with(syncSeq: seq)
            try repo.upsertEntry(saved)
            return saved
        }
    }

    @discardableResult
    public func deleteEntry(id: String, expected: ExpectedVersion? = nil) throws -> DeleteResult {
        let checkedId = try requireIdentifier(id, label: "mood_entry_id")
        return try db.inTransaction {
            let existing = try repo.fetchEntry(id: checkedId)
            if let expected = expected {
                let snap: VersionSnapshot<MoodEntry>
                if let e = existing {
                    snap = try VersionSnapshot(
                        resourceType: "mood_entry",
                        resourceId: checkedId,
                        instanceId: instanceId,
                        state: e.isDeleted ? .deleted : .active,
                        syncSeq: e.syncSeq,
                        deletedAt: e.deletedAt,
                        latest: e.isDeleted ? nil : e
                    )
                } else {
                    snap = try VersionSnapshot(
                        resourceType: "mood_entry",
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
            let deleted = try existing.softDeleted(nowUs: db.clock.nowUtcMicros(), actor: instanceId)
            let seq = try db.nextSyncSeq()
            let saved = try deleted.with(syncSeq: seq)
            try repo.upsertEntry(saved)
            return DeleteResult(
                deleted: true,
                instanceId: instanceId,
                resourceState: .deleted,
                syncSeq: seq,
                deletedAt: saved.deletedAt
            )
        }
    }

    // MARK: - Mood Words Lexicon

    public func listWords(seedDefaults: Bool = true) throws -> [MoodWord] {
        if seedDefaults {
            try ensureWordsSeeded()
        }
        return try db.inRead { try repo.listWords(includeDeleted: false) }
    }

    @discardableResult
    public func createWord(
        name: String,
        icon: String = "Sparkles",
        color: String = "#94a3b8",
        suggestedScore: Int64 = 50,
        sortOrder: Int64? = nil
    ) throws -> MoodWord {
        try ensureWordsSeeded()
        return try db.inTransaction {
            let nextOrder: Int64
            if let sortOrder = sortOrder {
                nextOrder = sortOrder
            } else {
                let existing = try repo.listWords(includeDeleted: false)
                nextOrder = (existing.map(\.sortOrder).max() ?? -1) + 1
            }
            let word = try MoodWord.create(
                name: name,
                icon: icon,
                color: color,
                suggestedScore: suggestedScore,
                sortOrder: nextOrder,
                nowUs: db.clock.nowUtcMicros(),
                actor: instanceId
            )
            let seq = try db.nextSyncSeq()
            let saved = try word.with(syncSeq: seq)
            try repo.upsertWord(saved)
            return saved
        }
    }

    @discardableResult
    public func updateWord(
        id: String,
        name: String? = nil,
        icon: String? = nil,
        color: String? = nil,
        suggestedScore: Int64? = nil,
        sortOrder: Int64? = nil
    ) throws -> MoodWord {
        try db.inTransaction {
            guard let existing = try repo.fetchWord(id: id), !existing.isDeleted else {
                throw SyncCoreError.notFound(code: "NOT_FOUND", detail: "Mood word not found: \(id)")
            }
            let updated = try existing.updated(
                name: name,
                icon: icon,
                color: color,
                suggestedScore: suggestedScore,
                sortOrder: sortOrder,
                nowUs: db.clock.nowUtcMicros(),
                actor: instanceId
            )
            if updated == existing { return existing }
            let seq = try db.nextSyncSeq()
            let saved = try updated.with(syncSeq: seq)
            try repo.upsertWord(saved)
            return saved
        }
    }

    @discardableResult
    public func deleteWord(id: String) throws -> Bool {
        try db.inTransaction {
            guard let existing = try repo.fetchWord(id: id), !existing.isDeleted else { return false }
            let deleted = try existing.softDeleted(nowUs: db.clock.nowUtcMicros(), actor: instanceId)
            let seq = try db.nextSyncSeq()
            try repo.upsertWord(try deleted.with(syncSeq: seq))
            return true
        }
    }

    // MARK: - Mood Factors Lexicon

    public func listFactors(seedDefaults: Bool = true) throws -> [MoodFactor] {
        if seedDefaults {
            try ensureFactorsSeeded()
        }
        return try db.inRead { try repo.listFactors(includeDeleted: false) }
    }

    @discardableResult
    public func createFactor(name: String, sortOrder: Int64? = nil) throws -> MoodFactor {
        try ensureFactorsSeeded()
        return try db.inTransaction {
            let nextOrder: Int64
            if let sortOrder = sortOrder {
                nextOrder = sortOrder
            } else {
                let existing = try repo.listFactors(includeDeleted: false)
                nextOrder = (existing.map(\.sortOrder).max() ?? -1) + 1
            }
            let factor = try MoodFactor.create(
                name: name,
                sortOrder: nextOrder,
                nowUs: db.clock.nowUtcMicros(),
                actor: instanceId
            )
            let seq = try db.nextSyncSeq()
            let saved = try factor.with(syncSeq: seq)
            try repo.upsertFactor(saved)
            return saved
        }
    }

    @discardableResult
    public func updateFactor(id: String, name: String? = nil, sortOrder: Int64? = nil) throws -> MoodFactor {
        try db.inTransaction {
            guard let existing = try repo.fetchFactor(id: id), !existing.isDeleted else {
                throw SyncCoreError.notFound(code: "NOT_FOUND", detail: "Mood factor not found: \(id)")
            }
            let updated = try existing.updated(
                name: name,
                sortOrder: sortOrder,
                nowUs: db.clock.nowUtcMicros(),
                actor: instanceId
            )
            if updated == existing { return existing }
            let seq = try db.nextSyncSeq()
            let saved = try updated.with(syncSeq: seq)
            try repo.upsertFactor(saved)
            return saved
        }
    }

    @discardableResult
    public func deleteFactor(id: String) throws -> Bool {
        try db.inTransaction {
            guard let existing = try repo.fetchFactor(id: id), !existing.isDeleted else { return false }
            let deleted = try existing.softDeleted(nowUs: db.clock.nowUtcMicros(), actor: instanceId)
            let seq = try db.nextSyncSeq()
            try repo.upsertFactor(try deleted.with(syncSeq: seq))
            return true
        }
    }
}
