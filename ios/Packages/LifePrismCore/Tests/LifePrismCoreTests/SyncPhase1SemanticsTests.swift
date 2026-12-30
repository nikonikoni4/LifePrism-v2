import ActivityContext
import Foundation
import LifePrismBootstrap
import LifePrismInfra
import LifePrismShared
import RecordsContext
import SyncContext
import XCTest

private final class Phase1MutableClock: SyncClock, @unchecked Sendable {
    private let lock = NSLock()
    private var currentUs: Int64

    init(startIso: String) throws {
        self.currentUs = try parseUtcMicros(startIso)
    }

    func nowUtcMicros() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return currentUs
    }

    func advance(seconds: Int64 = 1) {
        lock.lock()
        currentUs += seconds * 1_000_000
        lock.unlock()
    }
}

final class SyncPhase1SemanticsTests: XCTestCase {
    private func makeTempContainer(
        prefix: String,
        clock: Phase1MutableClock,
        localSyncRole: SyncRole? = nil
    ) throws -> (URL, AppContainer) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lifeprism-p1-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        let paths = try LifePrismDataPaths(rootURL: dir, excludeFromBackup: false)
        let container = try AppContainer(
            paths: paths,
            devicePrefix: prefix,
            clock: clock,
            localSyncRole: localSyncRole,
            runRecovery: true
        )
        return (dir, container)
    }

    func testMobileTypeCreationStreamMonotonicPaginationAndProofVerification() throws {
        let clock = try Phase1MutableClock(startIso: "2026-12-30T08:00:00.000000Z")
        let (iosDir, ios) = try makeTempContainer(prefix: "ios", clock: clock, localSyncRole: .mobileClient)
        let (winDir, win) = try makeTempContainer(prefix: "win", clock: clock, localSyncRole: .windowsPrimary)
        defer {
            ios.close()
            win.close()
            try? FileManager.default.removeItem(at: iosDir)
            try? FileManager.default.removeItem(at: winDir)
        }

        // Create a mobile manual type at seq 1 -> recorded automatically in mobile_type_creations.
        let createdType = try ios.records.createManualType(
            name: "咖啡笔记",
            description: "手冲风味",
            icon: "Coffee",
            color: "#a16b44",
            fields: [NewRecordFieldSpec(displayName: "豆子", kind: .text, highlight: true)]
        )
        let origSeq = createdType.syncSeq
        XCTAssertGreaterThanOrEqual(origSeq, 1)

        // Advance local seq with several mood writes, then apply a Windows edit to the same type at high seq.
        for i in 0..<5 {
            clock.advance(seconds: 1)
            _ = try ios.mood.createEntry(score: 75, content: "mood \(i)")
        }
        clock.advance(seconds: 10)
        let winTs = formatUtcMicros(clock.nowUtcMicros())
        let winEditedType = try CustomRecordType(
            id: createdType.id,
            name: "Windows已改名",
            description: createdType.description,
            icon: createdType.icon,
            color: createdType.color,
            sourceKind: .manual,
            archived: false,
            sortOrder: createdType.sortOrder,
            fields: createdType.fields + [
                try RecordField(
                    fieldKey: "rating",
                    displayName: "评分",
                    kind: .float,
                    unit: "分",
                    active: true,
                    highlight: false
                ),
            ],
            createdAt: createdType.createdAt,
            updatedAt: winTs,
            updatedBy: win.instanceId,
            syncSeq: 1
        )
        let pullBatch = try SyncChangesBatch(
            fromInstanceId: win.instanceId,
            maxSeq: 1,
            tables: ["custom_record_types": [try winEditedType.toSyncRow()]]
        )
        let pullCtx = try SyncApplyContext.forLanPull(
            peerInstanceId: win.instanceId,
            trustedRole: .windowsPrimary
        )
        let pullRes = try ios.syncStore.applyBatch(pullBatch, advancePullCursor: true, applyContext: pullCtx)
        XCTAssertEqual(pullRes.mutated, 1)

        // 1. Extracting from seq >= origSeq as mobileClient must NOT re-emit the Windows edit or regress maxSeq!
        let pageAfter = try ios.syncStore.getChangesPage(
            sinceSeq: origSeq,
            targetPeerId: "s3:vault-1",
            publishRole: .mobileClient
        )
        XCTAssertNil(pageAfter.batch.tables["custom_record_types"])
        XCTAssertTrue(pageAfter.batch.creationProofs.isEmpty)
        XCTAssertEqual(pageAfter.batch.maxSeq, try ios.syncStore.currentSyncSeq())

        // 2. Extracting from seq 0 emits original creation row at original_sync_seq + valid proof!
        let pageFrom0 = try ios.syncStore.getChangesPage(
            sinceSeq: 0,
            targetPeerId: "s3:vault-1",
            publishRole: .mobileClient
        )
        let emitted = try XCTUnwrap(pageFrom0.batch.tables["custom_record_types"])
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted[0].syncSeq, origSeq)
        XCTAssertEqual(pageFrom0.batch.creationProofs.count, 1)
        XCTAssertEqual(pageFrom0.batch.creationProofs[0].typePk, createdType.id)

        // 3. Simulated Windows host accepts initial creation, rejects tampered replay, accepts exact replay as 0.
        let pushCtx = try SyncApplyContext.forLanPush(
            peerInstanceId: ios.instanceId,
            trustedRole: .mobileClient,
            creationProofs: pageFrom0.batch.creationProofs
        )
        let firstApply = try win.syncStore.applyBatch(
            try SyncChangesBatch(
                fromInstanceId: ios.instanceId,
                maxSeq: origSeq,
                tables: ["custom_record_types": emitted],
                creationProofs: pageFrom0.batch.creationProofs
            ),
            advancePullCursor: false,
            applyContext: pushCtx
        )
        XCTAssertEqual(firstApply.mutated, 1)

        // Exact original replay -> mutated == 0
        let replay = try win.syncStore.applyBatch(
            try SyncChangesBatch(
                fromInstanceId: ios.instanceId,
                maxSeq: origSeq + 1,
                tables: ["custom_record_types": emitted],
                creationProofs: pageFrom0.batch.creationProofs
            ),
            advancePullCursor: false,
            applyContext: pushCtx
        )
        XCTAssertEqual(replay.mutated, 0)

        // Tampered updated_at -> rejected with WINDOWS_ONLY_TABLE
        let tamperedRow = try SyncRow(
            table: emitted[0].table,
            pk: emitted[0].pk,
            payload: emitted[0].payloadEntries.map { ($0.key, $0.value) },
            createdAt: emitted[0].createdAt,
            updatedAt: "2099-01-01T00:00:00.000000Z",
            updatedBy: emitted[0].updatedBy,
            syncSeq: origSeq + 2
        )
        let tamperedProof = try MobileTypeCreationProof.forRow(tamperedRow)
        let tamperedCtx = try SyncApplyContext.forLanPush(
            peerInstanceId: ios.instanceId,
            trustedRole: .mobileClient,
            creationProofs: [tamperedProof]
        )
        XCTAssertThrowsError(
            try win.syncStore.applyBatch(
                try SyncChangesBatch(
                    fromInstanceId: ios.instanceId,
                    maxSeq: origSeq + 2,
                    tables: ["custom_record_types": [tamperedRow]],
                    creationProofs: [tamperedProof]
                ),
                advancePullCursor: false,
                applyContext: tamperedCtx
            )
        ) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "WINDOWS_ONLY_TABLE")
        }
    }

    func testDeferredQueueStructuredFieldCheckDualWatermarksAndDrain() throws {
        let clock = try Phase1MutableClock(startIso: "2026-12-30T08:00:00.000000Z")
        let (iosDir, ios) = try makeTempContainer(prefix: "ios", clock: clock, localSyncRole: .mobileClient)
        defer {
            ios.close()
            try? FileManager.default.removeItem(at: iosDir)
        }

        let winId = "win#000000000099"
        let ts1 = formatUtcMicros(clock.nowUtcMicros())
        let typeId = "01950000-0000-7000-8000-00000000e101"
        let recGoodId = "01950000-0000-7000-8000-00000000e201"
        let recBadId = "01950000-0000-7000-8000-00000000e202"

        let recGood = try CustomRecord(
            id: recGoodId,
            typeId: typeId,
            sourceKind: .manual,
            occurredAt: ts1,
            contentMd: "先到记录",
            valueSnapshot: "",
            fields: ["pages": .int(20)],
            createdAt: ts1,
            updatedAt: ts1,
            updatedBy: winId,
            syncSeq: 10
        ).toSyncRow()
        let recBad = try CustomRecord(
            id: recBadId,
            typeId: typeId,
            sourceKind: .manual,
            occurredAt: ts1,
            contentMd: "坏值记录",
            valueSnapshot: "",
            fields: ["pages": .string("wrong-type")],
            createdAt: ts1,
            updatedAt: ts1,
            updatedBy: winId,
            syncSeq: 11
        ).toSyncRow()

        let pullCtx = try SyncApplyContext.forLanPull(peerInstanceId: winId, trustedRole: .windowsPrimary)
        let r1 = try ios.syncStore.applyBatch(
            try SyncChangesBatch(
                fromInstanceId: winId,
                maxSeq: 12,
                tables: ["custom_records": [recGood, recBad]]
            ),
            advancePullCursor: true,
            applyContext: pullCtx
        )
        XCTAssertEqual(r1.mutated, 0)
        XCTAssertEqual(r1.deferredCount, 2)

        let wm1 = try ios.syncStore.getInboundWatermark(sourceScope: "lan_pull:\(winId)", sourceActorId: winId)
        XCTAssertEqual(wm1.receivedThroughSeq, 12)
        XCTAssertEqual(wm1.resolvedThroughSeq, 9)

        // Parent type arrives -> good record drains, bad record quarantines without rolling back parent!
        let parentType = try CustomRecordType(
            id: typeId,
            name: "读书",
            description: "",
            icon: "BookOpen",
            color: "#2B4C6F",
            sourceKind: .manual,
            archived: false,
            sortOrder: 1,
            fields: [
                try RecordField(
                    fieldKey: "pages",
                    displayName: "页数",
                    kind: .integer,
                    unit: "页",
                    active: true,
                    highlight: true
                ),
            ],
            createdAt: ts1,
            updatedAt: ts1,
            updatedBy: winId,
            syncSeq: 13
        ).toSyncRow()

        let r2 = try ios.syncStore.applyBatch(
            try SyncChangesBatch(
                fromInstanceId: winId,
                maxSeq: 13,
                tables: ["custom_record_types": [parentType]]
            ),
            advancePullCursor: true,
            applyContext: pullCtx
        )
        XCTAssertEqual(r2.mutated, 2)
        XCTAssertEqual(r2.quarantinedCount, 1)

        let records = try ios.records.listRecords()
        XCTAssertEqual(records.map(\.record.id), [recGoodId])
        let quarantined = try ios.syncStore.listDeferredRows(status: .quarantined)
        XCTAssertEqual(quarantined.count, 1)
        XCTAssertEqual(quarantined[0].pk, recBadId)
        XCTAssertEqual(quarantined[0].reasonCode, .invalidFieldValue)

        let wm2 = try ios.syncStore.getInboundWatermark(sourceScope: "lan_pull:\(winId)", sourceActorId: winId)
        XCTAssertEqual(wm2.receivedThroughSeq, 13)
        XCTAssertEqual(wm2.resolvedThroughSeq, 10)
    }

    func testMobileClientFiltersWindowsOnlyTablesAndVersionedOutboxConfirmsSafely() throws {
        let clock = try Phase1MutableClock(startIso: "2026-12-30T08:00:00.000000Z")
        let (iosDir, ios) = try makeTempContainer(prefix: "ios", clock: clock, localSyncRole: .mobileClient)
        defer {
            ios.close()
            try? FileManager.default.removeItem(at: iosDir)
        }

        let winId = "win#000000000088"
        let ts = formatUtcMicros(clock.nowUtcMicros())
        let pullCtx = try SyncApplyContext.forLanPull(peerInstanceId: winId, trustedRole: .windowsPrimary)
        let catRow = try SyncRow(
            table: "activity_categories",
            pk: "cat-work",
            payload: [("color", .string("#5B8FF9")), ("name", .string("工作")), ("parent_id", .null)],
            createdAt: ts,
            updatedAt: ts,
            updatedBy: winId,
            syncSeq: 1
        )
        _ = try ios.syncStore.applyBatch(
            try SyncChangesBatch(fromInstanceId: winId, maxSeq: 1, tables: ["activity_categories": [catRow]]),
            advancePullCursor: true,
            applyContext: pullCtx
        )

        // Publishing toward a different destination (e.g. S3) as mobileClient MUST omit Windows-only tables!
        let s3Page = try ios.syncStore.getChangesPage(
            sinceSeq: 0,
            targetPeerId: "s3:vault-1",
            publishRole: .mobileClient
        )
        XCTAssertNil(s3Page.batch.tables["activity_categories"])

        // Versioned outbox: confirming seq 100 keeps concurrent seq 101!
        let dest = "s3:vault-1"
        try ios.syncOutbox.recordPending(
            destinationKey: dest, tableName: "diary", pk: "2026-12-29", syncSeq: 100, priority: .interactive
        )
        try ios.syncOutbox.recordPending(
            destinationKey: dest, tableName: "diary", pk: "2026-12-30", syncSeq: 101, priority: .interactive
        )
        let deleted = try ios.syncOutbox.confirmThroughSeq(destinationKey: dest, maxSeq: 100)
        XCTAssertEqual(deleted, 1)
        let remaining = try ios.syncOutbox.listPending(destinationKey: dest)
        XCTAssertEqual(remaining.map(\.syncSeq), [101])
    }
}
