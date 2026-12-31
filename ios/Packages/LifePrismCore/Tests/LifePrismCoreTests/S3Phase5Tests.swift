import Foundation
import LifePrismAdapters
@testable import LifePrismBootstrap
import LifePrismShared
import SyncContext
import XCTest

extension S3ObjectSyncEngineTests {
    func testLimitedWritePolicySurvivesReloadOnlyForProbedRevision() async throws {
        let store = InMemoryS3Store()
        store.capabilityReport = S3CapabilityReport(
            writable: true, readOnlyRestoreOnly: false, putIfNoneMatchSupported: false,
            concurrentCreateRaceSafe: false, putIfMatchSupported: false, rangeIfMatchSupported: true,
            multipartIfNoneMatchSupported: false, failedChecks: ["create_header_unsupported"]
        )
        let (mob, _) = try makeNode(prefix: "ios", role: .mobileClient, name: "Phone")
        let engine = mob.buildObjectSyncEngine(store: store)
        let cfg = try makeConfig()
        _ = try engine.configureBucket(cfg)
        _ = try await engine.probeAndRecordCapabilities(config: cfg)
        let stored = try MobileObjectStorage.storedProbe(mob.s3StateStore.getState())
        XCTAssertEqual(stored, store.capabilityReport)
        XCTAssertNotNil(MobileObjectStorage.warning(stored))
        let revised = try engine.configureBucket(cfg)
        XCTAssertTrue(revised.readOnlyRestoreOnly)
        XCTAssertNil(revised.capabilityReportJson)
        XCTAssertNil(try MobileObjectStorage.storedProbe(revised))
        let (_, checked) = try await engine.probeAndRecordCapabilities(config: cfg)
        XCTAssertFalse(checked.readOnlyRestoreOnly)
        XCTAssertEqual(try MobileObjectStorage.storedProbe(checked), stored)
    }

    func testManualCredentialsCannotFollowAChangedDestination() throws {
        var saved = MobileS3Settings()
        saved.endpoint = "https://s3.example.org"
        saved.region = "us-east-1"
        saved.bucket = "example"
        saved.accessKey = "old-id"
        saved.secretKey = "old-secret"
        var edited = saved
        edited.accessKey = ""
        edited.secretKey = ""
        edited.endpoint += "/"
        XCTAssertEqual(try saved.applyingManualSettings(edited).accessKey, "old-id")
        edited.bucket = "another"
        XCTAssertThrowsError(try saved.applyingManualSettings(edited))
        edited.bucket = saved.bucket
        edited.endpoint = "https://other.example.org"
        XCTAssertThrowsError(try saved.applyingManualSettings(edited))
        edited.accessKey = "new-id"
        XCTAssertThrowsError(try saved.applyingManualSettings(edited))
        edited.secretKey = "new-secret"
        let replacement = try saved.applyingManualSettings(edited)
        XCTAssertEqual(replacement.accessKey, "new-id")
        XCTAssertEqual(replacement.secretKey, "new-secret")
        XCTAssertEqual(replacement.endpoint, edited.endpoint)
        XCTAssertEqual(saved.secretKey, "old-secret")
    }

    func testAutoSyncActivationDebounceAndBackoff() {
        var scheduler = AutoSyncCoordinator()
        XCTAssertEqual(scheduler.next(now: 0, active: true, pending: 0), .pull)
        scheduler.completed(.pull, now: 0)
        XCTAssertNil(scheduler.next(now: 2, active: true, pending: 1))
        XCTAssertNil(scheduler.next(now: 8, active: false, pending: 2))
        XCTAssertNil(scheduler.next(now: 15, active: false, pending: 2))
        XCTAssertEqual(scheduler.next(now: 16, active: false, pending: 2), .sync)
        scheduler.failed(.sync, now: 16, transient: true)
        XCTAssertNil(scheduler.next(now: 45, active: true, pending: 2))
        XCTAssertEqual(scheduler.next(now: 46, active: true, pending: 2), .sync)
        scheduler.failed(.sync, now: 46, transient: false)
        XCTAssertNil(scheduler.next(now: 5000, active: true, pending: 3))
        scheduler.reset()
        XCTAssertEqual(scheduler.next(now: 5001, active: true, pending: 3), .sync)
    }

