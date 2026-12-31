#if targetEnvironment(simulator)
import XCTest

@MainActor
final class PersonalTransferTests: XCTestCase {
    private let app = XCUIApplication()

    private func open(_ scenario: String) {
        continueAfterFailure = false
        app.launchArguments = ["-LifePrismNavigationTest"]
        app.launchEnvironment["LP_TRANSFER_PREVIEW"] = scenario
        app.launch()
        let button = app.buttons["文件传输助手"]
        XCTAssertTrue(button.waitForExistence(timeout: 30))
        button.tap()
        XCTAssertTrue(app.buttons["添加附件"].waitForExistence(timeout: 10))
    }

    func testMissingReceiptCanRetryWithoutDuplicate() {
        open("failure")
        XCTAssertTrue(app.staticTexts["发送失败"].exists)
        app.buttons["重试"].tap()
        XCTAssertTrue(app.staticTexts["已送达"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["重试"].exists)
        XCTAssertEqual(app.staticTexts.matching(identifier: "沿湖步道，往返 8 公里").count, 1)
    }

    func testRelayIsNotDelivery() {
        open("relay")
        XCTAssertTrue(app.staticTexts["已中转，等待接收"].exists)
        XCTAssertFalse(app.staticTexts["已送达"].exists)
    }

    func testWaitingIsNotDelivery() {
        open("offline")
        XCTAssertTrue(app.staticTexts["等待设备上线"].exists)
        XCTAssertFalse(app.staticTexts["已送达"].exists)
    }

    func testSevenDayBoundary() {
        open("expired")
        XCTAssertTrue(app.staticTexts["发送文字、照片或文件到电脑"].exists)
        XCTAssertFalse(app.staticTexts["沿湖步道，往返 8 公里"].exists)
        XCTAssertFalse(app.staticTexts["周六 07:30　东门集合"].exists)
    }
}
#endif
