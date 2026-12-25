import Foundation
import LifePrismShared

public func normalizeDiaryContent(_ contentMd: String) -> String {
    normalizeLF(contentMd)
}

/// Platform-local display word count (Swift grapheme cluster non-whitespace count).
/// Matches `sync_canonical_v2.json` contract: never enters logical equality or canonical hash.
public func countDiaryWords(_ contentMd: String) -> Int64 {
    var count: Int64 = 0
    for ch in contentMd where !ch.isWhitespace {
        count += 1
    }
    return count
}

public func deterministicConflictId(
    diaryDate: String,
    contentHash: String,
    sourceDevice: String,
    sourceUpdatedAt: String
) -> String {
    let raw = "\(diaryDate)|\(contentHash)|\(sourceDevice)|\(sourceUpdatedAt)"
    let digest = sha256Hex(raw)
    return "cf-" + String(digest.prefix(24))
}

public typealias DiaryVersionSnapshot = VersionSnapshot<DiaryEntry>
public typealias DiaryDeleteResult = DeleteResult

/// The user-facing decision made when resolving two active diary versions.
/// The current diary row remains the local winner until a keep-conflict or merge
/// decision explicitly writes a new local row.
public enum DiaryConflictResolutionChoice: Sendable, Equatable {
    case keepCurrent
    case keepConflict
    case merge(contentMd: String)
}

public struct DiaryConflictReview: Sendable, Identifiable {
    public let conflict: DiaryConflictCopy
    public let current: DiaryEntry?
    public let currentSnapshot: DiaryVersionSnapshot

    public var id: String { conflict.id }

    public init(
        conflict: DiaryConflictCopy,
        current: DiaryEntry?,
        currentSnapshot: DiaryVersionSnapshot
    ) {
        self.conflict = conflict
        self.current = current
        self.currentSnapshot = currentSnapshot
    }
}

public struct DiaryConflictResolutionResult: Sendable {
    public let diary: DiaryEntry?
    public let conflict: DiaryConflictCopy

    public init(diary: DiaryEntry?, conflict: DiaryConflictCopy) {
        self.diary = diary
        self.conflict = conflict
    }
}

public extension StaleVersionContext {
    var latestDiary: DiaryEntry? {
        guard case .row(let syncRow) = latestPayload,
              utf8Equal(syncRow.table, "diary")
        else { return nil }
        return try? DiaryEntry.fromSyncRow(syncRow)
    }
}

public func verifyExpectedDiaryVersion(
    expected: ExpectedVersion,
    actual: DiaryVersionSnapshot
) throws {
    try verifyExpectedVersion(expected: expected, actual: actual) { entry in
        .row(try entry.toSyncRow())
    }
}

public struct DiaryEntry: Sendable, Equatable, Identifiable {
    public var id: String { date }
    public let date: String
    public let contentMd: String
    public let contentHash: String
    public let wordCount: Int64
    public let dotActor: String
    public let dotSeq: Int64
    public let vv: VersionVector
    public let createdAt: String
    public let updatedAt: String
    public let updatedBy: String
    public let deletedAt: String?
    public let receivedFromPeer: String?
    public let syncSeq: Int64

    public var isDeleted: Bool { deletedAt != nil }

