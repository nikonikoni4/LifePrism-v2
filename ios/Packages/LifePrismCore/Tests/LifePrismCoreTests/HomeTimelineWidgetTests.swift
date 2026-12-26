import ActivityContext
import Foundation
import LifePrismBootstrap
import LifePrismShared
import TimeBlocksContext
import XCTest

final class HomeTimelineWidgetTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private let day = "2026-12-25"

    private func makeDate(hour: Int, minute: Int) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        return cal.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: hour, minute: minute))!
    }

    private func utcIso(hour: Int, minute: Int) throws -> String {
        let iso = try XCTUnwrap(daySecondsToUtcIso(dateString: day, secondsOfDay: (hour * 60 + minute) * 60, timeZone: tz))
        return iso
    }

    private func makeBlock(
        id: String,
        content: String,
        startHour: Int,
        startMin: Int,
        endHour: Int,
        endMin: Int,
        color: String = "#bfdbfe"
    ) throws -> TimeBlock {
        let ts = try utcIso(hour: 8, minute: 0)
        return try TimeBlock(
            id: id,
            content: content,
            startedAt: try utcIso(hour: startHour, minute: startMin),
            endedAt: try utcIso(hour: endHour, minute: endMin),
            color: color,
            createdAt: ts,
            updatedAt: ts,
            updatedBy: "ios-test"
        )
    }

    private func makeSegment(
        id: String,
        startHour: Int,
        startMin: Int,
        endHour: Int,
        endMin: Int,
        categoryId: String?,
        categoryName: String = "开发",
        categoryColor: String = "#3B82F6"
    ) throws -> ActivityTimelineSegment {
        let s = try utcIso(hour: startHour, minute: startMin)
        let e = try utcIso(hour: endHour, minute: endMin)
        let dur = Double((endHour * 60 + endMin) - (startHour * 60 + startMin)) * 60.0
        return ActivityTimelineSegment(
            id: id,
            app: "Xcode",
            title: "LifePrism",
            startedAt: s,
            endedAt: e,
            durationSeconds: dur,
            categoryId: categoryId,
            categoryName: categoryName,
            categoryColor: categoryColor,
            subcategoryId: nil,
            subcategoryName: nil
        )
    }

    private func makeCategory(id: String, name: String, color: String) throws -> ActivityCategory {
        let ts = try utcIso(hour: 0, minute: 0)
        return try ActivityCategory(
            id: id,
            parentId: nil,
            name: name,
            color: color,
            createdAt: ts,
            updatedAt: ts,
            updatedBy: "win-test"
        )
    }

    func testDefaultLayoutIncludesRecentTimelineAsAlwaysWideAndPreservesLegacyDecode() throws {
        let def = HomeLayoutConfig.default
        XCTAssertTrue(def.enabledModules.contains(.recentTimeline))
        XCTAssertTrue(def.isWide(.recentTimeline))
        XCTAssertEqual(def.enabledModules.first, .recentDiary)
        XCTAssertEqual(def.enabledModules[1], .recentTimeline)

        // Even if wideModules omits .recentTimeline, it stays full-width.
        let narrowAttempt = HomeLayoutConfig(
            enabledModules: [.recentTimeline, .moodOverview],
            wideModules: []
        )
        XCTAssertTrue(narrowAttempt.isWide(.recentTimeline))

        // Round-trip Codable with .recentTimeline
        let encoded = try JSONEncoder().encode(def)
        let decoded = try JSONDecoder().decode(HomeLayoutConfig.self, from: encoded)
        XCTAssertEqual(decoded, def)

        // Legacy layout JSON without "timeline" decodes cleanly without forcing it back in
        let legacyJson = #"{"enabledModules":["diary","mood"],"wideModules":["diary"]}"#
        let legacyDecoded = try JSONDecoder().decode(HomeLayoutConfig.self, from: Data(legacyJson.utf8))
        XCTAssertEqual(legacyDecoded.enabledModules, [.recentDiary, .moodOverview])
    }

    func testNewYorkClockNoonIsNoonOnBothTransitionDays() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        for (date, utcHour) in [("2026-03-08", "16"), ("2026-11-01", "17")] {
            let start = date + "T" + utcHour + ":00:00.000000Z"
            let end = date + "T" + utcHour + ":30:00.000000Z"
            let now = Date(timeIntervalSince1970: Double(try parseUtcMicros(end)) / 1_000_000 + 900)
            let block = try TimeBlock(
                id: "noon", content: "午休", startedAt: start, endedAt: end, color: "#bfdbfe",
                createdAt: start, updatedAt: start, updatedBy: "ios-test"
            )
            let pc = ActivityTimelineSegment(
                id: "pc", app: "App", title: "Test", startedAt: start, endedAt: end,
                durationSeconds: 1800, categoryId: nil, categoryName: "开发", categoryColor: "#3B82F6",
                subcategoryId: nil, subcategoryName: nil
            )
            let view = HomeTimelineSlicer.build(
                timeBlocks: [block], activitySegments: [pc], categories: [], dateString: date,
                now: now, timeZone: zone
            )
            let item = try XCTUnwrap(view.timeBlocks.first)
            XCTAssertEqual(item.visibleStartHour, 12, accuracy: 0.000001)
            XCTAssertEqual(item.visibleEndHour, 12.5, accuracy: 0.000001)
            XCTAssertEqual(try XCTUnwrap(view.pcHours.first { $0.hour == 12 }).usedSec, 1800, accuracy: 0.001)
        }
    }

    func testFallBackSplitsTheBlockAndClipsAtTheActualMinute() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let day = "2026-11-01"
        let start = day + "T05:50:00.000000Z"
        let end = day + "T06:10:00.000000Z"
        let cross = try TimeBlock(
            id: "cross", content: "跨回拨", startedAt: start, endedAt: end, color: "#bfdbfe",
            createdAt: start, updatedAt: start, updatedBy: "ios-test"
        )
        let later = try TimeBlock(
            id: "later", content: "回拨后", startedAt: day + "T06:05:00.000000Z",
            endedAt: end, color: "#bfdbfe", createdAt: start, updatedAt: start, updatedBy: "ios-test"
        )
        let pc = ActivityTimelineSegment(
            id: "pc", app: "App", title: "Test", startedAt: start, endedAt: end,
            durationSeconds: 1200, categoryId: nil, categoryName: "开发", categoryColor: "#3B82F6",
            subcategoryId: nil, subcategoryName: nil
        )
        func snapshot(_ utc: String) throws -> HomeTimelineSnapshot {
            let us = try parseUtcMicros(day + "T" + utc + ":00.000000Z")
            return HomeTimelineSlicer.build(
                timeBlocks: [cross, later], activitySegments: [pc], categories: [],
                dateString: day, now: Date(timeIntervalSince1970: Double(us) / 1_000_000), timeZone: zone
            )
        }
        XCTAssertTrue(try snapshot("05:30").isEmpty)
        let during = try snapshot("06:05")
        XCTAssertEqual(during.pcHours.first { $0.hour == 1 }?.usedSec, 900)
        let after = try snapshot("07:05")
        XCTAssertEqual(after.pcHours.first { $0.hour == 1 }?.usedSec, 1200)
        let slices = after.timeBlocks.filter { $0.content == "跨回拨" }
        XCTAssertEqual(Set(slices.map { $0.id }).count, 2)
        let hours = slices.reduce(0.0) { $0 + $1.visibleEndHour - $1.visibleStartHour }
        XCTAssertEqual(hours, 1.0 / 3.0, accuracy: 0.000001)
    }

    func testWindowResolveEveningAndMidnightClamp() {
        let evening = HomeTimelineWindow.resolve(now: makeDate(hour: 21, minute: 35), windowHours: 4, timeZone: tz)
        XCTAssertEqual(evening.startHour, 18)
        XCTAssertEqual(evening.endHour, 22)
        XCTAssertEqual(evening.hourCount, 4)
        XCTAssertEqual(evening.subtitle, "18:00 – 21:35")
        XCTAssertEqual(evening.nowLabel, "21:35")

        let early = HomeTimelineWindow.resolve(now: makeDate(hour: 1, minute: 20), windowHours: 4, timeZone: tz)
        XCTAssertEqual(early.startHour, 0)
        XCTAssertEqual(early.endHour, 2)
        XCTAssertEqual(early.hourCount, 2)
        XCTAssertEqual(early.subtitle, "00:00 – 01:20")

        let lateNight = HomeTimelineWindow.resolve(now: makeDate(hour: 23, minute: 59), windowHours: 4, timeZone: tz)
        XCTAssertEqual(lateNight.startHour, 20)
        XCTAssertEqual(lateNight.endHour, 24)
        XCTAssertEqual(lateNight.subtitle, "20:00 – 23:59")
    }

    func testSlicerClipsTopBottomRelaysOutLocalLanesAndFoldsTop3Categories() throws {
        let now = makeDate(hour: 21, minute: 35)
        let blocks = [
            // Morning block completely outside 18..22 (and overlapping with tb-cross earlier)
            try makeBlock(id: "tb-early", content: "上午会议", startHour: 15, startMin: 0, endHour: 17, endMin: 30),
            // Crosses top boundary 18:00; only overlaps tb-early outside window -> laneCount MUST be 1 inside window!
            try makeBlock(id: "tb-cross", content: "跨边界任务", startHour: 17, startMin: 10, endHour: 18, endMin: 45),
            // Two overlapping blocks inside window; tb-now extends past 21:35 -> clippedBottom = true
            try makeBlock(id: "tb-now", content: "专注编码", startHour: 20, startMin: 0, endHour: 22, endMin: 0),
            try makeBlock(id: "tb-overlap", content: "轻音乐", startHour: 20, startMin: 30, endHour: 21, endMin: 15),
        ]

        let cats = [
            try makeCategory(id: "cat-work", name: "开发", color: "#5B8FF9"),
            try makeCategory(id: "cat-study", name: "阅读", color: "#5AD8A6"),
            try makeCategory(id: "cat-comm", name: "沟通", color: "#E8684A"),
            try makeCategory(id: "cat-life", name: "娱乐", color: "#F6BD16"),
        ]

        let segments = [
            // Outside window (10:00-11:00)
            try makeSegment(id: "s-old", startHour: 10, startMin: 0, endHour: 11, endMin: 0, categoryId: "cat-work"),
            // 4 categories in hour 20 -> top 3 + "其他"
            try makeSegment(id: "s1", startHour: 20, startMin: 0, endHour: 20, endMin: 25, categoryId: "cat-work"),
            try makeSegment(id: "s2", startHour: 20, startMin: 25, endHour: 20, endMin: 40, categoryId: "cat-study"),
            try makeSegment(id: "s3", startHour: 20, startMin: 40, endHour: 20, endMin: 50, categoryId: "cat-comm"),
            try makeSegment(id: "s4", startHour: 20, startMin: 50, endHour: 20, endMin: 55, categoryId: "cat-life"),
            // Ongoing hour 21: segment extends to 21:50 -> must clip to now (21:35)
            try makeSegment(id: "s5", startHour: 21, startMin: 5, endHour: 21, endMin: 50, categoryId: "cat-work"),
        ]

        let snap = HomeTimelineSlicer.build(
            timeBlocks: blocks,
            activitySegments: segments,
            categories: cats,
            dateString: day,
            now: now,
            windowHours: 4,
            timeZone: tz
        )

        XCTAssertFalse(snap.isEmpty)
        XCTAssertTrue(snap.hasVisibleTimeBlocks)
        XCTAssertTrue(snap.hasVisiblePcActivity)
        XCTAssertEqual(snap.timeBlocks.map(\.id), ["tb-cross", "tb-now", "tb-overlap"])

        let cross = try XCTUnwrap(snap.timeBlocks.first { $0.id == "tb-cross" })
        XCTAssertTrue(cross.clippedTop)
        XCTAssertFalse(cross.clippedBottom)
        XCTAssertEqual(cross.visibleStartHour, 18.0, accuracy: 0.001)
        XCTAssertEqual(cross.visibleEndHour, 18.75, accuracy: 0.001)
        XCTAssertEqual(cross.laneCount, 1)

        let nowBlock = try XCTUnwrap(snap.timeBlocks.first { $0.id == "tb-now" })
        XCTAssertFalse(nowBlock.clippedTop)
        XCTAssertTrue(nowBlock.clippedBottom)
        XCTAssertEqual(nowBlock.visibleEndHour, 21.0 + 35.0 / 60.0, accuracy: 0.001)
        XCTAssertEqual(nowBlock.laneCount, 2)

        XCTAssertEqual(snap.pcHours.map(\.hour), [18, 19, 20, 21])
        let hr20 = try XCTUnwrap(snap.pcHours.first { $0.hour == 20 })
        XCTAssertEqual(hr20.categories.count, 4) // top 3 + 其他
        XCTAssertEqual(hr20.categories.last?.name, "其他")
        XCTAssertEqual(hr20.usedSec, 55.0 * 60.0, accuracy: 1.0)

        let hr21 = try XCTUnwrap(snap.pcHours.first { $0.hour == 21 })
        XCTAssertEqual(hr21.usedSec, 30.0 * 60.0, accuracy: 1.0) // 21:05..21:35 clipped!
    }

    func testEmptySliceWhenOnlyEarlierRecordsExistAndTickCollisionSuppression() throws {
        let now = makeDate(hour: 21, minute: 35)
        let morningOnly = [
            try makeBlock(id: "tb-am", content: "晨读", startHour: 8, startMin: 0, endHour: 9, endMin: 0),
        ]
        let snap = HomeTimelineSlicer.build(
            timeBlocks: morningOnly,
            activitySegments: [],
            categories: [],
            dateString: day,
            now: now,
            windowHours: 4,
            timeZone: tz
        )
        XCTAssertTrue(snap.isEmpty)
        XCTAssertFalse(snap.hasVisibleTimeBlocks)
        XCTAssertFalse(snap.hasVisiblePcActivity)

        // At 21:55, the bottom 22:00 tick collides with the red 21:55 label and must be hidden.
        let nearBottom = HomeTimelineWindow.resolve(now: makeDate(hour: 21, minute: 55), windowHours: 4, timeZone: tz)
        XCTAssertFalse(HomeTimelineWindow.shouldShowHourTick(hour: 22, window: nearBottom, hourHeight: 44))
        XCTAssertTrue(HomeTimelineWindow.shouldShowHourTick(hour: 20, window: nearBottom, hourHeight: 44))
    }
}
