import Foundation
import XCTest
@testable import LifePrismSyncCore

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

/// In-memory SyncTransportProtocol directly backed by a simulated Windows peer store,
/// with optional one-shot Wi-Fi drop injection on chunk transfers.
private final class InMemoryPeerTransport: SyncTransportProtocol, @unchecked Sendable {
    private let hostStore: SqliteSyncStore
    private let lock = NSLock()
    private var failDownloadAtCall: Int?
    private var failUploadAtCall: Int?
    private var failPullAtCall: Int?
    private var mutateUpperSeqAtPullCall: Int?
    private var forceFalseEof: Bool
    private var protocolVersionOverride: Int64?
    private var helloSeqOverride: Int64?
    private var pullHardLimitBytes: Int
    private var afterFirstPullHook: (@Sendable () throws -> Void)?
    private var forceStalledHasMore: Bool
    private var forceGappedIntermediatePage: Bool
    private var forceIntermediateAtUpperSeq: Bool
    private var partialAckDelta: Int64
    private var underMutatedExtra: Int64
    private var firstPushRequiresRepull: Bool
    private var downloadCalls = 0
    private var uploadCalls = 0
    private var pullCalls = 0
    private var pushBatchCalls = 0
    private var recordedPullSinceSeqs: [Int64] = []

