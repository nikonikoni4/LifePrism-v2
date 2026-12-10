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
    private var forceFalseEof: Bool
    private var downloadCalls = 0
    private var uploadCalls = 0
    private var pushBatchCalls = 0

    init(
        hostStore: SqliteSyncStore,
        failDownloadAtCall: Int? = nil,
        failUploadAtCall: Int? = nil,
        forceFalseEof: Bool = false
    ) {
        self.hostStore = hostStore
        self.failDownloadAtCall = failDownloadAtCall
        self.failUploadAtCall = failUploadAtCall
        self.forceFalseEof = forceFalseEof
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

    private func recordPushBatch() {
        lock.lock()
        pushBatchCalls += 1
        lock.unlock()
    }

    func getPushBatchCalls() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return pushBatchCalls
    }

    func hello() async throws -> SyncHello {
        try SyncHello(
            instanceId: hostStore.instanceId,
            protocolVersion: SyncProtocolConstants.protocolVersion,
            currentSyncSeq: try hostStore.currentSyncSeq(),
            serverTimeUtc: formatUtcMicros(hostStore.db.clock.nowUtcMicros()),
            registeredTables: hostStore.registeredTables
        )
    }

    func pullChanges(clientInstanceId: String, sinceSeq: Int64) async throws -> SyncChangesBatch {
        try hostStore.getChangesSince(sinceSeq: sinceSeq, targetPeerId: clientInstanceId)
    }

    func pushChanges(_ batch: SyncChangesBatch) async throws -> PushAck {
        recordPushBatch()
        let res = try hostStore.applyBatch(batch, advancePullCursor: false)
        return PushAck(
            hostInstanceId: hostStore.instanceId,
            ackedClientSeq: batch.maxSeq,
            mutated: Int64(res.mutated),
            hostCurrentSeq: res.localSyncSeq,
            requiresRepull: res.generatedLocalMerges > 0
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
        try winStore.saveDiary(date: "2026-12-10", contentMd: "Windows offline entry")
        clock.advance(seconds: 5)
        try iosStore.saveDiary(date: "2026-12-10", contentMd: "iOS newer offline entry")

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

        // 1. Idempotent saveDiary must NOT bump sync_seq or VV
        let first = try iosStore.saveDiary(date: "2026-12-01", contentMd: "Hello\r\nWorld")
        let again = try iosStore.saveDiary(date: "2026-12-01", contentMd: "Hello\nWorld")
        XCTAssertEqual(first.syncSeq, again.syncSeq)
        XCTAssertEqual(first.vv, again.vv)

        // 2. Stale expectedSyncSeq must throw DIARY_STALE_BASE without overwriting
        XCTAssertThrowsError(try iosStore.saveDiary(date: "2026-12-01", contentMd: "Stale draft", expectedSyncSeq: 0)) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "DIARY_STALE_BASE")
        }
        XCTAssertEqual(try iosStore.getDiary(date: "2026-12-01")?.contentMd, "Hello\nWorld")

        // 3. Windowed multi-batch push splits large backlog across multiple pushChanges calls
        for day in 2...6 {
            clock.advance(seconds: 1)
            let d = String(format: "2026-12-%02d", day)
            try iosStore.saveDiary(date: d, contentMd: String(repeating: "x", count: 400))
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
}
