import XCTest

/// The existing navigation-test launch mode creates a new UUID directory and skips live discovery.
final class SyncSettingsTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUpWithError() throws {
        continueAfterFailure = false
        #if targetEnvironment(simulator)
        app.launchArguments = ["-LifePrismNavigationTest"]
        app.launch()
        #else
        throw XCTSkip("Use only a disposable simulator.")
        #endif
    }

    private func visible(_ identifier: String) -> XCUIElement {
        let element = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        for _ in 0..<4 {
            if element.waitForExistence(timeout: 1) && element.isHittable { return element }
            app.swipeUp()
        }
        XCTAssertTrue(element.waitForExistence(timeout: 4) && element.isHittable, identifier)
        return element
    }

    private func back() {
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.43))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.43))
        edge.press(forDuration: 0.05, thenDragTo: end)
    }

    private func openSettings() {
        let settings = app.buttons.matching(NSPredicate(format: "label == %@", "设置")).firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 6))
        settings.tap()
        visible("settings.sync").tap()
        XCTAssertTrue(app.navigationBars["设备与同步"].waitForExistence(timeout: 5))
    }

    func testWidgetUsesHomeStackAndUnfinishedSetupDoesNotChangeIt() {
        let widget = visible("widget.open")
        XCTAssertEqual(widget.value as? String, "设备同步")
        widget.tap()
        XCTAssertTrue(app.navigationBars["设备与同步"].waitForExistence(timeout: 5))
        XCTAssertEqual(visible("sync.action").label, "扫码配对")
        app.segmentedControls["sync.method"].buttons["云端"].tap()
        XCTAssertTrue(app.staticTexts["连接云端"].waitForExistence(timeout: 3))
        back()
        XCTAssertEqual(visible("widget.open").value as? String, "设备同步")
        XCTAssertEqual(visible("widget.action").label, "去设置")
    }

    func testNameValidationDiscardAndSave() throws {
        openSettings()
        let name = visible("sync.rename")
        XCTAssertEqual(name.label, "本机名称")
        let original = try XCTUnwrap(name.value as? String)
        name.tap()
        XCTAssertTrue(app.buttons["清空名称"].waitForExistence(timeout: 5))
        app.buttons["清空名称"].tap()
        XCTAssertFalse(app.buttons["保存"].isEnabled)
        app.buttons["取消"].tap()
        XCTAssertTrue(app.buttons["放弃修改"].waitForExistence(timeout: 4))
        app.buttons["放弃修改"].tap()
        XCTAssertEqual(visible("sync.rename").value as? String, original)
        visible("sync.rename").tap()
        XCTAssertTrue(app.buttons["清空名称"].waitForExistence(timeout: 5))
        app.buttons["清空名称"].tap()
        let input = app.textFields["name.input"]
        input.tap()
        input.typeText("TestPhone")
        app.buttons["保存"].tap()
        XCTAssertEqual(visible("sync.rename").value as? String, "TestPhone")
    }

    func testEmptySettingsAndManualPairingAreSeparate() {
        openSettings()
        // Browse and Chat keep their text fields in the accessibility tree on other tabs.
        let pairingFields: Set<String> = ["电脑地址（必填）", "TLS 证书指纹（必填）", "一次性配对码（必填）"]
        func visibleFields() -> Set<String> {
            let fields = app.textFields.allElementsBoundByIndex + app.secureTextFields.allElementsBoundByIndex
            return Set(fields.filter { $0.isHittable }.compactMap { $0.placeholderValue })
        }
        XCTAssertTrue(pairingFields.isDisjoint(with: visibleFields()))
        XCTAssertFalse(app.buttons["立即同步"].exists)
        app.buttons["手动配对"].tap()
        XCTAssertTrue(app.navigationBars["手动配对"].waitForExistence(timeout: 5))
        XCTAssertTrue(pairingFields.isSubset(of: visibleFields()))
        XCTAssertFalse(app.buttons["发起配对"].isEnabled)
        back()
        XCTAssertTrue(app.navigationBars["设备与同步"].waitForExistence(timeout: 5))
        back()
        XCTAssertTrue(visible("settings.sync").isHittable)
    }
}
