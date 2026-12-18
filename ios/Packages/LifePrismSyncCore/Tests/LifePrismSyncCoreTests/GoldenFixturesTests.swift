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

private struct PaginationConstantsSpec: Decodable {
    let defaultChangesPageBytes: Int
    let minChangesPageBytes: Int
    let maxChangesPageBytes: Int
    let maxChangesPayloadBytes: Int
    let maxPullPagesPerRound: Int
    let maxPushPagesPerRound: Int
    let protocolHeaderName: String

    enum CodingKeys: String, CodingKey {
        case defaultChangesPageBytes = "default_changes_page_bytes"
        case minChangesPageBytes = "min_changes_page_bytes"
        case maxChangesPageBytes = "max_changes_page_bytes"
        case maxChangesPayloadBytes = "max_changes_payload_bytes"
        case maxPullPagesPerRound = "max_pull_pages_per_round"
        case maxPushPagesPerRound = "max_push_pages_per_round"
        case protocolHeaderName = "protocol_header_name"
    }
}

private struct PaginationPullCase: Decodable {
    let name: String
    let expectValid: Bool
    let sinceSeq: Int64?
    let expectedUpperSeq: Int64?
    let wire: SyncChangesPageWire
    let expectedErrorCode: String?
    let expectedRowCount: Int?
    let expectedHasMore: Bool?
    let expectedMaxSeq: Int64?
    let expectedUpperSeqOut: Int64?
    let expectedCurrentSeqOut: Int64?

    enum CodingKeys: String, CodingKey {
        case name
        case expectValid = "expect_valid"
        case sinceSeq = "since_seq"
        case expectedUpperSeq = "expected_upper_seq"
        case wire
        case expectedErrorCode = "expected_error_code"
        case expectedRowCount = "expected_row_count"
        case expectedHasMore = "expected_has_more"
        case expectedMaxSeq = "expected_max_seq"
        case expectedUpperSeqOut = "expected_upper_seq_out"
        case expectedCurrentSeqOut = "expected_current_seq_out"
    }
}

private struct PaginationPushAckCase: Decodable {
    let name: String
    let prevPushedSeq: Int64
    let sentMaxSeq: Int64
    let hostSeqFloor: Int64
    let ack: PushAckWire
    let expectValid: Bool
    let expectedNeedRepull: Bool?
    let expectedErrorCode: String?

    enum CodingKeys: String, CodingKey {
        case name
        case prevPushedSeq = "prev_pushed_seq"
        case sentMaxSeq = "sent_max_seq"
        case hostSeqFloor = "host_seq_floor"
        case ack
        case expectValid = "expect_valid"
        case expectedNeedRepull = "expected_need_repull"
        case expectedErrorCode = "expected_error_code"
    }
}

private struct PaginationGoldenFixtureFile: Decodable {
    let schemaVersion: Int
    let protocolVersion: Int64
    let constants: PaginationConstantsSpec
    let pullPageWireCases: [PaginationPullCase]
    let pushAckValidationCases: [PaginationPushAckCase]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case protocolVersion = "protocol_version"
        case constants
        case pullPageWireCases = "pull_page_wire_cases"
        case pushAckValidationCases = "push_ack_validation_cases"
    }
}

final class GoldenFixturesTests: XCTestCase {
    private func fixturesDirURL() -> URL {
        // #filePath = <repo>/ios/Packages/LifePrismSyncCore/Tests/LifePrismSyncCoreTests/GoldenFixturesTests.swift
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // LifePrismSyncCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // LifePrismSyncCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // ios
            .deletingLastPathComponent() // <repo>
        return repoRoot
            .appendingPathComponent("contracts", isDirectory: true)
            .appendingPathComponent("fixtures", isDirectory: true)
    }

    private func loadGoldenFixture(filename: String) throws -> GoldenFixtureFile {
        let fixtureURL = fixturesDirURL().appendingPathComponent(filename, isDirectory: false)
        let data = try Data(contentsOf: fixtureURL)
        return try JSONDecoder().decode(GoldenFixtureFile.self, from: data)
    }

    private func loadPaginationFixture() throws -> PaginationGoldenFixtureFile {
        let fixtureURL = fixturesDirURL().appendingPathComponent("sync_pagination_v2.json", isDirectory: false)
        let data = try Data(contentsOf: fixtureURL)
        return try JSONDecoder().decode(PaginationGoldenFixtureFile.self, from: data)
    }

