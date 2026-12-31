import Foundation
import LifePrismBootstrap
import LifePrismInfra
import SyncContext
import XCTest

final class SyncActivityTests: XCTestCase {
    private let initial = Date(timeIntervalSince1970: 100)
    private let later = Date(timeIntervalSince1970: 200)

    private func summary(converged: Bool, missing: Int = 0) -> SyncSummary {
        SyncSummary(peerInstanceId: "fixture", rounds: 4, pulledRows: 1,
                    localMutated: 1, pushedRows: 0, remoteMutated: 0, blobsDownloaded: 0,
                    blobsUploaded: 0, bytesDownloaded: 0, bytesUploaded: 0,
                    blobsSkippedMissing: missing, converged: converged)
    }

    func testLANNeedsConvergenceAndAllFiles() {
        var history = SyncActivity()
        history.record(.lan(summary(converged: true)), at: initial)
        XCTAssertEqual(history.lastSuccess, initial)
        for incomplete in [summary(converged: false), summary(converged: true, missing: 2)] {
            history.record(.lan(incomplete), at: later)
            XCTAssertEqual(history.lastSuccess, initial)
            XCTAssertEqual(history.problemAt, later)
            XCTAssertEqual(history.outcome, .partial(files: incomplete.blobsSkippedMissing))
        }
    }

    func testPullAndSyncWithDeferredFilesOrPendingWritesDoNotReportSuccess() {
        var history = SyncActivity()
        let pull = S3PullReport(rosterGeneration: 1)
        let deferred = S3PullReport(rosterGeneration: 1, blobsDeferred: 2)
        history.record(.cloud(pull, pending: 0), at: initial)
        XCTAssertEqual(history.lastSuccess, initial)
        history.record(.cloud(deferred, pending: 0), at: later)
        XCTAssertEqual(history.outcome, .partial(files: 2))
        XCTAssertEqual(history.lastSuccess, initial)
        history.record(.cloud(pull, pending: 1), at: later)
        XCTAssertEqual(history.outcome, .partial(files: 0))
        XCTAssertEqual(history.lastSuccess, initial)
    }

    func testFailureCancellationAndRetryKeepDistinctTimes() {
        var activity = SyncActivity()
        XCTAssertNil(activity.outcome)
        activity.record(.failed, at: initial)
        XCTAssertNil(activity.lastSuccess)
        XCTAssertEqual(activity.problemAt, initial)
        activity.record(.success, at: later)
        XCTAssertNil(activity.problemAt)
        let failure = later.addingTimeInterval(30)
        activity.record(.failed, at: failure)
        XCTAssertEqual(activity.problemAt, failure)
        XCTAssertEqual(activity.lastSuccess, later)
        activity.record(.cancelled, at: failure.addingTimeInterval(1))
        XCTAssertEqual(activity.lastSuccess, later)
        XCTAssertNil(activity.problemAt)
        activity.record(.success, at: failure.addingTimeInterval(2))
        XCTAssertEqual(activity.lastSuccess, failure.addingTimeInterval(2))
        XCTAssertNil(activity.problemAt)
    }

    func testDefaultAndExplicitMethodOnlyUseConfiguredConnections() {
        XCTAssertEqual(SyncChannel.active(preferred: nil, cloud: false, lan: false), .lan)
        XCTAssertEqual(SyncChannel.active(preferred: nil, cloud: true, lan: true), .cloud)
        XCTAssertEqual(SyncChannel.active(preferred: .lan, cloud: true, lan: true), .lan)
        XCTAssertEqual(SyncChannel.active(preferred: .cloud, cloud: false, lan: true), .lan)
        XCTAssertEqual(SyncChannel.active(preferred: .lan, cloud: true, lan: false), .cloud)
    }

    func testActivitySurvivesReopenWithoutCrossingBindingsOrChangingSyncSequence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("sync-activity.db").path
        let db = try SqliteDatabase(path: path, devicePrefix: "ios")
        let before = try db.currentSyncSeq()
        let store = SyncActivityStore(db: db)
        let cloud = SyncActivityStore.Target.cloud(vaultID: "first")
        let lan = SyncActivityStore.Target.lan(hostID: "first", peerID: "peer")
        XCTAssertEqual(try store.load(cloud), SyncActivity())
        try store.record(.success, for: cloud, at: initial)
        try store.record(.failed, for: cloud, at: later)
        try store.record(.success, for: lan, at: later)
        XCTAssertEqual(try db.currentSyncSeq(), before)
        let values = try db.inRead {
            try db.queryAll("SELECT key, value FROM app_preferences WHERE key LIKE 'sync_activity_v1.%'") {
                $0.text(0) + $0.text(1)
            }
        }
        XCTAssertEqual(values.count, 2)
        XCTAssertFalse(values.contains { $0.contains("first") || $0.contains("peer") })
        db.close()

        let second = try SqliteDatabase(path: path, devicePrefix: "ios")
        defer { second.close() }
        let reopened = SyncActivityStore(db: second)
        XCTAssertEqual(try reopened.load(cloud).lastSuccess, initial)
        XCTAssertEqual(try reopened.load(cloud).problemAt, later)
        XCTAssertEqual(try reopened.load(lan).lastSuccess, later)
        XCTAssertEqual(try reopened.load(.cloud(vaultID: "other")), SyncActivity())
        XCTAssertEqual(try reopened.load(.lan(hostID: "other", peerID: "peer")), SyncActivity())
        XCTAssertEqual(try reopened.load(.lan(hostID: "first", peerID: "new")), SyncActivity())
        XCTAssertEqual(try second.currentSyncSeq(), before)
    }

    func testCorruptPreferenceIsRecoverableWithoutInventingSuccess() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try SqliteDatabase(path: root.appendingPathComponent("sync-activity.db").path, devicePrefix: "ios")
        defer { db.close() }
        let store = SyncActivityStore(db: db)
        let target = SyncActivityStore.Target.cloud(vaultID: "fixture")
        try store.record(.success, for: target, at: initial)
        try db.inTransaction {
            try db.execute("UPDATE app_preferences SET value = 'invalid' WHERE key LIKE 'sync_activity_v1.%'")
        }
        XCTAssertEqual(try store.load(target), SyncActivity())
        try store.record(.failed, for: target, at: later)
        XCTAssertNil(try store.load(target).lastSuccess)
        XCTAssertEqual(try store.load(target).problemAt, later)
    }
}
