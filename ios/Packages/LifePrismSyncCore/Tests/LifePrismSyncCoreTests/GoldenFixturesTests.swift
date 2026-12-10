import Foundation
import XCTest
@testable import LifePrismSyncCore

private struct GoldenFixtureFile: Decodable {
    let schemaVersion: Int
    let protocolVersion: Int64
    let canonicalRowCases: [CanonicalRowCase]
    let lwwMergeCases: [LwwMergeCase]
    let conflictExtraRankCases: [ConflictExtraRankCase]
    let diaryDvvMergeCases: [DiaryDvvMergeCase]
    let diaryEmojiWordCountWireCase: DiaryEmojiWireCase

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case protocolVersion = "protocol_version"
        case canonicalRowCases = "canonical_row_cases"
        case lwwMergeCases = "lww_merge_cases"
        case conflictExtraRankCases = "conflict_extra_rank_cases"
        case diaryDvvMergeCases = "diary_dvv_merge_cases"
        case diaryEmojiWordCountWireCase = "diary_emoji_word_count_wire_case"
    }
}

private struct FixtureRowSpec: Decodable {
    let table: String
    let pk: String
    let payload: [String: SyncScalar]
    let createdAt: String
    let updatedAt: String
    let updatedBy: String
    let deletedAt: String?

    enum CodingKeys: String, CodingKey {
        case table, pk, payload
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case updatedBy = "updated_by"
        case deletedAt = "deleted_at"
    }

    func toSyncRow() throws -> SyncRow {
        try SyncRow(
            table: table,
            pk: pk,
            payloadDict: payload,
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt
        )
    }
}

private struct CanonicalRowCase: Decodable {
    let name: String
    let row: FixtureRowSpec
    let expectedCanonicalJson: String
    let expectedCanonicalHash: String

    enum CodingKeys: String, CodingKey {
        case name, row
        case expectedCanonicalJson = "expected_canonical_json"
        case expectedCanonicalHash = "expected_canonical_hash"
    }
}

private struct LwwMergeCase: Decodable {
    let name: String
    let a: FixtureRowSpec
    let b: FixtureRowSpec
    let expectedWinner: String
    let expectedCreatedAt: String

    enum CodingKeys: String, CodingKey {
        case name, a, b
        case expectedWinner = "expected_winner"
        case expectedCreatedAt = "expected_created_at"
    }
}

private struct ConflictExtraRankCase: Decodable {
    let name: String
    let a: FixtureRowSpec
    let b: FixtureRowSpec
    let expectedWinner: String

    enum CodingKeys: String, CodingKey {
        case name, a, b
        case expectedWinner = "expected_winner"
    }
}

private struct FixtureDiarySpec: Decodable {
    let date: String
    let contentMd: String
    let contentHash: String
    let wordCount: Int64
    let dotActor: String
    let dotSeq: Int64
    let vv: [String: Int64]
    let createdAt: String
    let updatedAt: String
    let updatedBy: String
    let deletedAt: String?

    enum CodingKeys: String, CodingKey {
        case date
        case contentMd = "content_md"
        case contentHash = "content_hash"
        case wordCount = "word_count"
        case dotActor = "dot_actor"
        case dotSeq = "dot_seq"
        case vv
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case updatedBy = "updated_by"
        case deletedAt = "deleted_at"
    }

    func toDiaryEntry() throws -> DiaryEntry {
        try DiaryEntry(
            date: date,
            contentMd: contentMd,
            contentHash: contentHash,
            wordCount: wordCount,
            dotActor: dotActor,
            dotSeq: dotSeq,
            vv: try VersionVector(vv),
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt
        )
    }
}

private struct DiaryDvvMergeCase: Decodable {
    let name: String
    let a: FixtureDiarySpec
    let b: FixtureDiarySpec
    let expectedWinnerContent: String
    let expectedMergedVv: [String: Int64]
    let expectedConflictId: String?
    let expectedConflictContent: String?

    enum CodingKeys: String, CodingKey {
        case name, a, b
        case expectedWinnerContent = "expected_winner_content"
        case expectedMergedVv = "expected_merged_vv"
        case expectedConflictId = "expected_conflict_id"
        case expectedConflictContent = "expected_conflict_content"
    }
}

private struct DiaryEmojiWireCase: Decodable {
    let name: String
    let date: String
    let contentMd: String
    let contentHash: String
    let swiftGraphemeWordCount: Int64
    let pythonScalarWordCount: Int64

