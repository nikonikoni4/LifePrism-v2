import DiaryContext
import Foundation
import LifePrismBootstrap
import LifePrismInfra
import LifePrismShared
import XCTest

final class DiaryConflictResolutionTests: XCTestCase {
    func testConflictReviewCanChooseCurrentConflictOrMergedContent() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lifeprism-conflict-\(UUID().uuidString)", isDirectory: true)
        let app = try AppContainer(
            paths: try LifePrismDataPaths(rootURL: root, excludeFromBackup: false),
            devicePrefix: "ios",
            runRecovery: false
        )
        defer {
            app.close()
            try? FileManager.default.removeItem(at: root)
        }

        func addReview(date: String, currentText: String, conflictText: String) throws -> DiaryConflictReview {
            _ = try app.diary.saveDiary(
                date: date,
                contentMd: currentText,
                expected: try ExpectedVersion.absent(instanceId: app.instanceId)
            )
            let sourceUpdatedAt = "2026-12-20T10:01:00.000000Z"
            let copy = try DiaryConflictCopy(
                id: deterministicConflictId(
                    diaryDate: date,
                    contentHash: sha256Hex(conflictText),
                    sourceDevice: "windows-host",
                    sourceUpdatedAt: sourceUpdatedAt
                ),
                diaryDate: date,
                contentMd: conflictText,
                contentHash: sha256Hex(conflictText),
                sourceDevice: "windows-host",
                sourceUpdatedAt: sourceUpdatedAt,
                resolvedAt: nil,
                createdAt: sourceUpdatedAt,
                updatedAt: sourceUpdatedAt,
                updatedBy: "windows-host"
            )
            try app.db.inTransaction {
                let seq = try app.db.nextSyncSeq()
                try app.diary.repo.upsertConflict(try copy.with(syncSeq: seq))
            }
            return try XCTUnwrap(app.diary.listConflictReviews(diaryDate: date).first)
        }

        let currentReview = try addReview(date: "2026-12-20", currentText: "手机版本", conflictText: "电脑版本")
        XCTAssertEqual(currentReview.current?.contentMd, "手机版本")
        let keptCurrent = try app.diary.resolveConflict(
            id: currentReview.id,
            choice: .keepCurrent,
            expected: currentReview.currentSnapshot.toExpectedVersion()
        )
        XCTAssertEqual(keptCurrent.diary?.contentMd, "手机版本")
        XCTAssertTrue(keptCurrent.conflict.isResolved)

        let conflictReview = try addReview(date: "2026-12-21", currentText: "手机版本", conflictText: "电脑版本")
        let keptConflict = try app.diary.resolveConflict(
            id: conflictReview.id,
            choice: .keepConflict,
            expected: conflictReview.currentSnapshot.toExpectedVersion()
        )
        XCTAssertEqual(keptConflict.diary?.contentMd, "电脑版本")
        XCTAssertTrue(keptConflict.conflict.isResolved)

        let mergeReview = try addReview(date: "2026-12-22", currentText: "手机版本", conflictText: "电脑版本")
        let merged = try app.diary.resolveConflict(
            id: mergeReview.id,
            choice: .merge(contentMd: "手机版本\n\n电脑版本"),
            expected: mergeReview.currentSnapshot.toExpectedVersion()
        )
        XCTAssertEqual(merged.diary?.contentMd, "手机版本\n\n电脑版本")
        XCTAssertTrue(merged.conflict.isResolved)
    }
}
