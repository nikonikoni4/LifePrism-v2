import ActivityContext
import ChatContext
import DiaryContext
import Foundation
import LifePrismBootstrap
import LifePrismInfra
import LifePrismShared
import MediaContext
import MoodContext
import RecordsContext
import SyncContext
import ValuesContext
import XCTest

private struct GoldenFixtureFile: Decodable {
    let schemaVersion: Int
    let protocolVersion: Int64
    let canonicalRowCases: [CanonicalRowCase]
    let lwwMergeCases: [LwwMergeCase]
    let conflictExtraRankCases: [LwwMergeCase]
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
    let expectedCreatedAt: String?

    enum CodingKeys: String, CodingKey {
        case name, a, b
        case expectedWinner = "expected_winner"
        case expectedCreatedAt = "expected_created_at"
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

private struct PresetEntrySpec: Decodable {
    let row: FixtureRowSpec
    let expectedCanonicalJson: String
    let expectedCanonicalHash: String

    enum CodingKeys: String, CodingKey {
        case row
        case expectedCanonicalJson = "expected_canonical_json"
        case expectedCanonicalHash = "expected_canonical_hash"
    }
}

private struct PresetsV1Fixture: Decodable {
    let schemaVersion: Int
    let seedActor: String
    let seedTimestamp: String
    let sharedDeterministicPresets: [String: [PresetEntrySpec]]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case seedActor = "seed_actor"
        case seedTimestamp = "seed_timestamp"
        case sharedDeterministicPresets = "shared_deterministic_presets"
    }
}

private struct SyncTableCaseSpec: Decodable {
    let table: String
    let row: FixtureRowSpec
    let expectedCanonicalJson: String
    let expectedCanonicalHash: String

    enum CodingKeys: String, CodingKey {
        case table, row
        case expectedCanonicalJson = "expected_canonical_json"
        case expectedCanonicalHash = "expected_canonical_hash"
    }
}

private struct NestedJsonJcsCaseSpec: Decodable {
    let name: String
    let row: FixtureRowSpec
    let expectedFieldsJson: String
    let expectedCanonicalJson: String
    let expectedCanonicalHash: String

    enum CodingKeys: String, CodingKey {
        case name, row
        case expectedFieldsJson = "expected_fields_json"
        case expectedCanonicalJson = "expected_canonical_json"
        case expectedCanonicalHash = "expected_canonical_hash"
    }
}

private struct MinimalTurnFixtureSpec: Decodable {
    let logicalSessionId: String
    let traceId: String
    let sha256: String
    let sizeBytes: Int64
    let jsonl: String

    enum CodingKeys: String, CodingKey {
        case logicalSessionId = "logical_session_id"
        case traceId = "trace_id"
        case sha256
        case sizeBytes = "size_bytes"
        case jsonl
    }
}

private struct SyncTablesV2Fixture: Decodable {
    let schemaVersion: Int
    let protocolVersion: Int64
    let allTablesCanonicalCases: [SyncTableCaseSpec]
    let nestedJsonJcsCase: NestedJsonJcsCaseSpec
    let chatSessionIosMinimalTurnV1: MinimalTurnFixtureSpec

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case protocolVersion = "protocol_version"
        case allTablesCanonicalCases = "all_tables_canonical_cases"
        case nestedJsonJcsCase = "nested_json_jcs_case"
        case chatSessionIosMinimalTurnV1 = "chat_session_ios_minimal_turn_v1"
    }
}

private struct SyncSchemaV2Summary: Decodable {
    let schemaVersion: Int
    let protocolVersion: Int64
    let tableCount: Int
    let registeredTables: [String]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case protocolVersion = "protocol_version"
        case tableCount = "table_count"
        case registeredTables = "registered_tables"
    }
}

final class GoldenFixturesTests: XCTestCase {
    private func repoRootURL() -> URL {
        // #filePath = <repo>/ios/Packages/LifePrismCore/Tests/LifePrismCoreTests/GoldenFixturesTests.swift
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // LifePrismCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // LifePrismCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // ios
            .deletingLastPathComponent() // <repo>
    }

    private func fixturesDirURL() -> URL {
        repoRootURL()
            .appendingPathComponent("contracts", isDirectory: true)
            .appendingPathComponent("fixtures", isDirectory: true)
    }

    private func loadGoldenFixture(filename: String) throws -> GoldenFixtureFile {
        let data = try Data(contentsOf: fixturesDirURL().appendingPathComponent(filename))
        return try JSONDecoder().decode(GoldenFixtureFile.self, from: data)
    }