    public init(
        date: String,
        contentMd: String,
        contentHash: String,
        wordCount: Int64,
        dotActor: String,
        dotSeq: Int64,
        vv: VersionVector,
        createdAt: String,
        updatedAt: String,
        updatedBy: String,
        deletedAt: String? = nil,
        receivedFromPeer: String? = nil,
        syncSeq: Int64 = 0
    ) throws {
        self.date = try validateLocalDate(date)
        guard wordCount >= 0, dotSeq >= 0, syncSeq >= 0 else {
            throw SyncCoreError.validation(
                code: "INVALID_DIARY_ENTRY",
                detail: "word_count, dot_seq, and sync_seq must be >= 0"
            )
        }
        self.wordCount = wordCount
        self.dotActor = dotActor
        self.dotSeq = dotSeq
        self.vv = vv
        _ = try parseUtcMicros(createdAt)
        _ = try parseUtcMicros(updatedAt)
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.updatedBy = try requireIdentifier(updatedBy, label: "DiaryEntry updated_by")
        if let receivedFromPeer = receivedFromPeer {
            _ = try requireIdentifier(receivedFromPeer, label: "DiaryEntry received_from_peer")
        }
        self.receivedFromPeer = receivedFromPeer
        self.syncSeq = syncSeq

        if let deletedAt = deletedAt {
            _ = try parseUtcMicros(deletedAt)
            guard contentMd.isEmpty,
                  contentHash.isEmpty,
                  wordCount == 0,
                  dotActor.isEmpty,
                  dotSeq == 0
            else {
                throw SyncCoreError.validation(
                    code: "INVALID_DIARY_ENTRY",
                    detail: "Soft-deleted DiaryEntry must have empty content/hash/word_count and tombstone dot ('', 0)"
                )
            }
            self.contentMd = ""
            self.contentHash = ""
            self.deletedAt = deletedAt
        } else {
            guard !contentMd.utf8.contains(13) else {
                throw SyncCoreError.validation(
                    code: "INVALID_DIARY_ENTRY",
                    detail: "DiaryEntry content_md must use canonical LF line endings"
                )
            }
            let expectedHash = sha256Hex(contentMd)
            guard utf8Equal(contentHash, expectedHash) else {
                throw SyncCoreError.validation(
                    code: "INVALID_DIARY_ENTRY",
                    detail: "DiaryEntry content_hash does not match content_md"
                )
            }
            _ = try requireIdentifier(dotActor, label: "DiaryEntry dot_actor")
            guard dotSeq >= 1 else {
                throw SyncCoreError.validation(
                    code: "INVALID_DIARY_ENTRY",
                    detail: "Active DiaryEntry must have dot_seq >= 1"
                )
            }
            guard vv.counter(for: dotActor) >= dotSeq else {
                throw SyncCoreError.validation(
                    code: "INVALID_DIARY_ENTRY",
                    detail: "Active DiaryEntry vv must observe its own dot (\(dotActor), \(dotSeq))"
                )
            }
            self.contentMd = contentMd
            self.contentHash = contentHash
            self.deletedAt = nil
        }
    }

    public static func create(
        diaryDate: String,
        contentMd: String,
        nowUs: Int64,
        actor: String
    ) throws -> DiaryEntry {
        let validDate = try validateLocalDate(diaryDate)
        let normalized = normalizeDiaryContent(contentMd)
        let ts = try hlcNext(nowUs: nowUs, prev: nil)
        let vv = try VersionVector.empty.incrementing(actor: actor)
        return try DiaryEntry(
            date: validDate,
            contentMd: normalized,
            contentHash: sha256Hex(normalized),
            wordCount: countDiaryWords(normalized),
            dotActor: actor,
            dotSeq: vv.counter(for: actor),
            vv: vv,
            createdAt: ts,
            updatedAt: ts,
            updatedBy: actor,
            deletedAt: nil,
            receivedFromPeer: nil,
            syncSeq: 0
        )
    }

    public func edited(contentMd: String, nowUs: Int64, actor: String) throws -> DiaryEntry {
        let normalized = normalizeDiaryContent(contentMd)
        let ts = try hlcNext(nowUs: nowUs, prev: updatedAt)
        let newVV = try vv.incrementing(actor: actor)
        return try DiaryEntry(
            date: date,
            contentMd: normalized,
            contentHash: sha256Hex(normalized),
            wordCount: countDiaryWords(normalized),
            dotActor: actor,
            dotSeq: newVV.counter(for: actor),
            vv: newVV,
            createdAt: createdAt,
            updatedAt: ts,
            updatedBy: actor,
            deletedAt: nil,
            receivedFromPeer: nil,
            syncSeq: syncSeq
        )
    }

