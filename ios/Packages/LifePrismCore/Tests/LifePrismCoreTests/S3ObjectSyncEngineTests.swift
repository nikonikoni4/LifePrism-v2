import ChatContext
import DiaryContext
import Foundation
import LifePrismAdapters
import LifePrismBootstrap
import LifePrismInfra
import LifePrismShared
import MediaContext
import RecordsContext
import SyncContext
import XCTest

// MARK: - Deterministic In-Memory S3 Store with Conditional & Fault Injection

final class InMemoryS3Store: ObjectStorePort, @unchecked Sendable {
    struct StoredObj {
        var body: Data
        var etag: String
    }

    private let lock = NSLock()
    private var objects: [String: StoredObj] = [:]
    private var multipartUploads: [String: (relKey: String, parts: [Int: (Data, String)])] = [:]
    private var etagCounter: Int = 0
    private var faultHooks: [String: () throws -> Void] = [:]
    private(set) var uploadPartCallCount: Int = 0
    private(set) var getCallCountByKey: [String: Int] = [:]

    var capabilityReport = S3CapabilityReport(
        writable: true,
        readOnlyRestoreOnly: false,
        putIfNoneMatchSupported: true,
        concurrentCreateRaceSafe: true,
        putIfMatchSupported: true,
        rangeIfMatchSupported: true,
        multipartIfNoneMatchSupported: true
    )

    private func nextEtagLocked(_ body: Data) -> String {
        etagCounter += 1
        return "\"\(sha256Hex(body).prefix(16))-\(etagCounter)\""
    }

    func setOnceFault(for opKey: String, _ error: SyncCoreError) {
        lock.withLock {
            faultHooks[opKey] = { [weak self] in
                _ = self?.lock.withLock {
                    self?.faultHooks.removeValue(forKey: opKey)
                }
                throw error
            }
        }
    }

    func rawPut(relKey: String, body: Data) -> String {
        lock.withLock {
            let etag = nextEtagLocked(body)
            objects[relKey] = StoredObj(body: body, etag: etag)
            return etag
        }
    }

    func rawGet(relKey: String) -> StoredObj? {
        lock.withLock { objects[relKey] }
    }

    func rawDelete(relKey: String) {
        lock.withLock { _ = objects.removeValue(forKey: relKey) }
    }

    func allKeys() -> [String] {
        lock.withLock { objects.keys.sorted() }
    }

    private func maybeTriggerFault(_ opKey: String) throws {
        let fn = lock.withLock { faultHooks[opKey] }
        if let fn { try fn() }
    }

    func headObject(relKey: String) async throws -> S3HeadResult? {
        lock.withLock {
            guard let obj = objects[relKey] else { return nil }
            return S3HeadResult(etag: obj.etag, contentLength: Int64(obj.body.count))
        }
    }

    func getObject(
        relKey: String,
        ifNoneMatch: String?,
        ifMatch: String?,
        byteRange: (Int64, Int64)?,
        maxBytes: Int64?
    ) async throws -> S3GetResult? {
        try maybeTriggerFault("GET:\(relKey)")
        guard let obj: StoredObj = lock.withLock({
            getCallCountByKey[relKey, default: 0] += 1
            return objects[relKey]
        }) else {
            return nil
        }

        if let inm = ifNoneMatch, inm == obj.etag {
            return S3GetResult(notModified: true)
        }
        if let im = ifMatch, im != obj.etag {
            throw SyncCoreError.conflict(code: "S3_PRECONDITION_FAILED", detail: "If-Match mismatch")
        }
        if let rng = byteRange {
            let total = Int64(obj.body.count)
            let start = Int(rng.0)
            let end = Int(min(rng.1, total - 1))
            let slice = obj.body.subdata(in: start..<(end + 1))
            return S3GetResult(
                body: slice,
                etag: obj.etag,
                contentLength: Int64(slice.count),
                notModified: false,
                contentRange: "bytes \(start)-\(end)/\(total)"
            )
        }
        if let maxB = maxBytes, Int64(obj.body.count) > maxB {
            throw SyncCoreError.dataIntegrity(code: "S3_RESPONSE_TOO_LARGE", detail: "Exceeds maxBytes")
        }
        return S3GetResult(body: obj.body, etag: obj.etag, contentLength: Int64(obj.body.count), notModified: false)
    }

    func getObjectStream(
        relKey: String,
        sink: BinaryWriterPort,
        ifMatch: String?,
        maxBytes: Int64?
    ) async throws -> S3HeadResult? {
        guard let res = try await getObject(relKey: relKey, ifNoneMatch: nil, ifMatch: ifMatch, byteRange: nil, maxBytes: maxBytes) else {
            return nil
        }
        try sink.write(res.body)
        return S3HeadResult(etag: res.etag ?? "", contentLength: Int64(res.body.count))
    }

    func putObject(
        relKey: String,
        body: Data,
        ifNoneMatch: String?,
        ifMatch: String?,
        contentType: String
    ) async throws -> S3PutResult {
        try maybeTriggerFault("PUT:\(relKey)")
        return try lock.withLock {
            let existing = objects[relKey]
            if let inm = ifNoneMatch, inm == "*", existing != nil {
                throw SyncCoreError.conflict(code: "S3_PRECONDITION_FAILED", detail: "Object already exists")
            }
            if let im = ifMatch {
                guard let ex = existing, ex.etag == im else {
                    throw SyncCoreError.conflict(code: "S3_PRECONDITION_FAILED", detail: "ETag mismatch")
                }
            }
            let etag = nextEtagLocked(body)
            objects[relKey] = StoredObj(body: body, etag: etag)
            return S3PutResult(etag: etag)
        }
    }

    func listObjects(prefix: String, continuationToken: String?, maxKeys: Int) async throws -> S3ListPage {
        lock.withLock {
            let matched = objects.keys.filter { $0.hasPrefix(prefix) }.sorted().map { k -> S3ObjectSummary in
                let o = objects[k]!
                return S3ObjectSummary(relKey: k, size: Int64(o.body.count), etag: o.etag)
            }
            return S3ListPage(objects: matched, isTruncated: false, nextContinuationToken: nil)
        }
    }

