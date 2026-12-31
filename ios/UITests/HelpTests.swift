import XCTest

final class HelpTests: XCTestCase {
    private let app = XCUIApplication()
    private let preview = ["-LifePrismNavigationTest", "-LifePrismHelpPreview"]

    override func setUpWithError() throws {
        continueAfterFailure = false
        #if !targetEnvironment(simulator)
        throw XCTSkip("Help tests require an isolated iOS simulator.")
        #endif
    }

    private func tap(_ id: String) {
        let button = app.buttons[id].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 8), "Missing button \(id)")
        button.tap()
    }

    func testFirstPresentationSwipeDirectoryOptOutAndReplay() {
        // Launch overrides apply to just the first process. Relaunch reads the persisted preference.
        app.launchArguments = preview + ["-lifeprism.help.preview.seen", "0", "-lifeprism.help.preview.muted", "NO"]
        app.launch()
        XCTAssertTrue(app.buttons["help.close"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["1 / 3"].exists)
        app.swipeLeft()
        XCTAssertTrue(app.staticTexts["2 / 3"].waitForExistence(timeout: 4))
        tap("help.index")
        tap("help.topic.preview.3")
        XCTAssertTrue(app.staticTexts["3 / 3"].waitForExistence(timeout: 4))
        tap("help.index")
        tap("help.index")
        XCTAssertTrue(app.staticTexts["3 / 3"].waitForExistence(timeout: 4))
        tap("help.muted")
        XCTAssertEqual(app.buttons["help.muted"].value as? String, "已勾选")
        tap("help.close")
        app.terminate()
        app.launchArguments = preview
        app.launch()
        tap("设置")
        XCTAssertFalse(app.buttons["help.close"].exists)
        tap("help.open.intro")
        XCTAssertTrue(app.buttons["help.muted"].waitForExistence(timeout: 4))
        XCTAssertEqual(app.buttons["help.muted"].value as? String, "已勾选")
        tap("help.close")
    }

    func testPageAndSettingAreScopedAndDoNotOfferStartupPreferences() {
        app.launchArguments = preview + ["-lifeprism.help.preview.muted", "YES"]
        app.launch()
        tap("回顾")
        tap("help.open.page:report.view")
        XCTAssertTrue(app.staticTexts["1 / 2"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["help.muted"].exists)
        tap("help.close")
        tap("设置")
        let sync = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "配对与同步")).firstMatch
        XCTAssertTrue(sync.waitForExistence(timeout: 4))
        sync.tap()
        tap("help.open.setting:sync")
        XCTAssertTrue(app.staticTexts["配置说明预览"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["help.index"].exists)
        XCTAssertFalse(app.buttons["help.muted"].exists)
        tap("help.close")
    }

    func testRegistrationRemovalInvalidDuplicatesAndLocalFallback() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertTrue(HelpCatalog(folder: dir).topics(for: .intro).isEmpty)
        func write(_ name: String, _ content: String) throws {
            try content.write(to: dir.appendingPathComponent(name + ".json"), atomically: true, encoding: .utf8)
        }
        let valid = #"{"id":"a","title":"改名","category":"测试","slots":["intro","page:p","setting:s"],"text":"占位","media":{"file":"missing.png","alt":"示例"}}"#
        try write("a", valid)
        try write("wrong", "{")
        try write("badslot", valid.replacingOccurrences(of: "page:p", with: "page:"))
        try write("other", String(valid.dropLast()) + #","platforms":["windows"]}"#)
        try write("empty", #"{"id":"empty","title":"空","category":"测试","slots":["intro"]}"#)
        let registered = HelpCatalog(folder: dir)
        XCTAssertEqual(registered.topics(for: .intro).map(\.id), ["a"])
        XCTAssertEqual(registered.topics(for: .page("p")).first?.title, "改名")
        XCTAssertEqual(registered.topics(for: .setting("s")).first?.id, "a")
        XCTAssertTrue(registered.topics(for: .page("other")).isEmpty)
        XCTAssertNil(registered.topics(for: .intro).first?.media)
        try write("duplicate", valid)
        XCTAssertTrue(HelpCatalog(folder: dir).topics(for: .intro).isEmpty)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("duplicate.json"))
        try FileManager.default.removeItem(at: dir.appendingPathComponent("a.json"))
        XCTAssertTrue(HelpCatalog(folder: dir).topics(for: .page("p")).isEmpty)
    }

    func testPromptNeverConsumesEmptyOrMutedEditions() throws {
        let domain = "HelpTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(domain + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        func topic(_ edition: Int) throws -> HelpTopic {
            let data = #"{"id":"a","category":"测试","title":"示例","slots":["intro"],"text":"占位","edition":\#(edition)}"#
            try data.write(to: file, atomically: true, encoding: .utf8)
            return try XCTUnwrap(HelpTopic(file: file, resources: [:]))
        }
        let first = try topic(1)
        let second = try topic(2)
        let prompt = HelpPrompt(defaults: defaults, preview: false)
        XCTAssertFalse(prompt.claim([]))
        XCTAssertNil(defaults.object(forKey: "lifeprism.help.seen"))
        XCTAssertTrue(prompt.claim([first]))
        XCTAssertFalse(prompt.claim([first]))
        prompt.muted = true
        XCTAssertFalse(HelpPrompt(defaults: defaults, preview: false).claim([second]))
        XCTAssertTrue(HelpPrompt(defaults: defaults, preview: true).claim([first]))
        prompt.muted = false
        XCTAssertTrue(prompt.claim([second]))
        XCTAssertFalse(prompt.claim([first]))
    }
}
