import Foundation
import XCTest
import LifePrismSessionFormat

final class SessionIndexTests: XCTestCase {
    func testSharedNativeSession() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        let data = try Data(contentsOf: root.appendingPathComponent("contracts/fixtures/chat_session_v1.jsonl"))
        let index = try SessionIndex(bytes: data)
        XCTAssertEqual(index.sessionID, "default")
        let turn = try XCTUnwrap(index.turns.first)
        XCTAssertEqual(turn.runID, "demo-1")
        XCTAssertEqual(turn.reference, "读书 📖")
        XCTAssertEqual(turn.question, "今天做了什么？")
        XCTAssertEqual(turn.answer, "你读了书。")
        XCTAssertThrowsError(try SessionIndex(bytes: Data(data.dropLast())))
        let newer = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\"format_version\":1", with: "\"format_version\":2")
        XCTAssertThrowsError(try SessionIndex(bytes: Data(newer.utf8)))
    }
}
