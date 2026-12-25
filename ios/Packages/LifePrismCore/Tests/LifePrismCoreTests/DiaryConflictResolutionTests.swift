import DiaryContext
import Foundation
import LifePrismBootstrap
import LifePrismInfra
import LifePrismShared
import SyncContext
import XCTest

private final class DirectPeerTransport: SyncTransportProtocol, @unchecked Sendable {
    let host: AppContainer

    init(host: AppContainer) {
        self.host = host
    }

    func hello() async throws -> SyncHello {
        try SyncHello(
            instanceId: host.instanceId,
            protocolVersion: SyncProtocolConstants.protocolVersion,
            currentSyncSeq: try host.syncStore.currentSyncSeq(),
            serverTimeUtc: formatUtcMicros(host.db.clock.nowUtcMicros()),
            registeredTables: host.syncStore.registeredTables
        )
    }

    func pullChanges(
        clientInstanceId: String,
        sinceSeq: Int64,
        upperSeq: Int64?,
        maxBytes: Int?
    ) async throws -> SyncChangesPage {
        try host.syncStore.getChangesPage(
            sinceSeq: sinceSeq,
            targetPeerId: clientInstanceId,
            upperSeq: upperSeq,
            maxBytes: maxBytes ?? SyncProtocolConstants.defaultChangesPageBytes
        )
    }

    func pushChanges(_ batch: SyncChangesBatch) async throws -> PushAck {
        let res = try host.syncStore.applyBatch(batch, advancePullCursor: false)
        return PushAck(
            hostInstanceId: host.instanceId,
            ackedClientSeq: batch.maxSeq,
            mutated: Int64(res.mutated),
            hostCurrentSeq: res.localSyncSeq,
            requiresRepull: res.generatedLocalMerges > 0
        )
    }

    func missingBlobs(_ sha256List: [String]) async throws -> [String] { [] }
    func downloadBlobChunk(sha256: String, offset: Int64, length: Int) async throws -> BlobChunk? { nil }
    func blobUploadOffset(sha256: String) async throws -> Int64 { 0 }
    func uploadBlobChunk(sha256: String, offset: Int64, data: Data) async throws -> Int64 { 0 }
    func finalizeBlobUpload(sha256: String) async throws {}
}

final class DiaryConflictResolutionTests: XCTestCase {
    private func makeTempContainer(prefix: String = "ios") throws -> (AppContainer, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lifeprism-conflict-\(UUID().uuidString)", isDirectory: true)
        let app = try AppContainer(
            paths: try LifePrismDataPaths(rootURL: root, excludeFromBackup: false),
            devicePrefix: prefix,
            runRecovery: false
        )
        return (app, root)
    }

    private func insertConflictCopy(
        in app: AppContainer,
        date: String,
        contentMd: String,
        sourceDevice: String = "windows-host",
        sourceUpdatedAt: String = "2026-12-20T10:01:00.000000Z"
    ) throws -> DiaryConflictCopy {
        let copy = try DiaryConflictCopy(
            id: deterministicConflictId(
                diaryDate: date,
                contentHash: sha256Hex(contentMd),
                sourceDevice: sourceDevice,
                sourceUpdatedAt: sourceUpdatedAt
            ),
            diaryDate: date,
            contentMd: contentMd,
            contentHash: sha256Hex(contentMd),
            sourceDevice: sourceDevice,
            sourceUpdatedAt: sourceUpdatedAt,
            resolvedAt: nil,
            createdAt: sourceUpdatedAt,
            updatedAt: sourceUpdatedAt,
            updatedBy: sourceDevice
        )
        try app.db.inTransaction {
            let seq = try app.db.nextSyncSeq()
            try app.diary.repo.upsertConflict(try copy.with(syncSeq: seq))
        }
        return copy
    }

    func testConflictReviewCanChooseCurrentConflictOrMergedContent() throws {
        let (app, root) = try makeTempContainer()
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
            _ = try insertConflictCopy(in: app, date: date, contentMd: conflictText)
            return try XCTUnwrap(app.diary.listConflictReviews(diaryDate: date).first)
        }

        let currentReview = try addReview(date: "2026-12-20", currentText: "手机版本", conflictText: "电脑版本")
        XCTAssertEqual(currentReview.current?.contentMd, "手机版本")
        let keptCurrent = try app.diary.resolveConflict(
            id: currentReview.id,
            choice: .keepCurrent,
            expected: try currentReview.currentSnapshot.toExpectedVersion()
        )
        XCTAssertEqual(keptCurrent.diary?.contentMd, "手机版本")
        XCTAssertTrue(keptCurrent.conflict.isResolved)