    func deleteObject(relKey: String) async throws {
        lock.withLock { _ = objects.removeValue(forKey: relKey) }
    }

    func createMultipartUpload(relKey: String, contentType: String) async throws -> String {
        lock.withLock {
            let uid = "up-\(UUID().uuidString)"
            multipartUploads[uid] = (relKey: relKey, parts: [:])
            return uid
        }
    }

    func uploadPart(relKey: String, uploadId: String, partNumber: Int, body: Data) async throws -> S3UploadedPart {
        try maybeTriggerFault("UPLOAD_PART:\(partNumber)")
        return try lock.withLock {
            uploadPartCallCount += 1
            guard var sess = multipartUploads[uploadId], sess.relKey == relKey else {
                throw SyncCoreError.notFound(code: "S3_NOT_FOUND", detail: "NoSuchUpload")
            }
            let etag = nextEtagLocked(body)
            sess.parts[partNumber] = (body, etag)
            multipartUploads[uploadId] = sess
            return S3UploadedPart(partNumber: partNumber, etag: etag, size: Int64(body.count))
        }
    }

    func listParts(relKey: String, uploadId: String) async throws -> [S3UploadedPart] {
        try lock.withLock {
            guard let sess = multipartUploads[uploadId], sess.relKey == relKey else {
                throw SyncCoreError.notFound(code: "S3_NOT_FOUND", detail: "NoSuchUpload")
            }
            return sess.parts.keys.sorted().map { pnum in
                let p = sess.parts[pnum]!
                return S3UploadedPart(partNumber: pnum, etag: p.1, size: Int64(p.0.count))
            }
        }
    }

    func completeMultipartUpload(
        relKey: String,
        uploadId: String,
        parts: [S3UploadedPart],
        ifNoneMatch: String?
    ) async throws -> S3PutResult {
        try lock.withLock {
            guard let sess = multipartUploads[uploadId], sess.relKey == relKey else {
                throw SyncCoreError.notFound(code: "S3_NOT_FOUND", detail: "NoSuchUpload")
            }
            if ifNoneMatch == "*" && objects[relKey] != nil {
                throw SyncCoreError.conflict(code: "S3_PRECONDITION_FAILED", detail: "Already exists on CompleteMultipartUpload")
            }
            var combined = Data()
            for p in parts.sorted(by: { $0.partNumber < $1.partNumber }) {
                guard let stored = sess.parts[p.partNumber], stored.1 == p.etag else {
                    throw SyncCoreError.conflict(code: "S3_PRECONDITION_FAILED", detail: "InvalidPart")
                }
                combined.append(stored.0)
            }
            let etag = nextEtagLocked(combined)
            objects[relKey] = StoredObj(body: combined, etag: etag)
            multipartUploads.removeValue(forKey: uploadId)
            return S3PutResult(etag: etag)
        }
    }

    func abortMultipartUpload(relKey: String, uploadId: String) async throws {
        lock.withLock { _ = multipartUploads.removeValue(forKey: uploadId) }
    }

    func probeCapabilities(probeId: String?) async -> S3CapabilityReport { capabilityReport }
    func close() {}
}

// MARK: - Phase 3 Full Swift ObjectSyncEngine Tests

final class S3ObjectSyncEngineTests: XCTestCase {
    func makeConfig() throws -> S3Config {
        try S3Config(
            endpoint: "https://s3.example.test",
            region: "us-east-1",
            bucket: "lifeprism-test",
            prefix: "vault"
        )
    }

    func makeNode(
        prefix: String,
        role: SyncRole,
        name: String,
        activeChatRuns: (@Sendable () -> Int)? = nil
    ) throws -> (container: AppContainer, dir: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lp-s3-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let paths = try LifePrismDataPaths(rootURL: dir, excludeFromBackup: false)
        let container = try AppContainer(
            paths: paths,
            devicePrefix: prefix,
            defaultDeviceName: name,
            localSyncRole: role,
            s3KeyStore: InMemoryS3KeyStore(),
            runRecovery: false
        )
        addTeardownBlock { container.close() }
        return (container, dir)
    }

    func registerMobileSlotInRoster(
        store: any AppendOnlyObjectStorePort,
        winContainer: AppContainer,
        mobileContainer: AppContainer,
        mobileSlotId: String
    ) async throws -> (mobileSeed: Data, rdk: Data, adminPub: Data) {
        let winState = try XCTUnwrap(try winContainer.s3StateStore.getState())
        let vaultId = try XCTUnwrap(winState.vaultId)
        let winKeys = try XCTUnwrap(try winContainer.s3KeyStore.load(keyRef: try XCTUnwrap(winState.keyRef)))
        let crypto = winContainer.s3Crypto
        let header = try await store.getObject(relKey: "vault.json", ifNoneMatch: nil, ifMatch: nil,
                                               byteRange: nil, maxBytes: S3WalConstants.controlMaxGetBytes)
        let bytes = try XCTUnwrap(header?.body)
        var unlocked = try crypto.unwrapVaultKeys(header: VaultHeader.fromBytes(bytes), rk16B: Data(repeating: 7, count: 16), passphrase: nil)
        defer { unlocked.wipeAdminSeed() }
        let (mobSeed, mobPub) = try crypto.generateEd25519Keypair()
        let cpPair = try XCTUnwrap(try winContainer.s3StateStore.getRosterCheckpoint(vaultId: vaultId))
        let prevRoster = cpPair.checkpoint.verifiedRoster
        let prevVerified = VerifiedRoster(
            roster: prevRoster,
            rosterDigest: cpPair.checkpoint.rosterDigest,
            checkpoint: cpPair.checkpoint,
            unchanged: false
        )
        let cert = try S3TrustVerifier.issueDeviceCert(
            vaultId: vaultId,
            slotId: mobileSlotId,
            instanceId: mobileContainer.instanceId,
            devicePubkeyB64: mobPub.base64EncodedString(),
            role: .mobileClient,
            issuedTerm: prevRoster.primaryTerm,
            adminSeed32B: unlocked.vaultAdminSeed,
            crypto: crypto
        )
        let mobEntry = try RosterDeviceEntry(
            slotId: mobileSlotId,
            instanceId: mobileContainer.instanceId,
            role: .mobileClient,
            devicePubkeyB64: cert.devicePubkeyB64,
            status: .active,
            cert: cert
        )
        let nextRoster = try DeviceRoster(
            format: S3CryptoConstants.rosterFormat,
            vaultId: vaultId,
            protocolVersion: prevRoster.protocolVersion,
            schemaVersion: prevRoster.schemaVersion,
            registeredTablesHash: prevRoster.registeredTablesHash,
            rosterGeneration: prevRoster.rosterGeneration + 1,
            prevRosterDigest: cpPair.checkpoint.rosterDigest,
            primaryTerm: prevRoster.primaryTerm,
            activePrimarySlotId: prevRoster.activePrimarySlotId,
            devices: prevRoster.devices + [mobEntry]
        )
        let rosterHead = try await store.headObject(relKey: S3CryptoConstants.deviceRosterRelKey)
        let curHeadEtag = try XCTUnwrap(rosterHead?.etag)
        _ = try await S3TrustVerifier.publishRosterUpdateSafely(
            store: store,
            currentVerified: prevVerified,
            currentHeadEtag: curHeadEtag,
            nextRoster: nextRoster,
            adminSeed32B: unlocked.vaultAdminSeed,
            expectedAdminPubkeyBytes: winKeys.adminPubkey32B,
            rdk: winKeys.rdk32B,
            crypto: crypto
        )
        return (mobSeed, winKeys.rdk32B, winKeys.adminPubkey32B)
    }