    func testCrossLanguageGoldenFixturesMatchByteForByte() throws {
        // Frozen v1 canonical fixture stays untouched as regression anchor.
        let v1Fixture = try loadGoldenFixture(filename: "sync_canonical_v1.json")
        XCTAssertEqual(v1Fixture.schemaVersion, 2)
        XCTAssertEqual(v1Fixture.protocolVersion, 1)

        // Active v2 canonical fixture matches current SyncProtocolConstants.protocolVersion == 2.
        let fixture = try loadGoldenFixture(filename: "sync_canonical_v2.json")
        XCTAssertEqual(fixture.schemaVersion, 2)
        XCTAssertEqual(fixture.protocolVersion, SyncProtocolConstants.protocolVersion)

        // Ensure canonical row hashes stay identical between frozen v1 and active v2.
        XCTAssertEqual(v1Fixture.canonicalRowCases.count, fixture.canonicalRowCases.count)
        for (v1Item, v2Item) in zip(v1Fixture.canonicalRowCases, fixture.canonicalRowCases) {
            XCTAssertEqual(v1Item.expectedCanonicalHash, v2Item.expectedCanonicalHash)
        }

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

    func testCrossLanguageSyncPaginationV2GoldenFixture() throws {
        let fixture = try loadPaginationFixture()
        XCTAssertEqual(fixture.schemaVersion, 1)
        XCTAssertEqual(fixture.protocolVersion, SyncProtocolConstants.protocolVersion)

        let c = fixture.constants
        XCTAssertEqual(c.defaultChangesPageBytes, SyncProtocolConstants.defaultChangesPageBytes)
        XCTAssertEqual(c.minChangesPageBytes, SyncProtocolConstants.minChangesPageBytes)
        XCTAssertEqual(c.maxChangesPageBytes, SyncProtocolConstants.maxChangesPageBytes)
        XCTAssertEqual(c.maxChangesPayloadBytes, SyncProtocolConstants.maxChangesPayloadBytes)
        XCTAssertEqual(c.maxPullPagesPerRound, SyncProtocolConstants.maxPullPagesPerRound)
        XCTAssertEqual(c.maxPushPagesPerRound, SyncProtocolConstants.maxPushPagesPerRound)
        XCTAssertEqual(c.protocolHeaderName, SyncProtocolConstants.protocolHeaderName)

        for item in fixture.pullPageWireCases {
            if item.expectValid {
                let page = try item.wire.toDomain()
                let settledUpper = try validatePullPageInContext(
                    page,
                    peerId: page.batch.fromInstanceId,
                    sinceSeq: item.sinceSeq ?? 0,
                    expectedUpperSeq: item.expectedUpperSeq,
                    observedHostSeqFloor: 0
                )
                XCTAssertEqual(settledUpper, item.expectedUpperSeqOut, item.name)
                XCTAssertEqual(page.batch.rowCount, item.expectedRowCount, item.name)
                XCTAssertEqual(page.hasMore, item.expectedHasMore, item.name)
                XCTAssertEqual(page.batch.maxSeq, item.expectedMaxSeq, item.name)
                XCTAssertEqual(page.upperSeq, item.expectedUpperSeqOut, item.name)
                XCTAssertEqual(page.currentSeq, item.expectedCurrentSeqOut, item.name)
            } else {
                XCTAssertThrowsError(try item.wire.toDomain(), item.name) { err in
                    XCTAssertEqual((err as? SyncCoreError)?.code, item.expectedErrorCode, item.name)
                }
            }
        }

        for item in fixture.pushAckValidationCases {
            let ack = try item.ack.toDomain()
            if item.expectValid {
                let needRepull = try validatePushAck(
                    ack,
                    peerId: ack.hostInstanceId,
                    prevPushedSeq: item.prevPushedSeq,
                    sentMaxSeq: item.sentMaxSeq,
                    hostSeqFloor: item.hostSeqFloor
                )
                XCTAssertEqual(needRepull, item.expectedNeedRepull, item.name)
            } else {
                XCTAssertThrowsError(
                    try validatePushAck(
                        ack,
                        peerId: ack.hostInstanceId,
                        prevPushedSeq: item.prevPushedSeq,
                        sentMaxSeq: item.sentMaxSeq,
                        hostSeqFloor: item.hostSeqFloor
                    ),
                    item.name
                ) { err in
                    XCTAssertEqual((err as? SyncCoreError)?.code, item.expectedErrorCode, item.name)
                }
            }
        }
    }

    private struct TimeCanonicalGoldenFixture: Decodable {
        let fixtureVersion: Int
        let canonicalUtcValid: [String]
        let canonicalUtcInvalid: [String]
        let localDateValid: [String]
        let localDateInvalid: [String]

        enum CodingKeys: String, CodingKey {
            case fixtureVersion = "fixture_version"
            case canonicalUtcValid = "canonical_utc_valid"
            case canonicalUtcInvalid = "canonical_utc_invalid"
            case localDateValid = "local_date_valid"
            case localDateInvalid = "local_date_invalid"
        }
    }

    func testTimeCanonicalGoldenFixture() throws {
        let url = fixturesDirURL().appendingPathComponent("time_canonical_v1.json", isDirectory: false)
        let data = try Data(contentsOf: url)
        let fixture = try JSONDecoder().decode(TimeCanonicalGoldenFixture.self, from: data)
        XCTAssertEqual(fixture.fixtureVersion, 1)

        for validUtc in fixture.canonicalUtcValid {
            let us = try parseUtcMicros(validUtc)
            XCTAssertEqual(formatUtcMicros(us), validUtc, "Roundtrip mismatch for \(validUtc)")
        }
        for invalidUtc in fixture.canonicalUtcInvalid {
            XCTAssertThrowsError(try parseUtcMicros(invalidUtc), "Expected rejection for \(invalidUtc)")
        }
        for validDate in fixture.localDateValid {
            XCTAssertEqual(try validateLocalDate(validDate), validDate)
        }
        for invalidDate in fixture.localDateInvalid {
            XCTAssertThrowsError(try validateLocalDate(invalidDate), "Expected rejection for \(invalidDate)")
        }
    }
}
