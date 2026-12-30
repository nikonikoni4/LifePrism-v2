import ActivityContext
import ChatContext
import DiaryContext
import Foundation
import LifePrismAdapters
import LifePrismBootstrap
import LifePrismInfra
import LifePrismShared
import MediaContext
import MoodContext
import RecordsContext
import ReportContext
import SyncContext
import TimeBlocksContext
import ValuesContext
import XCTest

private final class MutableClock: SyncClock, @unchecked Sendable {
    private let lock = NSLock()
    private var currentUs: Int64

    init(startIso: String = "2026-12-10T10:00:00.000000Z") throws {
        self.currentUs = try parseUtcMicros(startIso)
    }

    func nowUtcMicros() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return currentUs
    }

    func advance(seconds: Int64) {
        lock.lock()
        defer { lock.unlock() }
        currentUs += seconds * 1_000_000
    }
}

/// In-memory SyncTransportProtocol directly backed by a simulated peer AppContainer.
private final class InMemoryPeerTransport: SyncTransportProtocol, @unchecked Sendable {
    private let host: AppContainer
    private let lock = NSLock()
    private var failDownloadAtCall: Int?
    private var failPullAtCall: Int?
    private var mutateUpperSeqAtPullCall: Int?
    private var forceFalseEof: Bool
    private var protocolVersionOverride: Int64?
    private var helloSeqOverride: Int64?
    private var pullHardLimitBytes: Int
    private var afterFirstPullHook: (@Sendable () throws -> Void)?
    private var forceStalledHasMore: Bool
    private var partialAckDelta: Int64
    private var underMutatedExtra: Int64
    private var firstPushRequiresRepull: Bool
    private var downloadCalls = 0
    private var pullCalls = 0
    private var pushBatchCalls = 0
    private var recordedPullSinceSeqs: [Int64] = []

    init(
        host: AppContainer,
        failDownloadAtCall: Int? = nil,
        failPullAtCall: Int? = nil,
        mutateUpperSeqAtPullCall: Int? = nil,
        forceFalseEof: Bool = false,
        protocolVersionOverride: Int64? = nil,
        helloSeqOverride: Int64? = nil,
        pullHardLimitBytes: Int = SyncProtocolConstants.maxChangesPayloadBytes,
        afterFirstPullHook: (@Sendable () throws -> Void)? = nil,
        forceStalledHasMore: Bool = false,
        partialAckDelta: Int64 = 0,
        underMutatedExtra: Int64 = 0,
        firstPushRequiresRepull: Bool = false
    ) {
        self.host = host
        self.failDownloadAtCall = failDownloadAtCall
        self.failPullAtCall = failPullAtCall
        self.mutateUpperSeqAtPullCall = mutateUpperSeqAtPullCall
        self.forceFalseEof = forceFalseEof
        self.protocolVersionOverride = protocolVersionOverride
        self.helloSeqOverride = helloSeqOverride
        self.pullHardLimitBytes = pullHardLimitBytes
        self.afterFirstPullHook = afterFirstPullHook
        self.forceStalledHasMore = forceStalledHasMore
        self.partialAckDelta = partialAckDelta
        self.underMutatedExtra = underMutatedExtra
        self.firstPushRequiresRepull = firstPushRequiresRepull
    }

