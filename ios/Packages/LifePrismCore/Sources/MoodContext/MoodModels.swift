import Foundation
import LifePrismShared

public enum MoodValidationConstants {
    public static let maxContentChars = 50_000
    public static let maxLexiconNameChars = 32
    public static let maxTagsPerEntry = 50
}

public func normalizeMoodScore(_ score: Int64, label: String = "score") throws -> Int64 {
    guard score >= 0 && score <= 100 else {
        throw SyncCoreError.validation(
            code: "INVALID_MOOD_SCORE",
            detail: "\(label) must be between 0 and 100, got \(score)"
        )
    }
    return score
}

public func normalizeMoodLexiconName(_ raw: String, label: String = "name") throws -> String {
    let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty else {
        throw SyncCoreError.validation(code: "INVALID_MOOD_NAME", detail: "\(label) must not be empty")
    }
    guard cleaned.unicodeScalars.count <= MoodValidationConstants.maxLexiconNameChars else {
        throw SyncCoreError.validation(
            code: "INVALID_MOOD_NAME",
            detail: "\(label) exceeds maximum length of \(MoodValidationConstants.maxLexiconNameChars) chars"
        )
    }
    return cleaned
}

public func normalizeMoodIconName(_ raw: String) throws -> String {
    let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let bytes = Array(cleaned.utf8)
    guard !bytes.isEmpty && bytes.count <= 32 else {
        throw SyncCoreError.validation(code: "INVALID_MOOD_ICON", detail: "icon must be 1..32 ASCII chars")
    }
    for b in bytes {
        let ok = (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57) || b == 95 || b == 45
        if !ok {
            throw SyncCoreError.validation(code: "INVALID_MOOD_ICON", detail: "icon must be ASCII identifier chars, got '\(raw)'")
        }
    }
    return cleaned
}

public func normalizeMoodHexColor(_ raw: String) throws -> String {
    let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard isValidHexColor(cleaned, requireLowercase: true) else {
        throw SyncCoreError.validation(code: "INVALID_MOOD_COLOR", detail: "color must be lowercase #rrggbb, got '\(raw)'")
    }
    return cleaned
}

public func normalizeMoodContent(_ raw: String) throws -> String {
    let normalized = normalizeLF(raw)
    guard normalized.unicodeScalars.count <= MoodValidationConstants.maxContentChars else {
        throw SyncCoreError.validation(
            code: "INVALID_MOOD_CONTENT",
            detail: "content exceeds maximum length \(MoodValidationConstants.maxContentChars)"
        )
    }
    return normalized
}

public func normalizeMoodTagList(_ tags: [String], label: String) throws -> [String] {
    var seen = Set<[UInt8]>()
    var result: [String] = []
    for raw in tags {
        let cleaned = try normalizeMoodLexiconName(raw, label: "\(label) item")
        if seen.insert(Array(cleaned.utf8)).inserted {
            result.append(cleaned)
        }
    }
    guard result.count <= MoodValidationConstants.maxTagsPerEntry else {
        throw SyncCoreError.validation(
            code: "INVALID_MOOD_TAGS",
            detail: "\(label) cannot exceed \(MoodValidationConstants.maxTagsPerEntry) items"
        )
    }
    return result
}

public func serializeMoodTagsJSON(_ tags: [String]) -> String {
    CanonicalJSON.encodeStringArray(tags)
}

public func parseMoodTagsJSON(_ rawJSON: String, label: String) throws -> [String] {
    let value = try CanonicalJSON.decodeValue(from: rawJSON)
    guard case .array(let items) = value else {
        throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "\(label) must be a JSON array")
    }
    var strings: [String] = []
    strings.reserveCapacity(items.count)
    for item in items {
        guard case .string(let s) = item else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "\(label) items must be strings")
        }
        strings.append(s)
    }
    return try normalizeMoodTagList(strings, label: label)
}