    public func softDeleted(nowUs: Int64, actor: String) throws -> DiaryEntry {
        if isDeleted { return self }
        let ts = try hlcNext(nowUs: nowUs, prev: updatedAt)
        let newVV = try vv.incrementing(actor: actor)
        return try DiaryEntry(
            date: date,
            contentMd: "",
            contentHash: "",
            wordCount: 0,
            dotActor: "",
            dotSeq: 0,
            vv: newVV,
            createdAt: createdAt,
            updatedAt: ts,
            updatedBy: actor,
            deletedAt: ts,
            receivedFromPeer: nil,
            syncSeq: syncSeq
        )
    }

    public func with(
        createdAt: String? = nil,
        vv: VersionVector? = nil,
        dotActor: String? = nil,
        dotSeq: Int64? = nil,
        contentMd: String? = nil,
        contentHash: String? = nil,
        wordCount: Int64? = nil,
        receivedFromPeer: String?? = nil,
        syncSeq: Int64? = nil
    ) throws -> DiaryEntry {
        try DiaryEntry(
            date: date,
            contentMd: contentMd ?? self.contentMd,
            contentHash: contentHash ?? self.contentHash,
            wordCount: wordCount ?? self.wordCount,
            dotActor: dotActor ?? self.dotActor,
            dotSeq: dotSeq ?? self.dotSeq,
            vv: vv ?? self.vv,
            createdAt: createdAt ?? self.createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt,
            receivedFromPeer: receivedFromPeer ?? self.receivedFromPeer,
            syncSeq: syncSeq ?? self.syncSeq
        )
    }

    /// Logical equivalence matching Python `DiaryEntry.logical_tuple()` (excludes `wordCount`).
    public func isLogicallyEqual(to other: DiaryEntry) -> Bool {
        utf8Equal(date, other.date)
            && utf8Equal(contentMd, other.contentMd)
            && utf8Equal(contentHash, other.contentHash)
            && utf8Equal(dotActor, other.dotActor)
            && dotSeq == other.dotSeq
            && vv == other.vv
            && utf8Equal(updatedAt, other.updatedAt)
            && utf8Equal(updatedBy, other.updatedBy)
            && optionalUtf8Equal(deletedAt, other.deletedAt)
    }

    public func toSyncRow() throws -> SyncRow {
        try SyncRow(
            table: "diary",
            pk: date,
            payload: [
                ("content_hash", .string(contentHash)),
                ("content_md", .string(contentMd)),
                ("dot_actor", .string(dotActor)),
                ("dot_seq", .int(dotSeq)),
                ("version_json", .string(vv.toJSONString())),
                ("word_count", .int(wordCount)),
            ],
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt,
            receivedFromPeer: receivedFromPeer,
            syncSeq: syncSeq
        )
    }

    private static let expectedPayloadKeys: Set<String> = [
        "content_md", "content_hash", "word_count", "dot_actor", "dot_seq", "version_json",
    ]

