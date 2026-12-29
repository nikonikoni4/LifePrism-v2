import Foundation
import XCTest
import HabitsContext
import LifePrismBootstrap
import LifePrismInfra
import LifePrismShared
import SyncContext

private final class HabitClock: SyncClock, @unchecked Sendable {
    private var now: Int64
    init() throws { now = try parseUtcMicros("2026-12-01T10:00:00.000000Z") }
    func nowUtcMicros() -> Int64 { now }
    func advance(_ days: Int = 1) { now += Int64(days)*86_400_000_000 }
}

final class HabitTests: XCTestCase {
    private func node(_ clock: HabitClock, _ prefix: String = "ios") throws -> AppContainer {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lp-habit-\(UUID().uuidString)")
        let paths = try LifePrismDataPaths(rootURL: root, excludeFromBackup: false)
        let app = try AppContainer(paths: paths, devicePrefix: prefix, clock: clock, runRecovery: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return app
    }

    func testChallengeDeadlineBackfillPauseRestartAndRollback() throws {
        let clock = try HabitClock()
        let app = try node(clock)
        let service = app.habits
        var h = HabitItem()
        h.name = "阅读"
        var board = try service.read(zone: TimeZone(identifier: "Asia/Shanghai")!)
        board = try service.perform(.save(h, confirmed: false), on: board)
        XCTAssertEqual(board.cards.first?.goal, 12)
        for _ in 0..<11 {
            board = try service.perform(.mark(h.id, offset: 0, done: true), on: board)
            clock.advance()
            board = try service.read()
        }
        clock.advance(2)
        XCTAssertThrowsError(try service.perform(.pause(h.id, true), on: board))
        board = try service.read()
        board = try service.perform(.mark(h.id, offset: 0, done: true), on: board)
        XCTAssertEqual(board.cards.first?.level, 0)
        board = try service.perform(.mark(h.id, offset: 0, done: false), on: board)
        clock.advance()
        board = try service.read()
        XCTAssertTrue(try XCTUnwrap(board.cards.first).pending)
        XCTAssertThrowsError(try service.perform(.mark(h.id, offset: -7, done: true), on: board))
        board = try service.perform(.mark(h.id, offset: -1, done: true), on: board)
        XCTAssertEqual(board.cards.first?.level, 1)
        XCTAssertEqual(board.cards.first?.hits.count, 0)
        XCTAssertEqual(board.heat[-1], 1)
        board = try service.perform(.pause(h.id, true), on: board)
        XCTAssertThrowsError(try service.perform(.mark(h.id, offset: 0, done: true), on: board))
        board = try service.perform(.pause(h.id, false), on: board)
        clock.advance(21)
        board = try service.read()
        board = try service.perform(.restart(h.id), on: board)
        XCTAssertEqual(board.cards.first?.level, 1)
        XCTAssertEqual(board.cards.first?.age, 0)
        XCTAssertEqual(board.zone, "Asia/Shanghai")
        var bad = HabitItem()
        bad.name = " "
        XCTAssertThrowsError(try service.perform(.save(bad, confirmed: false), on: board))
        XCTAssertEqual(try service.read().revision, board.revision)
    }

    func testIndependentMarksAndProfileLWWConverge() throws {
        let clock = try HabitClock()
        let left = try node(clock, "win")
        let right = try node(clock)
        func copy(_ from: AppContainer, _ to: AppContainer) throws {
            let batch = try from.syncStore.getChangesSince(sinceSeq: 0, targetPeerId: to.instanceId)
            _ = try to.syncStore.applyBatch(batch, advancePullCursor: false)
            XCTAssertEqual(try to.syncStore.applyBatch(batch, advancePullCursor: false).mutated, 0)
        }
        var h = HabitItem()
        h.name = "拉伸"
        h.frequency = "自定义"
        h.custom = [1,3,5]
        var a = try left.habits.perform(.save(h, confirmed: true), on: left.habits.read())
        var c = HabitChain()
        c.anchor = "早饭后"
        c.steps = [h.id]
        a = try left.habits.perform(.chain(c), on: a)
        try copy(left, right)
        let b = try right.habits.read()
        XCTAssertEqual(b.cards.first?.goal, 6)
        XCTAssertEqual(b.chains.first?.steps, [h.id])
        a = try left.habits.perform(.mark(h.id, offset: 0, done: true), on: a)
        var other = try XCTUnwrap(b.cards.first)
        other.name = "瑜伽"
        _ = try right.habits.perform(.save(other, confirmed: false), on: b)
        clock.advance()
        _ = try right.habits.perform(.mark(h.id, offset: 0, done: true), on: right.habits.read())
        try copy(left, right)
        try copy(right, left)
        for node in [left,right] {
            let board = try node.habits.read()
            XCTAssertEqual(board.cards.first?.name, "瑜伽")
            XCTAssertEqual(board.cards.first?.hits, Set([-1,0]))
        }
        _ = try right.habits.perform(.delete(h.id), on: right.habits.read())
        try copy(right, left)
        XCTAssertTrue(try left.habits.read().cards.isEmpty)
        XCTAssertTrue(try left.habits.read().chains.isEmpty)
    }
}