private func exactStringArrayEqual(_ lhs: [String], _ rhs: [String]) -> Bool {
    guard lhs.count == rhs.count else { return false }
    for i in 0..<lhs.count where !utf8Equal(lhs[i], rhs[i]) {
        return false
    }
    return true
}

public struct MoodEntry: Sendable, Equatable, Identifiable {
    public let id: String
    public let score: Int64
    public let moodWords: [String]
    public let factors: [String]
    public let content: String
    public let occurredAt: String
    public let createdAt: String
    public let updatedAt: String
    public let updatedBy: String
    public let deletedAt: String?
    public let receivedFromPeer: String?
    public let syncSeq: Int64

    public var isDeleted: Bool { deletedAt != nil }
    public var moodWordsJSON: String { serializeMoodTagsJSON(moodWords) }
    public var factorsJSON: String { serializeMoodTagsJSON(factors) }

    /// Combine the selected diary day with the local clock, including on DST transitions.
    public static func dateForLocalDay(
        _ day: String, matching clock: Date = Date(), timeZone: TimeZone = .autoupdatingCurrent
    ) throws -> Date {
        let bounds = try localDayUtcBounds(dateString: day, timeZone: timeZone)
        let start = Date(timeIntervalSince1970: Double(try parseUtcMicros(bounds.startUtc)) / 1_000_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let time = calendar.dateComponents([.hour, .minute, .second], from: clock)
        guard let date = calendar.date(
            bySettingHour: time.hour ?? 0, minute: time.minute ?? 0, second: time.second ?? 0,
            of: start, matchingPolicy: .nextTimePreservingSmallerComponents
        ), todayLocalDateString(date: date, timeZone: timeZone) == day else {
            throw SyncCoreError.validation(code: "INVALID_LOCAL_DATE", detail: "无法在选中日期记录心情")
        }
        return date
    }

    public init(
        id: String,
        score: Int64,
        moodWords: [String],
        factors: [String],
        content: String,
        occurredAt: String,
        createdAt: String,
        updatedAt: String,
        updatedBy: String,
        deletedAt: String? = nil,
        receivedFromPeer: String? = nil,
        syncSeq: Int64 = 0
    ) throws {
        self.id = try requireIdentifier(id, label: "MoodEntry id")
        self.score = try normalizeMoodScore(score, label: "MoodEntry score")
        let checkedWords = try normalizeMoodTagList(moodWords, label: "MoodEntry mood_words")
        guard exactStringArrayEqual(checkedWords, moodWords) else {
            throw SyncCoreError.validation(code: "INVALID_MOOD_ENTRY", detail: "mood_words must be pre-normalized and deduplicated")
        }
        self.moodWords = checkedWords
        let checkedFactors = try normalizeMoodTagList(factors, label: "MoodEntry factors")
        guard exactStringArrayEqual(checkedFactors, factors) else {
            throw SyncCoreError.validation(code: "INVALID_MOOD_ENTRY", detail: "factors must be pre-normalized and deduplicated")
        }
        self.factors = checkedFactors
        guard !content.utf8.contains(13) else {
            throw SyncCoreError.validation(code: "INVALID_MOOD_ENTRY", detail: "content must use canonical LF line endings")
        }
        guard content.unicodeScalars.count <= MoodValidationConstants.maxContentChars else {
            throw SyncCoreError.validation(code: "INVALID_MOOD_ENTRY", detail: "content exceeds max length")
        }
        self.content = content
        _ = try parseUtcMicros(occurredAt)
        _ = try parseUtcMicros(createdAt)
        _ = try parseUtcMicros(updatedAt)
        self.occurredAt = occurredAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.updatedBy = try requireIdentifier(updatedBy, label: "MoodEntry updated_by")
        if let deletedAt = deletedAt { _ = try parseUtcMicros(deletedAt) }
        self.deletedAt = deletedAt
        if let receivedFromPeer = receivedFromPeer {
            _ = try requireIdentifier(receivedFromPeer, label: "MoodEntry received_from_peer")
        }
        self.receivedFromPeer = receivedFromPeer
        guard syncSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_MOOD_ENTRY", detail: "sync_seq must be >= 0")
        }
        self.syncSeq = syncSeq
    }

