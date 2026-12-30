import Foundation
import LifePrismBootstrap
import LifePrismInfra
import LifePrismShared
import SyncContext
import XCTest

private final class MutableClock: SyncClock, @unchecked Sendable {
    private let lock = NSLock()
    private var currentUs: Int64

    init(startUs: Int64 = 1_798_600_000_000_000) {
        self.currentUs = startUs
    }

    func nowUtcMicros() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return currentUs
    }

    func advance(seconds: Double) {
        lock.lock()
        currentUs += Int64(seconds * 1_000_000.0)
        lock.unlock()
    }
}

private actor SessionTrackingMockTransport: SyncTransportProtocol {
    let hostInstanceId: String
    let registeredTables: [String]
    let clock: MutableClock
    var legacy404: Bool = false
    var acquiredCount = 0
    var heartbeatCount = 0
    var releasedCount = 0
    var activeSessionId: String? = nil

    init(hostInstanceId: String, registeredTables: [String], clock: MutableClock) {
        self.hostInstanceId = hostInstanceId
        self.registeredTables = registeredTables
        self.clock = clock
    }

    func setLegacy404(_ v: Bool) { legacy404 = v }

    func hello() async throws -> SyncHello {
        try SyncHello(
            instanceId: hostInstanceId,
            protocolVersion: SyncProtocolConstants.protocolVersion,
            currentSyncSeq: 0,
            serverTimeUtc: formatUtcMicros(clock.nowUtcMicros()),
            registeredTables: registeredTables
        )
    }

    func acquireSession(ttlSeconds: Double) async throws -> LanSyncSessionLease? {
        if legacy404 { return nil }
        acquiredCount += 1
        let sid = UUIDv7Generator.shared.next()
        activeSessionId = sid
        return LanSyncSessionLease(
            sessionId: sid,
            peerInstanceId: "ios#client",
            leaseGeneration: Int64(acquiredCount),
            expiresAt: formatUtcMicros(clock.nowUtcMicros() + Int64(ttlSeconds * 1_000_000)),
            ttlSeconds: ttlSeconds
        )
    }

    func heartbeatSession(sessionId: String, leaseGeneration: Int64, ttlSeconds: Double?) async throws -> LanSyncSessionLease {
        heartbeatCount += 1
        return LanSyncSessionLease(
            sessionId: sessionId,
            peerInstanceId: "ios#client",
            leaseGeneration: leaseGeneration,
            expiresAt: formatUtcMicros(clock.nowUtcMicros() + 60_000_000),
            ttlSeconds: ttlSeconds ?? 60.0
        )
    }

    func releaseSession(sessionId: String, leaseGeneration: Int64) async throws {
        releasedCount += 1
        activeSessionId = nil
    }

    func pullChanges(clientInstanceId: String, sinceSeq: Int64, upperSeq: Int64?, maxBytes: Int?) async throws -> SyncChangesPage {
        let batch = try SyncChangesBatch(fromInstanceId: hostInstanceId, maxSeq: 0, tables: [:])
        return try SyncChangesPage(batch: batch, upperSeq: 0, currentSeq: 0, hasMore: false)
    }

    func pushChanges(_ batch: SyncChangesBatch) async throws -> PushAck {
        PushAck(hostInstanceId: hostInstanceId, ackedClientSeq: batch.maxSeq, mutated: 0, hostCurrentSeq: 0, requiresRepull: false)
    }

    func missingBlobs(_ sha256List: [String]) async throws -> [String] { [] }
    func downloadBlobChunk(sha256: String, offset: Int64, length: Int) async throws -> BlobChunk? { nil }
    func blobUploadOffset(sha256: String) async throws -> Int64 { 0 }
    func uploadBlobChunk(sha256: String, offset: Int64, data: Data) async throws -> Int64 { offset + Int64(data.count) }
    func finalizeBlobUpload(sha256: String) async throws {}
}

final class SyncCoordinatorTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lp-coord-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testFourStateMutualExclusionAndExpiredLanPreemption() async throws {
        let clock = MutableClock()
        let coord = SyncCoordinator(clock: clock, s3Enabled: false)

        // Legacy LAN allowed when S3 disabled
        let legacyRan = try coord.withLegacyLanOperation {
            XCTAssertEqual(coord.snapshotState().state, .lanActive)
            XCTAssertEqual(coord.snapshotState().lanMode, .legacy)
            return true
        }
        XCTAssertTrue(legacyRan)
        XCTAssertEqual(coord.snapshotState().state, .idle)