    func testMobileS3ProofAndGrantScope() throws {
        let json = #"{"bucket":"example","config_revision":4,"credentials":true,"decryption":false,"endpoint":"https://s3.example.org","grant_id":"ffffffffffffffffffffffffffffffffffffffffffffffff","host_id":"win#host","mobile_id":"ios#test","peer_id":"peer","prefix":"sync","region":"us-east-1","vault_id":"test","write":false}"#
        let offer = try JSONDecoder().decode(S3ConfigOffer.self, from: Data(json.utf8))
        XCTAssertFalse(offer.fullAccess)
        let challenge = try offer.challenge(peer: "peer", host: "win#host", mobile: "ios#test")
        XCTAssertEqual(challenge, Data(("LP2-S3-IMPORT|" + json).utf8))
        XCTAssertThrowsError(try offer.challenge(peer: "peer", host: "win#other", mobile: "ios#test"))
        let crypto = S3CryptoAdapter()
        let pair = try crypto.generateEd25519Keypair()
        let sig = try crypto.ed25519Sign(seed32B: pair.seed32B, message: challenge)
        XCTAssertTrue(crypto.ed25519Verify(pubkey32B: pair.pubkey32B, message: challenge, signature64B: sig))
        var delivery = ["grant_id": offer.grant_id, "access_key_id": "sample", "secret_access_key": "temporary"]
        let valid = try S3ConfigDelivery.decode(JSONEncoder().encode(delivery), for: offer)
        XCTAssertNil(valid.rdk)
        delivery["rdk"] = Data(repeating: 1, count: 32).base64EncodedString()
        XCTAssertThrowsError(try S3ConfigDelivery.decode(JSONEncoder().encode(delivery), for: offer))
        delivery["recovery_key"] = "forbidden"
        XCTAssertThrowsError(try S3ConfigDelivery.decode(JSONEncoder().encode(delivery), for: offer))
        XCTAssertThrowsError(try S3ConfigDelivery.decode(Data(count: 4097), for: offer))

        let readOnlyJson = #"{"bucket":"example","config_revision":4,"credentials":false,"decryption":true,"endpoint":"https://s3.example.org","grant_id":"ffffffffffffffffffffffffffffffffffffffffffffffff","host_id":"win#host","mobile_id":"ios#test","peer_id":"peer","prefix":"sync","region":"us-east-1","vault_id":"test","write":false}"#
        let readOnlyOffer = try JSONDecoder().decode(S3ConfigOffer.self, from: Data(readOnlyJson.utf8))
        let readOnlyDelivery = [
            "grant_id": readOnlyOffer.grant_id,
            "rdk": Data(repeating: 1, count: 32).base64EncodedString(),
            "admin_public_key": Data(repeating: 2, count: 32).base64EncodedString(),
        ]
        let decodedReadOnly = try S3ConfigDelivery.decode(JSONEncoder().encode(readOnlyDelivery), for: readOnlyOffer)
        XCTAssertNil(decodedReadOnly.slot_id)
    }

    func testSafetyBackupIndependentMutableFilesAndVerifiedMedia() throws {
        let (app, dir) = try makeNode(prefix: "ios", role: .mobileClient, name: "Backup")
        _ = try app.diary.saveDiary(date: "2026-12-30", contentMd: "sample", expected: .absent(instanceId: app.instanceId))
        _ = try app.media.attachBytes(ownerType: "diary", ownerId: "2026-12-30", data: Data("fixture".utf8),
            mediaKind: .image, ext: "jpg", mimeType: "image/jpeg")
        let chat = dir.appendingPathComponent("session/chat/sample.jsonl")
        try Data("original".utf8).write(to: chat)
        let receipt = try app.safetyBackup.create()
        XCTAssertEqual(receipt.blobCount, 1)
        try Data("changed".utf8).write(to: chat)
        let restored = dir.appendingPathComponent("restored")
        try app.safetyBackup.restore(receipt, to: restored)
        XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent("session/chat/sample.jsonl")), Data("original".utf8))
        XCTAssertThrowsError(try app.safetyBackup.restore(receipt, to: restored))
        let copy = dir.appendingPathComponent("pre_merge_backups/\(receipt.backupId)/session/chat/sample.jsonl")
        try Data("corrupt".utf8).write(to: copy)
        XCTAssertThrowsError(try app.safetyBackup.restore(receipt, to: dir.appendingPathComponent("other")))
    }
}