    public static func create(
        score: Int64,
        moodWords: [String] = [],
        factors: [String] = [],
        content: String = "",
        occurredAt: String? = nil,
        nowUs: Int64,
        actor: String,
        entryId: String? = nil
    ) throws -> MoodEntry {
        let id = try entryId.map { try requireIdentifier($0, label: "entry_id") } ?? UUIDv7Generator.shared.next()
        let ts = try hlcNext(nowUs: nowUs, prev: nil)
        let occ = occurredAt ?? formatUtcMicros(nowUs)
        _ = try parseUtcMicros(occ)
        return try MoodEntry(
            id: id,
            score: try normalizeMoodScore(score),
            moodWords: try normalizeMoodTagList(moodWords, label: "mood_words"),
            factors: try normalizeMoodTagList(factors, label: "factors"),
            content: try normalizeMoodContent(content),
            occurredAt: occ,
            createdAt: ts,
            updatedAt: ts,
            updatedBy: actor,
            deletedAt: nil,
            receivedFromPeer: nil,
            syncSeq: 0
        )
    }

    public func updated(
        score: Int64? = nil,
        moodWords: [String]? = nil,
        factors: [String]? = nil,
        content: String? = nil,
        occurredAt: String? = nil,
        nowUs: Int64,
        actor: String
    ) throws -> MoodEntry {
        guard !isDeleted else {
            throw SyncCoreError.conflict(code: "INVALID_TRANSITION", detail: "Cannot update deleted mood entry \(id)")
        }
        let nextScore = try score.map { try normalizeMoodScore($0) } ?? self.score
        let nextWords = try moodWords.map { try normalizeMoodTagList($0, label: "mood_words") } ?? self.moodWords
        let nextFactors = try factors.map { try normalizeMoodTagList($0, label: "factors") } ?? self.factors
        let nextContent = try content.map { try normalizeMoodContent($0) } ?? self.content
        let nextOccurred = occurredAt ?? self.occurredAt
        _ = try parseUtcMicros(nextOccurred)
        if nextScore == self.score
            && exactStringArrayEqual(nextWords, self.moodWords)
            && exactStringArrayEqual(nextFactors, self.factors)
            && utf8Equal(nextContent, self.content)
            && utf8Equal(nextOccurred, self.occurredAt)
        {
            return self
        }
        let ts = try hlcNext(nowUs: nowUs, prev: updatedAt)
        return try MoodEntry(
            id: id,
            score: nextScore,
            moodWords: nextWords,
            factors: nextFactors,
            content: nextContent,
            occurredAt: nextOccurred,
            createdAt: createdAt,
            updatedAt: ts,
            updatedBy: actor,
            deletedAt: nil,
            receivedFromPeer: nil,
            syncSeq: syncSeq
        )
    }

    public func softDeleted(nowUs: Int64, actor: String) throws -> MoodEntry {
        if isDeleted { return self }
        let ts = try hlcNext(nowUs: nowUs, prev: updatedAt)
        return try MoodEntry(
            id: id,
            score: score,
            moodWords: moodWords,
            factors: factors,
            content: content,
            occurredAt: occurredAt,
            createdAt: createdAt,
            updatedAt: ts,
            updatedBy: actor,
            deletedAt: ts,
            receivedFromPeer: nil,
            syncSeq: syncSeq
        )
    }