    public static func fromSyncRow(_ row: SyncRow) throws -> DiaryEntry {
        guard utf8Equal(row.table, "diary") else {
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_ROW",
                detail: "Expected table 'diary', got '\(row.table)'"
            )
        }
        guard row.payloadKeySet == expectedPayloadKeys else {
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_ROW",
                detail: "Diary SyncRow payload keys mismatch"
            )
        }
        guard case .string(let contentMd) = row.payloadValue(for: "content_md"),
              case .string(let contentHash) = row.payloadValue(for: "content_hash"),
              case .int(let rawWordCount) = row.payloadValue(for: "word_count"),
              case .string(let dotActor) = row.payloadValue(for: "dot_actor"),
              case .int(let dotSeq) = row.payloadValue(for: "dot_seq"),
              case .string(let versionJSON) = row.payloadValue(for: "version_json")
        else {
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_ROW",
                detail: "Invalid scalar types in diary SyncRow payload"
            )
        }
        guard rawWordCount >= 0 else {
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_ROW",
                detail: "diary.word_count must be >= 0"
            )
        }
        let derivedWordCount: Int64 = row.deletedAt != nil ? rawWordCount : countDiaryWords(contentMd)
        return try DiaryEntry(
            date: row.pk,
            contentMd: contentMd,
            contentHash: contentHash,
            wordCount: derivedWordCount,
            dotActor: dotActor,
            dotSeq: dotSeq,
            vv: try VersionVector.fromJSONString(versionJSON),
            createdAt: row.createdAt,
            updatedAt: row.updatedAt,
            updatedBy: row.updatedBy,
            deletedAt: row.deletedAt,
            receivedFromPeer: row.receivedFromPeer,
            syncSeq: row.syncSeq
        )
    }

    public static func == (lhs: DiaryEntry, rhs: DiaryEntry) -> Bool {
        lhs.isLogicallyEqual(to: rhs)
            && lhs.wordCount == rhs.wordCount
            && utf8Equal(lhs.createdAt, rhs.createdAt)
            && lhs.syncSeq == rhs.syncSeq
            && optionalUtf8Equal(lhs.receivedFromPeer, rhs.receivedFromPeer)
    }
}

public struct DiaryConflictCopy: Sendable, Equatable, Identifiable {
    public let id: String
    public let diaryDate: String
    public let contentMd: String
    public let contentHash: String
    public let sourceDevice: String
    public let sourceUpdatedAt: String
    public let resolvedAt: String?
    public let createdAt: String
    public let updatedAt: String
    public let updatedBy: String
    public let deletedAt: String?
    public let receivedFromPeer: String?
    public let syncSeq: Int64

    public var isResolved: Bool { resolvedAt != nil }
    public var isDeleted: Bool { deletedAt != nil }

    public init(
        id: String,
        diaryDate: String,
        contentMd: String,
        contentHash: String,
        sourceDevice: String,
        sourceUpdatedAt: String,
        resolvedAt: String?,
        createdAt: String,
        updatedAt: String,
        updatedBy: String,
        deletedAt: String? = nil,
        receivedFromPeer: String? = nil,
        syncSeq: Int64 = 0
    ) throws {
        self.id = try requireIdentifier(id, label: "DiaryConflictCopy id")
        self.diaryDate = try validateLocalDate(diaryDate)
        guard !contentMd.utf8.contains(13) else {
            throw SyncCoreError.validation(
                code: "INVALID_CONFLICT_COPY",
                detail: "DiaryConflictCopy content_md must use canonical LF"
            )
        }
        guard utf8Equal(contentHash, sha256Hex(contentMd)) else {
            throw SyncCoreError.validation(
                code: "INVALID_CONFLICT_COPY",
                detail: "DiaryConflictCopy content_hash mismatch"
            )
        }
        self.contentMd = contentMd
        self.contentHash = contentHash
        self.sourceDevice = try requireIdentifier(sourceDevice, label: "DiaryConflictCopy source_device")
        _ = try parseUtcMicros(sourceUpdatedAt)
        self.sourceUpdatedAt = sourceUpdatedAt
        if let resolvedAt = resolvedAt { _ = try parseUtcMicros(resolvedAt) }
        self.resolvedAt = resolvedAt
        _ = try parseUtcMicros(createdAt)
        _ = try parseUtcMicros(updatedAt)
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.updatedBy = try requireIdentifier(updatedBy, label: "DiaryConflictCopy updated_by")
        if let deletedAt = deletedAt { _ = try parseUtcMicros(deletedAt) }
        self.deletedAt = deletedAt
        if let receivedFromPeer = receivedFromPeer {
            _ = try requireIdentifier(receivedFromPeer, label: "DiaryConflictCopy received_from_peer")
        }
        self.receivedFromPeer = receivedFromPeer
        guard syncSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_CONFLICT_COPY", detail: "sync_seq must be >= 0")
        }
        self.syncSeq = syncSeq