        let conflictReview = try addReview(date: "2026-12-21", currentText: "手机版本", conflictText: "电脑版本")
        let keptConflict = try app.diary.resolveConflict(
            id: conflictReview.id,
            choice: .keepConflict,
            expected: try conflictReview.currentSnapshot.toExpectedVersion()
        )
        XCTAssertEqual(keptConflict.diary?.contentMd, "电脑版本")
        XCTAssertTrue(keptConflict.conflict.isResolved)

        let mergeReview = try addReview(date: "2026-12-22", currentText: "手机版本", conflictText: "电脑版本")
        let merged = try app.diary.resolveConflict(
            id: mergeReview.id,
            choice: .merge(contentMd: "手机版本\n\n电脑版本"),
            expected: try mergeReview.currentSnapshot.toExpectedVersion()
        )
        XCTAssertEqual(merged.diary?.contentMd, "手机版本\n\n电脑版本")
        XCTAssertTrue(merged.conflict.isResolved)
    }

    func testResolveConflictRejectsStaleVersionAtomically() throws {
        let (app, root) = try makeTempContainer()
        defer {
            app.close()
            try? FileManager.default.removeItem(at: root)
        }

        let initial = try app.diary.saveDiary(
            date: "2026-12-25",
            contentMd: "初始版本",
            expected: try ExpectedVersion.absent(instanceId: app.instanceId)
        )
        _ = try insertConflictCopy(in: app, date: "2026-12-25", contentMd: "冲突副本")
        let staleReview = try XCTUnwrap(app.diary.listConflictReviews(diaryDate: "2026-12-25").first)

        // Advance the main diary behind the review's back.
        _ = try app.diary.saveDiary(
            date: "2026-12-25",
            contentMd: "后台更新后的新正文",
            expected: try ExpectedVersion.active(instanceId: app.instanceId, syncSeq: initial.syncSeq)
        )

        XCTAssertThrowsError(
            try app.diary.resolveConflict(
                id: staleReview.id,
                choice: .keepConflict,
                expected: try staleReview.currentSnapshot.toExpectedVersion()
            )
        ) { error in
            guard case SyncCoreError.staleVersion(let ctx) = error else {
                return XCTFail("Expected staleVersion error, got \(error)")
            }
            XCTAssertEqual(ctx.code, .staleVersion)
            XCTAssertEqual(ctx.latestDiary?.contentMd, "后台更新后的新正文")
        }

        // Neither the main diary nor the conflict copy should have been mutated.
        XCTAssertEqual(try app.diary.getDiary(date: "2026-12-25")?.contentMd, "后台更新后的新正文")
        let stillUnresolved = try app.diary.listConflicts(diaryDate: "2026-12-25", includeResolved: false)
        XCTAssertEqual(stillUnresolved.count, 1)
    }

    func testConflictReviewAndResolutionWhenCurrentDiaryIsDeletedOrAbsent() throws {
        let (app, root) = try makeTempContainer()
        defer {
            app.close()
            try? FileManager.default.removeItem(at: root)
        }

        // 1. Deleted main diary: review.current must be nil (not the tombstone), and both choices work.
        let saved = try app.diary.saveDiary(
            date: "2026-12-22",
            contentMd: "将被删除的正文",
            expected: try ExpectedVersion.absent(instanceId: app.instanceId)
        )
        _ = try app.diary.deleteDiary(
            date: "2026-12-22",
            expected: try ExpectedVersion.active(instanceId: app.instanceId, syncSeq: saved.syncSeq)
        )
        _ = try insertConflictCopy(in: app, date: "2026-12-22", contentMd: "冲突里保存的正文")

        let deletedReview = try XCTUnwrap(app.diary.listConflictReviews(diaryDate: "2026-12-22").first)
        XCTAssertNil(deletedReview.current)
        XCTAssertEqual(deletedReview.currentSnapshot.state, .deleted)

        let restored = try app.diary.resolveConflict(
            id: deletedReview.id,
            choice: .keepConflict,
            expected: try deletedReview.currentSnapshot.toExpectedVersion()
        )
        XCTAssertEqual(restored.diary?.contentMd, "冲突里保存的正文")
        XCTAssertTrue(restored.conflict.isResolved)
        XCTAssertEqual(try app.diary.getDiary(date: "2026-12-22")?.contentMd, "冲突里保存的正文")

        // 2. Keep deleted state explicitly on another day.
        let saved2 = try app.diary.saveDiary(
            date: "2026-12-23",
            contentMd: "原文",
            expected: try ExpectedVersion.absent(instanceId: app.instanceId)
        )
        _ = try app.diary.deleteDiary(
            date: "2026-12-23",
            expected: try ExpectedVersion.active(instanceId: app.instanceId, syncSeq: saved2.syncSeq)
        )
        _ = try insertConflictCopy(in: app, date: "2026-12-23", contentMd: "另一份副本")
        let deletedReview2 = try XCTUnwrap(app.diary.listConflictReviews(diaryDate: "2026-12-23").first)
        let keptDeleted = try app.diary.resolveConflict(
            id: deletedReview2.id,
            choice: .keepCurrent,
            expected: try deletedReview2.currentSnapshot.toExpectedVersion()
        )
        XCTAssertNil(keptDeleted.diary)
        XCTAssertTrue(keptDeleted.conflict.isResolved)
        XCTAssertNil(try app.diary.getDiary(date: "2026-12-23"))
    }

    func testResolvingAlreadyResolvedConflictIsIdempotentAndDoesNotOverwriteDiary() throws {
        let (app, root) = try makeTempContainer()
        defer {
            app.close()
            try? FileManager.default.removeItem(at: root)
        }

        let entry = try app.diary.saveDiary(
            date: "2026-12-24",
            contentMd: "当前正文",
            expected: try ExpectedVersion.absent(instanceId: app.instanceId)
        )
        _ = try insertConflictCopy(in: app, date: "2026-12-24", contentMd: "旧冲突正文")
        let review = try XCTUnwrap(app.diary.listConflictReviews(diaryDate: "2026-12-24").first)

        _ = try app.diary.resolveConflict(
            id: review.id,
            choice: .keepCurrent,
            expected: try review.currentSnapshot.toExpectedVersion()
        )
        let newer = try app.diary.saveDiary(
            date: "2026-12-24",
            contentMd: "解决后又新写的内容",
            expected: try ExpectedVersion.active(instanceId: app.instanceId, syncSeq: entry.syncSeq)
        )

        // Calling resolveConflict again with .keepConflict must NOT overwrite the newer diary.
        let second = try app.diary.resolveConflict(
            id: review.id,
            choice: .keepConflict,
            expected: try ExpectedVersion.active(instanceId: app.instanceId, syncSeq: newer.syncSeq)
        )
        XCTAssertTrue(second.conflict.isResolved)
        XCTAssertEqual(second.diary?.contentMd, "解决后又新写的内容")
        XCTAssertEqual(try app.diary.getDiary(date: "2026-12-24")?.contentMd, "解决后又新写的内容")
    }

    func testResolvedConflictConvergesBidirectionallyWithoutSpawningNewConflict() async throws {
        let (iosApp, iosRoot) = try makeTempContainer(prefix: "ios")
        let (winApp, winRoot) = try makeTempContainer(prefix: "win")
        defer {
            iosApp.close()
            winApp.close()
            try? FileManager.default.removeItem(at: iosRoot)
            try? FileManager.default.removeItem(at: winRoot)
        }

        // Concurrent edits on the same date on both devices before first sync.
        _ = try iosApp.diary.saveDiary(
            date: "2026-12-25",
            contentMd: "手机端写的版本",
            expected: try ExpectedVersion.absent(instanceId: iosApp.instanceId)
        )
        _ = try winApp.diary.saveDiary(
            date: "2026-12-25",
            contentMd: "电脑端写的版本",
            expected: try ExpectedVersion.absent(instanceId: winApp.instanceId)
        )

        let transport = DirectPeerTransport(host: winApp)
        _ = try await iosApp.syncEngine.syncWith(
            transport: transport,
            expectedPeerInstanceId: winApp.instanceId,
            maxRounds: 4,
            syncBlobs: false
        )

        let iosReviews = try iosApp.diary.listConflictReviews(diaryDate: "2026-12-25")
        XCTAssertEqual(iosReviews.count, 1)
        let review = try XCTUnwrap(iosReviews.first)

        // Resolve on iOS by merging both versions.
        let merged = try iosApp.diary.resolveConflict(
            id: review.id,
            choice: .merge(contentMd: "合并后的最终正文"),
            expected: try review.currentSnapshot.toExpectedVersion()
        )
        XCTAssertEqual(merged.diary?.contentMd, "合并后的最终正文")
        XCTAssertTrue(merged.conflict.isResolved)

        // Sync again: Windows must adopt the merged diary and mark the conflict resolved with zero new conflicts.
        let secondSync = try await iosApp.syncEngine.syncWith(
            transport: transport,
            expectedPeerInstanceId: winApp.instanceId,
            maxRounds: 4,
            syncBlobs: false
        )
        XCTAssertTrue(secondSync.converged)
        XCTAssertEqual(try winApp.diary.getDiary(date: "2026-12-25")?.contentMd, "合并后的最终正文")
        XCTAssertEqual(try iosApp.diary.listConflicts(diaryDate: "2026-12-25", includeResolved: false).count, 0)
        XCTAssertEqual(try winApp.diary.listConflicts(diaryDate: "2026-12-25", includeResolved: false).count, 0)
    }

    func testDiaryConflictDiffPreviewMultilineSingleLineDeletedAbsentAndIdentical() {
        // 1. Multi-line diff starting at line 12: anchors at line 11 (10 identical lines collapsed).
        let shared = (1...11).map { "第 \($0) 行相同内容" }
        let currentDoc = (shared + ["第 12 行电脑版本", "第 13 行", "第 14 行", "第 15 行", "第 16 行", "第 17 行", "第 18 行"]).joined(separator: "\n")
        let conflictDoc = (shared + ["第 12 行手机版本", "第 13 行手机"]).joined(separator: "\n")

        let multi = buildDiaryConflictDiffPreview(
            currentState: .active,
            currentContentMd: currentDoc,
            conflictContentMd: conflictDoc,
            maxPreviewLines: 6
        )
        XCTAssertEqual(multi.kind, .lineDiff(firstMismatchLine: 12))
        XCTAssertEqual(multi.caption, "第 12 行起有差异")
        XCTAssertEqual(multi.currentSide?.collapsedPrefixLines, 10)
        XCTAssertEqual(multi.currentSide?.prefixNote, "前 10 行相同")
        XCTAssertEqual(multi.currentSide?.previewLines.first?.lineNumber, 11)
        XCTAssertEqual(multi.currentSide?.previewLines.first?.isMismatch, false)
        XCTAssertEqual(multi.currentSide?.previewLines[1].lineNumber, 12)
        XCTAssertEqual(multi.currentSide?.previewLines[1].isMismatch, true)
        XCTAssertEqual(multi.currentSide?.collapsedSuffixLines, 2)
        XCTAssertEqual(multi.currentSide?.suffixNote, "还有 2 行")
        XCTAssertEqual(multi.currentSide?.isTruncated, true)
        XCTAssertEqual(multi.conflictSide.collapsedPrefixLines, 10)
        XCTAssertEqual(multi.conflictSide.collapsedSuffixLines, 0)

        // 2. Single long paragraph (>100 chars): character-level anchor around mismatch.
        let prefix = String(repeating: "甲", count: 90)
        let single = buildDiaryConflictDiffPreview(
            currentState: .active,
            currentContentMd: prefix + "电脑结尾内容说明",
            conflictContentMd: prefix + "手机结尾不同文本"
        )
        XCTAssertEqual(single.kind, .singleLineDiff(firstMismatchCharOffset: 90))
        XCTAssertEqual(single.caption, "正文内容有差异")
        XCTAssertEqual(single.currentSide?.isTruncated, true)
        XCTAssertTrue(single.currentSide?.previewLines.first?.text.hasPrefix("…") == true)
        XCTAssertTrue(single.currentSide?.previewLines.first?.text.contains("电脑结尾内容说明") == true)
        XCTAssertTrue(single.conflictSide.previewLines.first?.text.contains("手机结尾不同文本") == true)

        // 3. Deleted main diary.
        let deleted = buildDiaryConflictDiffPreview(
            currentState: .deleted,
            currentContentMd: nil,
            conflictContentMd: "保留的正文"
        )
        XCTAssertEqual(deleted.kind, .currentDeleted)
        XCTAssertEqual(deleted.caption, "当前日记已删除")
        XCTAssertNil(deleted.currentSide)
        XCTAssertEqual(deleted.conflictSide.fullLines.first?.text, "保留的正文")

        // 4. Absent main diary.
        let absent = buildDiaryConflictDiffPreview(
            currentState: .absent,
            currentContentMd: nil,
            conflictContentMd: "副本正文"
        )
        XCTAssertEqual(absent.kind, .currentAbsent)
        XCTAssertNil(absent.currentSide)

        // 5. Identical contents.
        let identical = buildDiaryConflictDiffPreview(
            currentState: .active,
            currentContentMd: "一样\r\n两行",
            conflictContentMd: "一样\n两行"
        )
        XCTAssertEqual(identical.kind, .identical)
        XCTAssertEqual(identical.caption, "两版正文一致")
        XCTAssertEqual(identical.currentSide?.previewLines.allSatisfy { !$0.isMismatch }, true)
    }
}