    public func with(syncSeq: Int64) throws -> MoodEntry {
        try MoodEntry(
            id: id,
            score: score,
            moodWords: moodWords,
            factors: factors,
            content: content,
            occurredAt: occurredAt,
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
            table: "mood_entries",
            pk: id,
            payload: [
                ("content", .string(content)),
                ("factors_json", .string(factorsJSON)),
                ("mood_words_json", .string(moodWordsJSON)),
                ("occurred_at", .string(occurredAt)),
                ("score", .int(score)),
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
        "score", "mood_words_json", "factors_json", "content", "occurred_at",
    ]

    public static func fromSyncRow(_ row: SyncRow) throws -> MoodEntry {
        guard utf8Equal(row.table, "mood_entries"), row.payloadKeySet == expectedKeys else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "mood_entries SyncRow schema mismatch")
        }
        guard case .int(let score) = row.payloadValue(for: "score"),
              case .string(let rawWords) = row.payloadValue(for: "mood_words_json"),
              case .string(let rawFactors) = row.payloadValue(for: "factors_json"),
              case .string(let content) = row.payloadValue(for: "content"),
              case .string(let occurredAt) = row.payloadValue(for: "occurred_at")
        else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid scalar types in mood_entries SyncRow")
        }
        let words = try parseMoodTagsJSON(rawWords, label: "mood_words_json")
        let factors = try parseMoodTagsJSON(rawFactors, label: "factors_json")
        return try MoodEntry(
            id: row.pk,
            score: score,
            moodWords: words,
            factors: factors,
            content: content,
            occurredAt: occurredAt,
            createdAt: row.createdAt,
            updatedAt: row.updatedAt,
            updatedBy: row.updatedBy,
            deletedAt: row.deletedAt,
            receivedFromPeer: row.receivedFromPeer,
            syncSeq: row.syncSeq
        )
    }

    public static func == (lhs: MoodEntry, rhs: MoodEntry) -> Bool {
        utf8Equal(lhs.id, rhs.id)
            && lhs.score == rhs.score
            && exactStringArrayEqual(lhs.moodWords, rhs.moodWords)
            && exactStringArrayEqual(lhs.factors, rhs.factors)
            && utf8Equal(lhs.content, rhs.content)
            && utf8Equal(lhs.occurredAt, rhs.occurredAt)
            && utf8Equal(lhs.createdAt, rhs.createdAt)
            && utf8Equal(lhs.updatedAt, rhs.updatedAt)
            && utf8Equal(lhs.updatedBy, rhs.updatedBy)
            && optionalUtf8Equal(lhs.deletedAt, rhs.deletedAt)
            && optionalUtf8Equal(lhs.receivedFromPeer, rhs.receivedFromPeer)
            && lhs.syncSeq == rhs.syncSeq
    }
}