        let expectedId = deterministicConflictId(
            diaryDate: self.diaryDate,
            contentHash: self.contentHash,
            sourceDevice: self.sourceDevice,
            sourceUpdatedAt: self.sourceUpdatedAt
        )
        guard utf8Equal(self.id, expectedId) else {
            throw SyncCoreError.validation(
                code: "INVALID_CONFLICT_COPY",
                detail: "DiaryConflictCopy id mismatch: expected '\(expectedId)', got '\(self.id)'"
            )
        }
    }

    public func resolved(nowUs: Int64, actor: String) throws -> DiaryConflictCopy {
        guard !isDeleted else {
            throw SyncCoreError.conflict(
                code: "INVALID_TRANSITION",
                detail: "Cannot resolve deleted diary conflict copy '\(id)'"
            )
        }
        if isResolved { return self }
        let ts = try hlcNext(nowUs: nowUs, prev: updatedAt)
        return try DiaryConflictCopy(
            id: id,
            diaryDate: diaryDate,
            contentMd: contentMd,
            contentHash: contentHash,
            sourceDevice: sourceDevice,
            sourceUpdatedAt: sourceUpdatedAt,
            resolvedAt: ts,
            createdAt: createdAt,
            updatedAt: ts,
            updatedBy: actor,
            deletedAt: nil,
            receivedFromPeer: nil,
            syncSeq: syncSeq
        )
    }

    public func with(receivedFromPeer: String?? = nil, syncSeq: Int64? = nil) throws -> DiaryConflictCopy {
        try DiaryConflictCopy(
            id: id,
            diaryDate: diaryDate,
            contentMd: contentMd,
            contentHash: contentHash,
            sourceDevice: sourceDevice,
            sourceUpdatedAt: sourceUpdatedAt,
            resolvedAt: resolvedAt,
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt,
            receivedFromPeer: receivedFromPeer ?? self.receivedFromPeer,
            syncSeq: syncSeq ?? self.syncSeq
        )
    }

    public func toSyncRow() throws -> SyncRow {
        try SyncRow(
            table: "diary_conflict_copies",
            pk: id,
            payload: [
                ("content_hash", .string(contentHash)),
                ("content_md", .string(contentMd)),
                ("diary_date", .string(diaryDate)),
                ("resolved_at", resolvedAt.map { .string($0) } ?? .null),
                ("source_device", .string(sourceDevice)),
                ("source_updated_at", .string(sourceUpdatedAt)),
            ],
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt,
            receivedFromPeer: receivedFromPeer,
            syncSeq: syncSeq
        )
    }

    private static let expectedPayloadKeys: Set<String> = [
        "diary_date", "content_md", "content_hash", "source_device", "source_updated_at", "resolved_at",
    ]

    public static func fromSyncRow(_ row: SyncRow) throws -> DiaryConflictCopy {
        guard utf8Equal(row.table, "diary_conflict_copies") else {
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_ROW",
                detail: "Expected 'diary_conflict_copies', got '\(row.table)'"
            )
        }
        guard row.payloadKeySet == expectedPayloadKeys else {
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_ROW",
                detail: "DiaryConflictCopy SyncRow payload keys mismatch"
            )
        }
        guard case .string(let diaryDate) = row.payloadValue(for: "diary_date"),
              case .string(let contentMd) = row.payloadValue(for: "content_md"),
              case .string(let contentHash) = row.payloadValue(for: "content_hash"),
              case .string(let sourceDevice) = row.payloadValue(for: "source_device"),
              case .string(let sourceUpdatedAt) = row.payloadValue(for: "source_updated_at")
        else {
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_ROW",
                detail: "Invalid scalar types in diary_conflict_copies SyncRow"
            )
        }
        let resolvedAt: String?
        switch row.payloadValue(for: "resolved_at") {
        case .null: resolvedAt = nil
        case .string(let s): resolvedAt = s
        default:
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_ROW",
                detail: "diary_conflict_copies.resolved_at must be string or null"
            )
        }
        return try DiaryConflictCopy(
            id: row.pk,
            diaryDate: diaryDate,
            contentMd: contentMd,
            contentHash: contentHash,
            sourceDevice: sourceDevice,
            sourceUpdatedAt: sourceUpdatedAt,
            resolvedAt: resolvedAt,
            createdAt: row.createdAt,
            updatedAt: row.updatedAt,
            updatedBy: row.updatedBy,
            deletedAt: row.deletedAt,
            receivedFromPeer: row.receivedFromPeer,
            syncSeq: row.syncSeq
        )
    }

    public static func == (lhs: DiaryConflictCopy, rhs: DiaryConflictCopy) -> Bool {
        utf8Equal(lhs.id, rhs.id)
            && utf8Equal(lhs.diaryDate, rhs.diaryDate)
            && utf8Equal(lhs.contentMd, rhs.contentMd)
            && utf8Equal(lhs.contentHash, rhs.contentHash)
            && utf8Equal(lhs.sourceDevice, rhs.sourceDevice)
            && utf8Equal(lhs.sourceUpdatedAt, rhs.sourceUpdatedAt)
            && optionalUtf8Equal(lhs.resolvedAt, rhs.resolvedAt)
            && utf8Equal(lhs.createdAt, rhs.createdAt)
            && utf8Equal(lhs.updatedAt, rhs.updatedAt)
            && utf8Equal(lhs.updatedBy, rhs.updatedBy)
            && optionalUtf8Equal(lhs.deletedAt, rhs.deletedAt)
            && optionalUtf8Equal(lhs.receivedFromPeer, rhs.receivedFromPeer)
            && lhs.syncSeq == rhs.syncSeq
    }
}