    private func nextDownloadShouldFail() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        downloadCalls += 1
        return failDownloadAtCall == downloadCalls
    }

    private func recordPullCall(sinceSeq: Int64) -> Int {
        lock.lock()
        defer { lock.unlock() }
        pullCalls += 1
        recordedPullSinceSeqs.append(sinceSeq)
        return pullCalls
    }

    private func recordPushBatch() -> Int {
        lock.lock()
        defer { lock.unlock() }
        pushBatchCalls += 1
        return pushBatchCalls
    }

    func getRecordedPullSinceSeqs() -> [Int64] {
        lock.lock()
        defer { lock.unlock() }
        return recordedPullSinceSeqs
    }

    func getPushBatchCalls() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return pushBatchCalls
    }

    func hello() async throws -> SyncHello {
        try SyncHello(
            instanceId: host.instanceId,
            protocolVersion: protocolVersionOverride ?? SyncProtocolConstants.protocolVersion,
            currentSyncSeq: helloSeqOverride ?? (try host.syncStore.currentSyncSeq()),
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
        let callNum = recordPullCall(sinceSeq: sinceSeq)
        if failPullAtCall == callNum {
            throw SyncCoreError.network(statusCode: nil, code: "WIFI_DROP", detail: "Simulated mid-pull drop")
        }
        let effectiveMax = maxBytes ?? SyncProtocolConstants.defaultChangesPageBytes
        var page = try host.syncStore.getChangesPage(
            sinceSeq: sinceSeq,
            targetPeerId: clientInstanceId,
            upperSeq: upperSeq,
            maxBytes: effectiveMax,
            hardLimitBytes: pullHardLimitBytes,
            publishRole: .windowsPrimary
        )
        if callNum == 1, let hook = afterFirstPullHook {
            try hook()
        }
        if mutateUpperSeqAtPullCall == callNum {
            page = try SyncChangesPage(
                batch: page.batch,
                upperSeq: page.upperSeq + 1,
                currentSeq: page.currentSeq + 1,
                hasMore: page.hasMore
            )
        }
        if forceStalledHasMore, let firstRow = page.batch.tables["diary"]?.first {
            let stalledRow = try firstRow.with(syncSeq: sinceSeq)
            let stalledBatch = try SyncChangesBatch(
                fromInstanceId: host.instanceId,
                maxSeq: sinceSeq,
                tables: ["diary": [stalledRow]]
            )
            return try SyncChangesPage(
                batch: stalledBatch,
                upperSeq: page.upperSeq,
                currentSeq: page.currentSeq,
                hasMore: true
            )
        }
        return page
    }

    func pushChanges(_ batch: SyncChangesBatch) async throws -> PushAck {
        let callNum = recordPushBatch()
        let pushCtx = try SyncApplyContext.forLanPush(
            peerInstanceId: batch.fromInstanceId,
            trustedRole: .mobileClient,
            creationProofs: batch.creationProofs,
            dependencyHints: batch.dependencyHints
        )
        let res = try host.syncStore.applyBatch(
            batch,
            advancePullCursor: false,
            applyContext: pushCtx
        )
        let acked = max(0, batch.maxSeq - partialAckDelta)
        let mutated = Int64(res.mutated) + underMutatedExtra
        let repull = firstPushRequiresRepull ? (callNum == 1) : (res.generatedLocalMerges > 0)
        return PushAck(
            hostInstanceId: host.instanceId,
            ackedClientSeq: acked,
            mutated: mutated,
            hostCurrentSeq: res.localSyncSeq,
            requiresRepull: repull
        )
    }

    func missingBlobs(_ sha256List: [String]) async throws -> [String] {
        let active = try host.syncStore.activeBlobSizes()
        let referenced = sha256List.filter { active[$0] != nil }
        return try host.syncBlobs.missingFrom(referenced)
    }

    func downloadBlobChunk(sha256: String, offset: Int64, length: Int) async throws -> BlobChunk? {
        if nextDownloadShouldFail() {
            throw SyncCoreError.network(statusCode: nil, code: "WIFI_DROP", detail: "Simulated LAN drop")
        }
        guard let totalSize = try host.syncBlobs.statSize(sha256),
              let data = try host.syncBlobs.readChunk(sha256, offset: offset, length: length)
        else { return nil }
        let isEof = forceFalseEof ? false : (offset + Int64(data.count) == totalSize)
        return BlobChunk(
            sha256: sha256,
            offset: offset,
            totalSize: totalSize,
            data: data,
            eof: isEof
        )
    }

    func blobUploadOffset(sha256: String) async throws -> Int64 {
        if let size = try host.syncBlobs.statSize(sha256) {
            return size
        }
        return try host.syncBlobs.partialSize(sha256)
    }

    func uploadBlobChunk(sha256: String, offset: Int64, data: Data) async throws -> Int64 {
        let sizes = try host.syncStore.activeBlobSizes()[sha256] ?? []
        guard sizes.count == 1, let expected = sizes.first else {
            throw SyncCoreError.validation(code: "UNREFERENCED_BLOB", detail: "Unreferenced blob")
        }
        return try host.syncBlobs.writeChunk(sha256, offset: offset, data: data, expectedTotalSize: expected)
    }

    func finalizeBlobUpload(sha256: String) async throws {
        let sizes = try host.syncStore.activeBlobSizes()[sha256] ?? []
        guard sizes.count == 1, let expected = sizes.first else {
            throw SyncCoreError.validation(code: "UNREFERENCED_BLOB", detail: "Unreferenced blob")
        }
        _ = try host.syncBlobs.finalizePartial(sha256, expectedTotalSize: expected)
    }
}

final class SyncEngineAndAllContextsTests: XCTestCase {
    func testCompletionRequiresConvergenceAndNoMissingBlobs() {
        func summary(converged: Bool, missing: Int) -> SyncSummary {
            SyncSummary(
                peerInstanceId: "peer", rounds: 1, pulledRows: 1, localMutated: 1,
                pushedRows: 0, remoteMutated: 0, blobsDownloaded: 0, blobsUploaded: 0,
                bytesDownloaded: 0, bytesUploaded: 0, blobsSkippedMissing: missing,
                converged: converged
            )
        }
        XCTAssertTrue(summary(converged: true, missing: 0).isComplete)
        XCTAssertFalse(summary(converged: false, missing: 0).isComplete)
        let incomplete = summary(converged: true, missing: 1)
        XCTAssertTrue(incomplete.converged)
        XCTAssertFalse(incomplete.isComplete)
    }

