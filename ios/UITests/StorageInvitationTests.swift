import XCTest

final class StorageInvitationTests: XCTestCase {
    @MainActor
    func testInvitation() throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        func capture(_ name: String) {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }
        func tap(_ title: String) {
            let button = app.buttons[title]
            XCTAssertTrue(button.waitForExistence(timeout: 8), title)
            button.tap()
        }
        for dark in [false, true] {
            app.launchArguments = ["-LifePrismNavigationTest", "-StorageInvitationPreview"]
                + (dark ? ["-PreviewDark", "-PreviewOffline"] : [])
            app.launch()
            XCTAssertTrue(app.buttons["接受并连接"].waitForExistence(timeout: 8))
            capture(dark ? "invite-dark" : "invite-light")
            tap("拒绝")
            tap("从已配对电脑导入")
            tap("接受并连接")
            if dark {
                XCTAssertTrue(app.buttons["重试"].waitForExistence(timeout: 8))
                capture("failed")
                tap("重试")
            }
            XCTAssertTrue(app.buttons["立即同步"].waitForExistence(timeout: 8))
            capture(dark ? "connected-dark" : "connected-light")
            tap("立即同步")
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "刚刚同步")).firstMatch.waitForExistence(timeout: 8))
            app.terminate()
        }
        #else
        throw XCTSkip("Simulator preview only")
        #endif
    }
}