public struct MoodWord: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let icon: String
    public let color: String
    public let suggestedScore: Int64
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
        name: String,
        icon: String,
        color: String,
        suggestedScore: Int64,
        sortOrder: Int64,
        createdAt: String,
        updatedAt: String,
        updatedBy: String,
        deletedAt: String? = nil,
        receivedFromPeer: String? = nil,
        syncSeq: Int64 = 0
    ) throws {
        self.id = try requireIdentifier(id, label: "MoodWord id")
        let cleanName = try normalizeMoodLexiconName(name, label: "MoodWord name")
        guard utf8Equal(cleanName, name) else {
            throw SyncCoreError.validation(code: "INVALID_MOOD_WORD", detail: "MoodWord name must be trimmed")
        }
        self.name = cleanName
        let cleanIcon = try normalizeMoodIconName(icon)
        guard utf8Equal(cleanIcon, icon) else {
            throw SyncCoreError.validation(code: "INVALID_MOOD_WORD", detail: "MoodWord icon must be normalized")
        }
        self.icon = cleanIcon
        let cleanColor = try normalizeMoodHexColor(color)
        guard utf8Equal(cleanColor, color) else {
            throw SyncCoreError.validation(code: "INVALID_MOOD_WORD", detail: "MoodWord color must be lowercase #rrggbb")
        }
        self.color = cleanColor
        self.suggestedScore = try normalizeMoodScore(suggestedScore, label: "MoodWord suggested_score")
        guard sortOrder >= 0, syncSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_MOOD_WORD", detail: "sort_order and sync_seq must be >= 0")
        }
        self.sortOrder = sortOrder
        _ = try parseUtcMicros(createdAt)
        _ = try parseUtcMicros(updatedAt)
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.updatedBy = try requireIdentifier(updatedBy, label: "MoodWord updated_by")
        if let deletedAt = deletedAt { _ = try parseUtcMicros(deletedAt) }
        self.deletedAt = deletedAt
        if let receivedFromPeer = receivedFromPeer {
            _ = try requireIdentifier(receivedFromPeer, label: "MoodWord received_from_peer")
        }
        self.receivedFromPeer = receivedFromPeer
        self.syncSeq = syncSeq
    }

    public static func preset(
        wordId: String,
        name: String,
        icon: String,
        color: String,
        suggestedScore: Int64,
        sortOrder: Int64
    ) throws -> MoodWord {
        try MoodWord(
            id: wordId,
            name: name,
            icon: icon,
            color: color,
            suggestedScore: suggestedScore,
            sortOrder: sortOrder,
            createdAt: SyncProtocolConstants.seedTimestamp,
            updatedAt: SyncProtocolConstants.seedTimestamp,
            updatedBy: SyncProtocolConstants.seedActor,
            deletedAt: nil,
            receivedFromPeer: nil,
            syncSeq: 0
        )
    }

    public static func create(
        name: String,
        icon: String = "Sparkles",
        color: String = "#94a3b8",
        suggestedScore: Int64 = 50,
        sortOrder: Int64 = 0,
        nowUs: Int64,
        actor: String,
        wordId: String? = nil
    ) throws -> MoodWord {
        let id = try wordId.map { try requireIdentifier($0, label: "word_id") } ?? UUIDv7Generator.shared.next()
        let ts = try hlcNext(nowUs: nowUs, prev: nil)
        return try MoodWord(
            id: id,
            name: try normalizeMoodLexiconName(name),
            icon: try normalizeMoodIconName(icon),
            color: try normalizeMoodHexColor(color),
            suggestedScore: try normalizeMoodScore(suggestedScore, label: "suggested_score"),
            sortOrder: sortOrder,
            createdAt: ts,
            updatedAt: ts,
            updatedBy: actor
        )
    }

    public func updated(
        name: String? = nil,
        icon: String? = nil,
        color: String? = nil,
        suggestedScore: Int64? = nil,
        sortOrder: Int64? = nil,
        nowUs: Int64,
        actor: String
    ) throws -> MoodWord {
        guard !isDeleted else {
            throw SyncCoreError.conflict(code: "INVALID_TRANSITION", detail: "Cannot update deleted mood word \(id)")
        }
        let nextName = try name.map { try normalizeMoodLexiconName($0) } ?? self.name
        let nextIcon = try icon.map { try normalizeMoodIconName($0) } ?? self.icon
        let nextColor = try color.map { try normalizeMoodHexColor($0) } ?? self.color
        let nextScore = try suggestedScore.map { try normalizeMoodScore($0, label: "suggested_score") } ?? self.suggestedScore
        let nextOrder = sortOrder ?? self.sortOrder
        if utf8Equal(nextName, self.name) && utf8Equal(nextIcon, self.icon) && utf8Equal(nextColor, self.color)
            && nextScore == self.suggestedScore && nextOrder == self.sortOrder
        {
            return self
        }
        let ts = try hlcNext(nowUs: nowUs, prev: updatedAt)
        return try MoodWord(
            id: id,
            name: nextName,
            icon: nextIcon,
            color: nextColor,
            suggestedScore: nextScore,
            sortOrder: nextOrder,
            createdAt: createdAt,
            updatedAt: ts,
            updatedBy: actor,
            deletedAt: nil,
            receivedFromPeer: nil,
            syncSeq: syncSeq
        )
    }

    public func softDeleted(nowUs: Int64, actor: String) throws -> MoodWord {
        if isDeleted { return self }
        let ts = try hlcNext(nowUs: nowUs, prev: updatedAt)
        return try MoodWord(
            id: id,
            name: name,
            icon: icon,
            color: color,
            suggestedScore: suggestedScore,
            sortOrder: sortOrder,
            createdAt: createdAt,
            updatedAt: ts,
            updatedBy: actor,
            deletedAt: ts,
            receivedFromPeer: nil,
            syncSeq: syncSeq
        )
    }

    public func with(syncSeq: Int64) throws -> MoodWord {
        try MoodWord(
            id: id,
            name: name,
            icon: icon,
            color: color,
            suggestedScore: suggestedScore,
            sortOrder: sortOrder,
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
            table: "mood_words",
            pk: id,
            payload: [
                ("color", .string(color)),
                ("icon", .string(icon)),
                ("name", .string(name)),
                ("sort_order", .int(sortOrder)),
                ("suggested_score", .int(suggestedScore)),
            ],
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt,
            receivedFromPeer: receivedFromPeer,
            syncSeq: syncSeq
        )
    }

    private static let expectedKeys: Set<String> = ["name", "icon", "color", "suggested_score", "sort_order"]

    public static func fromSyncRow(_ row: SyncRow) throws -> MoodWord {
        guard utf8Equal(row.table, "mood_words"), row.payloadKeySet == expectedKeys else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "mood_words SyncRow schema mismatch")
        }
        guard case .string(let name) = row.payloadValue(for: "name"),
              case .string(let icon) = row.payloadValue(for: "icon"),
              case .string(let color) = row.payloadValue(for: "color"),
              case .int(let suggestedScore) = row.payloadValue(for: "suggested_score"),
              case .int(let sortOrder) = row.payloadValue(for: "sort_order")
        else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid scalar types in mood_words SyncRow")
        }
        return try MoodWord(
            id: row.pk,
            name: name,
            icon: icon,
            color: color,
            suggestedScore: suggestedScore,
            sortOrder: sortOrder,
            createdAt: row.createdAt,
            updatedAt: row.updatedAt,
            updatedBy: row.updatedBy,
            deletedAt: row.deletedAt,
            receivedFromPeer: row.receivedFromPeer,
            syncSeq: row.syncSeq
        )
    }
}