// MARK: - Symmetric DVV Diary Merge (1:1 with Python `diary/domain/sync_merge.py`)

public struct DiaryRank: Sendable, Equatable, Comparable {
    public let updatedAt: String
    public let updatedBy: String
    public let contentHash: String
    public let dotActor: String
    public let dotSeq: Int64
    public let deletedAt: String

    public static func == (lhs: DiaryRank, rhs: DiaryRank) -> Bool {
        utf8Equal(lhs.updatedAt, rhs.updatedAt)
            && utf8Equal(lhs.updatedBy, rhs.updatedBy)
            && utf8Equal(lhs.contentHash, rhs.contentHash)
            && utf8Equal(lhs.dotActor, rhs.dotActor)
            && lhs.dotSeq == rhs.dotSeq
            && utf8Equal(lhs.deletedAt, rhs.deletedAt)
    }

    public static func < (lhs: DiaryRank, rhs: DiaryRank) -> Bool {
        let c0 = utf8Compare(lhs.updatedAt, rhs.updatedAt)
        if c0 != 0 { return c0 < 0 }
        let c1 = utf8Compare(lhs.updatedBy, rhs.updatedBy)
        if c1 != 0 { return c1 < 0 }
        let c2 = utf8Compare(lhs.contentHash, rhs.contentHash)
        if c2 != 0 { return c2 < 0 }
        let c3 = utf8Compare(lhs.dotActor, rhs.dotActor)
        if c3 != 0 { return c3 < 0 }
        if lhs.dotSeq != rhs.dotSeq { return lhs.dotSeq < rhs.dotSeq }
        return utf8LessThan(lhs.deletedAt, rhs.deletedAt)
    }
}

public func diaryRank(_ row: DiaryEntry) -> DiaryRank {
    DiaryRank(
        updatedAt: row.updatedAt,
        updatedBy: row.updatedBy,
        contentHash: row.contentHash,
        dotActor: row.dotActor,
        dotSeq: row.dotSeq,
        deletedAt: row.deletedAt ?? ""
    )
}