    init(
        hostStore: SqliteSyncStore,
        failDownloadAtCall: Int? = nil,
        failUploadAtCall: Int? = nil,
        failPullAtCall: Int? = nil,
        mutateUpperSeqAtPullCall: Int? = nil,
        forceFalseEof: Bool = false,
        protocolVersionOverride: Int64? = nil,
        helloSeqOverride: Int64? = nil,
        pullHardLimitBytes: Int = SyncProtocolConstants.maxChangesPayloadBytes,
        afterFirstPullHook: (@Sendable () throws -> Void)? = nil,
        forceStalledHasMore: Bool = false,
        forceGappedIntermediatePage: Bool = false,
        forceIntermediateAtUpperSeq: Bool = false,
        partialAckDelta: Int64 = 0,
        underMutatedExtra: Int64 = 0,
        firstPushRequiresRepull: Bool = false
    ) {
        self.hostStore = hostStore
        self.failDownloadAtCall = failDownloadAtCall
        self.failUploadAtCall = failUploadAtCall
        self.failPullAtCall = failPullAtCall
        self.mutateUpperSeqAtPullCall = mutateUpperSeqAtPullCall
        self.forceFalseEof = forceFalseEof
        self.protocolVersionOverride = protocolVersionOverride
        self.helloSeqOverride = helloSeqOverride
        self.pullHardLimitBytes = pullHardLimitBytes
        self.afterFirstPullHook = afterFirstPullHook
        self.forceStalledHasMore = forceStalledHasMore
        self.forceGappedIntermediatePage = forceGappedIntermediatePage
        self.forceIntermediateAtUpperSeq = forceIntermediateAtUpperSeq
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

    private func nextUploadShouldFail() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        uploadCalls += 1
        return failUploadAtCall == uploadCalls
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

    func getPullCalls() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return pullCalls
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
            instanceId: hostStore.instanceId,
            protocolVersion: protocolVersionOverride ?? SyncProtocolConstants.protocolVersion,
            currentSyncSeq: helloSeqOverride ?? (try hostStore.currentSyncSeq()),
            serverTimeUtc: formatUtcMicros(hostStore.db.clock.nowUtcMicros()),
            registeredTables: hostStore.registeredTables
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
        var page = try hostStore.getChangesPage(
            sinceSeq: sinceSeq,
            targetPeerId: clientInstanceId,
            upperSeq: upperSeq,
            maxBytes: effectiveMax,
            hardLimitBytes: pullHardLimitBytes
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
        if forceGappedIntermediatePage, let firstRow = page.batch.tables["diary"]?.first {
            let gappedMax = firstRow.syncSeq + 2
            let gappedUpper = gappedMax + 1
            let gappedBatch = try SyncChangesBatch(
                fromInstanceId: hostStore.instanceId,
                maxSeq: gappedMax,
                tables: ["diary": [firstRow]]
            )
            return try SyncChangesPage(
                batch: gappedBatch,
                upperSeq: gappedUpper,
                currentSeq: max(page.currentSeq, gappedUpper),
                hasMore: true
            )
        }
        if forceIntermediateAtUpperSeq, let firstRow = page.batch.tables["diary"]?.first {
            let eqBatch = try SyncChangesBatch(
                fromInstanceId: hostStore.instanceId,
                maxSeq: firstRow.syncSeq,
                tables: ["diary": [firstRow]]
            )
            return try SyncChangesPage(
                batch: eqBatch,
                upperSeq: firstRow.syncSeq,
                currentSeq: max(page.currentSeq, firstRow.syncSeq),
                hasMore: true
            )
        }
        if forceStalledHasMore, let firstRow = page.batch.tables["diary"]?.first {
            let stalledRow = try SyncRow(
                table: firstRow.table,
                pk: firstRow.pk,
                payload: firstRow.payloadEntries,
                createdAt: firstRow.createdAt,
                updatedAt: firstRow.updatedAt,
                updatedBy: firstRow.updatedBy,
                deletedAt: firstRow.deletedAt,
                receivedFromPeer: firstRow.receivedFromPeer,
                syncSeq: sinceSeq
            )
            let stalledBatch = try SyncChangesBatch(
                fromInstanceId: hostStore.instanceId,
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
        let res = try hostStore.applyBatch(batch, advancePullCursor: false)
        let acked = max(0, batch.maxSeq - partialAckDelta)
        let mutated = Int64(res.mutated) + underMutatedExtra
        let repull = firstPushRequiresRepull ? (callNum == 1) : (res.generatedLocalMerges > 0)
        return PushAck(
            hostInstanceId: hostStore.instanceId,
            ackedClientSeq: acked,
            mutated: mutated,
            hostCurrentSeq: res.localSyncSeq,
            requiresRepull: repull
        )
    }

    func missingBlobs(_ sha256List: [String]) async throws -> [String] {
        let active = try hostStore.activeBlobSizes()
        let referenced = sha256List.filter { active[$0] != nil }
        return try hostStore.blobs.missingFrom(referenced)
    }

    func downloadBlobChunk(sha256: String, offset: Int64, length: Int) async throws -> BlobChunk? {
        if nextDownloadShouldFail() {
            throw SyncCoreError.network(statusCode: nil, code: "WIFI_DROP", detail: "Simulated LAN drop")
        }
        guard let totalSize = try hostStore.blobs.statSize(sha256),
              let data = try hostStore.blobs.readChunk(sha256, offset: offset, length: length)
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
        if let size = try hostStore.blobs.statSize(sha256) {
            return size
        }
        return try hostStore.blobs.partialSize(sha256)
    }

    func uploadBlobChunk(sha256: String, offset: Int64, data: Data) async throws -> Int64 {
        if nextUploadShouldFail() {
            throw SyncCoreError.network(statusCode: nil, code: "WIFI_DROP", detail: "Simulated LAN drop")
        }
        let sizes = try hostStore.activeBlobSizes()[sha256] ?? []
        guard sizes.count == 1, let expected = sizes.first else {
            throw SyncCoreError.validation(code: "UNREFERENCED_BLOB", detail: "Unreferenced blob")
        }
        return try hostStore.blobs.writeChunk(sha256, offset: offset, data: data, expectedTotalSize: expected)
    }

    func finalizeBlobUpload(sha256: String) async throws {
        let sizes = try hostStore.activeBlobSizes()[sha256] ?? []
        guard sizes.count == 1, let expected = sizes.first else {
            throw SyncCoreError.validation(code: "UNREFERENCED_BLOB", detail: "Unreferenced blob")
        }
        _ = try hostStore.blobs.finalizePartial(sha256, expectedTotalSize: expected)
    }
}

final class SyncEngineTests: XCTestCase {
    private func makeNode(prefix: String, clock: MutableClock) throws -> (URL, SqliteSyncStore) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lifeprism-ios-test-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try SqliteDatabase(
            path: dir.appendingPathComponent("lifeprism.db").path,
            devicePrefix: prefix,
            clock: clock
        )
        let blobs = try LocalBlobStore(rootURL: dir.appendingPathComponent("media", isDirectory: true))
        return (dir, SqliteSyncStore(db: db, blobs: blobs))
    }

    func testTwoNodeBidirectionalSyncConflictsAndResumableBlobs() async throws {
        let clock = try MutableClock()
        let (winDir, winStore) = try makeNode(prefix: "win", clock: clock)
        let (iosDir, iosStore) = try makeNode(prefix: "ios", clock: clock)
        defer {
            winStore.db.close()
            iosStore.db.close()
            try? FileManager.default.removeItem(at: winDir)
            try? FileManager.default.removeItem(at: iosDir)
        }

        // Concurrent edits on the same date on both devices
        try winStore.saveDiary(
            date: "2026-12-10",
            contentMd: "Windows offline entry",
            expected: try ExpectedVersion.absent(instanceId: winStore.instanceId)
        )
        clock.advance(seconds: 5)
        try iosStore.saveDiary(
            date: "2026-12-10",
            contentMd: "iOS newer offline entry",
            expected: try ExpectedVersion.absent(instanceId: iosStore.instanceId)
        )

        // Media attachments on both devices (multi-chunk)
        let winBlob = Data(repeating: 0xAB, count: 140)
        let iosBlob = Data(repeating: 0xCD, count: 140)
        let winAtt = try winStore.attachMediaBytes(
            ownerType: "diary",
            ownerId: "2026-12-10",
            data: winBlob,
            mediaKind: .image,
            ext: "jpg",
            mimeType: "image/jpeg"
        )
        let iosAtt = try iosStore.attachMediaBytes(
            ownerType: "diary",
            ownerId: "2026-12-10",
            data: iosBlob,
            mediaKind: .image,
            ext: "png",
            mimeType: "image/png"
        )

        // First sync drops mid-download chunk 2 -> metadata converges, partial blob staged
        let flaky = InMemoryPeerTransport(hostStore: winStore, failDownloadAtCall: 2)
        let engine = SyncEngine(store: iosStore, blobChunkBytes: 50)
        do {
            _ = try await engine.syncWith(transport: flaky, syncBlobs: true)
            XCTFail("Expected simulated Wi-Fi drop on chunk 2")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "WIFI_DROP")
        }
        XCTAssertEqual(try iosStore.blobs.partialSize(winAtt.sha256), 50)

        // Retry with healthy transport -> resumes from offset 50 and completes bidirectional sync!
        let healthy = InMemoryPeerTransport(hostStore: winStore)
        let summary = try await engine.syncWith(transport: healthy, syncBlobs: true)
        XCTAssertTrue(summary.converged)
        XCTAssertEqual(summary.blobsDownloaded, 1)
        XCTAssertEqual(summary.blobsUploaded, 1)
        XCTAssertEqual(summary.bytesDownloaded, 90) // Resumed remaining 90 of 140 bytes!
        XCTAssertEqual(summary.bytesUploaded, 140)

        // Both nodes have identical main text & identical conflict copy ID
        let winDiary = try XCTUnwrap(try winStore.getDiary(date: "2026-12-10"))
        let iosDiary = try XCTUnwrap(try iosStore.getDiary(date: "2026-12-10"))
        XCTAssertEqual(winDiary.contentMd, "iOS newer offline entry")
        XCTAssertEqual(iosDiary.contentMd, "iOS newer offline entry")
        XCTAssertEqual(winDiary.vv, iosDiary.vv)

        let winConflicts = try winStore.listConflicts(diaryDate: "2026-12-10")
        let iosConflicts = try iosStore.listConflicts(diaryDate: "2026-12-10")
        XCTAssertEqual(winConflicts.count, 1)
        XCTAssertEqual(iosConflicts.count, 1)
        XCTAssertEqual(winConflicts[0].id, iosConflicts[0].id)
        XCTAssertEqual(winConflicts[0].contentMd, "Windows offline entry")

        // Verify both blobs exist & pass SHA-256 verification on opposite devices
        XCTAssertEqual(try iosStore.blobs.readBytes(winAtt.sha256), winBlob)
        XCTAssertEqual(try winStore.blobs.readBytes(iosAtt.sha256), iosBlob)

        // Resolving conflict on iOS propagates to Windows on next sync
        try iosStore.resolveConflict(id: iosConflicts[0].id)
        let summary2 = try await engine.syncWith(transport: healthy, syncBlobs: true)
        XCTAssertTrue(summary2.converged)
        XCTAssertEqual(try winStore.listConflicts(diaryDate: "2026-12-10").count, 0)
        XCTAssertEqual(try winStore.listConflicts(diaryDate: "2026-12-10", includeResolved: true).count, 1)
    }

    func testClockSkewRejectionAndSecurityGuards() async throws {
        let winClock = try MutableClock(startIso: "2026-12-10T10:00:00.000000Z")
        let iosClock = try MutableClock(startIso: "2026-12-10T10:20:00.000000Z") // 20 min skew > 15 min limit
        let (winDir, winStore) = try makeNode(prefix: "win", clock: winClock)
        let (iosDir, iosStore) = try makeNode(prefix: "ios", clock: iosClock)
        defer {
            winStore.db.close()
            iosStore.db.close()
            try? FileManager.default.removeItem(at: winDir)
            try? FileManager.default.removeItem(at: iosDir)
        }

        let engine = SyncEngine(store: iosStore)
        do {
            _ = try await engine.syncWith(transport: InMemoryPeerTransport(hostStore: winStore))
            XCTFail("Expected CLOCK_SKEW_TOO_LARGE")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "CLOCK_SKEW_TOO_LARGE")
        }

        // HttpSyncClient refuses plaintext http:// and bad fingerprint
        XCTAssertThrowsError(
            try HttpSyncClient(
                baseURLString: "http://192.168.1.10:8443",
                pinnedCertFingerprint: String(repeating: "a", count: 64),
                bearerToken: "tok"
            )
        )
        XCTAssertThrowsError(
            try HttpSyncClient(
                baseURLString: "https://192.168.1.10:8443",
                pinnedCertFingerprint: "not-sha256",
                bearerToken: "tok"
            )
        )

        // Wire fails closed on has_more=true
        let paginatedJSON = """
        {"from_instance_id":"win#1","max_seq":1,"tables":{},"has_more":true}
        """.data(using: .utf8)!
        let wire = try JSONDecoder().decode(SyncChangesBatchWire.self, from: paginatedJSON)
        XCTAssertThrowsError(try wire.toDomain()) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "UNSUPPORTED_PAGINATION")
        }
    }

    func testBonjourTXTParsingPairingPayloadAndTimeUtilities() throws {
        let validFp = String(repeating: "f", count: 64)
        let meta = parseBonjourTXTRecord([
            ("V", "1"),
            ("ID", "win#abcdef123456"),
            ("FP", validFp),
            ("TLS", "1"),
        ])
        XCTAssertEqual(meta?.hostInstanceId, "win#abcdef123456")
        XCTAssertEqual(meta?.protocolVersion, 1)
        XCTAssertEqual(meta?.certFingerprint, validFp)

        // Unicode digit `²` rejected cleanly without crash
        XCTAssertNil(parseBonjourTXTRecord([("v", "\u{00B2}"), ("id", "win#1"), ("fp", validFp), ("tls", "1")]))
        XCTAssertNil(parseBonjourTXTRecord([("v", "1"), ("id", "win#1"), ("fp", validFp), ("tls", "0")]))
        XCTAssertNil(parseBonjourTXTRecord([("v", "1"), ("id", "win#1"), ("fp", "short"), ("tls", "1")]))

        // Pairing QR JSON payload parsing
        let payload = try PairingQRPayload.parse(
            from: """
            {"url":"https://172.29.55.123:8443","pair_code":"abc123","cert_fingerprint":"\(validFp)","host_instance_id":"win#1"}
            """
        )
        XCTAssertEqual(payload.url, "https://172.29.55.123:8443")
        XCTAssertEqual(payload.pairCode, "abc123")
        XCTAssertEqual(payload.certFingerprint, validFp)

        // UTC microsecond round-trip & HLC monotonicity
        let ts1 = "2026-12-10T23:59:59.999999Z"
        let us1 = try parseUtcMicros(ts1)
        XCTAssertEqual(formatUtcMicros(us1), ts1)
        let next = try hlcNext(nowUs: us1 - 5_000_000, prev: ts1)
        XCTAssertEqual(next, "2026-12-11T00:00:00.000000Z")

        // UUIDv7 monotonicity
        let gen = UUIDv7Generator()
        var prev = gen.next()
        for _ in 0..<200 {
            let cur = gen.next()
            XCTAssertTrue(utf8LessThan(prev, cur))
            prev = cur
        }

        // Empty-payload SyncRow must not crash (regression for 1..<0 range bug)
        let emptyRow = try SyncRow(
            table: "t",
            pk: "pk-empty",
            payload: [],
            createdAt: "2026-12-10T10:00:00.000000Z",
            updatedAt: "2026-12-10T10:00:00.000000Z",
            updatedBy: "ios#1"
        )
        XCTAssertTrue(emptyRow.payloadEntries.isEmpty)
        XCTAssertEqual(emptyRow.canonicalHash().count, 64)

        // NFC vs NFD strict Equatable on MediaAttachment
        let zeroSha = sha256Hex(Data())
        let mNfc = try MediaAttachment(
            id: "att-1",
            ownerType: "diary",
            ownerId: "2026-12-10",
            sha256: zeroSha,
            mediaKind: .image,
            ext: "jpg",
            mimeType: "image/jpeg",
            sizeBytes: 0,
            sortOrder: 0,
            transcriptText: "caf\u{00E9}",
            createdAt: "2026-12-10T10:00:00.000000Z",
            updatedAt: "2026-12-10T10:00:00.000000Z",
            updatedBy: "ios#1"
        )
        let mNfd = try MediaAttachment(
            id: "att-1",
            ownerType: "diary",
            ownerId: "2026-12-10",
            sha256: zeroSha,
            mediaKind: .image,
            ext: "jpg",
            mimeType: "image/jpeg",
            sizeBytes: 0,
            sortOrder: 0,
            transcriptText: "cafe\u{0301}",
            createdAt: "2026-12-10T10:00:00.000000Z",
            updatedAt: "2026-12-10T10:00:00.000000Z",
            updatedBy: "ios#1"
        )
        XCTAssertNotEqual(mNfc, mNfd)

        // Conflicting case-folded duplicate TXT keys are rejected
        XCTAssertNil(parseBonjourTXTRecord([
            ("v", "1"),
            ("id", "win#1"),
            ("fp", validFp),
            ("FP", String(repeating: "0", count: 64)),
            ("tls", "1"),
        ]))

        // SyncChangesBatch rejects row with sync_seq > max_seq
        let futureRow = try SyncRow(
            table: "diary",
            pk: "2026-12-10",
            payload: [],
            createdAt: "2026-12-10T10:00:00.000000Z",
            updatedAt: "2026-12-10T10:00:00.000000Z",
            updatedBy: "win#1",
            syncSeq: 5
        )
        XCTAssertThrowsError(try SyncChangesBatch(fromInstanceId: "win#1", maxSeq: 3, tables: ["diary": [futureRow]]))

        // PushAckWire accepts omitted requires_repull (defaults to false)
        let ackData = """
        {"host_instance_id":"win#1","acked_client_seq":1,"mutated":0,"host_current_seq":1}
        """.data(using: .utf8)!
        let decodedAck = try JSONDecoder().decode(PushAckWire.self, from: ackData).toDomain()
        XCTAssertFalse(decodedAck.requiresRepull)
    }

    func testIdempotentSaveStaleBaseGuardWindowedPushCorruptBlobHealAndEofGuard() async throws {
        let clock = try MutableClock()
        let (winDir, winStore) = try makeNode(prefix: "win", clock: clock)
        let (iosDir, iosStore) = try makeNode(prefix: "ios", clock: clock)
        defer {
            winStore.db.close()
            iosStore.db.close()
            try? FileManager.default.removeItem(at: winDir)
            try? FileManager.default.removeItem(at: iosDir)
        }

        // 1. Idempotent saveDiary (matched baseline) must NOT bump sync_seq or VV
        let first = try iosStore.saveDiary(
            date: "2026-12-01",
            contentMd: "Hello\r\nWorld",
            expected: try ExpectedVersion.absent(instanceId: iosStore.instanceId)
        )
        let again = try iosStore.saveDiary(
            date: "2026-12-01",
            contentMd: "Hello\nWorld",
            expected: try ExpectedVersion.active(instanceId: iosStore.instanceId, syncSeq: first.syncSeq)
        )
        XCTAssertEqual(first.syncSeq, again.syncSeq)
        XCTAssertEqual(first.vv, again.vv)

        // 2. Stale baseline (absent(0) against active(1)) must throw STALE_VERSION with atomic latest snapshot
        do {
            _ = try iosStore.saveDiary(
                date: "2026-12-01",
                contentMd: "Stale draft",
                expected: try ExpectedVersion.absent(instanceId: iosStore.instanceId)
            )
            XCTFail("Expected STALE_VERSION")
        } catch let SyncCoreError.staleVersion(ctx) {
            XCTAssertEqual(ctx.code, .staleVersion)
            XCTAssertEqual(ctx.actualState, .active)
            XCTAssertEqual(ctx.actualSyncSeq, first.syncSeq)
            XCTAssertEqual(ctx.latestDiary?.contentMd, "Hello\nWorld")
        }
        XCTAssertEqual(try iosStore.getDiary(date: "2026-12-01")?.contentMd, "Hello\nWorld")

        // 3. Windowed multi-batch push splits large backlog across multiple pushChanges calls
        for day in 2...6 {
            clock.advance(seconds: 1)
            let d = String(format: "2026-12-%02d", day)
            try iosStore.saveDiary(
                date: d,
                contentMd: String(repeating: "x", count: 400),
                expected: try ExpectedVersion.absent(instanceId: iosStore.instanceId)
            )
        }
        let transport = InMemoryPeerTransport(hostStore: winStore)
        let windowedEngine = SyncEngine(store: iosStore, pushBatchMaxBytes: 900)
        let summary = try await windowedEngine.syncWith(
            transport: transport,
            expectedPeerInstanceId: winStore.instanceId,
            syncBlobs: true
        )
        XCTAssertTrue(summary.converged)
        XCTAssertGreaterThan(transport.getPushBatchCalls(), 1)
        XCTAssertEqual(try winStore.listActiveDiaries().count, 6)

        // 4. Mismatched expectedPeerInstanceId rejected fail-closed
        do {
            _ = try await windowedEngine.syncWith(
                transport: transport,
                expectedPeerInstanceId: "win#wrong-host",
                syncBlobs: false
            )
            XCTFail("Expected PEER_INSTANCE_MISMATCH")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "PEER_INSTANCE_MISMATCH")
        }

        // 5. Corrupted local blob self-heals on next sync
        let payload = Data(repeating: 0x5A, count: 120)
        let winAtt = try winStore.attachMediaBytes(
            ownerType: "diary",
            ownerId: "2026-12-01",
            data: payload,
            mediaKind: .image,
            ext: "jpg",
            mimeType: "image/jpeg"
        )
        // Pre-plant corrupted bytes at the target SHA-256 path on iOS
        let corruptURL = try iosStore.blobs.blobURL(for: winAtt.sha256)
        try FileManager.default.createDirectory(at: corruptURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x00, count: 120).write(to: corruptURL)

        let healSummary = try await windowedEngine.syncWith(
            transport: transport,
            expectedPeerInstanceId: winStore.instanceId,
            syncBlobs: true
        )
        XCTAssertEqual(healSummary.blobsDownloaded, 1)
        XCTAssertEqual(try iosStore.blobs.readBytes(winAtt.sha256), payload)

        // 6. Final chunk missing eof=true is rejected
        let payload2 = Data(repeating: 0x7E, count: 40)
        _ = try winStore.attachMediaBytes(
            ownerType: "diary",
            ownerId: "2026-12-02",
            data: payload2,
            mediaKind: .image,
            ext: "jpg",
            mimeType: "image/jpeg"
        )
        let badEofTransport = InMemoryPeerTransport(hostStore: winStore, forceFalseEof: true)
        do {
            _ = try await windowedEngine.syncWith(
                transport: badEofTransport,
                expectedPeerInstanceId: winStore.instanceId,
                syncBlobs: true
            )
            XCTFail("Expected BLOB_SIZE_MISMATCH on missing EOF")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "BLOB_SIZE_MISMATCH")
        }
    }

    func testSyncProtocolV2PaginationStreamingBudgetConcurrencyResumeLimitsAndStrictAcks() async throws {
        let clock = try MutableClock()
        let (winDir, winStore) = try makeNode(prefix: "win", clock: clock)
        let (iosDir, iosStore) = try makeNode(prefix: "ios", clock: clock)
        defer {
            winStore.db.close()
            iosStore.db.close()
            try? FileManager.default.removeItem(at: winDir)
            try? FileManager.default.removeItem(at: iosDir)
        }

        // 1. Seed 12 diaries on Windows with rich Unicode/escapes + media attachments (C02, C07, C09)
        for day in 1...12 {
            clock.advance(seconds: 1)
            let d = String(format: "2026-11-%02d", day)
            try winStore.saveDiary(
                date: d,
                contentMd: "日记😀 \"quote\" \\slash\\ day-\(day)-" + String(repeating: "中", count: 80),
                expected: try ExpectedVersion.absent(instanceId: winStore.instanceId)
            )
            if day % 3 == 0 {
                _ = try winStore.attachMediaBytes(
                    ownerType: "diary",
                    ownerId: d,
                    data: Data("blob-\(day)".utf8),
                    mediaKind: .file,
                    ext: "bin",
                    mimeType: "application/octet-stream"
                )
            }
        }

        // C07: Streaming cursor fetches ONLY page rows + <= 1 lookahead per table (never whole table)
        let probePage = try winStore.getChangesPage(
            sinceSeq: 0,
            targetPeerId: iosStore.instanceId,
            maxBytes: 900
        )
        XCTAssertTrue(probePage.hasMore)
        XCTAssertGreaterThanOrEqual(probePage.batch.rowCount, 1)
        XCTAssertLessThanOrEqual(winStore.lastPageRowsFetchedFromDB, probePage.batch.rowCount + 3)

        // C28a: Pull hits maxPullPagesPerRound=2 -> converged=false, stopReason=.pullPageLimit, cursor saved
        let limitedEngine = SyncEngine(
            store: iosStore,
            pullPageMaxBytes: 900,
            pushBatchMaxBytes: 900,
            maxPullPagesPerRound: 2,
            maxPushPagesPerRound: 2
        )
        let partialPull = try await limitedEngine.syncWith(
            transport: InMemoryPeerTransport(hostStore: winStore),
            syncBlobs: false
        )
        XCTAssertFalse(partialPull.converged)
        XCTAssertEqual(partialPull.stopReason, .pullPageLimit)
        XCTAssertEqual(partialPull.pullPages, 2)
        let midPullCursor = try iosStore.getCursor(peerInstanceId: winStore.instanceId).lastPulledSeq
        XCTAssertGreaterThan(midPullCursor, 0)

        // C17: Mid-round upperSeq mutation rejected with INVALID_SYNC_PAGE
        do {
            _ = try await limitedEngine.syncWith(
                transport: InMemoryPeerTransport(hostStore: winStore, mutateUpperSeqAtPullCall: 2),
                syncBlobs: false
            )
            XCTFail("Expected INVALID_SYNC_PAGE on upper_seq tamper")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "INVALID_SYNC_PAGE")
        }

        // C19: Mid-pull network drop commits page 1 cursor and resumes strictly from it
        let cursorBeforeDrop = try iosStore.getCursor(peerInstanceId: winStore.instanceId).lastPulledSeq
        do {
            _ = try await limitedEngine.syncWith(
                transport: InMemoryPeerTransport(hostStore: winStore, failPullAtCall: 2),
                syncBlobs: false
            )
            XCTFail("Expected WIFI_DROP on pull page 2")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "WIFI_DROP")
        }
        let cursorAfterDrop = try iosStore.getCursor(peerInstanceId: winStore.instanceId).lastPulledSeq
        XCTAssertGreaterThan(cursorAfterDrop, cursorBeforeDrop)

        // C13-C15: Concurrent host write during multi-page pull isolated by fixed upperSeq & picked up in Round 2
        let fullEngine = SyncEngine(store: iosStore, pullPageMaxBytes: 900, pushBatchMaxBytes: 900)
        let concurrentTx = InMemoryPeerTransport(
            hostStore: winStore,
            afterFirstPullHook: {
                clock.advance(seconds: 5)
                try winStore.saveDiary(
                    date: "2026-11-25",
                    contentMd: "Written concurrently mid-pull",
                    expected: try ExpectedVersion.absent(instanceId: winStore.instanceId)
                )
            }
        )
        let convSummary = try await fullEngine.syncWith(transport: concurrentTx, maxRounds: 4, syncBlobs: false)
        XCTAssertTrue(convSummary.converged)
        XCTAssertEqual(convSummary.stopReason, .converged)
        XCTAssertEqual(concurrentTx.getRecordedPullSinceSeqs().first, cursorAfterDrop)
        XCTAssertEqual(convSummary.rounds, 2)
        XCTAssertEqual(try iosStore.getDiary(date: "2026-11-25")?.contentMd, "Written concurrently mid-pull")
        XCTAssertEqual(try iosStore.listActiveDiaries().count, 13)

        // C24 + C28b: Multi-page Push with pushPageLimit + intermediate requiresRepull=true
        for day in 1...6 {
            clock.advance(seconds: 1)
            let d = String(format: "2026-10-%02d", day)
            try iosStore.saveDiary(
                date: d,
                contentMd: "ios-push-\(day)-" + String(repeating: "p", count: 220),
                expected: try ExpectedVersion.absent(instanceId: iosStore.instanceId)
            )
        }
        let partialPush = try await limitedEngine.syncWith(
            transport: InMemoryPeerTransport(hostStore: winStore),
            syncBlobs: false
        )
        XCTAssertFalse(partialPush.converged)
        XCTAssertEqual(partialPush.stopReason, .pushPageLimit)
        XCTAssertEqual(partialPush.pushPages, 2)

        let repullTx = InMemoryPeerTransport(hostStore: winStore, firstPushRequiresRepull: true)
        let repullSum = try await fullEngine.syncWith(transport: repullTx, maxRounds: 3, syncBlobs: false)
        XCTAssertTrue(repullSum.converged)
        XCTAssertGreaterThanOrEqual(repullTx.getPushBatchCalls(), 2)
        XCTAssertGreaterThanOrEqual(repullSum.rounds, 2)

        // C25: Partial ACK & under-mutated hostCurrentSeq rejected with INVALID_PUSH_ACK
        try iosStore.saveDiary(
            date: "2026-10-20",
            contentMd: "ack-guard",
            expected: try ExpectedVersion.absent(instanceId: iosStore.instanceId)
        )
        let beforePush = try iosStore.getCursor(peerInstanceId: winStore.instanceId).lastPushedSeq
        do {
            _ = try await fullEngine.syncWith(
                transport: InMemoryPeerTransport(hostStore: winStore, partialAckDelta: 1),
                syncBlobs: false
            )
            XCTFail("Expected INVALID_PUSH_ACK on partial ack")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "INVALID_PUSH_ACK")
        }
        XCTAssertEqual(try iosStore.getCursor(peerInstanceId: winStore.instanceId).lastPushedSeq, beforePush)

        do {
            _ = try await fullEngine.syncWith(
                transport: InMemoryPeerTransport(hostStore: winStore, underMutatedExtra: 3),
                syncBlobs: false
            )
            XCTFail("Expected INVALID_PUSH_ACK on host_current_seq < floor + mutated")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "INVALID_PUSH_ACK")
        }

        // C27: Non-advancing has_more=true rejected with INVALID_SYNC_PAGE
        try winStore.saveDiary(
            date: "2026-10-21",
            contentMd: "stall-check",
            expected: try ExpectedVersion.absent(instanceId: winStore.instanceId)
        )
        do {
            _ = try await fullEngine.syncWith(
                transport: InMemoryPeerTransport(hostStore: winStore, forceStalledHasMore: true),
                syncBlobs: false
            )
            XCTFail("Expected INVALID_SYNC_PAGE on stalled has_more")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "INVALID_SYNC_PAGE")
        }

        // C31: Protocol v1/v2 mismatch rejected with explicit upgrade guidance
        do {
            _ = try await fullEngine.syncWith(
                transport: InMemoryPeerTransport(hostStore: winStore, protocolVersionOverride: 1),
                syncBlobs: false
            )
            XCTFail("Expected UNSUPPORTED_SYNC_PROTOCOL")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "UNSUPPORTED_SYNC_PROTOCOL")
            XCTAssertTrue(err.detail.lowercased().contains("upgrade"))
        }

        // C03/C04/C05: Dedicated page > soft budget + 413 PAYLOAD_TOO_LARGE on single row > hard ceiling
        let (bigDir, bigStore) = try makeNode(prefix: "big", clock: clock)
        defer {
            bigStore.db.close()
            try? FileManager.default.removeItem(at: bigDir)
        }
        try bigStore.saveDiary(
            date: "2026-12-01",
            contentMd: "normal-row",
            expected: try ExpectedVersion.absent(instanceId: bigStore.instanceId)
        )
        try bigStore.saveDiary(
            date: "2026-12-02",
            contentMd: String(repeating: "M", count: 2500),
            expected: try ExpectedVersion.absent(instanceId: bigStore.instanceId)
        )
        try bigStore.saveDiary(
            date: "2026-12-03",
            contentMd: String(repeating: "H", count: 9000),
            expected: try ExpectedVersion.absent(instanceId: bigStore.instanceId)
        )

        // Preceding normal row emits first even when an oversized row follows!
        let p1 = try bigStore.getChangesPage(
            sinceSeq: 0,
            targetPeerId: iosStore.instanceId,
            maxBytes: 2048,
            hardLimitBytes: 8192
        )
        XCTAssertTrue(p1.hasMore)
        XCTAssertEqual(p1.batch.maxSeq, 1)

        // Single row in (soft, hard] gets its own dedicated page
        let p2 = try bigStore.getChangesPage(
            sinceSeq: 1,
            targetPeerId: iosStore.instanceId,
            upperSeq: p1.upperSeq,
            maxBytes: 2048,
            hardLimitBytes: 8192
        )
        XCTAssertTrue(p2.hasMore)
        XCTAssertEqual(p2.batch.maxSeq, 2)

        // Reaching single row > hardLimitBytes throws structured .payloadTooLarge without skipping it
        do {
            _ = try bigStore.getChangesPage(
                sinceSeq: 2,
                targetPeerId: iosStore.instanceId,
                upperSeq: p1.upperSeq,
                maxBytes: 2048,
                hardLimitBytes: 8192
            )
            XCTFail("Expected PAYLOAD_TOO_LARGE")
        } catch let SyncCoreError.payloadTooLarge(code, _, table, pk, syncSeq, limitBytes) {
            XCTAssertEqual(code, "PAYLOAD_TOO_LARGE")
            XCTAssertEqual(table, "diary")
            XCTAssertEqual(pk, "2026-12-03")
            XCTAssertEqual(syncSeq, 3)
            XCTAssertEqual(limitBytes, 8192)
        }

        // C10: Duplicate global sync_seq across tables raises DUPLICATE_SYNC_SEQ
        try bigStore.db.inTransaction {
            let dupSeq = try bigStore.db.nextSyncSeq()
            let ts = formatUtcMicros(clock.nowUtcMicros())
            try bigStore.db.execute(
                """
                INSERT INTO media_attachments(
                    id, owner_type, owner_id, sha256, media_kind, ext, mime_type, size_bytes,
                    sort_order, created_at, updated_at, updated_by, sync_seq
                ) VALUES ('dup-att', 'diary', '2026-12-01', ?, 'file', 'bin', 'app/bin', 1, 0, ?, ?, ?, ?)
                """,
                params: [
                    .text(String(repeating: "a", count: 64)),
                    .text(ts),
                    .text(ts),
                    .text(bigStore.instanceId),
                    .int(dupSeq),
                ]
            )
            try bigStore.db.execute(
                "UPDATE diary SET sync_seq = ? WHERE date = '2026-12-01'",
                params: [.int(dupSeq)]
            )
        }
        XCTAssertThrowsError(
            try bigStore.getChangesPage(
                sinceSeq: 3,
                targetPeerId: iosStore.instanceId,
                maxBytes: 2048,
                hardLimitBytes: 8192
            )
        ) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "DUPLICATE_SYNC_SEQ")
        }

        // D15: LocalBlobStore.putBytes clears stale .partial file left by an aborted download
        let localData = Data("local-put-clears-stale-partial".utf8)
        let localSha = sha256Hex(localData)
        _ = try iosStore.blobs.writeChunk(
            localSha,
            offset: 0,
            data: localData.prefix(8),
            expectedTotalSize: Int64(localData.count)
        )
        XCTAssertEqual(try iosStore.blobs.partialSize(localSha), 8)
        _ = try iosStore.blobs.putBytes(localData)
        XCTAssertEqual(try iosStore.blobs.partialSize(localSha), 0)
        XCTAssertTrue(try iosStore.blobs.hasVerified(localSha, expectedSize: Int64(localData.count)))
        XCTAssertFalse(try iosStore.blobs.hasVerified(localSha, expectedSize: Int64(localData.count) + 1))
    }

    func testLocalDiaryOccFullLifecycleAndConflictSnapshots() async throws {
        let clock = try MutableClock()
        let (winDir, winStore) = try makeNode(prefix: "win", clock: clock)
        let (iosDir, iosStore) = try makeNode(prefix: "ios", clock: clock)
        defer {
            winStore.db.close()
            iosStore.db.close()
            try? FileManager.default.removeItem(at: winDir)
            try? FileManager.default.removeItem(at: iosDir)
        }

        // 1. Invalid ExpectedVersion invariants rejected fail-closed
        XCTAssertThrowsError(try ExpectedVersion(instanceId: iosStore.instanceId, state: .absent, syncSeq: 1)) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "INVALID_EXPECTED_VERSION")
        }
        XCTAssertThrowsError(try ExpectedVersion(instanceId: iosStore.instanceId, state: .active, syncSeq: 0)) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "INVALID_EXPECTED_VERSION")
        }
        XCTAssertThrowsError(try ExpectedVersion(instanceId: iosStore.instanceId, state: .deleted, syncSeq: 0)) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "INVALID_EXPECTED_VERSION")
        }

        let date = "2026-12-14"
        let snap0 = try iosStore.getDiarySnapshot(date: date)
        XCTAssertEqual(snap0.state, .absent)
        XCTAssertEqual(snap0.syncSeq, 0)
        XCTAssertNil(snap0.latest)

        // 2. INSTANCE_MISMATCH rejected even on absent(0) with zero sync_seq consumed
        let wrongInstance = "ios#other-db-instance"
        let seqBeforeMismatch = try iosStore.currentSyncSeq()
        do {
            _ = try iosStore.saveDiary(
                date: date,
                contentMd: "wrong instance create",
                expected: try ExpectedVersion.absent(instanceId: wrongInstance)
            )
            XCTFail("Expected INSTANCE_MISMATCH")
        } catch let SyncCoreError.staleVersion(ctx) {
            XCTAssertEqual(ctx.code, .instanceMismatch)
            XCTAssertEqual(ctx.actualInstanceId, iosStore.instanceId)
            XCTAssertEqual(ctx.actualState, .absent)
            XCTAssertEqual(ctx.actualSyncSeq, 0)
        }
        XCTAssertEqual(try iosStore.currentSyncSeq(), seqBeforeMismatch)

        // 3. Create v1 from absent(0) -> sync to Windows -> Windows updates to v2 -> sync back to iOS
        let v1 = try iosStore.saveDiary(
            date: date,
            contentMd: "v1 base",
            expected: try snap0.toExpectedVersion()
        )
        let engine = SyncEngine(store: iosStore)
        let transport = InMemoryPeerTransport(hostStore: winStore)
        _ = try await engine.syncWith(transport: transport, syncBlobs: false)

        clock.advance(seconds: 5)
        let winSnap1 = try winStore.getDiarySnapshot(date: date)
        _ = try winStore.saveDiary(
            date: date,
            contentMd: "v2 from Windows",
            expected: try winSnap1.toExpectedVersion()
        )
        _ = try await engine.syncWith(transport: transport, syncBlobs: false)

        // 4. Stale draft based on v1 MUST be rejected with STALE_VERSION carrying v2 atomically (zero seq consumed)
        let seqBeforeStale = try iosStore.currentSyncSeq()
        let firstConflict: StaleVersionContext
        do {
            _ = try iosStore.saveDiary(
                date: date,
                contentMd: "stale draft from v1",
                expected: try ExpectedVersion.active(instanceId: iosStore.instanceId, syncSeq: v1.syncSeq)
            )
            XCTFail("Expected STALE_VERSION")
            return
        } catch let SyncCoreError.staleVersion(ctx) {
            firstConflict = ctx
        }
        XCTAssertEqual(firstConflict.code, .staleVersion)
        XCTAssertEqual(firstConflict.actualState, .active)
        XCTAssertEqual(firstConflict.latestDiary?.contentMd, "v2 from Windows")
        XCTAssertEqual(try iosStore.currentSyncSeq(), seqBeforeStale)

        // 5. ADR A (2A) strict version-first: stale baseline with IDENTICAL content ("v2 from Windows") still throws STALE_VERSION
        do {
            _ = try iosStore.saveDiary(
                date: date,
                contentMd: "v2 from Windows",
                expected: try ExpectedVersion.active(instanceId: iosStore.instanceId, syncSeq: v1.syncSeq)
            )
            XCTFail("Expected STALE_VERSION even when content matches")
        } catch let SyncCoreError.staleVersion(ctx) {
            XCTAssertEqual(ctx.code, .staleVersion)
            XCTAssertEqual(ctx.actualSyncSeq, firstConflict.actualSyncSeq)
        }
        XCTAssertEqual(try iosStore.currentSyncSeq(), seqBeforeStale)

        // 6. Second sync lands v3 BEFORE user clicks "overwrite" -> retry bound to firstConflict MUST fail with v3!
        clock.advance(seconds: 5)
        let winSnap2 = try winStore.getDiarySnapshot(date: date)
        _ = try winStore.saveDiary(
            date: date,
            contentMd: "v3 second concurrent Windows edit",
            expected: try winSnap2.toExpectedVersion()
        )
        _ = try await engine.syncWith(transport: transport, syncBlobs: false)

        let secondConflict: StaleVersionContext
        do {
            _ = try iosStore.saveDiary(
                date: date,
                contentMd: "confirmed overwrite draft",
                expected: try firstConflict.actualExpectedVersion()
            )
            XCTFail("Expected STALE_VERSION when v3 arrived before confirmation")
            return
        } catch let SyncCoreError.staleVersion(ctx) {
            secondConflict = ctx
        }
        XCTAssertEqual(secondConflict.code, .staleVersion)
        XCTAssertEqual(secondConflict.latestDiary?.contentMd, "v3 second concurrent Windows edit")

        // Confirmed overwrite bound to secondConflict succeeds cleanly!
        let overwritten = try iosStore.saveDiary(
            date: date,
            contentMd: "confirmed overwrite draft",
            expected: try secondConflict.actualExpectedVersion()
        )
        XCTAssertEqual(overwritten.contentMd, "confirmed overwrite draft")

        // 7. Delete OCC: stale delete rejected; matched active delete succeeds; matched deleted/absent delete is zero-side-effect idempotent
        let seqBeforeBadDelete = try iosStore.currentSyncSeq()
        do {
            _ = try iosStore.deleteDiary(
                date: date,
                expected: try ExpectedVersion.active(instanceId: iosStore.instanceId, syncSeq: v1.syncSeq)
            )
            XCTFail("Expected STALE_VERSION on stale delete")
        } catch let SyncCoreError.staleVersion(ctx) {
            XCTAssertEqual(ctx.code, .staleVersion)
            XCTAssertEqual(ctx.actualSyncSeq, overwritten.syncSeq)
        }
        XCTAssertEqual(try iosStore.currentSyncSeq(), seqBeforeBadDelete)

        let delRes = try iosStore.deleteDiary(
            date: date,
            expected: try ExpectedVersion.active(instanceId: iosStore.instanceId, syncSeq: overwritten.syncSeq)
        )
        XCTAssertTrue(delRes.deleted)
        XCTAssertEqual(delRes.resourceState, .deleted)
        XCTAssertNotNil(delRes.deletedAt)

        // Matched delete on already-deleted tombstone -> deleted=false, zero seq bump!
        let seqAfterDel = try iosStore.currentSyncSeq()
        let delIdem = try iosStore.deleteDiary(
            date: date,
            expected: try ExpectedVersion.deleted(instanceId: iosStore.instanceId, syncSeq: delRes.syncSeq)
        )
        XCTAssertFalse(delIdem.deleted)
        XCTAssertEqual(delIdem.resourceState, .deleted)
        XCTAssertEqual(try iosStore.currentSyncSeq(), seqAfterDel)

        // Matched delete on never-existed date -> deleted=false, zero seq bump!
        let absentDel = try iosStore.deleteDiary(
            date: "2026-12-20",
            expected: try ExpectedVersion.absent(instanceId: iosStore.instanceId)
        )
        XCTAssertFalse(absentDel.deleted)
        XCTAssertEqual(absentDel.resourceState, .absent)
        XCTAssertEqual(try iosStore.currentSyncSeq(), seqAfterDel)

        // 8. Soft-deleted tombstone recreation: absent(0) REJECTED; deleted(N) SUCCEEDS and advances DVV!
        do {
            _ = try iosStore.saveDiary(
                date: date,
                contentMd: "recreate with wrong absent baseline",
                expected: try ExpectedVersion.absent(instanceId: iosStore.instanceId)
            )
            XCTFail("Expected STALE_VERSION on absent(0) against deleted tombstone")
        } catch let SyncCoreError.staleVersion(ctx) {
            XCTAssertEqual(ctx.code, .staleVersion)
            XCTAssertEqual(ctx.actualState, .deleted)
            XCTAssertEqual(ctx.actualSyncSeq, delRes.syncSeq)
            XCTAssertNotNil(ctx.actualDeletedAt)
            XCTAssertNil(ctx.latestDiary)
        }

        let recreated = try iosStore.saveDiary(
            date: date,
            contentMd: "recreated cleanly from tombstone",
            expected: try ExpectedVersion.deleted(instanceId: iosStore.instanceId, syncSeq: delRes.syncSeq)
        )
        XCTAssertEqual(recreated.contentMd, "recreated cleanly from tombstone")
        XCTAssertFalse(recreated.isDeleted)
        XCTAssertGreaterThan(recreated.vv.counter(for: iosStore.instanceId), overwritten.vv.counter(for: iosStore.instanceId))
    }

    func testExactWireBoundariesPullContextInvariantsAndHostSeqFloorMonotonicity() async throws {
        let clock = try MutableClock()
        let (nodeDir, nodeStore) = try makeNode(prefix: "win", clock: clock)
        let (iosDir, iosStore) = try makeNode(prefix: "ios", clock: clock)
        defer {
            nodeStore.db.close()
            iosStore.db.close()
            try? FileManager.default.removeItem(at: nodeDir)
            try? FileManager.default.removeItem(at: iosDir)
        }

        // 1. P1-04: Measure exact wire byte lengths for Pull Page Wire vs Push Batch Wire
        try nodeStore.saveDiary(
            date: "2026-12-14",
            contentMd: String(repeating: "A", count: 2000),
            expected: try ExpectedVersion.absent(instanceId: nodeStore.instanceId)
        )
        let probePull = try nodeStore.getChangesPage(
            sinceSeq: 0,
            targetPeerId: iosStore.instanceId,
            maxBytes: 1024,
            hardLimitBytes: 16384,
            forPush: false
        )
        let probePush = try nodeStore.getChangesPage(
            sinceSeq: 0,
            targetPeerId: iosStore.instanceId,
            maxBytes: 1024,
            hardLimitBytes: 16384,
            forPush: true
        )
        let exactPullLen = try XCTUnwrap(probePull.encodedWireData?.count)
        let exactPushLen = try XCTUnwrap(probePush.batch.encodedWireData?.count)
        XCTAssertLessThan(exactPushLen, exactPullLen)

        // Verify hardLimit - 1 (fail 413), hardLimit (pass), hardLimit + 1 (pass) for BOTH directions!
        for (forPush, exactLen) in [(false, exactPullLen), (true, exactPushLen)] {
            // hardLimit == exactLen + 1 -> PASS
            let pPlus1 = try nodeStore.getChangesPage(
                sinceSeq: 0,
                targetPeerId: iosStore.instanceId,
                maxBytes: 512,
                hardLimitBytes: exactLen + 1,
                forPush: forPush
            )
            let wPlus1 = forPush ? pPlus1.batch.encodedWireData : pPlus1.encodedWireData
            XCTAssertEqual(wPlus1?.count, exactLen)

            // hardLimit == exactLen -> PASS (no conservative +16 false rejection!)
            let pExact = try nodeStore.getChangesPage(
                sinceSeq: 0,
                targetPeerId: iosStore.instanceId,
                maxBytes: 512,
                hardLimitBytes: exactLen,
                forPush: forPush
            )
            let wExact = forPush ? pExact.batch.encodedWireData : pExact.encodedWireData
            XCTAssertEqual(wExact?.count, exactLen)

            // hardLimit == exactLen - 1 -> PAYLOAD_TOO_LARGE
            do {
                _ = try nodeStore.getChangesPage(
                    sinceSeq: 0,
                    targetPeerId: iosStore.instanceId,
                    maxBytes: 512,
                    hardLimitBytes: exactLen - 1,
                    forPush: forPush
                )
                XCTFail("Expected PAYLOAD_TOO_LARGE at exactLen - 1 (forPush=\(forPush))")
            } catch let SyncCoreError.payloadTooLarge(code, _, table, pk, syncSeq, limitBytes) {
                XCTAssertEqual(code, "PAYLOAD_TOO_LARGE")
                XCTAssertEqual(table, "diary")
                XCTAssertEqual(pk, "2026-12-14")
                XCTAssertEqual(syncSeq, 1)
                XCTAssertEqual(limitBytes, exactLen - 1)
            }
        }

        // 2. P2-01: Gapped intermediate page & intermediate max_seq == upper_seq rejected before cursor advance
        let engine = SyncEngine(store: iosStore)
        do {
            _ = try await engine.syncWith(
                transport: InMemoryPeerTransport(hostStore: nodeStore, forceGappedIntermediatePage: true),
                syncBlobs: false
            )
            XCTFail("Expected INVALID_SYNC_PAGE on gapped intermediate page")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "INVALID_SYNC_PAGE")
        }
        XCTAssertEqual(try iosStore.getCursor(peerInstanceId: nodeStore.instanceId).lastPulledSeq, 0)

        do {
            _ = try await engine.syncWith(
                transport: InMemoryPeerTransport(hostStore: nodeStore, forceIntermediateAtUpperSeq: true),
                syncBlobs: false
            )
            XCTFail("Expected INVALID_SYNC_PAGE on intermediate page with max_seq == upper_seq")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "INVALID_SYNC_PAGE")
        }
        XCTAssertEqual(try iosStore.getCursor(peerInstanceId: nodeStore.instanceId).lastPulledSeq, 0)

        // 3. P2-02: Handshake observes host seq=10, first pull returns current_seq=1 -> PEER_SEQ_REGRESSED!
        do {
            _ = try await engine.syncWith(
                transport: InMemoryPeerTransport(hostStore: nodeStore, helloSeqOverride: 10),
                syncBlobs: false
            )
            XCTFail("Expected PEER_SEQ_REGRESSED when pull current_seq < hello current_sync_seq")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "PEER_SEQ_REGRESSED")
        }
        XCTAssertEqual(try iosStore.getCursor(peerInstanceId: nodeStore.instanceId).lastPulledSeq, 0)
    }
}
