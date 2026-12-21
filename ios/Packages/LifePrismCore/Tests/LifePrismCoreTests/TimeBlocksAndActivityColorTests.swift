import ActivityContext
import Foundation
import LifePrismShared
import TimeBlocksContext
import XCTest

final class TimeBlocksAndActivityColorTests: XCTestCase {
    func testActivityColorTransformMatchesDesktopExactHexOutputs() throws {
        // Seed palette mapping (mirrors desktop/tests/unit/activityTimeline.test.ts)
        XCTAssertEqual(ActivityColorTransform.categoryColor(id: "cat-work", storedColor: "#5B8FF9"), "#3B82F6")
        XCTAssertEqual(ActivityColorTransform.categoryColor(id: "cat-study", storedColor: "#5AD8A6"), "#06B6D4")
        XCTAssertEqual(ActivityColorTransform.categoryColor(id: "cat-entertainment", storedColor: "#F6BD16"), "#22C55E")
        XCTAssertEqual(ActivityColorTransform.categoryColor(id: "cat-other", storedColor: "#E8684A"), "#EC4899")
        XCTAssertEqual(ActivityColorTransform.categoryColor(id: "cat-work", storedColor: "#123456"), "#123456")
        XCTAssertEqual(ActivityColorTransform.categoryColor(id: "custom", storedColor: "#5B8FF9"), "#5B8FF9")

        // Tailwind 500 -> 300 softening + custom HSL truncation vs rounding parity
        XCTAssertEqual(ActivityColorTransform.softenColor("#3b82f6", mode: .thumbnail), "#93C5FD")
        XCTAssertEqual(ActivityColorTransform.softenColor("#3B82F6", mode: .detail), "#93C5FD")
        XCTAssertEqual(ActivityColorTransform.softenColor("#123456", mode: .thumbnail), "#9bb7d3")
        XCTAssertEqual(ActivityColorTransform.softenColor("#5c5fee", mode: .thumbnail), "#a5a7e0")
        XCTAssertEqual(ActivityColorTransform.softenColor("#123456", mode: .detail), "#9cb8d4")

        // Brightness adjustment
        XCTAssertEqual(ActivityColorTransform.adjustBrightness("#93C5FD", delta: -15), "#84b6ee")
        XCTAssertEqual(ActivityColorTransform.adjustBrightness("#050505", delta: -20), "#000000")

        // Category tree subcategory inheritance
        let ts = "2026-12-20T00:00:00.000000Z"
        let tree = ActivityColorTransform.buildCategoryTree([
            try ActivityCategory(id: "cat-work", parentId: nil, name: "工作", color: "#5B8FF9", createdAt: ts, updatedAt: ts, updatedBy: "win#1"),
            try ActivityCategory(id: "sub-dev", parentId: "cat-work", name: "开发", color: "#5B8FF9", createdAt: ts, updatedAt: ts, updatedBy: "win#1"),
            try ActivityCategory(id: "sub-doc", parentId: "cat-work", name: "文档", color: "#5B8FF9", createdAt: ts, updatedAt: ts, updatedBy: "win#1"),
        ])
        XCTAssertEqual(tree.count, 1)
        XCTAssertEqual(tree[0].color, "#3B82F6")
        XCTAssertEqual(tree[0].subcategories.count, 2)
        XCTAssertNotEqual(tree[0].subcategories[0].color, tree[0].subcategories[1].color)
    }

    func testTimeBlockLayoutPacksOverlappingClustersAndClipsCrossMidnight() throws {
        let utc = TimeZone(secondsFromGMT: 0)!
        let ts = "2026-12-20T00:00:00.000000Z"
        let b1 = try TimeBlock(
            id: "tb-1", content: "跨午夜",
            startedAt: "2026-12-19T23:00:00.000000Z", endedAt: "2026-12-20T03:00:00.000000Z",
            color: "#bfdbfe", createdAt: ts, updatedAt: ts, updatedBy: "ios#1", syncSeq: 1
        )
        let b2 = try TimeBlock(
            id: "tb-2", content: "重叠项",
            startedAt: "2026-12-20T01:00:00.000000Z", endedAt: "2026-12-20T04:00:00.000000Z",
            color: "#fecdd3", createdAt: ts, updatedAt: ts, updatedBy: "ios#1", syncSeq: 2
        )
        let b3 = try TimeBlock(
            id: "tb-3", content: "独立项",
            startedAt: "2026-12-20T06:00:00.000000Z", endedAt: "2026-12-20T07:00:00.000000Z",
            color: "#a7f3d0", createdAt: ts, updatedAt: ts, updatedBy: "ios#1", syncSeq: 3
        )
        let positioned = try layoutTimeBlocksForDay([b3, b2, b1], dateString: "2026-12-20", timeZone: utc)
        XCTAssertEqual(positioned.count, 3)
        XCTAssertEqual(positioned[0].block.id, "tb-1")
        XCTAssertEqual(positioned[0].startHour, 0.0, accuracy: 1e-6)
        XCTAssertEqual(positioned[0].endHour, 3.0, accuracy: 1e-6)
        XCTAssertEqual(positioned[0].lane, 0)
        XCTAssertEqual(positioned[0].laneCount, 2)

        XCTAssertEqual(positioned[1].block.id, "tb-2")
        XCTAssertEqual(positioned[1].lane, 1)
        XCTAssertEqual(positioned[1].laneCount, 2)

        XCTAssertEqual(positioned[2].block.id, "tb-3")
        XCTAssertEqual(positioned[2].lane, 0)
        XCTAssertEqual(positioned[2].laneCount, 1)
    }

    func testDaySecondsToUtcIsoAnchorsCurrentClockToViewedDate() throws {
        let tz = TimeZone(secondsFromGMT: 8 * 3600)!
        // System wall clock is 2026-12-21 14:23:47+08:00 (2026-12-21T06:23:47Z).
        let nowUs = try parseUtcMicros("2026-12-21T06:23:47.000000Z")
        let nowDate = Date(timeIntervalSince1970: Double(nowUs) / 1_000_000.0)
        let clock = LocalClockTime.from(date: nowDate, timeZone: tz)
        XCTAssertEqual(clock, LocalClockTime(hour: 14, minute: 23, second: 47))

        // Viewing yesterday 2026-12-20 and clicking 10:00 -> must anchor both endpoints to 2026-12-20.
        let startIso = daySecondsToUtcIso(dateString: "2026-12-20", secondsOfDay: 10 * 3600, timeZone: tz)
        let endIso = daySecondsToUtcIso(dateString: "2026-12-20", secondsOfDay: clock.secondsOfDay, timeZone: tz)
        XCTAssertEqual(startIso, "2026-12-20T02:00:00.000000Z")
        XCTAssertEqual(endIso, "2026-12-20T06:23:47.000000Z")

        let bounds = try localDayUtcBounds(dateString: "2026-12-20", timeZone: tz)
        XCTAssertEqual(daySecondsToUtcIso(dateString: "2026-12-20", secondsOfDay: 0, timeZone: tz), bounds.startUtc)
        XCTAssertEqual(daySecondsToUtcIso(dateString: "2026-12-20", secondsOfDay: 86_400, timeZone: tz), bounds.endUtc)
    }
}