    private func makeNode(
        prefix: String,
        clock: MutableClock,
        blobChunkBytes: Int = SyncProtocolConstants.defaultBlobChunkBytes,
        pullPageMaxBytes: Int = SyncProtocolConstants.defaultChangesPageBytes,
        pushBatchMaxBytes: Int = SyncProtocolConstants.defaultPushBatchMaxBytes,
        maxPullPagesPerRound: Int = SyncProtocolConstants.maxPullPagesPerRound,
        maxPushPagesPerRound: Int = SyncProtocolConstants.maxPushPagesPerRound
    ) throws -> (URL, AppContainer) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lifeprism-core-test-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        let paths = try LifePrismDataPaths(rootURL: dir, excludeFromBackup: false)
        let container = try AppContainer(
            paths: paths,
            devicePrefix: prefix,
            clock: clock,
            blobChunkBytes: blobChunkBytes,
            pullPageMaxBytes: pullPageMaxBytes,
            pushBatchMaxBytes: pushBatchMaxBytes,
            maxPullPagesPerRound: maxPullPagesPerRound,
            maxPushPagesPerRound: maxPushPagesPerRound,
            credentialStore: InMemoryCredentialStore(),
            runRecovery: false
        )
        return (dir, container)
    }

    func testChatPhotoReferencesSurviveInterruptedSyncAndSharedContentDeletion() async throws {
        let clock = try MutableClock()
        let (hostDir, host) = try makeNode(prefix: "win", clock: clock, blobChunkBytes: 64)
        let (peerDir, peer) = try makeNode(prefix: "ios", clock: clock, blobChunkBytes: 64)
        defer {
            host.close()
            peer.close()
            try? FileManager.default.removeItem(at: hostDir)
            try? FileManager.default.removeItem(at: peerDir)
        }
        let sid = try host.chat.createSession(name: "图片").sessionId
        let data = Data(repeating: 74, count: 512)
        let scope = sha256Hex("openai\nhttps://api.example.com/v1\nfake")
        let photo = try host.media.attachBytes(ownerType: "chat", ownerId: sid, data: data,
                                               mediaKind: .image, ext: "jpg", mimeType: "image/jpeg")
        try host.chat.appendCompletedTurn(sessionId: sid, question: "图", answer: "好",
                                          imageIds: [photo.id], imageScope: scope)
        do {
            _ = try await peer.syncEngine.syncWith(transport: InMemoryPeerTransport(host: host, failDownloadAtCall: 2),
                                                   maxRounds: 4, syncBlobs: true)
            XCTFail("Should simulate an interrupted download")
        } catch let error as SyncCoreError { XCTAssertEqual(error.code, "WIFI_DROP") }
        let link = InMemoryPeerTransport(host: host)
        _ = try await peer.syncEngine.syncWith(transport: link, maxRounds: 4, syncBlobs: true)
        XCTAssertEqual(try peer.chat.getHistory(sessionId: sid).first?.imageIds, [photo.id])
        XCTAssertEqual(try peer.chat.image(id: photo.id, session: sid), data)
        clock.advance(seconds: 2)
        let copy = try peer.media.attachBytes(ownerType: "chat", ownerId: defaultChatSessionId, data: data,
                                              mediaKind: .image, ext: "jpg", mimeType: "image/jpeg")
        try peer.chat.appendCompletedTurn(question: "同一张图", answer: "好", imageIds: [copy.id], imageScope: scope)
        try peer.chat.deleteSession(sessionId: sid)
        _ = try await peer.syncEngine.syncWith(transport: link, maxRounds: 4, syncBlobs: true)
        XCTAssertTrue(try host.chat.getHistory(sessionId: sid).isEmpty)
        XCTAssertNil(try host.chat.image(id: photo.id, session: sid))
        XCTAssertEqual(try host.chat.image(id: copy.id, session: defaultChatSessionId), data)
        XCTAssertEqual(try host.chat.getHistory(sessionId: defaultChatSessionId).last?.imageIds, [copy.id])
    }

    func testConcurrentAgentDocumentsKeepBothVersionsWithoutPropagatingPermissions() async throws {
        let clock = try MutableClock()
        let (a, win) = try makeNode(prefix: "win", clock: clock)
        let (b, ios) = try makeNode(prefix: "ios", clock: clock)
        defer {
            win.close()
            ios.close()
            try? FileManager.default.removeItem(at: a)
            try? FileManager.default.removeItem(at: b)
        }
        let first = win.agentTools.documents, second = ios.agentTools.documents
        let base = try first.save("个人偏好\r\n先给结论", expected: 0)
        let link = InMemoryPeerTransport(host: win)
        _ = try await ios.syncEngine.syncWith(transport: link, maxRounds: 5, syncBlobs: true)
        let local = try second.current()
        XCTAssertEqual(local.text, "个人偏好\n先给结论")
        XCTAssertThrowsError(try second.save("旧草稿", expected: 0))
        try second.save("手机离线改动", expected: local.revision)
        clock.advance(seconds: 2)
        try first.save("电脑离线改动", expected: base.revision)
        _ = try await ios.syncEngine.syncWith(transport: link, maxRounds: 5, syncBlobs: true)
        XCTAssertEqual(try first.current().text, "电脑离线改动")
        XCTAssertEqual(try second.current().text, "电脑离线改动")
        XCTAssertEqual(try first.conflicts().map(\.text), ["手机离线改动"])
        XCTAssertEqual(try second.conflicts().map(\.text), ["手机离线改动"])
        var modes = AgentTools.defaults
        modes["agents"] = .off
        try ios.agentTools.setAccess(modes)
        try second.save("新的约定", expected: second.current().revision)
        _ = try await ios.syncEngine.syncWith(transport: link, maxRounds: 5, syncBlobs: true)
        XCTAssertEqual(try ios.agentTools.reminder(session: "default"), "")
        XCTAssertEqual(try win.agentTools.reminder(session: "default"), "新的约定")
        XCTAssertEqual(try first.conflicts().count, 1)
    }

    func testAllTablesBidirectionalSyncIncludingChatAndOutOfOrderActivity() async throws {
        let clock = try MutableClock(startIso: "2026-12-20T08:00:00.000000Z")
        let (winDir, win) = try makeNode(prefix: "win", clock: clock, blobChunkBytes: 64)
        let (iosDir, ios) = try makeNode(prefix: "ios", clock: clock, blobChunkBytes: 64)
        defer {
            win.close()
            ios.close()
            try? FileManager.default.removeItem(at: winDir)
            try? FileManager.default.removeItem(at: iosDir)
        }

        // 1. Diary + Media on both sides
        try win.diary.saveDiary(date: "2026-12-20", contentMd: "Win diary", expected: try ExpectedVersion.absent(instanceId: win.instanceId))
        clock.advance(seconds: 5)
        try ios.diary.saveDiary(date: "2026-12-20", contentMd: "iOS newer diary", expected: try ExpectedVersion.absent(instanceId: ios.instanceId))
        let imgData = Data(repeating: 0xAB, count: 160)
        let att = try ios.media.attachBytes(ownerType: "diary", ownerId: "2026-12-20", data: imgData, mediaKind: .image, ext: "jpg", mimeType: "image/jpeg")

        // 2. Mood entries + lexicon on iOS (presets already deterministic!)
        _ = try ios.mood.listWords(seedDefaults: true)
        _ = try ios.mood.listFactors(seedDefaults: true)
        let customWord = try ios.mood.createWord(name: "笃定", icon: "Compass", color: "#2b4c6f", suggestedScore: 80)
        _ = try ios.mood.createEntry(score: 85, moodWords: ["宁静", customWord.name], factors: ["健康", "工作"], content: "专注而轻松")

        // 3. Values + Commitments + TimeBlocks on iOS
        _ = try ios.values.getUniverse(seedDefaults: true)
        let newVal = try ios.values.createValue(keyword: "好奇", english: "Curiosity", essence: "保持追问", accent: "#2B4C6F")
        _ = try ios.values.createScenario(valueId: newVal.id, kind: .situation, context: "遇到陌生领域", commitment: "先做一个小实验")
        _ = try ios.commitments.createCommitment(content: "23点前放下手机", valueLabel: "健康")
        let iosBlock = try ios.timeBlocks.createBlock(
            content: "晨跑与早餐",
            startedAt: "2026-12-20T06:00:00.000000Z",
            endedAt: "2026-12-20T06:45:00.000000Z",
            color: "#A7F3D0"
        )
        let winBlock = try win.timeBlocks.createBlock(
            content: "深度开发",
            startedAt: "2026-12-20T08:00:00.000000Z",
            endedAt: "2026-12-20T09:30:00.000000Z",
            color: "#bfdbfe"
        )

        // 4. Windows-only Custom Record Type + Activity (labels inserted BEFORE window_activity/categories to verify zero FKs!)
        let ts = formatUtcMicros(clock.nowUtcMicros())
        try win.db.inTransaction {
            let readingType = try CustomRecordType(
                id: "type-reading",
                name: "读书笔记",
                description: "记录书目",
                icon: "BookOpen",
                color: "#2B4C6F",
                sourceKind: .manual,
                archived: false,
                sortOrder: 1,
                fields: [try RecordField(fieldKey: "pages", displayName: "页数", kind: .integer, unit: "页", active: true, highlight: true)],
                createdAt: ts,
                updatedAt: ts,
                updatedBy: win.instanceId,
                syncSeq: try win.db.nextSyncSeq()
            )
            try SqliteRecordsRepository(db: win.db).upsertType(readingType)

            let actRepo = SqliteActivityRepository(db: win.db)
            // Deliberately insert label first -> category -> window_activity!
            try actRepo.upsertLabel(try ActivityLabel(
                id: "act-1", categoryId: "cat-work", subcategoryId: nil, source: .model,
                createdAt: ts, updatedAt: ts, updatedBy: win.instanceId, syncSeq: try win.db.nextSyncSeq()
            ))
            try actRepo.upsertCategory(try ActivityCategory(
                id: "cat-work", parentId: nil, name: "工作", color: "#5B8FF9",
                createdAt: ts, updatedAt: ts, updatedBy: win.instanceId, syncSeq: try win.db.nextSyncSeq()
            ))
            try actRepo.upsertWindowActivity(try WindowActivity(
                id: "act-1", app: "Code.exe", title: "LifePrism",
                startedAt: "2026-12-20T07:00:00.000000Z", endedAt: "2026-12-20T07:45:00.000000Z",
                createdAt: ts, updatedAt: ts, updatedBy: win.instanceId, syncSeq: try win.db.nextSyncSeq()
            ))
        }

        // 5. Bidirectional Chat Session (Turn 1 authored on Windows)
        try win.agentTools.documents.save("本次先给结论", expected: 0)
        _ = try win.chat.appendCompletedTurn(
            sessionId: defaultChatSessionId,
            sessionName: "默认会话",
            question: "早上写了什么代码？",
            answer: "完成了 16 张表契约冻结。"
        )

        // First Sync (with simulated flaky drop mid-blob to test resumption!)
        let flaky = InMemoryPeerTransport(host: win, failDownloadAtCall: 2)
        do {
            _ = try await ios.syncEngine.syncWith(transport: flaky, maxRounds: 4, syncBlobs: true)
            XCTFail("Expected simulated WIFI_DROP")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "WIFI_DROP")
        }

        let healthy = InMemoryPeerTransport(host: win)
        let s1 = try await ios.syncEngine.syncWith(transport: healthy, maxRounds: 4, syncBlobs: true)
        XCTAssertTrue(s1.converged)

        // Verify iOS received ALL Windows tables + chat turn 1 + activity summary!
        XCTAssertEqual(try ios.diary.getDiary(date: "2026-12-20")?.contentMd, "iOS newer diary")
        XCTAssertEqual(try win.diary.getDiary(date: "2026-12-20")?.contentMd, "iOS newer diary")
        XCTAssertEqual(try ios.diary.listConflicts(diaryDate: "2026-12-20").count, 1)
        XCTAssertEqual(try win.mediaBlobs.readBytes(att.sha256), imgData)
        XCTAssertEqual(try win.mood.listEntries().count, 1)
        XCTAssertEqual(try win.commitments.listCommitments().count, 1)
        XCTAssertEqual(try ios.records.listTypes().map(\.id), ["type-reading"])

        let actSummary = try ios.activity.dailySummary(dateString: "2026-12-20", timeZone: TimeZone(secondsFromGMT: 0)!)
        XCTAssertEqual(actSummary.totalSeconds, 2700.0, accuracy: 0.01)
        XCTAssertEqual(actSummary.categories.first?.name, "工作")

        // Verify TimeBlocks synced bidirectionally AND are strictly excluded from ActivityDailySummary
        let utc = TimeZone(secondsFromGMT: 0)!
        let iosDayBlocks = try ios.timeBlocks.listBlocks(dateString: "2026-12-20", timeZone: utc)
        let winDayBlocks = try win.timeBlocks.listBlocks(dateString: "2026-12-20", timeZone: utc)
        XCTAssertEqual(Set(iosDayBlocks.map(\.id)), Set([iosBlock.id, winBlock.id]))
        XCTAssertEqual(Set(winDayBlocks.map(\.id)), Set([iosBlock.id, winBlock.id]))
        XCTAssertEqual(iosDayBlocks.first(where: { $0.id == iosBlock.id })?.color, "#a7f3d0")

        let iosHistory1 = try ios.chat.getHistory(sessionId: defaultChatSessionId)
        XCTAssertEqual(try ios.agentTools.documents.current().text, "本次先给结论")
        XCTAssertEqual(iosHistory1.count, 1)
        XCTAssertEqual(iosHistory1[0].question, "早上写了什么代码？")

        // Now iOS creates a manual custom record AND appends Turn 2 to the SAME synced chat session!
        clock.advance(seconds: 10)
        _ = try ios.records.createManualRecord(
            typeId: "type-reading",
            contentMd: "架构整洁之道",
            fields: ["pages": .int(42)]
        )
        _ = try ios.chat.appendCompletedTurn(
            sessionId: defaultChatSessionId,
            sessionName: "默认会话",
            question: "下午继续做什么？",
            answer: "启动 iOS 核心层测试。"
        )

        let s2 = try await ios.syncEngine.syncWith(transport: healthy, maxRounds: 4, syncBlobs: true)
        XCTAssertTrue(s2.converged)

        // Windows sees BOTH turns with ZERO conflict archive (byte-for-byte fast-forward)!
        let winHistory = try win.chat.getHistory(sessionId: defaultChatSessionId)
        XCTAssertEqual(winHistory.count, 2)
        XCTAssertEqual(winHistory[1].answer, "启动 iOS 核心层测试。")
        let conflictsOnWin = (try? FileManager.default.contentsOfDirectory(at: win.paths.sessionConflictsDirURL, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(conflictsOnWin.isEmpty)

        // Windows sees the manual custom record created on iOS!
        let winRecords = try win.records.listRecords(typeId: "type-reading")
        XCTAssertEqual(winRecords.count, 1)
        XCTAssertEqual(winRecords[0].record.fields["pages"], .int(42))

        // Read-only ReportService aggregates cleanly across all tables
        let dailyReport = try ios.report.dailyOverview(dateString: "2026-12-20", timeZone: TimeZone(secondsFromGMT: 0)!)
        XCTAssertTrue(dailyReport.hasDiary)
        XCTAssertEqual(dailyReport.moodEntryCount, 1)
        XCTAssertEqual(dailyReport.customRecordCount, 1)
        XCTAssertEqual(dailyReport.activeCommitmentCount, 1)
        XCTAssertEqual(dailyReport.computerActivitySeconds, 2700.0, accuracy: 0.01)
    }

    func testOfflineDeletedTypeFallbackPerChildHlcCascadeAndBadChatSnapshotDiscard() async throws {
        let clock = try MutableClock(startIso: "2026-12-20T10:00:00.000000Z")
        let (winDir, win) = try makeNode(prefix: "win", clock: clock)
        let (iosDir, ios) = try makeNode(prefix: "ios", clock: clock)
        defer {
            win.close()
            ios.close()
            try? FileManager.default.removeItem(at: winDir)
            try? FileManager.default.removeItem(at: iosDir)
        }

        // Decision A3: Create type on win -> sync to ios -> win soft-deletes type while ios offline creates manual record
        let ts0 = formatUtcMicros(clock.nowUtcMicros())
        try win.db.inTransaction {
            try SqliteRecordsRepository(db: win.db).upsertType(try CustomRecordType(
                id: "type-temp", name: "临时记录", description: "", icon: "Tag", color: "#2B4C6F",
                sourceKind: .manual, archived: false, sortOrder: 0, fields: [],
                createdAt: ts0, updatedAt: ts0, updatedBy: win.instanceId, syncSeq: try win.db.nextSyncSeq()
            ))
        }
        let tx = InMemoryPeerTransport(host: win)
        _ = try await ios.syncEngine.syncWith(transport: tx, syncBlobs: false)

        clock.advance(seconds: 5)
        let tsDel = formatUtcMicros(clock.nowUtcMicros())
        try win.db.inTransaction {
            let repo = SqliteRecordsRepository(db: win.db)
            let cur = try XCTUnwrap(try repo.fetchType(id: "type-temp"))
            try repo.upsertType(try CustomRecordType(
                id: cur.id, name: cur.name, description: cur.description, icon: cur.icon, color: cur.color,
                sourceKind: cur.sourceKind, archived: cur.archived, sortOrder: cur.sortOrder, fields: cur.fields,
                createdAt: cur.createdAt, updatedAt: tsDel, updatedBy: win.instanceId, deletedAt: tsDel,
                syncSeq: try win.db.nextSyncSeq()
            ))
        }
        let offlineRec = try ios.records.createManualRecord(typeId: "type-temp", contentMd: "离线记录")

        let converged = try await ios.syncEngine.syncWith(transport: tx, syncBlobs: false)
        XCTAssertTrue(converged.converged)

        // Type stays deleted; record is shown under read-only deleted-type fallback (view/delete allowed, edit forbidden)!
        let items = try ios.records.listRecords()
        let item = try XCTUnwrap(items.first { $0.id == offlineRec.id })
        XCTAssertTrue(item.isDeletedTypeFallback)
        XCTAssertFalse(item.canEdit)
        XCTAssertTrue(item.canDelete)
        XCTAssertThrowsError(try ios.records.updateManualRecord(id: offlineRec.id, contentMd: "blocked")) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "RECORD_TYPE_DELETED")
        }
        let del = try ios.records.deleteManualRecord(id: offlineRec.id)
        XCTAssertTrue(del.deleted)

        // ValuesService.deleteValue per-child HLC cascade: child scenario has updated_at ahead of wall clock!
        let val = try ios.values.createValue(keyword: "测试价值")
        let futureTs = "2026-12-20T12:00:00.000000Z"
        try ios.db.inTransaction {
            let sc = try ValueScenario(
                id: "sc-future-1", valueId: val.id, kind: .situation,
                context: "未来场景", commitment: "保持准确", practice: "", quadrant: 0, sortOrder: 0,
                createdAt: futureTs, updatedAt: futureTs, updatedBy: ios.instanceId, syncSeq: try ios.db.nextSyncSeq()
            )
            try SqliteValuesRepository(db: ios.db).upsertScenario(sc)
        }
        XCTAssertTrue(try ios.values.deleteValue(id: val.id))
        let deletedChild = try XCTUnwrap(try SqliteValuesRepository(db: ios.db).fetchScenario(id: "sc-future-1"))
        XCTAssertTrue(deletedChild.isDeleted)
        XCTAssertTrue(utf8LessThan(futureTs, deletedChild.updatedAt), "Child tombstone HLC must strictly advance past child.updatedAt")

        // Bad chat snapshot: passes SHA-256 but fails JSONL validation -> RoutedSyncBlobStore discards uninstalled snapshot!
        let badBytes = Data("{\"type\":\"meta_data\",\"format_version\":999}\n".utf8)
        let badSha = sha256Hex(badBytes)
        let badTrace = randomLowercaseUUIDv4()
        let badTs = formatUtcMicros(clock.nowUtcMicros())
        try ios.db.inTransaction {
            let manifestRow = try SyncRow(
                table: "chat_session_files",
                pk: randomLowercaseUUIDv4(),
                payload: [
                    ("format_version", .int(1)),
                    ("sha256", .string(badSha)),
                    ("size_bytes", .int(Int64(badBytes.count))),
                    ("trace_id", .string(badTrace)),
                ],
                createdAt: badTs,
                updatedAt: badTs,
                updatedBy: win.instanceId,
                syncSeq: try ios.db.nextSyncSeq()
            )
            try ChatSessionSyncAdapter.saveManifest(db: ios.db, row: manifestRow)
        }
        _ = try ios.syncBlobs.writeChunk(badSha, offset: 0, data: badBytes, expectedTotalSize: Int64(badBytes.count))
        XCTAssertThrowsError(try ios.syncBlobs.finalizePartial(badSha, expectedTotalSize: Int64(badBytes.count))) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "INVALID_SESSION_JSONL")
        }
        // Snapshot must have been discarded (not stuck as a zombie file)!
        XCTAssertFalse(try ios.syncBlobs.hasVerified(badSha, expectedSize: Int64(badBytes.count)))
    }

    func testOccDiaryLifecyclePaginationSecurityAndBonjourGuards() async throws {
        let clock = try MutableClock()
        let (winDir, win) = try makeNode(prefix: "win", clock: clock, pullPageMaxBytes: 900, pushBatchMaxBytes: 900)
        let (iosDir, ios) = try makeNode(prefix: "ios", clock: clock, pullPageMaxBytes: 900, pushBatchMaxBytes: 900)
        defer {
            win.close()
            ios.close()
            try? FileManager.default.removeItem(at: winDir)
            try? FileManager.default.removeItem(at: iosDir)
        }

        // OCC lifecycle + StaleVersionContext.latestDiary via table-agnostic OccConflictPayload.row(SyncRow)!
        let date = "2026-12-14"
        let snap0 = try ios.diary.getDiarySnapshot(date: date)
        let v1 = try ios.diary.saveDiary(date: date, contentMd: "v1 base", expected: try snap0.toExpectedVersion())
        let tx = InMemoryPeerTransport(host: win)
        _ = try await ios.syncEngine.syncWith(transport: tx, syncBlobs: false)

        clock.advance(seconds: 5)
        let winSnap = try win.diary.getDiarySnapshot(date: date)
        _ = try win.diary.saveDiary(date: date, contentMd: "v2 from Windows", expected: try winSnap.toExpectedVersion())
        _ = try await ios.syncEngine.syncWith(transport: tx, syncBlobs: false)

        do {
            _ = try ios.diary.saveDiary(
                date: date,
                contentMd: "stale draft",
                expected: try ExpectedVersion.active(instanceId: ios.instanceId, syncSeq: v1.syncSeq)
            )
            XCTFail("Expected STALE_VERSION")
        } catch let SyncCoreError.staleVersion(ctx) {
            XCTAssertEqual(ctx.code, .staleVersion)
            XCTAssertEqual(ctx.latestDiary?.contentMd, "v2 from Windows")
            let overwritten = try ios.diary.saveDiary(
                date: date,
                contentMd: "confirmed overwrite",
                expected: try ctx.actualExpectedVersion()
            )
            XCTAssertEqual(overwritten.contentMd, "confirmed overwrite")
        }

        // Security guards: plaintext http:// & invalid fingerprint rejected
        XCTAssertThrowsError(try HttpSyncClient(baseURLString: "http://192.168.1.10:8443", pinnedCertFingerprint: String(repeating: "a", count: 64), bearerToken: "tok"))
        XCTAssertThrowsError(try HttpSyncClient(baseURLString: "https://192.168.1.10:8443", pinnedCertFingerprint: "bad", bearerToken: "tok"))

        // Bonjour TXT parsing & PairingQRPayload
        let validFp = String(repeating: "f", count: 64)
        let meta = parseBonjourTXTRecord([("V", "2"), ("ID", "win#abcdef123456"), ("FP", validFp), ("TLS", "1")])
        XCTAssertEqual(meta?.protocolVersion, 2)
        XCTAssertNil(parseBonjourTXTRecord([("v", "2"), ("id", "win#1"), ("fp", validFp), ("FP", String(repeating: "0", count: 64)), ("tls", "1")]))
        let qr = try PairingQRPayload.parse(from: "{\"url\":\"https://10.0.0.2:8443\",\"pair_code\":\"p123\",\"cert_fingerprint\":\"\(validFp)\"}")
        XCTAssertEqual(qr.pairCode, "p123")

        // HomeLayoutStore persistence
        let customLayout = HomeLayoutConfig(enabledModules: [.recentDiary, .moodOverview], lastBrowseModuleId: "mood")
        try ios.homeLayout.saveLayout(customLayout)
        XCTAssertEqual(try ios.homeLayout.loadLayout(), customLayout)
    }

    func testTimeBlocksLifecycleOccActiveDatesAndActivityTrend() throws {
        let clock = try MutableClock(startIso: "2026-12-20T10:00:00.000000Z")
        let (dir, node) = try makeNode(prefix: "ios", clock: clock)
        defer {
            node.close()
            try? FileManager.default.removeItem(at: dir)
        }
        let utc = TimeZone(secondsFromGMT: 0)!

        // Validation guards
        XCTAssertThrowsError(try node.timeBlocks.createBlock(
            content: "   ",
            startedAt: "2026-12-20T09:00:00.000000Z",
            endedAt: "2026-12-20T10:00:00.000000Z",
            color: "#bfdbfe"
        ))
        XCTAssertThrowsError(try node.timeBlocks.createBlock(
            content: "无效范围",
            startedAt: "2026-12-20T10:00:00.000000Z",
            endedAt: "2026-12-20T10:00:00.000000Z",
            color: "#bfdbfe"
        ))
        XCTAssertThrowsError(try node.timeBlocks.createBlock(
            content: "坏颜色",
            startedAt: "2026-12-20T09:00:00.000000Z",
            endedAt: "2026-12-20T10:00:00.000000Z",
            color: "red"
        ))

        // Cross-midnight creation + active calendar dates
        let created = try node.timeBlocks.createBlock(
            content: "  跨午夜阅读\r\n第二行  ",
            startedAt: "2026-12-20T23:00:00.000000Z",
            endedAt: "2026-12-21T01:30:00.000000Z",
            color: "#BFDBFE"
        )
        XCTAssertEqual(created.content, "跨午夜阅读\n第二行")
        XCTAssertEqual(created.color, "#bfdbfe")

        let decDates = try node.timeBlocks.listActiveDateKeys(year: 2026, month: 12, timeZone: utc)
        XCTAssertEqual(decDates, Set(["2026-12-20", "2026-12-21"]))

        // Update with OCC success + stale OCC failure
        let snap1 = try node.timeBlocks.getBlockSnapshot(id: created.id)
        let updated = try node.timeBlocks.updateBlock(
            id: created.id,
            content: "更新后的阅读",
            color: "#fecdd3",
            expected: try snap1.toExpectedVersion()
        )
        XCTAssertEqual(updated.content, "更新后的阅读")
        XCTAssertEqual(updated.color, "#fecdd3")
        XCTAssertGreaterThan(updated.syncSeq, created.syncSeq)

        do {
            _ = try node.timeBlocks.updateBlock(
                id: created.id,
                content: "过期写入",
                expected: try snap1.toExpectedVersion()
            )
            XCTFail("Expected STALE_VERSION")
        } catch let SyncCoreError.staleVersion(ctx) {
            XCTAssertEqual(ctx.code, .staleVersion)
            XCTAssertEqual(ctx.latestTimeBlock?.content, "更新后的阅读")
        }

        // Delete with OCC
        let snap2 = try node.timeBlocks.getBlockSnapshot(id: created.id)
        let del = try node.timeBlocks.deleteBlock(id: created.id, expected: try snap2.toExpectedVersion())
        XCTAssertTrue(del.deleted)
        XCTAssertNil(try node.timeBlocks.getBlock(id: created.id))
        XCTAssertEqual(try node.timeBlocks.countActive(), 0)

        // ActivityQueryService trend totals + active dates across midnight boundary
        XCTAssertFalse(try node.activity.hasAnyActivity())
        let ts = formatUtcMicros(clock.nowUtcMicros())
        try node.db.inTransaction {
            let repo = SqliteActivityRepository(db: node.db)
            try repo.upsertCategory(try ActivityCategory(
                id: "cat-work", parentId: nil, name: "工作", color: "#5B8FF9",
                createdAt: ts, updatedAt: ts, updatedBy: "win#1", syncSeq: try node.db.nextSyncSeq()
            ))
            try repo.upsertCategory(try ActivityCategory(
                id: "sub-dev", parentId: "cat-work", name: "编程", color: "#5B8FF9",
                createdAt: ts, updatedAt: ts, updatedBy: "win#1", syncSeq: try node.db.nextSyncSeq()
            ))
            try repo.upsertLabel(try ActivityLabel(
                id: "a-cross", categoryId: "cat-work", subcategoryId: "sub-dev", source: .model,
                createdAt: ts, updatedAt: ts, updatedBy: "win#1", syncSeq: try node.db.nextSyncSeq()
            ))
            try repo.upsertWindowActivity(try WindowActivity(
                id: "a-cross", app: "Code.exe", title: "LifePrism",
                startedAt: "2026-12-20T23:30:00.000000Z", endedAt: "2026-12-21T01:00:00.000000Z",
                createdAt: ts, updatedAt: ts, updatedBy: "win#1", syncSeq: try node.db.nextSyncSeq()
            ))
        }
        XCTAssertTrue(try node.activity.hasAnyActivity())
        let trend = try node.activity.dailyTrendTotals(startDate: "2026-12-19", endDate: "2026-12-22", timeZone: utc)
        XCTAssertEqual(trend["2026-12-20"]?["total"] ?? 0, 1800.0, accuracy: 0.01)
        XCTAssertEqual(trend["2026-12-20"]?["cat-work"] ?? 0, 1800.0, accuracy: 0.01)
        XCTAssertEqual(trend["2026-12-20"]?["sub-dev"] ?? 0, 1800.0, accuracy: 0.01)
        XCTAssertEqual(trend["2026-12-21"]?["total"] ?? 0, 3600.0, accuracy: 0.01)
        let actDates = try node.activity.listActiveDateKeys(year: 2026, month: 12, timeZone: utc)
        XCTAssertEqual(actDates, Set(["2026-12-20", "2026-12-21"]))
    }

    func testMobileCreatedManualTypeAndRecordSyncRoundTrip() async throws {
        let clock = try MutableClock()
        let (hostDir, host) = try makeNode(prefix: "win", clock: clock)
        let (peerDir, peer) = try makeNode(prefix: "ios", clock: clock)
        defer {
            host.close()
            peer.close()
            try? FileManager.default.removeItem(at: hostDir)
            try? FileManager.default.removeItem(at: peerDir)
        }

        let createdType = try peer.records.createManualType(
            name: "观影票根",
            description: "院线观影记录",
            icon: "Camera",
            color: "#56637d",
            fields: [
                NewRecordFieldSpec(displayName: "片名", kind: .text, highlight: true),
                NewRecordFieldSpec(displayName: "评分", kind: .float, unit: "分", highlight: true),
            ]
        )
        let createdRecord = try peer.records.createManualRecord(
            typeId: createdType.id,
            contentMd: "慢节奏但很打动人",
            fields: [
                createdType.fields[0].fieldKey: .string("海街日记"),
                createdType.fields[1].fieldKey: .double(8.9),
            ]
        )
        XCTAssertLessThan(createdType.syncSeq, createdRecord.syncSeq)

        let transport = InMemoryPeerTransport(host: host)
        let summary = try await peer.syncEngine.syncWith(transport: transport, maxRounds: 3, syncBlobs: false)
        XCTAssertTrue(summary.converged)

        let hostTypes = try host.records.listTypes()
        let syncedType = try XCTUnwrap(hostTypes.first(where: { $0.id == createdType.id }))
        XCTAssertEqual(syncedType.name, "观影票根")
        XCTAssertEqual(syncedType.fields.count, 2)
        let hostRecords = try host.records.listRecords(typeId: createdType.id)
        XCTAssertEqual(hostRecords.count, 1)
        XCTAssertEqual(hostRecords[0].record.fields[createdType.fields[0].fieldKey], .string("海街日记"))

        // Host appends another field; next sync pulls the updated schema back to iOS.
        clock.advance(seconds: 60)
        let laterTs = try hlcNext(nowUs: clock.nowUtcMicros(), prev: syncedType.updatedAt)
        let extraField = try RecordField(
            fieldKey: "cinema", displayName: "影院", kind: .text, unit: "", active: true, highlight: false
        )
        try host.db.inTransaction {
            let expanded = try CustomRecordType(
                id: syncedType.id,
                name: syncedType.name,
                description: syncedType.description,
                icon: syncedType.icon,
                color: syncedType.color,
                sourceKind: .manual,
                archived: false,
                sortOrder: syncedType.sortOrder,
                fields: syncedType.fields + [extraField],
                createdAt: syncedType.createdAt,
                updatedAt: laterTs,
                updatedBy: host.instanceId,
                deletedAt: nil,
                receivedFromPeer: nil,
                syncSeq: try host.db.nextSyncSeq()
            )
            try host.records.repo.upsertType(expanded)
        }

        let summary2 = try await peer.syncEngine.syncWith(transport: transport, maxRounds: 3, syncBlobs: false)
        XCTAssertTrue(summary2.converged)
        let peerUpdated = try XCTUnwrap(try peer.records.listTypes().first(where: { $0.id == createdType.id }))
        XCTAssertEqual(peerUpdated.fields.count, 3)
        XCTAssertEqual(peerUpdated.fields.last?.fieldKey, "cinema")
    }
}
