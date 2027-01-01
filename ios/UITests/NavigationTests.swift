import XCTest

final class NavigationTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUpWithError() throws {
        continueAfterFailure = false
        #if targetEnvironment(simulator)
        app.launchArguments = ["-LifePrismNavigationTest"]
        app.launch()
        button("浏览").tap()
        #else
        throw XCTSkip("Navigation tests require an isolated iOS simulator.")
        #endif
    }

    private func button(_ label: String) -> XCUIElement {
        let item = app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 6), "Missing button \(label)")
        return item
    }

    private func portal(_ id: String) -> XCUIElement {
        app.buttons["browse.\(id)"]
    }

    private func open(_ id: String) {
        let card = portal(id)
        if !card.waitForExistence(timeout: 2) || !card.isHittable { app.swipeUp() }
        XCTAssertTrue(card.waitForExistence(timeout: 4) && card.isHittable, "Missing portal \(id)")
        card.tap()
    }

    private func swipeBack() {
        // XCUIElement.swipeRight() starts at the centre and never exercises the edge recognizer.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.42))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.83, dy: 0.42))
        start.press(forDuration: 0.05, thenDragTo: end)
    }

    private func expectBrowse(_ id: String) {
        let card = portal(id)
        XCTAssertTrue(card.waitForExistence(timeout: 5) && card.isHittable, "Did not return to Browse from \(id)")
    }

    private func checkRoundTrip(_ id: String, marker: String) {
        open(id)
        XCTAssertTrue(button(marker).isHittable)
        swipeBack()
        expectBrowse(id)
    }

    func testUnsentFirstChatRemainsReachableAfterStartingAnother() {
        button("聊天").tap()
        let input = app.textFields["chat.input"]
        XCTAssertTrue(input.waitForExistence(timeout: 6))
        input.tap()
        input.typeText("12345")
        XCTAssertFalse(button("发送消息").isEnabled)
        button("设置聊天模型").tap()
        button("完成").tap()
        XCTAssertEqual(input.value as? String, "12345")
        button("新建会话").tap()
        XCTAssertTrue(app.staticTexts["新对话 1"].waitForExistence(timeout: 6))
        button("会话记录").tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 6) && search.isHittable)
        search.tap()
        search.typeText("999")
        XCTAssertTrue(app.staticTexts["没有匹配的会话"].waitForExistence(timeout: 4))
        button("清除搜索").tap()
        search.typeText("12345")
        let first = app.buttons["chat.session.default"]
        XCTAssertTrue(first.waitForExistence(timeout: 6))
        first.tap()
        XCTAssertTrue(input.waitForExistence(timeout: 6))
        XCTAssertEqual(input.value as? String, "12345")
    }

    func testHabits() { checkRoundTrip("habits", marker: "新建习惯") }
    func testHabitCreateCheckUndo() {
        open("habits")
        button("新建习惯").tap()
        let field = app.textFields["habit.name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Walk")
        button("创建习惯").tap()
        button("打卡 Walk").tap()
        XCTAssertTrue(app.staticTexts["全部完成"].waitForExistence(timeout: 5))
        button("撤销").tap()
        XCTAssertTrue(button("打卡 Walk").isHittable)

        // The completed group stays useful even when the transient undo action is gone.
        button("打卡 Walk").tap()
        button("已完成 · 1").tap()
        button("撤销打卡 Walk").tap()
        XCTAssertTrue(button("打卡 Walk").isHittable)
    }

    func testManualRecords() { checkRoundTrip("records-all", marker: "搜索记录") }
    func testImportedRecords() { checkRoundTrip("records-ext", marker: "搜索记录") }
    func testTimeline() { checkRoundTrip("time-timeline", marker: "视图设置") }
    func testOverview() { checkRoundTrip("time-overview", marker: "刷新概览") }
    func testDiary() { checkRoundTrip("diary", marker: "编辑") }
    func testMood() { checkRoundTrip("mood", marker: "心情记录") }

    func testHomeLayoutCanReorderThenDiscard() {
        button("首页").tap()
        button("编辑首页").tap()
        let diary = app.buttons["home.layout.mod:diary"]
        let timeline = app.buttons["home.layout.mod:timeline"]
        XCTAssertTrue(diary.waitForExistence(timeout: 5))
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        let firstPosition = diary.frame.minY
        XCTAssertLessThan(firstPosition, timeline.frame.minY)
        diary.tap()
        button("下移").tap()
        button("取消").tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        alert.buttons["继续编辑"].tap()
        XCTAssertGreaterThan(diary.frame.minY, timeline.frame.minY)
        button("取消").tap()
        alert.buttons["放弃修改"].tap()
        XCTAssertTrue(diary.waitForNonExistence(timeout: 4))
        button("编辑首页").tap()
        XCTAssertTrue(diary.waitForExistence(timeout: 5))
        XCTAssertLessThan(diary.frame.minY, timeline.frame.minY)
    }

    func testQuickAddRecordOpensTypePicker() {
        button("首页").tap()
        button("添加或快速跳转").tap()
        button("自定义记录").tap()
        button("新建记录").tap()
        let create = app.buttons["records.createType"]
        XCTAssertTrue(create.waitForExistence(timeout: 6) && create.isHittable)
    }

    func testQuickMoodSaveKeepsTheCanvasResponsiveAndMatchesHistory() {
        open("mood")
        button("直接保存").tap()
        // Sound feedback can stall when the audio route has no output.
        // Saving must still leave the history button interactive.
        button("心情记录").tap()
        XCTAssertTrue(button("再记一笔").isHittable)
        XCTAssertTrue(app.staticTexts["64"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["舒朗"].firstMatch.waitForExistence(timeout: 5))
    }

    func testMoodInternalBackDoesNotPopTheWholeModule() {
        open("mood")
        button("心情记录").tap()
        button("再记一笔").tap()
        XCTAssertTrue(button("心情记录").isHittable)
        swipeBack()
        XCTAssertTrue(button("再记一笔").isHittable)
        swipeBack()
        XCTAssertTrue(button("心情记录").isHittable)
        swipeBack()
        expectBrowse("mood")
    }

    private func expectProtectedDraft(_ editor: XCUIElement, close: String) {
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.tap()
        editor.typeText("12345")
        button(close).tap()
        let prompt = app.alerts.firstMatch
        XCTAssertTrue(prompt.waitForExistence(timeout: 3))
        prompt.buttons["继续编辑"].tap()
        XCTAssertEqual(editor.value as? String, "12345")
        button(close).tap()
        prompt.buttons["放弃修改"].tap()
        XCTAssertTrue(editor.waitForNonExistence(timeout: 4))
    }

    func testHabitDraftCanResumeOrDiscard() {
        open("habits")
        button("新建习惯").tap()
        expectProtectedDraft(app.textFields["habit.name"], close: "关闭")
    }

    func testBlockDraftCanResumeOrDiscard() {
        open("time-timeline")
        button("新建时段记录").tap()
        expectProtectedDraft(app.textViews.firstMatch, close: "取消")
    }

    func testSavedBlockUsesEditorMinutesInTheTimeline() {
        open("time-timeline")
        button("新建时段记录").tap()
        func minute(_ prefix: String) -> String {
            let slot = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
            XCTAssertTrue(slot.waitForExistence(timeout: 5))
            return String(slot.label.suffix(5))
        }
        let range = "\(minute("开始")) 至 \(minute("结束"))"
        let input = app.textViews.firstMatch
        input.tap()
        input.typeText("987")
        button("保存").tap()
        let saved = button("编辑时段记录 987")
        XCTAssertEqual(saved.value as? String, range)
    }

    func testRecordFieldErrorKeepsTheInputReachable() {
        open("records-all")
        button("新建记录").tap()
        let create = app.buttons["records.createType"]
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        create.tap()
        let name = app.textFields["recordType.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("606")
        let add = button("添加字段")
        if !add.isHittable { app.swipeUp() }
        add.tap()
        button("仅创建").tap()
        let error = app.staticTexts["请填写第 1 个字段的名称，或移除空字段。"]
        XCTAssertTrue(error.waitForExistence(timeout: 5) && error.isHittable)
        let field = app.textFields["recordType.field.0"]
        XCTAssertTrue(field.isHittable)
        field.tap()
        field.typeText("22")
        XCTAssertTrue(error.waitForNonExistence(timeout: 4))
        XCTAssertEqual(field.value as? String, "22")
        XCTAssertEqual(name.value as? String, "606")
    }

    func testTypeDraftCanResumeOrDiscard() {
        open("records-all")
        button("新建记录").tap()
        let create = app.buttons["records.createType"]
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        create.tap()
        expectProtectedDraft(app.textFields["recordType.name"], close: "关闭")
    }

    func testDiaryDraftRequiresConfirmationAndSurvivesCancel() {
        open("diary")
        button("编辑").tap()
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.tap()
        editor.typeText("12345")
        swipeBack()
        let prompt = app.alerts.firstMatch
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        prompt.buttons["取消"].tap()
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertEqual(editor.value as? String, "12345")
        swipeBack()
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        prompt.buttons["放弃正文修改"].tap()
        expectBrowse("diary")
    }
}
