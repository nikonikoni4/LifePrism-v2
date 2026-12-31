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
        app.launchArguments = ["-LifePrismNavigationTest"]
        app.launchEnvironment["LP_TEST_STORAGE_OFFER"] = #"{"bucket":"lifeprism","config_revision":1,"credentials":true,"decryption":true,"endpoint":"https://s3.example.test","grant_id":"ffffffffffffffffffffffffffffffffffffffffffffffff","host_id":"win#fixture","mobile_id":"ios#fixture","peer_id":"test","prefix":"sync","region":"us-east-1","vault_id":"fixture","write":true}"#
        for accept in [false, true] {
            app.launch()
            let button = app.buttons[accept ? "接受并连接" : "拒绝"]
            XCTAssertTrue(button.waitForExistence(timeout: 15))
            capture(accept ? "invitation-accept" : "invitation-decline")
            button.tap()
            // The test sandbox has no pairing. A real claim must not be sent.
            if accept {
                XCTAssertTrue(app.buttons["查看同步设置"].waitForExistence(timeout: 12))
                capture("unpaired")
                app.buttons["查看同步设置"].tap()
            }
            XCTAssertFalse(app.buttons["接受并连接"].exists)
            app.terminate()
        }
        #else
        throw XCTSkip("Simulator preview only")
        #endif
    }
}
