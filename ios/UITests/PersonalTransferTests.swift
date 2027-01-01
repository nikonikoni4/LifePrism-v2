#if targetEnvironment(simulator)
import XCTest

@MainActor
final class PersonalTransferTests: XCTestCase {
    private let app = XCUIApplication()
    private let preferenceDomainID = UUID().uuidString
    private var entry: XCUIElement { app.buttons["文件传输助手"] }

    private func launch(_ scenario: String? = nil, night: Bool = false) {
        continueAfterFailure = false
        app.launchArguments = ["-LifePrismNavigationTest", "-lifeprism.theme.phase.preference.v1", night ? "night" : "day"]
        app.launchEnvironment["LP_TRANSFER_TEST_RUN"] = preferenceDomainID
        app.launchEnvironment["LP_TRANSFER_PREVIEW"] = scenario
        app.launch()
        XCTAssertTrue(app.buttons["编辑首页"].waitForExistence(timeout: 30))
    }

    private func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func toggle(_ enable: Bool, screenshot: String? = nil) {
        app.buttons["设置"].tap()
        let control = app.switches["settings.transfer.enabled"].firstMatch
        XCTAssertTrue(control.waitForExistence(timeout: 8))
        XCTAssertEqual(control.value as? String, enable ? "0" : "1")
        control.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        XCTAssertEqual(control.value as? String, enable ? "1" : "0")
        if let screenshot { capture(screenshot) }
        app.buttons["首页"].tap()
        XCTAssertTrue(app.buttons["编辑首页"].waitForExistence(timeout: 8))
        XCTAssertEqual(entry.exists, enable)
    }

    private func enter() {
        XCTAssertTrue(entry.waitForExistence(timeout: 8))
        entry.tap()
        XCTAssertTrue(app.buttons["添加附件"].waitForExistence(timeout: 10))
    }

    private func open(_ scenario: String) {
        launch(scenario)
        XCTAssertFalse(entry.exists, "The simulator fixture must not enable the feature.")
        toggle(true)
        enter()
    }

    private func closeAndDisable() {
        app.buttons["关闭传输助手"].tap()
        toggle(false)
    }

    private func assertUnavailable() {
        XCTAssertTrue(app.staticTexts["请先配对电脑或连接同一个云端。"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["发送"].isEnabled)
        XCTAssertFalse(app.buttons["添加附件"].isEnabled)
        XCTAssertFalse(app.descendants(matching: .any)["transfer.draft"].firstMatch.isEnabled)
        XCTAssertFalse(app.staticTexts["沿湖步道，往返 8 公里"].exists)
        XCTAssertFalse(app.staticTexts["已送达"].exists)
    }

    func testDefaultOffAndPersistentUserChoice() {
        launch()
        XCTAssertFalse(entry.exists)
        capture("default-off")
        toggle(true, screenshot: "settings-on")
        capture("home-on")
        enter()
        assertUnavailable()
        capture("conversation-day")
        app.terminate()
        launch(night: true)
        enter()
        assertUnavailable()
        capture("conversation-night")
        app.buttons["关闭传输助手"].tap()
        toggle(false, screenshot: "settings-off")
        app.terminate()
        launch()
        XCTAssertFalse(entry.exists)
    }

    func testDisablePreservesExistingThread() {
        open("failure")
        app.buttons["重试"].tap()
        XCTAssertTrue(app.staticTexts["已送达"].waitForExistence(timeout: 5))
        closeAndDisable()
        toggle(true)
        enter()
        XCTAssertTrue(app.staticTexts["已送达"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["重试"].exists)
        closeAndDisable()
    }

    func testMissingReceiptCanRetryWithoutDuplicate() {
        open("failure")
        XCTAssertTrue(app.staticTexts["发送失败"].exists)
        app.buttons["重试"].tap()
        XCTAssertTrue(app.staticTexts["已送达"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["重试"].exists)
        XCTAssertEqual(app.staticTexts.matching(identifier: "沿湖步道，往返 8 公里").count, 1)
        closeAndDisable()
    }

    func testRelayIsNotDelivery() {
        open("relay")
        XCTAssertTrue(app.staticTexts["已中转，等待接收"].exists)
        XCTAssertFalse(app.staticTexts["已送达"].exists)
        closeAndDisable()
    }

    func testWaitingIsNotDelivery() {
        open("offline")
        XCTAssertTrue(app.staticTexts["等待设备上线"].exists)
        XCTAssertFalse(app.staticTexts["已送达"].exists)
        closeAndDisable()
    }

    private func swipeBack() {
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.42))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.42))
        edge.press(forDuration: 0.05, thenDragTo: end)
        XCTAssertTrue(entry.waitForExistence(timeout: 4) && entry.isHittable)
    }

    func testEdgeSwipeReturnsToHome() {
        open("empty")
        swipeBack()
        XCTAssertTrue(app.buttons["设置"].isHittable)
    }

    func testManualRefreshAndAttachmentPreview() async throws {
        open("day")
        let sync = app.buttons["立即同步"]
        XCTAssertTrue(sync.isHittable)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH '保存或分享'")).firstMatch.exists)
        capture("transfer-light")
        sync.tap()
        XCTAssertTrue(app.staticTexts["已同步"].waitForExistence(timeout: 6))
        capture("transfer-synced")
        let image = app.buttons["预览湖畔日落.png"]
        XCTAssertTrue(image.isHittable)
        image.tap()
        // Quick Look renders out-of-process. Allow its presentation animation to finish.
        try await Task.sleep(nanoseconds: 1_100_000_000)
        XCTAssertFalse(sync.isHittable)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        try await Task.sleep(nanoseconds: 400_000_000)
        capture("transfer-preview")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.095, dy: 0.069)).tap()
        XCTAssertTrue(sync.waitForExistence(timeout: 5) && sync.isHittable)
        sync.tap()
        XCTAssertTrue(app.staticTexts["已同步"].waitForExistence(timeout: 6))
        swipeBack()
    }

    func testNightConversation() {
        launch("night", night: true)
        toggle(true)
        enter()
        capture("transfer-dark")
        XCTAssertTrue(app.buttons["立即同步"].isHittable)
        swipeBack()
    }

    func testSevenDayBoundary() {
        open("expired")
        XCTAssertTrue(app.staticTexts["发送文字、照片或文件到电脑"].exists)
        XCTAssertFalse(app.staticTexts["沿湖步道，往返 8 公里"].exists)
        XCTAssertFalse(app.staticTexts["周六 07:30　东门集合"].exists)
        closeAndDisable()
    }
}
#endif