        // Enable S3 -> legacy LAN rejected fail-closed with LAN_SESSION_REQUIRED
        try await coord.setS3Enabled(true)
        XCTAssertThrowsError(try coord.withLegacyLanOperation { () }) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "LAN_SESSION_REQUIRED")
        }

        // Acquire explicit LAN session -> S3 must be blocked while session is live
        let lease = try await coord.acquireLanSession(peerInstanceId: "ios#peer1", ttlSeconds: 60.0)
        XCTAssertEqual(coord.snapshotState().state, .lanActive)
        do {
            _ = try await coord.acquireS3(ownerId: "s3#1", drainTimeoutSeconds: 0.1)
            XCTFail("Expected SYNC_CHANNEL_BUSY while LAN session is live")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "SYNC_CHANNEL_BUSY")
        }

        // Heartbeat extends lease
        clock.advance(seconds: 30.0)
        _ = try coord.heartbeatLanSession(
            sessionId: lease.sessionId,
            peerInstanceId: lease.peerInstanceId,
            leaseGeneration: lease.leaseGeneration
        )
        clock.advance(seconds: 40.0) // Still within 60s of heartbeat
        do {
            _ = try await coord.acquireS3(ownerId: "s3#2", drainTimeoutSeconds: 0.1)
            XCTFail("Heartbeat should keep LAN session alive")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "SYNC_CHANNEL_BUSY")
        }

        // Advance past expiry -> S3 preempts cleanly!
        clock.advance(seconds: 25.0)
        let s3Token = try await coord.acquireS3(ownerId: "s3#3", drainTimeoutSeconds: 1.0)
        XCTAssertEqual(coord.snapshotState().state, .s3Active)
        // Expired LAN commit permit rejected
        XCTAssertThrowsError(
            try coord.acquireLanCommitPermit(
                sessionId: lease.sessionId,
                peerInstanceId: lease.peerInstanceId,
                leaseGeneration: lease.leaseGeneration
            )
        ) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "LAN_SESSION_EXPIRED")
        }
        coord.releaseS3(s3Token)
        XCTAssertEqual(coord.snapshotState().state, .idle)
    }

    func testCommitPermitBlocksDrainerAndRollsBackOnExpiry() async throws {
        let dir = try makeTempDir()
        let clock = MutableClock()
        let db = try SqliteDatabase(path: dir.appendingPathComponent("t.db").path, devicePrefix: "ios", clock: clock)
        defer { db.close() }
        let coord = SyncCoordinator(clock: clock, s3Enabled: true)

        let lease = try await coord.acquireLanSession(peerInstanceId: "ios#p1", ttlSeconds: 60.0)

        // Valid commit permit commits cleanly inside SqliteDatabase.inTransaction(beforeCommit:)
        try db.inTransaction(beforeCommit: {
            try coord.acquireLanCommitPermit(
                sessionId: lease.sessionId,
                peerInstanceId: lease.peerInstanceId,
                leaseGeneration: lease.leaseGeneration
            )
        }) {
            try db.setMeta("permit_ok", value: "yes")
        }
        XCTAssertEqual(try db.inRead { try db.getMeta("permit_ok") }, "yes")

        // Hold an active permit -> S3 drain times out WITHOUT zeroing commitPermitsActive!
        let releasePermit = try coord.acquireLanCommitPermit(
            sessionId: lease.sessionId,
            peerInstanceId: lease.peerInstanceId,
            leaseGeneration: lease.leaseGeneration
        )
        clock.advance(seconds: 61.0)
        do {
            _ = try await coord.acquireS3(ownerId: "s3#wait", drainTimeoutSeconds: 0.05)
            XCTFail("Expected drain timeout while commit permit held")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "SYNC_CHANNEL_DRAIN_TIMEOUT")
        }
        XCTAssertEqual(coord.snapshotState().commitPermitsActive, 1)
        releasePermit()
        XCTAssertEqual(coord.snapshotState().state, .idle)
        XCTAssertEqual(coord.snapshotState().commitPermitsActive, 0)

        // Expired session during beforeCommit rolls back SQLite transaction completely!
        XCTAssertThrowsError(
            try db.inTransaction(beforeCommit: {
                try coord.acquireLanCommitPermit(
                    sessionId: lease.sessionId,
                    peerInstanceId: lease.peerInstanceId,
                    leaseGeneration: lease.leaseGeneration
                )
            }) {
                try db.setMeta("should_rollback", value: "bad")
            }
        ) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "LAN_SESSION_EXPIRED")
        }
        XCTAssertNil(try db.inRead { try db.getMeta("should_rollback") })
    }

    func testSyncEngineExplicitLanSessionAndLegacy404Fallback() async throws {
        let dir = try makeTempDir()
        let clock = MutableClock()
        let paths = try LifePrismDataPaths(rootURL: dir, excludeFromBackup: false)
        let container = try AppContainer(paths: paths, devicePrefix: "ios", clock: clock, runRecovery: false)
        defer { container.close() }

        let transport = SessionTrackingMockTransport(
            hostInstanceId: "win#host01",
            registeredTables: container.syncStore.registeredTables,
            clock: clock
        )
        let summary = try await container.syncEngine.syncWith(transport: transport, syncBlobs: false)
        XCTAssertTrue(summary.converged)
        let acq = await transport.acquiredCount
        let rel = await transport.releasedCount
        XCTAssertEqual(acq, 1)
        XCTAssertEqual(rel, 1)
        XCTAssertEqual(container.syncCoordinator.snapshotState().state, .idle)

        // Legacy 404 fallback still succeeds gracefully
        await transport.setLegacy404(true)
        let summary2 = try await container.syncEngine.syncWith(transport: transport, syncBlobs: false)
        XCTAssertTrue(summary2.converged)
        let acq2 = await transport.acquiredCount
        XCTAssertEqual(acq2, 1)
    }

    func testMigration17DdlConstraintsPositiveAndNegative() throws {
        let dir = try makeTempDir()
        let db = try SqliteDatabase(path: dir.appendingPathComponent("ddl.db").path, devicePrefix: "ios")
        defer { db.close() }

        // Verify sync_deferred_rows has peer_instance_id column
        let cols: [String] = try db.inRead {
            try db.queryAll("PRAGMA table_info(sync_deferred_rows)") { $0.text(1) }
        }
        XCTAssertTrue(cols.contains("peer_instance_id"))

        // Negative DDL test: s3_blob_pins direction='upload' with owner_kind='business_row' MUST fail CHECK
        let sha = String(repeating: "a", count: 64)
        let now = "2026-12-30T00:00:00.000000Z"
        XCTAssertThrowsError(
            try db.inTransaction {
                try db.execute(
                    """
                    INSERT INTO s3_blob_pins (
                        pin_id, vault_id, direction, partition, plain_sha256,
                        expected_size, owner_kind, owner_id, ref_version,
                        local_sync_seq, state, created_at, updated_at
                    ) VALUES ('p1', 'v1', 'upload', 'media', ?, 10, 'business_row', 'm:1', 'v1', NULL, 'active', ?, ?)
                    """,
                    params: [.text(sha), .text(now), .text(now)]
                )
            }
        )

        // Negative DDL test: s3_blob_pins direction='download' with owner_kind='wal_staging' MUST fail CHECK
        XCTAssertThrowsError(
            try db.inTransaction {
                try db.execute(
                    """
                    INSERT INTO s3_blob_pins (
                        pin_id, vault_id, direction, partition, plain_sha256,
                        expected_size, owner_kind, owner_id, ref_version,
                        local_sync_seq, state, created_at, updated_at
                    ) VALUES ('p2', 'v1', 'download', 'media', ?, 10, 'wal_staging', 'w1', 'v1', NULL, 'active', ?, ?)
                    """,
                    params: [.text(sha), .text(now), .text(now)]
                )
            }
        )

        // Negative DDL test: s3_backup_verifications symmetric CHECK (is_complete=0 requires non-empty invalidation_reason)
        XCTAssertThrowsError(
            try db.inTransaction {
                try db.execute(
                    """
                    INSERT INTO s3_backup_verifications (
                        verification_id, vault_id, bucket_fingerprint, roster_generation,
                        roster_digest, checkpoint_kind, checkpoint_id, commit_digest,
                        slot_checkpoints_json, history_segments_verified, history_chain_complete,
                        required_blobs_digest, required_blob_count, verified_blob_count,
                        missing_blob_count, corrupt_blob_count, missing_blobs_json,
                        is_complete, invalidation_reason, verified_at
                    ) VALUES ('bv1', 'v1', ?, 1, ?, 'commit', 'c1', ?, '{}', 0, 1, ?, 0, 0, 0, 0, '[]', 0, NULL, ?)
                    """,
                    params: [.text(sha), .text(sha), .text(sha), .text(sha), .text(now)]
                )
            }
        )

        // Negative DDL test: is_complete=1 with invalidation_reason != NULL MUST fail CHECK
        XCTAssertThrowsError(
            try db.inTransaction {
                try db.execute(
                    """
                    INSERT INTO s3_backup_verifications (
                        verification_id, vault_id, bucket_fingerprint, roster_generation,
                        roster_digest, checkpoint_kind, checkpoint_id, commit_digest,
                        slot_checkpoints_json, history_segments_verified, history_chain_complete,
                        required_blobs_digest, required_blob_count, verified_blob_count,
                        missing_blob_count, corrupt_blob_count, missing_blobs_json,
                        is_complete, invalidation_reason, verified_at
                    ) VALUES ('bv2', 'v1', ?, 1, ?, 'commit', 'c1', ?, '{}', 0, 1, ?, 0, 0, 0, 0, '[]', 1, 'SHOULD_FAIL', ?)
                    """,
                    params: [.text(sha), .text(sha), .text(sha), .text(sha), .text(now)]
                )
            }
        )
    }
}