public func diaryConflictExtraRank(_ row: SyncRow) -> [LwwRankAtom] {
    let isResolved: Bool
    if let val = row.payloadValue(for: "resolved_at"), val != .null {
        isResolved = true
    } else {
        isResolved = false
    }
    return [.bool(isResolved)]
}

public struct DiaryMergeOutcome: Sendable, Equatable {
    public let row: DiaryEntry
    public let changed: Bool
    public let conflictCopy: DiaryConflictCopy?

    public init(row: DiaryEntry, changed: Bool, conflictCopy: DiaryConflictCopy? = nil) {
        self.row = row
        self.changed = changed
        self.conflictCopy = conflictCopy
    }
}

private func makeConflictCopy(from loser: DiaryEntry) throws -> DiaryConflictCopy {
    let cid = deterministicConflictId(
        diaryDate: loser.date,
        contentHash: loser.contentHash,
        sourceDevice: loser.updatedBy,
        sourceUpdatedAt: loser.updatedAt
    )
    return try DiaryConflictCopy(
        id: cid,
        diaryDate: loser.date,
        contentMd: loser.contentMd,
        contentHash: loser.contentHash,
        sourceDevice: loser.updatedBy,
        sourceUpdatedAt: loser.updatedAt,
        resolvedAt: nil,
        createdAt: loser.updatedAt,
        updatedAt: loser.updatedAt,
        updatedBy: loser.updatedBy,
        deletedAt: nil,
        receivedFromPeer: nil,
        syncSeq: 0
    )
}