public struct MoodFactor: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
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
        name: String,
        sortOrder: Int64,
        createdAt: String,
        updatedAt: String,
        updatedBy: String,
        deletedAt: String? = nil,
        receivedFromPeer: String? = nil,
        syncSeq: Int64 = 0
    ) throws {
        self.id = try requireIdentifier(id, label: "MoodFactor id")
        let cleanName = try normalizeMoodLexiconName(name, label: "MoodFactor name")
        guard utf8Equal(cleanName, name) else {
            throw SyncCoreError.validation(code: "INVALID_MOOD_FACTOR", detail: "MoodFactor name must be trimmed")
        }
        self.name = cleanName
        guard sortOrder >= 0, syncSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_MOOD_FACTOR", detail: "sort_order and sync_seq must be >= 0")
        }
        self.sortOrder = sortOrder
        _ = try parseUtcMicros(createdAt)
        _ = try parseUtcMicros(updatedAt)
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.updatedBy = try requireIdentifier(updatedBy, label: "MoodFactor updated_by")
        if let deletedAt = deletedAt { _ = try parseUtcMicros(deletedAt) }
        self.deletedAt = deletedAt
        if let receivedFromPeer = receivedFromPeer {
            _ = try requireIdentifier(receivedFromPeer, label: "MoodFactor received_from_peer")
        }
        self.receivedFromPeer = receivedFromPeer
        self.syncSeq = syncSeq
    }

    public static func preset(factorId: String, name: String, sortOrder: Int64) throws -> MoodFactor {
        try MoodFactor(
            id: factorId,
            name: name,
            sortOrder: sortOrder,
            createdAt: SyncProtocolConstants.seedTimestamp,
            updatedAt: SyncProtocolConstants.seedTimestamp,
            updatedBy: SyncProtocolConstants.seedActor,
            deletedAt: nil,
            receivedFromPeer: nil,
            syncSeq: 0
        )
    }

    public static func create(
        name: String,
        sortOrder: Int64 = 0,
        nowUs: Int64,
        actor: String,
        factorId: String? = nil
    ) throws -> MoodFactor {
        let id = try factorId.map { try requireIdentifier($0, label: "factor_id") } ?? UUIDv7Generator.shared.next()
        let ts = try hlcNext(nowUs: nowUs, prev: nil)
        return try MoodFactor(
            id: id,
            name: try normalizeMoodLexiconName(name),
            sortOrder: sortOrder,
            createdAt: ts,
            updatedAt: ts,
            updatedBy: actor
        )
    }

    public func updated(name: String? = nil, sortOrder: Int64? = nil, nowUs: Int64, actor: String) throws -> MoodFactor {
        guard !isDeleted else {
            throw SyncCoreError.conflict(code: "INVALID_TRANSITION", detail: "Cannot update deleted mood factor \(id)")
        }
        let nextName = try name.map { try normalizeMoodLexiconName($0) } ?? self.name
        let nextOrder = sortOrder ?? self.sortOrder
        if utf8Equal(nextName, self.name) && nextOrder == self.sortOrder {
            return self
        }
        let ts = try hlcNext(nowUs: nowUs, prev: updatedAt)
        return try MoodFactor(
            id: id,
            name: nextName,
            sortOrder: nextOrder,
            createdAt: createdAt,
            updatedAt: ts,
            updatedBy: actor,
            deletedAt: nil,
            receivedFromPeer: nil,
            syncSeq: syncSeq
        )
    }

    public func softDeleted(nowUs: Int64, actor: String) throws -> MoodFactor {
        if isDeleted { return self }
        let ts = try hlcNext(nowUs: nowUs, prev: updatedAt)
        return try MoodFactor(
            id: id,
            name: name,
            sortOrder: sortOrder,
            createdAt: createdAt,
            updatedAt: ts,
            updatedBy: actor,
            deletedAt: ts,
            receivedFromPeer: nil,
            syncSeq: syncSeq
        )
    }

    public func with(syncSeq: Int64) throws -> MoodFactor {
        try MoodFactor(
            id: id,
            name: name,
            sortOrder: sortOrder,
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
            table: "mood_factors",
            pk: id,
            payload: [
                ("name", .string(name)),
                ("sort_order", .int(sortOrder)),
            ],
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt,
            receivedFromPeer: receivedFromPeer,
            syncSeq: syncSeq
        )
    }

    private static let expectedKeys: Set<String> = ["name", "sort_order"]

    public static func fromSyncRow(_ row: SyncRow) throws -> MoodFactor {
        guard utf8Equal(row.table, "mood_factors"), row.payloadKeySet == expectedKeys else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "mood_factors SyncRow schema mismatch")
        }
        guard case .string(let name) = row.payloadValue(for: "name"),
              case .int(let sortOrder) = row.payloadValue(for: "sort_order")
        else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_ROW", detail: "Invalid scalar types in mood_factors SyncRow")
        }
        return try MoodFactor(
            id: row.pk,
            name: name,
            sortOrder: sortOrder,
            createdAt: row.createdAt,
            updatedAt: row.updatedAt,
            updatedBy: row.updatedBy,
            deletedAt: row.deletedAt,
            receivedFromPeer: row.receivedFromPeer,
            syncSeq: row.syncSeq
        )
    }
}

public extension StaleVersionContext {
    var latestMoodEntry: MoodEntry? {
        guard case .row(let syncRow) = latestPayload, utf8Equal(syncRow.table, "mood_entries") else { return nil }
        return try? MoodEntry.fromSyncRow(syncRow)
    }
}