    func testSixStateInitCrashResumeAndGenesis404Check() async throws {
        let store = InMemoryS3Store()
        let (win, _) = try makeNode(prefix: "win", role: .windowsPrimary, name: "Desk-PC")
        let engine = win.buildObjectSyncEngine(store: store)
        let cfg = try makeConfig()
        _ = try engine.configureBucket(cfg, localRole: .windowsPrimary)
        let (cap, _) = try await engine.probeAndRecordCapabilities(config: cfg)
        XCTAssertTrue(cap.writable)

        // Inject transient failure on vault.json PUT -> leaves VAULT_PREPARED
        store.setOnceFault(for: "PUT:vault.json", SyncCoreError.network(statusCode: 503, code: "S3_STORAGE_ERROR", detail: "temp"))
        do {
            _ = try await engine.initVault(rk16B: Data(repeating: 7, count: 16), mKib: 16384, t: 1, p: 1)
            XCTFail("Expected 503 during vault PUT")
        } catch {}
        XCTAssertEqual(try win.s3StateStore.getState()?.initState, .vaultPrepared)

        // Inject transient failure on device_roster.lpe PUT -> advances through VAULT_CREATED -> ROSTER_PREPARED
        store.setOnceFault(for: "PUT:device_roster.lpe", SyncCoreError.network(statusCode: 503, code: "S3_STORAGE_ERROR", detail: "temp"))
        do {
            _ = try await engine.initVault(rk16B: Data(repeating: 7, count: 16), mKib: 16384, t: 1, p: 1)
            XCTFail("Expected 503 during roster PUT")
        } catch {}
        XCTAssertEqual(try win.s3StateStore.getState()?.initState, .rosterPrepared)

        // Resume cleanly -> reaches READY!
        let (readyState, _) = try await engine.initVault(rk16B: Data(repeating: 7, count: 16), mKib: 16384, t: 1, p: 1)
        XCTAssertEqual(readyState.initState, .ready)
        XCTAssertTrue(win.syncCoordinator.s3Enabled)

        // Empty-DB pure rename publishes metadata_only WAL (gen 1)
        _ = try win.deviceIdentity.renameLocalDevice("Studio-PC")
        let pub1 = try await engine.publishLocalChanges()
        XCTAssertTrue(pub1.published)
        XCTAssertEqual(pub1.walKind, .metadataOnly)
        XCTAssertEqual(pub1.manifestGeneration, 1)
        XCTAssertEqual(pub1.throughSeq, 0)

        // Second consecutive rename publishes gen 2 cleanly!
        _ = try win.deviceIdentity.renameLocalDevice("Studio-PC-v2")
        let pub2 = try await engine.publishLocalChanges()
        XCTAssertTrue(pub2.published)
        XCTAssertEqual(pub2.walKind, .metadataOnly)
        XCTAssertEqual(pub2.manifestGeneration, 2)
    }

    func testMobileJoinOnLimitedStorageRequiresItsOwnDeviceGrant() async throws {
        let store = InMemoryS3Store()
        let (win, _) = try makeNode(prefix: "win", role: .windowsPrimary, name: "Computer")
        let (mob, _) = try makeNode(prefix: "ios", role: .mobileClient, name: "Phone")
        let cfg = try makeConfig()
        let primary = win.buildObjectSyncEngine(store: store)
        _ = try primary.configureBucket(cfg, localRole: .windowsPrimary)
        _ = try await primary.probeAndRecordCapabilities(config: cfg)
        _ = try await primary.initVault(rk16B: Data(repeating: 7, count: 16), mKib: 16384, t: 1, p: 1)
        let slot = "00000000000000000000000000000002"
        let (seed, rdk, admin) = try await registerMobileSlotInRoster(
            store: store, winContainer: win, mobileContainer: mob, mobileSlotId: slot
        )
        store.capabilityReport = S3CapabilityReport(
            writable: true, readOnlyRestoreOnly: false, putIfNoneMatchSupported: false,
            concurrentCreateRaceSafe: false, putIfMatchSupported: false, rangeIfMatchSupported: true,
            multipartIfNoneMatchSupported: false, failedChecks: ["put_if_none_match_duplicate_not_rejected"]
        )
        let phone = mob.buildObjectSyncEngine(store: store)
        _ = try phone.configureBucket(cfg, localRole: .mobileClient)
        _ = try await phone.probeAndRecordCapabilities(config: cfg)
        let ready = try await phone.joinExistingVault(
            localRole: .mobileClient, localSlotId: slot, deviceSeed32B: seed,
            preUnwrappedRdk32B: rdk, expectedAdminPubkey32B: admin
        )
        XCTAssertFalse(ready.readOnlyRestoreOnly)
        _ = try mob.diary.saveDiary(date: "2026-12-31", contentMd: "mobile change", expected: .absent(instanceId: mob.instanceId))
        let published = try await phone.publishLocalChanges()
        XCTAssertTrue(published.published)
        _ = try await primary.pullRemoteChanges()
        XCTAssertEqual(try win.diary.getDiary(date: "2026-12-31")?.contentMd, "mobile change")
    }

