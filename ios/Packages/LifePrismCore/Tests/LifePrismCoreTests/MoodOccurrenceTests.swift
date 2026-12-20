import Foundation
import LifePrismShared
import MoodContext
import XCTest

final class MoodOccurrenceTests: XCTestCase {
    func testBackfillUsesSelectedLocalDayAcrossUTCMidnight() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try date("2026-12-19T16:35:00.000000Z")
        let chosen = try MoodEntry.dateForLocalDay("2026-12-18", matching: now, timeZone: zone)
        XCTAssertEqual(chosen, try date("2026-12-17T16:35:00.000000Z"))
        let entry = try MoodEntry.create(
            score: 64, occurredAt: formatUtcMicros(Int64(chosen.timeIntervalSince1970 * 1_000_000)),
            nowUs: Int64(now.timeIntervalSince1970 * 1_000_000), actor: "ios-test"
        )
        let bounds = try localDayUtcBounds(dateString: "2026-12-18", timeZone: zone)
        XCTAssertGreaterThanOrEqual(entry.occurredAt, bounds.startUtc)
        XCTAssertLessThan(entry.occurredAt, bounds.endUtc)
    }

    func testSkippedClockHourStaysOnSelectedDay() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let now = try date("2026-03-07T07:30:00.000000Z") // 02:30, skipped on March 8
        let chosen = try MoodEntry.dateForLocalDay("2026-03-08", matching: now, timeZone: zone)
        XCTAssertEqual(todayLocalDateString(date: chosen, timeZone: zone), "2026-03-08")
        XCTAssertThrowsError(try MoodEntry.dateForLocalDay("2026-02-30", matching: now, timeZone: zone))
    }

    private func date(_ iso: String) throws -> Date {
        Date(timeIntervalSince1970: Double(try parseUtcMicros(iso)) / 1_000_000)
    }
}