    enum CodingKeys: String, CodingKey {
        case name, date
        case contentMd = "content_md"
        case contentHash = "content_hash"
        case swiftGraphemeWordCount = "swift_grapheme_word_count"
        case pythonScalarWordCount = "python_scalar_word_count"
    }
}

final class GoldenFixturesTests: XCTestCase {
    private func loadGoldenFixture() throws -> GoldenFixtureFile {
        // #filePath = <repo>/ios/Packages/LifePrismSyncCore/Tests/LifePrismSyncCoreTests/GoldenFixturesTests.swift
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // LifePrismSyncCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // LifePrismSyncCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // ios
            .deletingLastPathComponent() // <repo>
        let fixtureURL = repoRoot
            .appendingPathComponent("contracts", isDirectory: true)
            .appendingPathComponent("fixtures", isDirectory: true)
            .appendingPathComponent("sync_canonical_v1.json", isDirectory: false)
        let data = try Data(contentsOf: fixtureURL)
        return try JSONDecoder().decode(GoldenFixtureFile.self, from: data)
    }

    func testCrossLanguageGoldenFixturesMatchByteForByte() throws {
        let fixture = try loadGoldenFixture()
        XCTAssertEqual(fixture.schemaVersion, 2)
        XCTAssertEqual(fixture.protocolVersion, SyncProtocolConstants.protocolVersion)

        // 1. RFC 8785 (JCS) canonical JSON & SHA-256 hash vectors (including floats, Int64 > 2^53, NFC vs NFD)
        for item in fixture.canonicalRowCases {
            let row = try item.row.toSyncRow()
            let actualJSON = row.canonicalJSON()
            let actualHash = row.canonicalHash()
            XCTAssertTrue(
                utf8Equal(actualJSON, item.expectedCanonicalJson),
                "[\(item.name)] canonical_json mismatch:\nactual:   \(actualJSON)\nexpected: \(item.expectedCanonicalJson)"
            )
            XCTAssertTrue(
                utf8Equal(actualHash, item.expectedCanonicalHash),
                "[\(item.name)] canonical_hash mismatch: \(actualHash) != \(item.expectedCanonicalHash)"
            )
        }

        // Explicitly confirm NFC vs NFD remain strictly distinct under UTF-8 comparison
        let nfcCase = try XCTUnwrap(fixture.canonicalRowCases.first { $0.name == "unicode_nfc_precomposed" })
        let nfdCase = try XCTUnwrap(fixture.canonicalRowCases.first { $0.name == "unicode_nfd_decomposed_distinct_from_nfc" })
        let nfcRow = try nfcCase.row.toSyncRow()
        let nfdRow = try nfdCase.row.toSyncRow()
        XCTAssertFalse(utf8Equal(nfcRow.canonicalJSON(), nfdRow.canonicalJSON()))
        XCTAssertNotEqual(nfcRow.canonicalHash(), nfdRow.canonicalHash())

        // Explicitly confirm Int64(0) == Double(0.0) == Double(-0.0) and Int64(1) == Double(1.0) in JCS
        let rowIntZero = try SyncRow(
            table: "t",
            pk: "1",
            payload: [("x", .int(0)), ("y", .int(1))],
            createdAt: "2026-12-08T10:00:00.000000Z",
            updatedAt: "2026-12-08T10:00:00.000000Z",
            updatedBy: "ios#1"
        )
        let rowFloatZero = try SyncRow(
            table: "t",
            pk: "1",
            payload: [("x", .double(-0.0)), ("y", .double(1.0))],
            createdAt: "2026-12-08T10:00:00.000000Z",
            updatedAt: "2026-12-08T10:00:00.000000Z",
            updatedBy: "ios#1"
        )
        XCTAssertTrue(utf8Equal(rowIntZero.canonicalJSON(), rowFloatZero.canonicalJSON()))
        XCTAssertEqual(rowIntZero.canonicalHash(), rowFloatZero.canonicalHash())

        // 2. LWW symmetric merge cases (both directions must converge identically)
        for item in fixture.lwwMergeCases {
            let rowA = try item.a.toSyncRow()
            let rowB = try item.b.toSyncRow()
            let expectedRow = item.expectedWinner == "a" ? rowA : rowB

            let (mergedAB, _) = try mergeLwwRow(local: rowA, remote: rowB, peerInstanceId: "peer#1")
            let (mergedBA, _) = try mergeLwwRow(local: rowB, remote: rowA, peerInstanceId: "peer#2")

            XCTAssertTrue(utf8Equal(mergedAB.canonicalJSON(), expectedRow.canonicalJSON()), "[\(item.name)] AB mismatch")
            XCTAssertTrue(utf8Equal(mergedBA.canonicalJSON(), expectedRow.canonicalJSON()), "[\(item.name)] BA mismatch")
            XCTAssertEqual(mergedAB.createdAt, item.expectedCreatedAt, "[\(item.name)] AB created_at")
            XCTAssertEqual(mergedBA.createdAt, item.expectedCreatedAt, "[\(item.name)] BA created_at")
        }

        // 3. Conflict copy extra-rank cases (resolved beats unresolved; deleted beats resolved)
        for item in fixture.conflictExtraRankCases {
            let rowA = try item.a.toSyncRow()
            let rowB = try item.b.toSyncRow()
            let expectedRow = item.expectedWinner == "a" ? rowA : rowB

            let (mergedAB, _) = try mergeLwwRow(
                local: rowA,
                remote: rowB,
                peerInstanceId: "peer#1",
                extraRank: diaryConflictExtraRank
            )
            let (mergedBA, _) = try mergeLwwRow(
                local: rowB,
                remote: rowA,
                peerInstanceId: "peer#2",
                extraRank: diaryConflictExtraRank
            )
            XCTAssertTrue(utf8Equal(mergedAB.canonicalJSON(), expectedRow.canonicalJSON()), "[\(item.name)] AB")
            XCTAssertTrue(utf8Equal(mergedBA.canonicalJSON(), expectedRow.canonicalJSON()), "[\(item.name)] BA")
        }

        // 4. Diary DVV merge cases (commutativity, conflict ID parity, ghost-conflict prevention, diamond)
        for item in fixture.diaryDvvMergeCases {
            let entryA = try item.a.toDiaryEntry()
            let entryB = try item.b.toDiaryEntry()
            let expectedVV = try VersionVector(item.expectedMergedVv)

            let outAB = try mergeDiary(local: entryA, remote: entryB, peerInstanceId: "peer#1")
            let outBA = try mergeDiary(local: entryB, remote: entryA, peerInstanceId: "peer#2")

            XCTAssertTrue(utf8Equal(outAB.row.contentMd, item.expectedWinnerContent), "[\(item.name)] AB content")
            XCTAssertTrue(utf8Equal(outBA.row.contentMd, item.expectedWinnerContent), "[\(item.name)] BA content")
            XCTAssertEqual(outAB.row.vv, expectedVV, "[\(item.name)] AB vv")
            XCTAssertEqual(outBA.row.vv, expectedVV, "[\(item.name)] BA vv")
            XCTAssertEqual(outAB.conflictCopy?.id, item.expectedConflictId, "[\(item.name)] AB conflict id")
            XCTAssertEqual(outBA.conflictCopy?.id, item.expectedConflictId, "[\(item.name)] BA conflict id")
            XCTAssertEqual(outAB.conflictCopy?.contentMd, item.expectedConflictContent, "[\(item.name)] AB conflict md")
            XCTAssertEqual(outBA.conflictCopy?.contentMd, item.expectedConflictContent, "[\(item.name)] BA conflict md")
        }

        // 5. Cross-language Emoji word_count wire compatibility
        let emojiCase = fixture.diaryEmojiWordCountWireCase
        XCTAssertEqual(sha256Hex(emojiCase.contentMd), emojiCase.contentHash)
        XCTAssertEqual(countDiaryWords(emojiCase.contentMd), emojiCase.swiftGraphemeWordCount)

        let wireFromPython = try SyncRow(
            table: "diary",
            pk: emojiCase.date,
            payload: [
                ("content_md", .string(emojiCase.contentMd)),
                ("content_hash", .string(emojiCase.contentHash)),
                ("word_count", .int(emojiCase.pythonScalarWordCount)),
                ("dot_actor", .string("win#0001")),
                ("dot_seq", .int(1)),
                ("version_json", .string("{\"win#0001\":1}")),
            ],
            createdAt: "2026-12-08T10:00:00.000000Z",
            updatedAt: "2026-12-08T10:00:00.000000Z",
            updatedBy: "win#0001"
        )
        let decodedOnIOS = try DiaryEntry.fromSyncRow(wireFromPython)
        XCTAssertEqual(decodedOnIOS.wordCount, emojiCase.swiftGraphemeWordCount)
        XCTAssertEqual(decodedOnIOS.contentHash, emojiCase.contentHash)
    }
}
