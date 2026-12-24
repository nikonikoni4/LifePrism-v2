import LifePrismBootstrap
import LifePrismShared
import RecordsContext
import XCTest

final class RecordInputLayoutTests: XCTestCase {
    private func field(_ id: String, _ kind: RecordFieldKind = .integer,
                       highlighted: Bool = false, active: Bool = true) throws -> RecordField {
        try RecordField(fieldKey: id, displayName: id, kind: kind, unit: "",
                        active: active, highlight: highlighted)
    }

    func testSmallFormsAndFallbackWithoutHighlights() throws {
        let fields = try ["a", "b", "c", "d"].map { try field($0) }
        XCTAssertTrue(RecordInputLayout(fields: [], values: [:]).primary.isEmpty)
        let three = RecordInputLayout(fields: Array(fields.prefix(3)), values: [:])
        XCTAssertEqual(three.primary.map(\.count), [3])
        XCTAssertTrue(three.additional.isEmpty)
        let four = RecordInputLayout(fields: fields, values: [:])
        XCTAssertEqual(four.primary.first?.map(\.id), ["a", "b"])
        XCTAssertEqual(four.additional.first?.map(\.id), ["c", "d"])
        let single = RecordInputLayout(fields: fields + [try field("only", highlighted: true)], values: [:])
        XCTAssertEqual(single.primary.first?.map(\.id), ["only"])
        XCTAssertEqual(single.additional.map(\.count), [3, 1])
    }

    func testReadingDraftKeepsCollapsedValuesAndLocatesInvalidInput() throws {
        let fields = try [
            field("title", .text, highlighted: true), field("author", .text), field("time", highlighted: true),
            field("pages"), field("ratio", .float), field("score", .float), field("press", .text), field("quote", .text)
        ]
        let stamp = formatUtcMicros(1_800_000_000_000_000)
        let type = try CustomRecordType(id: "read", name: "阅读", description: "", icon: "BookOpen",
            color: "#456789", sourceKind: .manual, archived: false, sortOrder: 0, fields: fields,
            createdAt: stamp, updatedAt: stamp, updatedBy: "ios", syncSeq: 1)
        var draft = RecordDraft(instanceId: "ios", type: type)
        draft.values = ["title": "书", "time": "0", "pages": "2.5", "quote": "第一行\n第二行", "author": " "]
        let layout = RecordInputLayout(fields: fields, values: draft.values)
        XCTAssertEqual(layout.primary.first?.map(\.id), ["title", "time"])
        XCTAssertEqual(layout.additional.map(\.count), [1, 3, 1, 1])
        XCTAssertEqual(layout.filledCount(draft.values), 4)
        XCTAssertTrue(layout.isAdditional(fields[3]))
        XCTAssertThrowsError(try draft.fields())
        draft.values["pages"] = "22"
        let saved = try draft.fields()
        XCTAssertEqual(saved["pages"], .int(22))
        XCTAssertEqual(saved["quote"], .string("第一行\n第二行"))
        XCTAssertNil(saved["author"])
    }

    func testTwentyFieldsAndRetiredValues() throws {
        let numeric = try (0..<20).map { try field("n\($0)") }
        let retired = try field("retired", active: false)
        let schema = numeric + [retired]
        let layout = RecordInputLayout(fields: schema, values: [:])
        XCTAssertEqual(layout.additional.map(\.count), Array(repeating: 3, count: 6))
        XCTAssertEqual(layout.fields.count, 20)
        let historical = RecordInputLayout(fields: schema, values: ["retired": "42"])
        XCTAssertEqual(historical.fields.last?.id, "retired")
        XCTAssertEqual(historical.additional.last, [retired])
    }

    func testSwitchingTypesKeepsSeparateDraftsForTheSameKey() {
        var input = RecordInputValues(["duration": "15", "title": "书"])
        input.switchType(from: "reading", to: "running")
        XCTAssertTrue(input.current.isEmpty)
        XCTAssertTrue(input.hasOtherInput)
        input.current["duration"] = "42"
        input.switchType(from: "running", to: "reading")
        XCTAssertEqual(input.current, ["duration": "15", "title": "书"])
        input.switchType(from: "reading", to: "running")
        XCTAssertEqual(input.current, ["duration": "42"])
    }
}