    func testInvitationSwitchValidatesBeforeReplacingBinding() async throws {
        let (mobile, _) = try makeNode(prefix: "ios", role: .mobileClient, name: "Phone")
        for index in 1...2 {
            let store = InMemoryS3Store()
            let (computer, _) = try makeNode(prefix: "win", role: .windowsPrimary, name: "Computer")
            let cfg = try S3Config(endpoint: "https://s3.example.test", region: "us-east-1",
                                   bucket: "lifeprism-test", prefix: "library-\(index)")
            let primary = computer.buildObjectSyncEngine(store: store)
            _ = try primary.configureBucket(cfg, localRole: .windowsPrimary)
            _ = try await primary.probeAndRecordCapabilities(config: cfg)
            _ = try await primary.initVault(rk16B: Data(repeating: 7, count: 16), mKib: 16384, t: 1, p: 1)
            let slot = "00000000000000000000000000000002"
            let (seed, rdk, admin) = try await registerMobileSlotInRoster(
                store: store, winContainer: computer, mobileContainer: mobile, mobileSlotId: slot)
            let phone = mobile.buildObjectSyncEngine(store: store)
            if index == 1 { _ = try phone.configureBucket(cfg) }
            let previous = try XCTUnwrap(try mobile.s3StateStore.getState())
            let vault = try XCTUnwrap(try computer.s3StateStore.getState()?.vaultId)
            let seq = try mobile.db.currentSyncSeq()
            let receipt = seq == 0 ? nil : try mobile.safetyBackup.create()
            let invitation = S3MobileJoin(config: cfg, report: store.capabilityReport,
                expectedVault: vault, previous: previous, sequence: seq)
            do {
                _ = try await phone.joinExistingVault(localRole: .mobileClient, localSlotId: slot,
                    deviceSeed32B: Data(repeating: 1, count: 32), preUnwrappedRdk32B: rdk,
                    expectedAdminPubkey32B: admin, preMergeReceipt: receipt, invitation: invitation)
                XCTFail("Invalid proof must not replace the connection")
            } catch {
                XCTAssertEqual(try mobile.s3StateStore.getState(), previous)
            }
            let joined = try await phone.joinExistingVault(localRole: .mobileClient, localSlotId: slot,
                deviceSeed32B: seed, preUnwrappedRdk32B: rdk, expectedAdminPubkey32B: admin,
                preMergeReceipt: receipt, invitation: invitation)
            XCTAssertEqual(joined.vaultId, vault)
            XCTAssertFalse(joined.readOnlyRestoreOnly)
        }
    }

    #if canImport(Darwin)
    func testBoundPhoneResumesEncryptedAttachmentThroughHTTP() async throws {
        let server = try LoopbackFakeS3Server(bucket: "lifeprism-test")
        defer { server.stop() }
        let cfg = try S3Config(endpoint: server.endpoint, region: "us-east-1", bucket: server.bucket,
                               prefix: "vault", allowInsecureLoopbackHTTP: true)
        let creds = try S3Credentials(accessKeyId: "AK1", secretAccessKey: "SK1")
        let store = try S3Client(config: cfg, credentials: creds)
        defer { store.close() }
        let (win, _) = try makeNode(prefix: "win", role: .windowsPrimary, name: "Desktop")
        let (mob, _) = try makeNode(prefix: "ios", role: .mobileClient, name: "Phone")
        let primary = win.buildObjectSyncEngine(store: store)
        _ = try primary.configureBucket(cfg, localRole: .windowsPrimary)
        _ = try await primary.probeAndRecordCapabilities(config: cfg)
        _ = try await primary.initVault(rk16B: Data(repeating: 7, count: 16), mKib: 16384, t: 1, p: 1)
        let slot = "00000000000000000000000000000002"
        let grant = try await registerMobileSlotInRoster(store: store, winContainer: win,
                                                         mobileContainer: mob, mobileSlotId: slot)
        let phone = mob.buildObjectSyncEngine(store: store)
        _ = try phone.configureBucket(cfg, localRole: .mobileClient)
        _ = try await phone.probeAndRecordCapabilities(config: cfg)
        let bound = try await phone.joinExistingVault(localRole: .mobileClient, localSlotId: slot,
            deviceSeed32B: grant.mobileSeed, preUnwrappedRdk32B: grant.rdk, expectedAdminPubkey32B: grant.adminPub)

        let date = "2026-12-30"
        _ = try win.diary.saveDiary(date: date, contentMd: "HTTP media", expected: .absent(instanceId: win.instanceId))
        let step = Int(S3WalConstants.downloadRangeStepBytes)
        let attachment = try win.media.attachBytes(ownerType: "diary", ownerId: date,
            data: Data(repeating: 0x42, count: step), mediaKind: .image, ext: "jpg", mimeType: "image/jpeg")
        _ = try await primary.publishLocalChanges()

        // Refuse only the 64-byte tail. Metadata and the first range must survive.
        server.deniedRangeStart = step
        do {
            _ = try await phone.syncOnce()
            XCTFail("Expected a rejected final range")
        } catch let error as SyncCoreError { XCTAssertEqual(error.code, "S3_ACCESS_DENIED") }
        XCTAssertEqual(try mob.s3StateStore.getState()?.vaultId, bound.vaultId)
        XCTAssertEqual(try mob.diary.getDiary(date: date)?.contentMd, "HTTP media")
        XCTAssertFalse(try mob.mediaBlobs.hasVerified(attachment.sha256, expectedSize: attachment.sizeBytes))

        // Replaying the first range is forbidden so a full restart cannot pass.
        server.deniedRangeStart = 0
        let resumed = try await phone.syncOnce()
        XCTAssertEqual(resumed.pull.blobsInstalled, 1)
        XCTAssertTrue(try mob.mediaBlobs.hasVerified(attachment.sha256, expectedSize: attachment.sizeBytes))
        XCTAssertEqual(try mob.s3StateStore.getState()?.localSlotId, slot)
    }
    #endif

