import AgentPrompts
import Foundation
import XCTest

final class PromptRegistryTests: XCTestCase {
    private struct Example: Decodable {
        let tools: Set<String>
        let values: [String: String]
        let systemIDs: [String]
        let reminder: String
        let runtime: String
    }

    func testSharedPromptCases() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        let url = root.appendingPathComponent("contracts/fixtures/agent_prompts_v1.json")
        let cases = try JSONDecoder().decode([Example].self, from: Data(contentsOf: url))
        let registry = try PromptRegistry.load()
        for example in cases {
            let prompt = try registry.render(tools: example.tools, values: example.values)
            XCTAssertEqual(prompt.systemIDs, example.systemIDs)
            XCTAssertEqual(prompt.reminder, example.reminder)
            XCTAssertEqual(prompt.runtime, example.runtime)
            let bot = try XCTUnwrap(example.values["bot_name"])
            XCTAssertTrue(prompt.system.contains(bot))
            if let model = example.values["model_prompt"] { XCTAssertTrue(prompt.system.contains(model)) }
            XCTAssertFalse(prompt.system.contains("<environment>"))
            for tool in ["write_diary", "search_records"] {
                XCTAssertEqual(prompt.system.contains(tool), example.tools.contains(tool))
            }
        }
        XCTAssertThrowsError(try registry.render(tools: [], values: ["bot_name": "test"]))
    }
}