    func testCrossLanguageGoldenFixturesMatchByteForByte() throws {
        let v1Fixture = try loadGoldenFixture(filename: "sync_canonical_v1.json")
        XCTAssertEqual(v1Fixture.schemaVersion, 2)
        XCTAssertEqual(v1Fixture.protocolVersion, 1)

        let fixture = try loadGoldenFixture(filename: "sync_canonical_v2.json")
        XCTAssertEqual(fixture.schemaVersion, 2)
        XCTAssertEqual(fixture.protocolVersion, 2)

        XCTAssertEqual(v1Fixture.canonicalRowCases.count, fixture.canonicalRowCases.count)
        for (v1Item, v2Item) in zip(v1Fixture.canonicalRowCases, fixture.canonicalRowCases) {
            XCTAssertEqual(v1Item.expectedCanonicalHash, v2Item.expectedCanonicalHash)
        }

        for item in fixture.canonicalRowCases {
            let row = try item.row.toSyncRow()
            let actualJSON = row.canonicalJSON()
            let actualHash = row.canonicalHash()
            XCTAssertTrue(utf8Equal(actualJSON, item.expectedCanonicalJson), "[\(item.name)] canonical_json mismatch")
            XCTAssertTrue(utf8Equal(actualHash, item.expectedCanonicalHash), "[\(item.name)] canonical_hash mismatch")
        }

        let nfcCase = try XCTUnwrap(fixture.canonicalRowCases.first { $0.name == "unicode_nfc_precomposed" })
        let nfdCase = try XCTUnwrap(fixture.canonicalRowCases.first { $0.name == "unicode_nfd_decomposed_distinct_from_nfc" })
        let nfcRow = try nfcCase.row.toSyncRow()
        let nfdRow = try nfdCase.row.toSyncRow()
        XCTAssertFalse(utf8Equal(nfcRow.canonicalJSON(), nfdRow.canonicalJSON()))
        XCTAssertNotEqual(nfcRow.canonicalHash(), nfdRow.canonicalHash())

        for item in fixture.lwwMergeCases {
            let rowA = try item.a.toSyncRow()
            let rowB = try item.b.toSyncRow()
            let expectedRow = item.expectedWinner == "a" ? rowA : rowB
            let (mergedAB, _) = try mergeLwwRow(local: rowA, remote: rowB, peerInstanceId: "peer#1")
            let (mergedBA, _) = try mergeLwwRow(local: rowB, remote: rowA, peerInstanceId: "peer#2")
            XCTAssertTrue(utf8Equal(mergedAB.canonicalJSON(), expectedRow.canonicalJSON()), "[\(item.name)] AB")
            XCTAssertTrue(utf8Equal(mergedBA.canonicalJSON(), expectedRow.canonicalJSON()), "[\(item.name)] BA")
            if let expectedCreatedAt = item.expectedCreatedAt {
                XCTAssertEqual(mergedAB.createdAt, expectedCreatedAt)
                XCTAssertEqual(mergedBA.createdAt, expectedCreatedAt)
            }
        }

        for item in fixture.conflictExtraRankCases {
            let rowA = try item.a.toSyncRow()
            let rowB = try item.b.toSyncRow()
            let expectedRow = item.expectedWinner == "a" ? rowA : rowB
            let (mergedAB, _) = try mergeLwwRow(local: rowA, remote: rowB, peerInstanceId: "peer#1", extraRank: { diaryConflictExtraRank($0) })
            let (mergedBA, _) = try mergeLwwRow(local: rowB, remote: rowA, peerInstanceId: "peer#2", extraRank: { diaryConflictExtraRank($0) })
            XCTAssertTrue(utf8Equal(mergedAB.canonicalJSON(), expectedRow.canonicalJSON()), "[\(item.name)] AB")
            XCTAssertTrue(utf8Equal(mergedBA.canonicalJSON(), expectedRow.canonicalJSON()), "[\(item.name)] BA")
        }

        for item in fixture.diaryDvvMergeCases {
            let entryA = try item.a.toDiaryEntry()
            let entryB = try item.b.toDiaryEntry()
            let expectedVV = try VersionVector(item.expectedMergedVv)
            let outAB = try mergeDiary(local: entryA, remote: entryB, peerInstanceId: "peer#1")
            let outBA = try mergeDiary(local: entryB, remote: entryA, peerInstanceId: "peer#2")
            XCTAssertTrue(utf8Equal(outAB.row.contentMd, item.expectedWinnerContent), "[\(item.name)] AB")
            XCTAssertTrue(utf8Equal(outBA.row.contentMd, item.expectedWinnerContent), "[\(item.name)] BA")
            XCTAssertEqual(outAB.row.vv, expectedVV)
            XCTAssertEqual(outBA.row.vv, expectedVV)
            XCTAssertEqual(outAB.conflictCopy?.id, item.expectedConflictId)
            XCTAssertEqual(outBA.conflictCopy?.id, item.expectedConflictId)
            XCTAssertEqual(outAB.conflictCopy?.contentMd, item.expectedConflictContent)
            XCTAssertEqual(outBA.conflictCopy?.contentMd, item.expectedConflictContent)
        }

        let emojiCase = fixture.diaryEmojiWordCountWireCase
        XCTAssertEqual(sha256Hex(emojiCase.contentMd), emojiCase.contentHash)
        XCTAssertEqual(countDiaryWords(emojiCase.contentMd), emojiCase.swiftGraphemeWordCount)
    }