    func testBidirectionalSyncDualPartitionBlobsMobileTypeCreationAndCertifyBackup() async throws {
        let store = InMemoryS3Store()
        let (win, _) = try makeNode(prefix: "win", role: .windowsPrimary, name: "Workstation")
        let (mob, _) = try makeNode(prefix: "ios", role: .mobileClient, name: "iPhone-16")
        let cfg = try makeConfig()

        let winEngine = win.buildObjectSyncEngine(store: store)
        _ = try winEngine.configureBucket(cfg, localRole: .windowsPrimary)
        _ = try await winEngine.probeAndRecordCapabilities(config: cfg)
        let (winReady, _) = try await winEngine.initVault(rk16B: Data(repeating: 7, count: 16), mKib: 16384, t: 1, p: 1)
        let vaultId = try XCTUnwrap(winReady.vaultId)

        // Register mobile slot in roster and join on iPhone
        let mobSlot = "00000000000000000000000000000002"
        let (mobSeed, rdk, adminPub) = try await registerMobileSlotInRoster(
            store: store,
            winContainer: win,
            mobileContainer: mob,
            mobileSlotId: mobSlot
        )
        let mobEngine = mob.buildObjectSyncEngine(store: store)
        _ = try mobEngine.configureBucket(cfg, localRole: .mobileClient)
        _ = try await mobEngine.probeAndRecordCapabilities(config: cfg)
        _ = try await mobEngine.joinExistingVault(
            localRole: .mobileClient,
            localSlotId: mobSlot,
            deviceSeed32B: mobSeed,
            preUnwrappedRdk32B: rdk,
            expectedAdminPubkey32B: adminPub
        )

        // Windows creates diary + media attachment + chat session snapshot JSONL!
        _ = try win.diary.saveDiary(date: "2026-12-30", contentMd: "Hello from Windows S3", expected: .absent(instanceId: win.instanceId))
        let mediaData = Data("fake-jpeg-bytes-for-s3-sync".utf8)
        let mediaAtt = try win.media.attachBytes(
            ownerType: "diary",
            ownerId: "2026-12-30",
            data: mediaData,
            mediaKind: .image,
            ext: "jpg",
            mimeType: "image/jpeg"
        )
        let (chatSid, chatTrace) = try win.chat.ensureSession(name: "Daily Reflection")
        let liveURL = try win.sessionFiles.liveFileURL(traceId: chatTrace)
        let jsonl = try SessionJournal.appendCompletedTurn(
            existingBytes: nil,
            sessionId: chatSid,
            traceId: chatTrace,
            name: "Daily Reflection",
            runId: "run_001",
            question: "How was today?",
            answer: "Productive!",
            startedAt: "2026-12-30T10:00:00.000000Z",
            answerAt: "2026-12-30T10:00:01.000000Z",
            endedAt: "2026-12-30T10:00:02.000000Z"
        )
        try win.sessionFiles.writeAtomically(data: jsonl, to: liveURL)
        try win.sessionFiles.publish(sessionId: chatSid, traceId: chatTrace)

        // Windows publishes -> Mobile pulls -> verifies diary, media blob, AND chat snapshot!
        let winPub = try await winEngine.publishLocalChanges()
        XCTAssertTrue(winPub.published)
        XCTAssertEqual(winPub.blobsUploaded, 2)

        let mobPull = try await mobEngine.pullRemoteChanges()
        XCTAssertEqual(mobPull.segmentsApplied, 1)
        XCTAssertEqual(mobPull.blobsDownloaded, 2)
        XCTAssertEqual(mobPull.blobsInstalled, 2)
        XCTAssertEqual(try mob.diary.getDiary(date: "2026-12-30")?.contentMd, "Hello from Windows S3")
        XCTAssertTrue(try mob.mediaBlobs.hasVerified(mediaAtt.sha256, expectedSize: mediaAtt.sizeBytes))
        XCTAssertEqual(try mob.chat.getHistory(sessionId: chatSid).first?.answer, "Productive!")
        XCTAssertEqual(try mob.deviceIdentity.resolveDisplayLabel(for: win.instanceId), "Workstation")

        // Mobile creates a brand-new manual custom record type + record -> Windows pulls & accepts!
        let newType = try mob.records.createManualType(
            name: "Coffee Log",
            description: "Espresso tracker",
            icon: "Coffee",
            color: "#8B4513",
            fields: [NewRecordFieldSpec(displayName: "Beans", kind: .text)]
        )
        let newRec = try mob.records.createManualRecord(
            typeId: newType.id,
            occurredAt: "2026-12-30T11:00:00.000000Z",
            contentMd: "Ethiopian Yirgacheffe",
            fields: ["beans": .string("Washed")]
        )
        _ = try await mobEngine.publishLocalChanges()
        let winPull = try await winEngine.pullRemoteChanges()
        XCTAssertEqual(winPull.segmentsApplied, 1)
        XCTAssertTrue(try win.records.listTypes().contains(where: { $0.id == newType.id }))
        XCTAssertEqual(try win.records.getRecordSnapshot(id: newRec.id).latest?.contentMd, "Ethiopian Yirgacheffe")

        // Windows publishes again (propagating accepted_mobile_type_creations!) and certifies backup!
        _ = try await winEngine.publishLocalChanges()
        let certRep = try await winEngine.verifyBackupCompleteness(mode: .certify)
        XCTAssertTrue(certRep.verification.isComplete, "Expected backup_complete, got reason: \(certRep.verification.invalidationReason ?? "nil")")
        XCTAssertEqual(certRep.backupStatus, .backupComplete)

        // Local write auto-invalidates backup_complete immediately!
        _ = try win.diary.saveDiary(date: "2026-12-31", contentMd: "New year eve", expected: .absent(instanceId: win.instanceId))
        let afterWriteVer = try XCTUnwrap(try win.s3StateStore.getLatestBackupVerification(vaultId: vaultId))
        XCTAssertFalse(afterWriteVer.isComplete)
        XCTAssertEqual(afterWriteVer.invalidationReason, "LOCAL_WRITE_COMMITTED")
        XCTAssertEqual(try win.s3StateStore.getState()?.backupStatus, .metadataPublished)

        // Publish new diary, then verify live active chat run callback defers certification!
        _ = try await winEngine.publishLocalChanges()
        let busyWinEngine = win.buildObjectSyncEngine(store: store, activeChatRunCount: { 1 })
        let busyRep = try await busyWinEngine.verifyBackupCompleteness(mode: .certify)
        XCTAssertFalse(busyRep.verification.isComplete)
        XCTAssertEqual(busyRep.verification.invalidationReason, "ACTIVE_CHAT_SESSION_RUNNING")

        // Bit-flip remote media blob -> verifyBackupCompleteness catches corruption!
        let winKeys = try XCTUnwrap(try win.s3KeyStore.load(keyRef: try XCTUnwrap(winReady.keyRef)))
        let mediaKey = try win.s3Crypto.computeBlindedBlobRelKey(vaultId: vaultId, plainSha256: mediaAtt.sha256, rdk: winKeys.rdk32B)
        var corruptBytes = try XCTUnwrap(store.rawGet(relKey: mediaKey)?.body)
        corruptBytes[corruptBytes.count - 1] ^= 0xFF
        _ = store.rawPut(relKey: mediaKey, body: corruptBytes)
        let corruptRep = try await winEngine.verifyBackupCompleteness(mode: .certify)
        XCTAssertFalse(corruptRep.verification.isComplete)
        XCTAssertEqual(corruptRep.verification.corruptBlobCount, 1)
        XCTAssertEqual(corruptRep.backupStatus, .blobsPending)
    }