public func mergeDiary(
    local: DiaryEntry?,
    remote: DiaryEntry,
    peerInstanceId: String
) throws -> DiaryMergeOutcome {
    guard let local = local else {
        return DiaryMergeOutcome(
            row: try remote.with(receivedFromPeer: .some(peerInstanceId)),
            changed: true
        )
    }

    let created = utf8Compare(local.createdAt, remote.createdAt) <= 0 ? local.createdAt : remote.createdAt
    let earlierCreatedFromRemote = !utf8Equal(created, local.createdAt)

    if local.vv == remote.vv {
        if local.isLogicallyEqual(to: remote) {
            if earlierCreatedFromRemote {
                return DiaryMergeOutcome(
                    row: try local.with(createdAt: created, receivedFromPeer: .some(peerInstanceId)),
                    changed: true
                )
            }
            return DiaryMergeOutcome(row: local, changed: false)
        }
        if local.isDeleted && !remote.isDeleted {
            let origin: String? = utf8Equal(created, remote.createdAt) ? peerInstanceId : nil
            return DiaryMergeOutcome(
                row: try remote.with(createdAt: created, receivedFromPeer: .some(origin)),
                changed: true
            )
        }
        if !local.isDeleted && remote.isDeleted {
            if earlierCreatedFromRemote {
                return DiaryMergeOutcome(
                    row: try local.with(createdAt: created, receivedFromPeer: .some(nil)),
                    changed: true
                )
            }
            return DiaryMergeOutcome(row: local, changed: false)
        }
        let bothActiveDiff = !local.isDeleted && !remote.isDeleted && !utf8Equal(local.contentHash, remote.contentHash)
        if diaryRank(remote) > diaryRank(local) {
            let origin: String? = utf8Equal(created, remote.createdAt) ? peerInstanceId : nil
            return DiaryMergeOutcome(
                row: try remote.with(createdAt: created, receivedFromPeer: .some(origin)),
                changed: true,
                conflictCopy: bothActiveDiff ? try makeConflictCopy(from: local) : nil
            )
        }
        if earlierCreatedFromRemote {
            return DiaryMergeOutcome(
                row: try local.with(createdAt: created, receivedFromPeer: .some(nil)),
                changed: true,
                conflictCopy: bothActiveDiff ? try makeConflictCopy(from: remote) : nil
            )
        }
        return DiaryMergeOutcome(
            row: local,
            changed: false,
            conflictCopy: bothActiveDiff ? try makeConflictCopy(from: remote) : nil
        )
    }

    if local.vv.isStrictlyLessThan(remote.vv) {
        let origin: String? = utf8Equal(created, remote.createdAt) ? peerInstanceId : nil
        return DiaryMergeOutcome(
            row: try remote.with(createdAt: created, receivedFromPeer: .some(origin)),
            changed: true
        )
    }

    if remote.vv.isStrictlyLessThan(local.vv) {
        if earlierCreatedFromRemote {
            return DiaryMergeOutcome(
                row: try local.with(createdAt: created, receivedFromPeer: .some(nil)),
                changed: true
            )
        }
        return DiaryMergeOutcome(row: local, changed: false)
    }

    let mvv = local.vv.merging(remote.vv)
    let localSeen = try remote.vv.dotSeen(actor: local.dotActor, seq: local.dotSeq)
    let remoteSeen = try local.vv.dotSeen(actor: remote.dotActor, seq: remote.dotSeq)

    if local.isDeleted && remote.isDeleted {
        let winner = diaryRank(local) > diaryRank(remote) ? local : remote
        return DiaryMergeOutcome(
            row: try winner.with(
                createdAt: created,
                vv: mvv,
                dotActor: "",
                dotSeq: 0,
                contentMd: "",
                contentHash: "",
                wordCount: 0,
                receivedFromPeer: .some(nil)
            ),
            changed: true
        )
    }

    if local.isDeleted && !remote.isDeleted {
        if remoteSeen {
            return DiaryMergeOutcome(
                row: try local.with(
                    createdAt: created,
                    vv: mvv,
                    dotActor: "",
                    dotSeq: 0,
                    receivedFromPeer: .some(nil)
                ),
                changed: true
            )
        }
        return DiaryMergeOutcome(
            row: try remote.with(createdAt: created, vv: mvv, receivedFromPeer: .some(nil)),
            changed: true
        )
    }

    if !local.isDeleted && remote.isDeleted {
        if localSeen {
            return DiaryMergeOutcome(
                row: try remote.with(
                    createdAt: created,
                    vv: mvv,
                    dotActor: "",
                    dotSeq: 0,
                    receivedFromPeer: .some(nil)
                ),
                changed: true
            )
        }
        return DiaryMergeOutcome(
            row: try local.with(createdAt: created, vv: mvv, receivedFromPeer: .some(nil)),
            changed: true
        )
    }

    if remoteSeen && !localSeen {
        return DiaryMergeOutcome(
            row: try local.with(createdAt: created, vv: mvv, receivedFromPeer: .some(nil)),
            changed: true
        )
    }
    if localSeen && !remoteSeen {
        return DiaryMergeOutcome(
            row: try remote.with(createdAt: created, vv: mvv, receivedFromPeer: .some(nil)),
            changed: true
        )
    }
    if localSeen && remoteSeen {
        let winner = diaryRank(local) > diaryRank(remote) ? local : remote
        return DiaryMergeOutcome(
            row: try winner.with(createdAt: created, vv: mvv, receivedFromPeer: .some(nil)),
            changed: true
        )
    }

    if utf8Equal(local.contentHash, remote.contentHash) {
        let winner = diaryRank(local) > diaryRank(remote) ? local : remote
        return DiaryMergeOutcome(
            row: try winner.with(createdAt: created, vv: mvv, receivedFromPeer: .some(nil)),
            changed: true
        )
    }

    let (winner, loser) = diaryRank(local) > diaryRank(remote) ? (local, remote) : (remote, local)
    return DiaryMergeOutcome(
        row: try winner.with(createdAt: created, vv: mvv, receivedFromPeer: .some(nil)),
        changed: true,
        conflictCopy: try makeConflictCopy(from: loser)
    )
}