    func testCrossLanguageSyncPaginationV2GoldenFixture() throws {
        let data = try Data(contentsOf: fixturesDirURL().appendingPathComponent("sync_pagination_v2.json"))
        let fixture = try JSONDecoder().decode(PaginationGoldenFixtureFile.self, from: data)
        XCTAssertEqual(fixture.schemaVersion, 1)
        XCTAssertEqual(fixture.protocolVersion, 2)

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

    func testCrossLanguageSyncProtocolV3GoldenFixture() throws {
        struct ProofCase: Decodable {
            let name: String
            let row: FixtureRowSpec
            let expectedEventDigest: String

            enum CodingKeys: String, CodingKey {
                case name, row
                case expectedEventDigest = "expected_event_digest"
            }
        }
        struct HintCase: Decodable {
            let name: String
            let localTypeRow: FixtureRowSpec
            let hint: RecordTypeDependencyHint
            let expectedReached: Bool

            enum CodingKeys: String, CodingKey {
                case name, hint
                case localTypeRow = "local_type_row"
                case expectedReached = "expected_reached"
            }
        }
        struct ProtocolV3Fixture: Decodable {
            let schemaVersion: Int
            let protocolVersion: Int64
            let mobileTypeCreationProofCase: ProofCase
            let dependencyHintVersionCases: [HintCase]

            enum CodingKeys: String, CodingKey {
                case schemaVersion = "schema_version"
                case protocolVersion = "protocol_version"
                case mobileTypeCreationProofCase = "mobile_type_creation_proof_case"
                case dependencyHintVersionCases = "dependency_hint_version_cases"
            }
        }

        let data = try Data(contentsOf: fixturesDirURL().appendingPathComponent("sync_protocol_v3.json"))
        let fixture = try JSONDecoder().decode(ProtocolV3Fixture.self, from: data)
        XCTAssertEqual(fixture.schemaVersion, 1)
        XCTAssertEqual(fixture.protocolVersion, 3)
        XCTAssertEqual(SyncProtocolConstants.protocolVersion, 3)

        let typeRow = try fixture.mobileTypeCreationProofCase.row.toSyncRow()
        let actualDigest = try computeMobileTypeCreationDigest(typeRow)
        XCTAssertEqual(actualDigest, fixture.mobileTypeCreationProofCase.expectedEventDigest)
        let proof = try MobileTypeCreationProof.forRow(typeRow)
        XCTAssertEqual(proof.typePk, typeRow.pk)
        XCTAssertEqual(proof.creatorInstanceId, typeRow.updatedBy)
        XCTAssertEqual(proof.eventDigest, fixture.mobileTypeCreationProofCase.expectedEventDigest)

        for item in fixture.dependencyHintVersionCases {
            let localType = try item.localTypeRow.toSyncRow()
            XCTAssertEqual(
                lwwTypeVersionReached(localTypeRow: localType, hint: item.hint),
                item.expectedReached,
                item.name
            )
        }
    }

    func testTimeCanonicalGoldenFixture() throws {
        struct TimeFixture: Decodable {
            let fixture_version: Int
            let canonical_utc_valid: [String]
            let canonical_utc_invalid: [String]
            let local_date_valid: [String]
            let local_date_invalid: [String]
        }
        let data = try Data(contentsOf: fixturesDirURL().appendingPathComponent("time_canonical_v1.json"))
        let fixture = try JSONDecoder().decode(TimeFixture.self, from: data)
        XCTAssertEqual(fixture.fixture_version, 1)
        for v in fixture.canonical_utc_valid {
            XCTAssertEqual(formatUtcMicros(try parseUtcMicros(v)), v)
        }
        for bad in fixture.canonical_utc_invalid {
            XCTAssertThrowsError(try parseUtcMicros(bad))
        }
        for d in fixture.local_date_valid {
            XCTAssertEqual(try validateLocalDate(d), d)
        }
        for bad in fixture.local_date_invalid {
            XCTAssertThrowsError(try validateLocalDate(bad))
        }
    }

    func testPresetsV1MatchWindowsByteForByteAndNeverSeedWindowsOnlyTables() throws {
        let data = try Data(contentsOf: fixturesDirURL().appendingPathComponent("presets_v1.json"))
        let fixture = try JSONDecoder().decode(PresetsV1Fixture.self, from: data)
        XCTAssertEqual(fixture.schemaVersion, 1)
        XCTAssertEqual(fixture.seedTimestamp, SyncProtocolConstants.seedTimestamp)
        XCTAssertEqual(fixture.seedActor, SyncProtocolConstants.seedActor)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lifeprism-presets-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let container = try AppContainer(paths: try LifePrismDataPaths(rootURL: dir, excludeFromBackup: false), runRecovery: false)
        defer { container.close() }

        let words = try container.mood.listWords(seedDefaults: true)
        let factors = try container.mood.listFactors(seedDefaults: true)
        let universe = try container.values.getUniverse(seedDefaults: true)

        let actualByTable: [String: [String: SyncRow]] = [
            "mood_words": Dictionary(uniqueKeysWithValues: try words.map { ($0.id, try $0.toSyncRow()) }),
            "mood_factors": Dictionary(uniqueKeysWithValues: try factors.map { ($0.id, try $0.toSyncRow()) }),
            "core_values": Dictionary(uniqueKeysWithValues: try universe.values.map { ($0.value.id, try $0.value.toSyncRow()) }),
            "value_scenarios": Dictionary(uniqueKeysWithValues: try universe.values.flatMap(\.scenarios).map { ($0.id, try $0.toSyncRow()) }),
            "value_filaments": Dictionary(uniqueKeysWithValues: try universe.filaments.map { ($0.id, try $0.toSyncRow()) }),
        ]

        XCTAssertEqual(Set(actualByTable.keys), Set(fixture.sharedDeterministicPresets.keys))
        for (table, specs) in fixture.sharedDeterministicPresets {
            let actualMap = try XCTUnwrap(actualByTable[table])
            XCTAssertEqual(actualMap.count, specs.count, "Preset count mismatch for \(table)")
            for spec in specs {
                let actualRow = try XCTUnwrap(actualMap[spec.row.pk], "Missing preset \(table)/\(spec.row.pk)")
                XCTAssertTrue(
                    utf8Equal(actualRow.canonicalJSON(), spec.expectedCanonicalJson),
                    "Preset canonical JSON mismatch for \(table)/\(spec.row.pk):\nactual:   \(actualRow.canonicalJSON())\nexpected: \(spec.expectedCanonicalJson)"
                )
                XCTAssertEqual(actualRow.canonicalHash(), spec.expectedCanonicalHash, "\(table)/\(spec.row.pk)")
                XCTAssertEqual(actualRow.syncSeq, 0, "Preset \(table)/\(spec.row.pk) must have sync_seq == 0")
            }
        }

        // Windows-only starter tables MUST stay empty on iOS cold start.
        XCTAssertTrue(try container.records.listTypes(includeArchived: true).isEmpty)
        XCTAssertTrue(try container.activity.listCategories().isEmpty)
    }

    func testAllTablesContractFixtureAndNestedJcsAndPortableChatFixture() throws {
        let schemaData = try Data(contentsOf: repoRootURL().appendingPathComponent("contracts/sync-schema.v2.json"))
        let schema = try JSONDecoder().decode(SyncSchemaV2Summary.self, from: schemaData)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lifeprism-all-tables-fixture-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let container = try AppContainer(paths: try LifePrismDataPaths(rootURL: dir, excludeFromBackup: false), runRecovery: false)
        defer { container.close() }

        XCTAssertEqual(container.syncStore.registeredTables, schema.registeredTables)
        XCTAssertEqual(container.syncStore.registeredTables.count, 19)

        // Architecture invariant: ZERO SQLite FOREIGN KEYs on ALL 19 syncable tables!
        for table in schema.registeredTables {
            let fks = try container.db.foreignKeyTargets(table: table)
            XCTAssertTrue(fks.isEmpty, "Syncable table '\(table)' must not declare FOREIGN KEY constraints, found \(fks)")
        }

        let tablesData = try Data(contentsOf: fixturesDirURL().appendingPathComponent("sync_tables_v2.json"))
        let tablesFixture = try JSONDecoder().decode(SyncTablesV2Fixture.self, from: tablesData)
        XCTAssertEqual(tablesFixture.allTablesCanonicalCases.count, 19)

        var batchTables: [String: [SyncRow]] = [:]
        for item in tablesFixture.allTablesCanonicalCases {
            let row = try item.row.toSyncRow()
            XCTAssertTrue(utf8Equal(row.canonicalJSON(), item.expectedCanonicalJson), "[\(item.table)] canonical_json")
            XCTAssertEqual(row.canonicalHash(), item.expectedCanonicalHash, "[\(item.table)] canonical_hash")
            batchTables[item.table, default: []].append(try row.with(syncSeq: 1))
        }

        // Apply all 19 fixture rows into real iOS AppContainer via OCP SqliteSyncStore!
        let batch = try SyncChangesBatch(fromInstanceId: "win#000000000001", maxSeq: 1, tables: batchTables)
        let applyRes = try container.syncStore.applyBatch(batch, advancePullCursor: true)
        XCTAssertEqual(applyRes.mutated, 19)
        XCTAssertEqual(try container.agentTools.reminder(session: "default"), "先给结论。")

        // Verify nested JCS fields_json formatting (`-0.0 -> 0`, `1.0 -> 1`, `1e-7 -> 1e-7`, `/` unescaped)
        let nestedCase = tablesFixture.nestedJsonJcsCase
        let nestedRow = try nestedCase.row.toSyncRow()
        let decodedRecord = try CustomRecord.fromSyncRow(nestedRow)
        XCTAssertTrue(utf8Equal(try decodedRecord.encodeFieldsJSON(), nestedCase.expectedFieldsJson))
        let reEncoded = try decodedRecord.toSyncRow()
        XCTAssertTrue(utf8Equal(reEncoded.canonicalJSON(), nestedCase.expectedCanonicalJson))
        XCTAssertEqual(reEncoded.canonicalHash(), nestedCase.expectedCanonicalHash)

        // Verify portable chat JSONL v1 fixture (both Windows native & iOS minimal turn)
        let minimal = tablesFixture.chatSessionIosMinimalTurnV1
        let minimalData = Data(minimal.jsonl.utf8)
        XCTAssertEqual(Int64(minimalData.count), minimal.sizeBytes)
        XCTAssertEqual(sha256Hex(minimalData), minimal.sha256)
        let proj = try SessionJournal.parseProjection(bytes: minimalData)
        XCTAssertEqual(proj.sessionId, minimal.logicalSessionId)
        XCTAssertEqual(proj.traceId, minimal.traceId)
        XCTAssertEqual(proj.runs.count, 1)
        XCTAssertEqual(proj.runs[0].runId, "ios-run-1")
        XCTAssertEqual(proj.runs[0].answer, "今天的核心关键词是专注与边界。")

        // Appending turn 2 preserves lines 2..N byte-for-byte (`SessionJournal.extends == true`)
        let extendedData = try SessionJournal.appendCompletedTurn(
            existingBytes: minimalData,
            sessionId: minimal.logicalSessionId,
            traceId: minimal.traceId,
            name: proj.name,
            runId: "ios-run-2",
            question: "明天怎么安排？",
            answer: "先完成核心一件事。",
            startedAt: "2026-12-20T09:05:00.000000Z",
            answerAt: "2026-12-20T09:05:02.000000Z",
            endedAt: "2026-12-20T09:05:03.000000Z"
        )
        XCTAssertTrue(SessionJournal.extends(oldData: minimalData, newData: extendedData))
        let extendedProj = try SessionJournal.parseProjection(bytes: extendedData)
        XCTAssertEqual(extendedProj.runs.count, 2)
        XCTAssertEqual(extendedProj.runs[1].runId, "ios-run-2")

        // Verify Windows native chat_session_v1.jsonl fixture parity & strict rejection guards
        let nativeData = try Data(contentsOf: fixturesDirURL().appendingPathComponent("chat_session_v1.jsonl"))
        let nativeProj = try SessionJournal.parseProjection(bytes: nativeData)
        XCTAssertEqual(nativeProj.sessionId, "default")
        let firstRun = try XCTUnwrap(nativeProj.runs.first)
        XCTAssertEqual(firstRun.runId, "demo-1")
        XCTAssertEqual(firstRun.reference, "读书 📖")
        XCTAssertEqual(firstRun.question, "今天做了什么？")
        XCTAssertEqual(firstRun.answer, "你读了书。")
        XCTAssertThrowsError(try SessionJournal.parseProjection(bytes: Data(nativeData.dropLast())))
        let newer = String(decoding: nativeData, as: UTF8.self)
            .replacingOccurrences(of: "\"format_version\":1", with: "\"format_version\":2")
        XCTAssertThrowsError(try SessionJournal.parseProjection(bytes: Data(newer.utf8)))
    }
}