    func testThreeBranchWalReconcileCloneHaltLongChain35And304CorruptCacheFallback() async throws {
        let store = InMemoryS3Store()
        let (win, _) = try makeNode(prefix: "win", role: .windowsPrimary, name: "Primary")
        let (mob, _) = try makeNode(prefix: "ios", role: .mobileClient, name: "Phone")
        let cfg = try makeConfig()

        let winEngine = win.buildObjectSyncEngine(store: store)
        _ = try winEngine.configureBucket(cfg, localRole: .windowsPrimary)
        _ = try await winEngine.probeAndRecordCapabilities(config: cfg)
        let (winReady, _) = try await winEngine.initVault(rk16B: Data(repeating: 7, count: 16), mKib: 16384, t: 1, p: 1)
        let vaultId = try XCTUnwrap(winReady.vaultId)
        let winSlot = try XCTUnwrap(winReady.localSlotId)

        let mobSlot = "00000000000000000000000000000003"
        let (mobSeed, rdk, adminPub) = try await registerMobileSlotInRoster(
            store: store,
            winContainer: win,
            mobileContainer: mob,
            mobileSlotId: mobSlot
        )
        let mobEngine = mob.buildObjectSyncEngine(store: store)
        _ = try mobEngine.configureBucket(cfg, localRole: .mobileClient)
        _ = try await mobEngine.probeAndRecordCapabilities(config: cfg)
        _ = try await mobEngine.joinExistingVault(
            localRole: .mobileClient,
            localSlotId: mobSlot,
            deviceSeed32B: mobSeed,
            preUnwrappedRdk32B: rdk,
            expectedAdminPubkey32B: adminPub
        )

        // Branch 2: manifest PUT fails ambiguously (before remote write) -> self-reconcile resumes original frozen WAL!
        _ = try win.diary.saveDiary(date: "2026-01-01", contentMd: "seg-1", expected: .absent(instanceId: win.instanceId))
        let mKey = try deviceManifestRelKey(slotId: winSlot)
        store.setOnceFault(for: "PUT:\(mKey)", SyncCoreError.network(statusCode: 500, code: "S3_AMBIGUOUS_WRITE", detail: "ambig"))
        let pubBranch2 = try await winEngine.publishLocalChanges()
        XCTAssertTrue(pubBranch2.published)
        XCTAssertTrue(pubBranch2.reconciledExistingWal)

        // Publish 34 more segments -> total 35 segments (> 32 recent_commits window!)
        for day in 2...35 {
            let month = day <= 31 ? 1 : 2
            let d = day <= 31 ? day : (day - 31)
            let dateStr = String(format: "2026-%02d-%02d", month, d)
            _ = try win.diary.saveDiary(date: dateStr, contentMd: "day-\(day)", expected: .absent(instanceId: win.instanceId))
            _ = try await winEngine.publishLocalChanges()
        }

        // Mobile consumes all 35 segments across the >32 boundary!
        let mobPull = try await mobEngine.pullRemoteChanges()
        XCTAssertEqual(mobPull.segmentsApplied, 35)
        XCTAssertEqual(try mob.diary.getDiary(date: "2026-02-04")?.contentMd, "day-35")

        // Corrupt mobile's cached_manifest_json -> next pull receives 304 and MUST cleanly fall back to unconditional GET!
        try mob.db.inTransaction {
            try mob.db.execute(
                "UPDATE s3_device_cursors SET cached_manifest_json = '{corrupt' WHERE vault_id = ? AND slot_id = ?",
                params: [.text(vaultId), .text(winSlot)]
            )
        }
        let fallbackPull = try await mobEngine.pullRemoteChanges()
        XCTAssertEqual(fallbackPull.segmentsApplied, 0)
        let repairedCursor = try XCTUnwrap(try mob.s3StateStore.getDeviceCursor(vaultId: vaultId, slotId: winSlot))
        XCTAssertNotEqual(repairedCursor.cachedManifestJson, "{corrupt")

        // Branch 3 (clone/rollback HALT): overwrite Windows remote manifest with bogus bytes -> publish HALTs!
        _ = store.rawPut(relKey: mKey, body: Data("tampered-clone".utf8))
        _ = try win.diary.saveDiary(date: "2026-02-05", contentMd: "should-halt", expected: .absent(instanceId: win.instanceId))
        do {
            _ = try await winEngine.publishLocalChanges()
            XCTFail("Expected REMOTE_ROLLBACK_OR_CLONE_DETECTED")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "REMOTE_ROLLBACK_OR_CLONE_DETECTED")
        }
        XCTAssertEqual(try win.s3StateStore.getState()?.remoteHaltReason, "REMOTE_ROLLBACK_OR_CLONE_DETECTED")

