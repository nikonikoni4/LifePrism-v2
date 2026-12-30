import Foundation
import LifePrismAdapters
import LifePrismBootstrap
import LifePrismInfra
import LifePrismShared
import SyncContext
import XCTest

extension S3ObjectSyncEngineTests {
    private var phase4Root: URL {
        (0..<6).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
    }

    func testPhase4Migration18AndAppendOnlyEngine() throws {
        let (app, _) = try makeNode(prefix: "ios", role: .mobileClient, name: "Test")
        let source = try String(contentsOf: phase4Root.appendingPathComponent(
            "ios/Packages/LifePrismCore/Sources/SyncContext/ObjectSyncEngine.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains(".deleteObject("))
        XCTAssertTrue(source.contains("let store: any AppendOnlyObjectStorePort"))
        let vault = String(repeating: "a", count: 32)
        let slot = String(repeating: "b", count: 32)
        let digest = String(repeating: "c", count: 64)
        for (generation, hash) in [(nil, digest), (0 as Int64?, digest), (1, nil), (2, "bad")] as [(Int64?, String?)] {
            XCTAssertThrowsError(try app.s3StateStore.saveObservedFinalCheckpoint(vaultId: vault, slotId: slot,
                instanceId: "ios#other", throughSeq: 0, lastCommitId: nil, lastCommitDigest: nil,
                frozenManifestGeneration: generation, frozenManifestDigest: hash, deviceName: nil))
        }
        let cursor = try app.s3StateStore.saveObservedFinalCheckpoint(vaultId: vault, slotId: slot,
            instanceId: "ios#other", throughSeq: 0, lastCommitId: nil, lastCommitDigest: nil,
            frozenManifestGeneration: 1, frozenManifestDigest: digest, deviceName: "Phone")
        XCTAssertEqual(cursor.frozenManifestGeneration, 1)
        XCTAssertEqual(cursor.frozenManifestDigest, digest)
        XCTAssertNil(cursor.observedManifestEtag)
    }

    func testT02Phase4RestorePythonFixtureAndRejectMobileSnapshot() async throws {
        let url = phase4Root.appendingPathComponent("contracts/fixtures/s3_phase4_interop_v1.json")
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let objects = try XCTUnwrap(obj["objects"] as? [String: [String: String]])
        let store = InMemoryS3Store()
        for (key, record) in objects {
            _ = store.rawPut(relKey: key, body: try XCTUnwrap(Data(base64Encoded: XCTUnwrap(record["body_b64"]))))
        }
        // The active term-2 snapshot covers all of the retired term-1 primary's segments.
        let oldPrimary = try XCTUnwrap(obj["win1_slot_id"] as? String)
        for key in store.allKeys() where key.hasPrefix("devices/\(oldPrimary)/segments/") {
            store.rawDelete(relKey: key)
        }
        let (app, _) = try makeNode(prefix: "ios", role: .mobileClient, name: "Restore")
        let engine = app.buildObjectSyncEngine(store: store)
        let config = try makeConfig()
        _ = try engine.configureBucket(config)
        _ = try await engine.probeAndRecordCapabilities(config: config)
        let rk = try XCTUnwrap(Data(base64Encoded: XCTUnwrap(obj["recovery_key_b64"] as? String)))
        _ = try await engine.joinExistingVault(localRole: .mobileClient, rk16B: rk, passphrase: obj["passphrase"] as? String,
                                               readOnlyRestoreOnly: true, restoreMode: true)
        XCTAssertEqual(try app.s3EngineBackend.getBootstrapState(), "restoring")
        do {
            _ = try await engine.publishSnapshot()
            XCTFail("Mobile snapshot unexpectedly published")
        } catch { XCTAssertEqual((error as? SyncCoreError)?.code, "PRIMARY_REQUIRED_FOR_SNAPSHOT") }
        let partial = try await engine.restoreFromSnapshot(downloadBlobs: false)
        XCTAssertFalse(partial.restoreCompleted)
        XCTAssertEqual(partial.incompleteReason, "BLOBS_DOWNLOAD_DISABLED")
        XCTAssertEqual(try app.s3EngineBackend.getRestoreState()?.phase, .snapshotAppliedCatchingUp)
        let report = try await engine.restoreFromSnapshot()
        XCTAssertTrue(report.restoreCompleted, report.incompleteReason ?? "")
        XCTAssertEqual(report.snapshotRef?.primaryTerm, 2)
        XCTAssertNil(try app.s3EngineBackend.getBootstrapState())
        for date in try XCTUnwrap(obj["expected_diary_dates"] as? [String]) {
            XCTAssertNotNil(try app.diary.getDiary(date: date))
        }
        let sha = try XCTUnwrap(obj["expected_media_sha256"] as? String)
        XCTAssertTrue(try app.mediaBlobs.hasVerified(sha, expectedSize: (obj["expected_media_size_bytes"] as? NSNumber)?.int64Value))
        let type = try XCTUnwrap(obj["expected_custom_type_id"] as? String)
        let accepted = try app.db.inRead { try app.syncStore.listAllAcceptedCreations(on: app.db) }
        XCTAssertTrue(accepted.contains { $0.typePk == type })
        let proof = try await engine.verifyBackupCompleteness()
        XCTAssertEqual(proof.verification.recoveryProofKind, .snapshotBaseline)
        XCTAssertFalse(proof.verification.historyChainComplete)
        XCTAssertNotNil(proof.verification.snapshotBaselineRefJson)
    }

    func testDetachedBackupNeedsNoWALSidecarsAndPreservesEscapedPath() throws {
        let (app, root) = try makeNode(prefix: "ios", role: .mobileClient, name: "Backup")
        try app.db.inTransaction { try app.db.setMeta("probe", value: "committed") }
        let url = root.appendingPathComponent("快照 #?% copy.db")
        func assertDetached(_ stage: String) {
            for suffix in ["-wal", "-shm", "-journal"] {
                XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + suffix), "\(stage): \(suffix)")
            }
        }
        try app.db.backupToFile(destinationURL: url)
        assertDetached("after backup close")
        let copy = try SqliteDatabase.openReadOnly(path: url.path)
        defer { copy.close() }
        XCTAssertEqual(try copy.inRead { try copy.getMeta("probe") }, "committed")
        XCTAssertEqual(try copy.queryOne("PRAGMA journal_mode") { $0.text(0) }, "delete")
        assertDetached("during immutable read")
        try app.db.inTransaction { try app.db.setMeta("probe", value: "new") }
        XCTAssertEqual(try app.db.withReadOnlySnapshot { try $0.getMeta("probe") }, "new")
        XCTAssertEqual(try copy.inRead { try copy.getMeta("probe") }, "committed")
        copy.close()
        assertDetached("after immutable read")
    }

    func testDetachedBackupRefusesExistingSidecars() throws {
        let (app, root) = try makeNode(prefix: "ios", role: .mobileClient, name: "Backup")
        for suffix in ["-wal", "-shm", "-journal"] {
            let url = root.appendingPathComponent("reserved.db")
            let sidecar = URL(fileURLWithPath: url.path + suffix)
            let marker = Data("unrelated".utf8)
            try marker.write(to: sidecar)
            XCTAssertThrowsError(try app.db.backupToFile(destinationURL: url))
            XCTAssertEqual(try Data(contentsOf: sidecar), marker)
            try FileManager.default.removeItem(at: sidecar)
        }
    }

    func testPhase4SwiftMobileRetirementWire() throws {
        let crypto = S3CryptoAdapter()
        let seed = Data((0..<32).map { UInt8($0) })
        let ticket = try S3TrustVerifier.issueRetirementTicket(vaultId: String(repeating: "a", count: 32),
            slotId: String(repeating: "b", count: 32), instanceId: "ios#interop", role: .mobileClient,
            primaryTerm: 2, rosterGeneration: 7, rosterDigest: String(repeating: "c", count: 64),
            manifestGeneration: 5, manifestDigest: String(repeating: "d", count: 64),
            finalCheckpoint: CommitCheckpoint(throughSeq: 42, lastCommitId: "c42", lastCommitDigest: String(repeating: "e", count: 64)),
            finalSnapshotRef: nil, deviceName: "Interop iPhone", deviceSeed32B: seed, crypto: crypto)
        let wire = try ticket.toCanonicalBytes() + Data([10])
        let fixture = phase4Root.appendingPathComponent("contracts/fixtures/s3_phase4_swift_to_python_v1.json")
        let expected = try Data(contentsOf: fixture)
        XCTAssertEqual(expected.count, 707)
        XCTAssertEqual(expected.last, 10)
        let reference = try DeviceRetirementTicket.fromBytes(Data(expected.dropLast()))
        let actualFields = try XCTUnwrap(JSONSerialization.jsonObject(with: wire) as? [String: NSObject])
        let expectedFields = try XCTUnwrap(JSONSerialization.jsonObject(with: expected) as? [String: NSObject])
        for key in Set(actualFields.keys).union(expectedFields.keys).sorted() where key != "signature_b64" {
            XCTAssertEqual(actualFields[key], expectedFields[key], "Retirement ticket field \(key)")
        }
        let message = try ticket.signingMessage()
        XCTAssertEqual(message, try reference.signingMessage())
        XCTAssertEqual(sha256Hex(message), "04660c8b1e61ab8a4056a28f9f547aed60264837f716863535503e18ca65d2eb")
        let publicKey = try crypto.ed25519PubkeyFromSeed(seed)
        XCTAssertTrue(crypto.ed25519Verify(pubkey32B: publicKey, message: message, signature64B: reference.signatureBytes))
        XCTAssertTrue(crypto.ed25519Verify(pubkey32B: publicKey, message: message, signature64B: ticket.signatureBytes))
        XCTAssertEqual(wire.count, expected.count)
        XCTAssertEqual(try reference.toCanonicalBytes() + Data([10]), expected)
    }

    func testT01T06T08MobileFreezeMigrationAndIncrementalResume() async throws {
        let store = InMemoryS3Store()
        let (win, _) = try makeNode(prefix: "win", role: .windowsPrimary, name: "Desktop")
        let (phone, root) = try makeNode(prefix: "ios", role: .mobileClient, name: "Phone")
        let primary = win.buildObjectSyncEngine(store: store)
        let engine = phone.buildObjectSyncEngine(store: store)
        let cfg = try makeConfig()
        _ = try primary.configureBucket(cfg, localRole: .windowsPrimary)
        _ = try await primary.probeAndRecordCapabilities(config: cfg)
        let rk = Data(repeating: 7, count: 16)
        _ = try await primary.initVault(rk16B: rk, mKib: 16384, t: 1, p: 1)
        let slot = String(repeating: "f", count: 32)
        let registration = try await registerMobileSlotInRoster(store: store, winContainer: win,
                                                                 mobileContainer: phone, mobileSlotId: slot)
        _ = try engine.configureBucket(cfg)
        _ = try await engine.probeAndRecordCapabilities(config: cfg)
        let joined = try await engine.joinExistingVault(localRole: .mobileClient, localSlotId: slot,
            deviceSeed32B: registration.mobileSeed, rk16B: rk, restoreMode: true)
        let partial = try await engine.restoreFromSnapshot(downloadBlobs: false)
        XCTAssertNil(partial.snapshotRef)
        XCTAssertFalse(partial.restoreCompleted)
        let resumed = try await engine.restoreFromSnapshot()
        XCTAssertTrue(resumed.restoreCompleted)
        let ref = try XCTUnwrap(joined.keyRef)
        let key = try XCTUnwrap(phone.s3KeyStore.load(keyRef: ref))
        let dir = root.appendingPathComponent(".s3-keys")
        let legacy = try LocalFileS3KeyStore(rootURL: dir)
        try legacy.save(keyRef: ref, material: key)
        let target = InMemoryS3KeyStore()
        let path = dir.appendingPathComponent(sha256Hex(ref) + ".key.json")
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        obj["admin_seed_b64"] = "forbidden"
        try JSONSerialization.data(withJSONObject: obj).write(to: path)
        XCTAssertThrowsError(try legacy.load(keyRef: ref))
        func migrate() throws {
            try migrateLegacyFileKeyStoreIfNeeded(stateStore: phone.s3StateStore, staging: phone.s3Staging,
                                                   keyStore: target, crypto: phone.s3Crypto)
        }
        try migrate()
        XCTAssertEqual(try target.load(keyRef: ref), key)
        for marker in ["COPIED_VERIFIED", "CLEANUP_PENDING"] {
            try phone.db.inTransaction { try phone.db.setMeta("s3_keystore_migration_state", value: marker) }
            try Data([0, 0]).write(to: path)
            try migrate()
            XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
            XCTAssertEqual(try phone.db.inRead { try phone.db.getMeta("s3_keystore_migration_state") }, "DONE")
        }
        for phase in [S3HandoverFreezeState.preparingRetirement, .preparingHandover] {
            _ = try phone.s3StateStore.setHandoverFreezeState(phase)
            XCTAssertTrue(try phone.s3EngineBackend.recoverIncompleteFreezeOnStartup().revertedFreeze)
        }
        let ticket = try await engine.prepareMobileRetirement()
        XCTAssertEqual(ticket.slotId, slot)
        XCTAssertFalse(try phone.s3EngineBackend.recoverIncompleteFreezeOnStartup().revertedFreeze)
        do { _ = try await engine.publishLocalChanges(); XCTFail("Published during freeze") }
        catch { XCTAssertEqual((error as? SyncCoreError)?.code, "HANDOVER_FROZEN") }
        try await engine.cancelRetirementFreeze(rk16B: rk)
        XCTAssertEqual(try phone.s3StateStore.getState()?.handoverFreezeState, S3HandoverFreezeState.none)
    }

    func testT03RebuildReplaysOwnSlotAndQuarantinesUnpublishedRows() async throws {
        let store = InMemoryS3Store()
        let (win, _) = try makeNode(prefix: "win", role: .windowsPrimary, name: "Desktop")
        let (phone, root) = try makeNode(prefix: "ios", role: .mobileClient, name: "Phone")
        let primary = win.buildObjectSyncEngine(store: store)
        let engine = phone.buildObjectSyncEngine(store: store)
        let config = try makeConfig()
        _ = try primary.configureBucket(config, localRole: .windowsPrimary)
        _ = try await primary.probeAndRecordCapabilities(config: config)
        let rk = Data(repeating: 7, count: 16)
        _ = try await primary.initVault(rk16B: rk, mKib: 16384, t: 1, p: 1)
        let slot = String(repeating: "f", count: 32)
        let registration = try await registerMobileSlotInRoster(store: store, winContainer: win,
                                                                 mobileContainer: phone, mobileSlotId: slot)
        _ = try engine.configureBucket(config)
        _ = try await engine.probeAndRecordCapabilities(config: config)
        _ = try await engine.joinExistingVault(localRole: .mobileClient, localSlotId: slot,
            deviceSeed32B: registration.mobileSeed, rk16B: rk)
        let id = phone.instanceId
        for day in 10...14 {
            _ = try phone.diary.saveDiary(date: "2026-12-\(day)", contentMd: "Published \(day)", expected: .absent(instanceId: id))
            _ = try await engine.publishLocalChanges()
        }
        _ = try phone.diary.saveDiary(date: "2026-12-15", contentMd: "Quarantine this", expected: .absent(instanceId: id))
        let seq = try phone.db.currentSyncSeq()
        let dir = root.appendingPathComponent("pre_merge_backups/bk")
        let copy = dir.appendingPathComponent("lifeprism.db")
        try phone.db.backupToFile(destinationURL: copy)
        let sha = sha256Hex(try Data(contentsOf: copy))
        let manifest = try JSONSerialization.data(withJSONObject: ["backup_id": "bk", "source_instance_id": id,
            "frozen_sync_seq": seq, "db_sha256": sha] as [String: Any])
        try manifest.write(to: dir.appendingPathComponent("manifest.json"))
        let receipt = try PreMergeSafetyBackupReceipt(backupId: "bk", backupDirRelPath: "bk", sourceInstanceId: id,
            frozenSyncSeq: seq, dbSha256: sha, manifestSha256: sha256Hex(manifest), createdAt: "2026-12-30T00:00:00.000000Z",
            blobFilesDigest: computeSnapshotRequiredBlobsDigest([]), blobCount: 0)
        let report = try await engine.rejoinAfterHistoricalDivergence(preMergeReceipt: receipt)
        XCTAssertTrue(report.restoredOwnSlot)
        XCTAssertEqual(report.restoredManifestGeneration, 5)
        XCTAssertEqual(phone.instanceId, id)
        XCTAssertGreaterThanOrEqual(report.currentSyncSeq, seq)
        XCTAssertEqual(try phone.diary.getDiary(date: "2026-12-14")?.contentMd, "Published 14")
        XCTAssertNil(try phone.diary.getDiary(date: "2026-12-15"))
        let archive = try phone.s3Staging.resolveWalURL(relPath: report.quarantineArchiveRelPath + "/diverged_rows.json")
        XCTAssertTrue(try String(contentsOf: archive, encoding: .utf8).contains("Quarantine this"))
        _ = try phone.diary.saveDiary(date: "2026-12-16", contentMd: "After rebuild", expected: .absent(instanceId: id))
        _ = try await engine.publishLocalChanges()
        XCTAssertEqual(try phone.s3StateStore.getState()?.localManifestGeneration, 6)
    }

    func testT07ObsoleteAndMissingInstalledTaskReused() throws {
        let (app, _) = try makeNode(prefix: "ios", role: .mobileClient, name: "Phone")
        let vault = String(repeating: "a", count: 32)
        let fp = String(repeating: "b", count: 64)
        let sha = String(repeating: "c", count: 64)
        func upsert() throws -> S3BlobTaskRecord {
            try app.db.inTransaction {
                try app.s3StateStore.upsertBlobTaskInTx(vaultId: vault, bucketFingerprint: fp, direction: .download,
                    partition: .media, plainSha256: sha, expectedSize: 10, blindedRelKey: "blobs/test.lpb")
            }
        }
        let original = try upsert()
        for state in ["obsolete", "installed"] {
            try app.db.inTransaction {
                try app.db.execute("UPDATE s3_blob_tasks SET state=?,bytes_transferred=7,remote_etag='stale' WHERE task_id=?",
                                   params: [.text(state), .text(original.taskId)])
            }
            let result = try upsert()
            XCTAssertEqual(result.taskId, original.taskId)
            XCTAssertEqual(result.state, .pending)
            XCTAssertEqual(result.bytesTransferred, 0)
            XCTAssertNil(result.remoteEtag)
        }
    }
}