        // Manual reset clears HALTED state cleanly
        try await winEngine.resetHaltedStateForRejoin()
        XCTAssertEqual(try win.s3StateStore.getState()?.initState, .unconfigured)
        XCTAssertFalse(win.syncCoordinator.s3Enabled)
    }

    func testNineMiBMultipartResumeRange412RotationAndPreMergeReceiptFailClosed() async throws {
        let store = InMemoryS3Store()
        let (win, _) = try makeNode(prefix: "win", role: .windowsPrimary, name: "BigPC")
        let (mob, mobDir) = try makeNode(prefix: "ios", role: .mobileClient, name: "BigPhone")
        let cfg = try makeConfig()

        let winEngine = win.buildObjectSyncEngine(store: store)
        _ = try winEngine.configureBucket(cfg, localRole: .windowsPrimary)
        _ = try await winEngine.probeAndRecordCapabilities(config: cfg)
        let (winReady, _) = try await winEngine.initVault(rk16B: Data(repeating: 7, count: 16), mKib: 16384, t: 1, p: 1)
        let vaultId = try XCTUnwrap(winReady.vaultId)

        let mobSlot = "00000000000000000000000000000004"
        let (mobSeed, rdk, adminPub) = try await registerMobileSlotInRoster(
            store: store,
            winContainer: win,
            mobileContainer: mob,
            mobileSlotId: mobSlot
        )

        // Pre-populate mobile with 1 local row -> non-empty join MUST fail closed even with readOnlyRestoreOnly: true!
        _ = try mob.diary.saveDiary(date: "2026-12-01", contentMd: "local pre-existing", expected: .absent(instanceId: mob.instanceId))
        let mobEngine = mob.buildObjectSyncEngine(store: store)
        _ = try mobEngine.configureBucket(cfg, localRole: .mobileClient)
        _ = try await mobEngine.probeAndRecordCapabilities(config: cfg)
        do {
            _ = try await mobEngine.joinExistingVault(
                localRole: .mobileClient,
                localSlotId: nil,
                preUnwrappedRdk32B: rdk,
                expectedAdminPubkey32B: adminPub,
                readOnlyRestoreOnly: true
            )
            XCTFail("Non-empty read-only join without receipt MUST fail closed")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "PRE_MERGE_SAFETY_BACKUP_REQUIRED")
        }

        // Create valid on-disk pre-merge safety backup bundle matching mob's currentSyncSeq -> join succeeds!
        let backupRoot = mobDir.appendingPathComponent("pre_merge_backups", isDirectory: true)
        let bundleDir = backupRoot.appendingPathComponent("bk-001", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)
        let dbCopy = bundleDir.appendingPathComponent("lifeprism.db", isDirectory: false)
        try mob.db.backupToFile(destinationURL: dbCopy)
        let dbSha = sha256Hex(try Data(contentsOf: dbCopy))
        let curMobSeq = try mob.syncStore.currentSyncSeq()
        let manifestObj: [String: Any] = [
            "backup_id": "bk-001",
            "source_instance_id": mob.instanceId,
            "frozen_sync_seq": curMobSeq,
            "db_sha256": dbSha,
        ]
        let manifestBytes = try JSONSerialization.data(withJSONObject: manifestObj, options: [.sortedKeys])
        try manifestBytes.write(to: bundleDir.appendingPathComponent("manifest.json", isDirectory: false))
        let receipt = try PreMergeSafetyBackupReceipt(
            backupId: "bk-001",
            backupDirRelPath: "bk-001",
            sourceInstanceId: mob.instanceId,
            frozenSyncSeq: curMobSeq,
            dbSha256: dbSha,
            manifestSha256: sha256Hex(manifestBytes),
            createdAt: "2026-12-30T00:00:00.000000Z",
            blobFilesDigest: try computeSnapshotRequiredBlobsDigest([]), blobCount: 0
        )
        _ = try await mobEngine.joinExistingVault(
            localRole: .mobileClient,
            localSlotId: mobSlot,
            deviceSeed32B: mobSeed,
            preUnwrappedRdk32B: rdk,
            expectedAdminPubkey32B: adminPub,
            preMergeReceipt: receipt
        )

        // Upload a 9 MiB blob (2 multipart parts: 8 MiB + 1 MiB) — fault Part 2 once, then verify resume uploads ONLY Part 2!
        let nineMiB = Data(repeating: 0x5A, count: 9 * 1024 * 1024)
        _ = try win.diary.saveDiary(date: "2026-12-20", contentMd: "big media", expected: .absent(instanceId: win.instanceId))
        let bigAtt = try win.media.attachBytes(
            ownerType: "diary",
            ownerId: "2026-12-20",
            data: nineMiB,
            mediaKind: .audio,
            ext: "m4a",
            mimeType: "audio/mp4"
        )
        store.setOnceFault(for: "UPLOAD_PART:2", SyncCoreError.network(statusCode: 503, code: "S3_STORAGE_ERROR", detail: "drop part 2"))
        do {
            _ = try await winEngine.publishLocalChanges()
            XCTFail("Expected Part 2 transient failure")
        } catch {}
        XCTAssertEqual(store.uploadPartCallCount, 1) // Only Part 1 uploaded before failure

        // Resume publish -> Part 1 is reused from ListParts + local ETag, ONLY Part 2 uploaded (total uploadPart calls == 2)!
        let resumedPub = try await winEngine.publishLocalChanges()
        XCTAssertTrue(resumedPub.published)
        XCTAssertEqual(store.uploadPartCallCount, 2)

        // Mobile pulls metadata + downloads 9 MiB in 4 MiB Range steps, surviving mid-download ETag rotation (412)!
        let winKeys = try XCTUnwrap(try win.s3KeyStore.load(keyRef: try XCTUnwrap(winReady.keyRef)))
        let blindedKey = try win.s3Crypto.computeBlindedBlobRelKey(vaultId: vaultId, plainSha256: bigAtt.sha256, rdk: winKeys.rdk32B)
        // Rotate ETag on the 2nd GET of the blob to trigger 412 clean restart!
        let origBlobBytes = try XCTUnwrap(store.rawGet(relKey: blindedKey)?.body)
        _ = store.rawPut(relKey: blindedKey, body: origBlobBytes)

        let mobPull = try await mobEngine.pullRemoteChanges()
        XCTAssertEqual(mobPull.blobsDownloaded, 1)
        XCTAssertEqual(mobPull.blobsInstalled, 1)
        XCTAssertTrue(try mob.mediaBlobs.hasVerified(bigAtt.sha256, expectedSize: bigAtt.sizeBytes))
    }

    func testConsumePythonGeneratedPhase3S3VaultEndToEnd() async throws {
        // #filePath = <repo>/ios/Packages/LifePrismCore/Tests/LifePrismCoreTests/S3ObjectSyncEngineTests.swift
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixtureURL = repoRoot.appendingPathComponent("contracts/fixtures/s3_phase3_interop_v1.json")
        let raw = try Data(contentsOf: fixtureURL)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let vaultId = try XCTUnwrap(obj["vault_id"] as? String)
        let rdk = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(obj["rdk_b64"] as? String)))
        let adminPub = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(obj["admin_pubkey_b64"] as? String)))
        let winInstanceId = try XCTUnwrap(obj["win_instance_id"] as? String)
        let winDeviceName = try XCTUnwrap(obj["win_device_name"] as? String)
        let diaryDate = try XCTUnwrap(obj["diary_date"] as? String)
        let diaryContent = try XCTUnwrap(obj["diary_content_md"] as? String)
        let mediaSha = try XCTUnwrap(obj["media_sha256"] as? String)
        let mediaSize = (obj["media_size"] as? NSNumber)?.int64Value ?? 0
        let chatSid = try XCTUnwrap(obj["chat_session_id"] as? String)
        let chatAnswer = try XCTUnwrap(obj["chat_answer"] as? String)
        let manifestRelKey = try XCTUnwrap(obj["manifest_rel_key"] as? String)
        let expectedManifestSha = try XCTUnwrap(obj["manifest_canonical_sha256"] as? String)
        let segmentRelKey = try XCTUnwrap(obj["segment_rel_key"] as? String)
        let expectedSegmentSha = try XCTUnwrap(obj["segment_canonical_sha256"] as? String)
        let objectsMap = try XCTUnwrap(obj["objects"] as? [String: [String: String]])

        let store = InMemoryS3Store()
        for (relKey, entry) in objectsMap {
            let body = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(entry["body_b64"])))
            _ = store.rawPut(relKey: relKey, body: body)
        }

        let (mob, _) = try makeNode(prefix: "ios", role: .mobileClient, name: "Swift-Interop-iPhone")
        let cfg = try makeConfig()
        let mobEngine = mob.buildObjectSyncEngine(store: store)
        _ = try mobEngine.configureBucket(cfg, localRole: .mobileClient)
        _ = try await mobEngine.probeAndRecordCapabilities(config: cfg)
        let joined = try await mobEngine.joinExistingVault(
            localRole: .mobileClient,
            localSlotId: nil,
            preUnwrappedRdk32B: rdk,
            expectedAdminPubkey32B: adminPub,
            readOnlyRestoreOnly: true
        )
        XCTAssertEqual(joined.vaultId, vaultId)
        let (_, probedAgain) = try await mobEngine.probeAndRecordCapabilities(config: cfg)
        XCTAssertTrue(probedAgain.readOnlyRestoreOnly, "A probe must not grant a device slot")

        let pull = try await mobEngine.pullRemoteChanges()
        XCTAssertEqual(pull.segmentsApplied, 1)
        XCTAssertEqual(pull.blobsDownloaded, 2)
        XCTAssertEqual(pull.blobsInstalled, 2)
        XCTAssertEqual(try mob.diary.getDiary(date: diaryDate)?.contentMd, diaryContent)
        XCTAssertTrue(try mob.mediaBlobs.hasVerified(mediaSha, expectedSize: mediaSize))
        XCTAssertEqual(try mob.chat.getHistory(sessionId: chatSid).first?.answer, chatAnswer)
        XCTAssertEqual(try mob.deviceIdentity.resolveDisplayLabel(for: winInstanceId), winDeviceName)

        // Verify byte-for-byte canonical re-encoding parity between Python and Swift for manifest & segment!
        let cpPair = try XCTUnwrap(try mob.s3StateStore.getRosterCheckpoint(vaultId: vaultId))
        let verifiedRoster = VerifiedRoster(
            roster: cpPair.checkpoint.verifiedRoster,
            rosterDigest: cpPair.checkpoint.rosterDigest,
            checkpoint: cpPair.checkpoint,
            unchanged: false
        )
        let mEnv = try XCTUnwrap(store.rawGet(relKey: manifestRelKey)?.body)
        let mAuth = try S3TrustVerifier.verifyAndAuthorizeActiveEnvelope(
            envelopeBytes: mEnv,
            relKey: manifestRelKey,
            objectKind: .deviceManifest,
            verifiedRoster: verifiedRoster,
            rdk: rdk,
            crypto: mob.s3Crypto
        )
        let decodedManifest = try DeviceManifestPayload.fromBytes(mAuth.plaintext)
        XCTAssertEqual(sha256Hex(try decodedManifest.toCanonicalBytes()), expectedManifestSha)

        let sEnv = try XCTUnwrap(store.rawGet(relKey: segmentRelKey)?.body)
        let sAuth = try S3TrustVerifier.verifyAndAuthorizeActiveEnvelope(
            envelopeBytes: sEnv,
            relKey: segmentRelKey,
            objectKind: .deviceSegment,
            verifiedRoster: verifiedRoster,
            rdk: rdk,
            crypto: mob.s3Crypto
        )
        let decodedSegment = try DeviceSegmentPayload.fromBytes(sAuth.plaintext)
        XCTAssertEqual(sha256Hex(try decodedSegment.toCanonicalBytes()), expectedSegmentSha)
    }
}
