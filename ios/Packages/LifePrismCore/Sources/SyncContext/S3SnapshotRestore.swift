import Foundation
import LifePrismInfra
import LifePrismShared

private final class SqliteSnapshotRestoreVerifierSession: S3SnapshotRestoreVerifierSessionProtocol {
    let stagingRelDir = "restore/" + UUID().uuidString
    let staging: LocalS3FileStaging
    let sync: SqliteSyncStore
    let vault: String
    let snapshot: String
    private var parts = Set<Int64>()
    private var rows: [String: Set<String>] = [:]
    private var accepted = Set<String>()
    private var blobs: [String: SnapshotRequiredBlob] = [:]
    private var referenced = Set<SnapshotRequiredBlob>()
    private var bindings = Set<String>()

    init(staging: LocalS3FileStaging, sync: SqliteSyncStore, vault: String, snapshot: String) {
        self.staging = staging
        self.sync = sync
        self.vault = vault
        self.snapshot = snapshot
    }

    func stagePartCiphertext(partIndex: Int64, envelopeBytes: Data) throws -> String {
        let path = "\(stagingRelDir)/\(partIndex).lpe"
        let writer = try staging.openPartialWriter(relPath: path)
        defer { writer.close() }
        try writer.write(envelopeBytes)
        try writer.synchronizeAndClose()
        return path
    }

    func readStagedPartCiphertext(partIndex: Int64) throws -> Data {
        let url = try staging.resolvePartialURL(relPath: "\(stagingRelDir)/\(partIndex).lpe")
        return try Data(contentsOf: url)
    }

    func recordVerifiedPart(partIndex: Int64, payload: SnapshotPartPayload) throws {
        guard parts.insert(partIndex).inserted, payload.partIndex == partIndex, payload.vaultId == vault,
              payload.snapshotId == snapshot else {
            throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_PART_MISMATCH", detail: "Duplicate or foreign part")
        }
        bindings.insert("\(payload.primaryTerm)/\(payload.partCount)")
        for (name, values) in payload.tables {
            if rows[name] == nil { rows[name] = [] }
            for row in values {
                guard rows[name, default: []].insert(row.pk).inserted else {
                    throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_DUPLICATE_ROW", detail: "Duplicate snapshot key")
                }
                for ref in try sync.extractBlobRefs(from: row) {
                    referenced.insert(try SnapshotRequiredBlob(partition: ref.partition.rawValue, sha256: ref.sha256, sizeBytes: ref.sizeBytes))
                }
            }
        }
        for record in payload.acceptedMobileTypeCreations {
            guard accepted.insert(record.typePk).inserted else {
                throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_DUPLICATE_ACCEPTED", detail: "Duplicate creation record")
            }
        }
        for blob in payload.requiredBlobs {
            let key = blob.partition + "/" + blob.sha256
            if let old = blobs[key], old != blob {
                throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_BLOB_SIZE_CONFLICT", detail: "Conflicting sizes")
            }
            blobs[key] = blob
        }
    }

    func finalizeAndVerifyMeta(_ meta: SnapshotMeta, registeredTables: [String]) throws {
        guard meta.vaultId == vault, meta.snapshotId == snapshot, parts == Set(0..<meta.partCount),
              bindings == ["\(meta.primaryTerm)/\(meta.partCount)"], Set(meta.registeredTables) == Set(registeredTables),
              Set(rows.keys).isSubset(of: Set(registeredTables)),
              Int64(rows.values.reduce(0) { $0 + $1.count }) == meta.totalRowCount,
              Int64(accepted.count) == meta.acceptedMobileTypeCreationsCount,
              accepted.isSubset(of: rows["custom_record_types"] ?? []), referenced == Set(blobs.values),
              Int64(blobs.count) == meta.requiredBlobCount,
              try computeSnapshotRequiredBlobsDigest(Array(blobs.values)) == meta.requiredBlobsDigest else {
            throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_COUNT_MISMATCH", detail: "Snapshot inventory does not match signed metadata")
        }
    }

    func closeAndCleanup() { staging.removePartialDir(relDir: stagingRelDir) }
}

extension SqliteS3EngineBackend {
    public func beginSnapshotRestoreVerification(vaultId: String, snapshotId: String) throws -> any S3SnapshotRestoreVerifierSessionProtocol {
        guard let staging = stateStore.staging else { throw SyncCoreError.storage(detail: "No staging directory") }
        return SqliteSnapshotRestoreVerifierSession(staging: staging, sync: syncStore, vault: vaultId, snapshot: snapshotId)
    }

    public func applyStagedSnapshotAtomic(vaultId: String, bucketFingerprint: String, signerSlotId: String,
        signerInstanceId: String, meta: SnapshotMeta, metaDigest: String, localSlotId: String?,
        decryptPartFn: (Int64) throws -> SnapshotPartPayload, blindedKeyFn: (String) throws -> String,
        restoreMode: Bool, advanceRestoreState: Bool) throws -> BatchApplyResult {
        let now = formatUtcMicros(db.clock.nowUtcMicros())
        let ref = try SnapshotAuthorizedRef(primaryTerm: meta.primaryTerm, snapshotId: meta.snapshotId, metaDigest: metaDigest)
        let context = try SyncApplyContext(peerInstanceId: signerInstanceId, trustedRole: .windowsPrimary,
            channelPeerId: "s3#\(vaultId)", sourceScope: "s3:\(vaultId)", sourceActorId: signerSlotId,
            restoreMode: restoreMode, receivedAt: now)
        return try db.inTransaction {
            guard let st = try stateStore.getStateInTx(), st.vaultId == vaultId, st.bucketFingerprint == bucketFingerprint,
                  st.localSlotId == localSlotId, st.remoteHaltReason == nil, meta.vaultId == vaultId,
                  meta.createdBySlotId == signerSlotId, meta.createdByInstanceId == signerInstanceId,
                  try stateStore.countActiveWalsInTx(vaultId: vaultId) == 0,
                  try stateStore.countUnresolvedDeferredInTx() == 0 else {
                throw SyncCoreError.conflict(code: "SNAPSHOT_STATE_CHANGED", detail: "Cannot apply snapshot to current state")
            }
            var tables: [String: [SyncRow]] = [:]
            var accepted: [AcceptedMobileTypeCreationRecord] = []
            for i in 0..<meta.partCount {
                let payload = try decryptPartFn(i)
                for (name, rows) in payload.tables { tables[name, default: []].append(contentsOf: rows) }
                accepted += payload.acceptedMobileTypeCreations.map {
                    AcceptedMobileTypeCreationRecord(typePk: $0.typePk, creatorInstanceId: $0.creatorInstanceId,
                                                     eventDigest: $0.eventDigest, acceptedAt: $0.acceptedAt)
                }
            }
            let result = try syncStore.applySnapshotInTransaction(tables: tables, acceptedCreationRecords: accepted, applyContext: context)
            for cp in meta.coveredCheckpoints where cp.slotId != localSlotId && cp.headKind != .none {
                let args: [SqliteValue] = [.text(vaultId), .text(cp.slotId), .text(cp.instanceId),
                    .int(cp.manifestGeneration), cp.manifestDigest.map(SqliteValue.text) ?? .null, .int(cp.throughSeq),
                    cp.commitId.map(SqliteValue.text) ?? .null, cp.commitDigest.map(SqliteValue.text) ?? .null,
                    cp.deviceName.map(SqliteValue.text) ?? .null, .text(now)]
                if cp.headKind == .finalCheckpoint {
                    _ = try stateStore.saveObservedFinalCheckpoint(vaultId: vaultId, slotId: cp.slotId, instanceId: cp.instanceId,
                        throughSeq: cp.throughSeq, lastCommitId: cp.commitId, lastCommitDigest: cp.commitDigest,
                        frozenManifestGeneration: cp.manifestGeneration, frozenManifestDigest: cp.manifestDigest, deviceName: cp.deviceName)
                    try db.execute("""
                        UPDATE s3_device_cursors SET applied_through_seq=observed_through_seq,applied_commit_id=observed_commit_id,
                        applied_commit_digest=observed_commit_digest WHERE vault_id=? AND slot_id=?
                        """, params: [.text(vaultId), .text(cp.slotId)])
                } else {
                    try db.execute("""
                        INSERT OR REPLACE INTO s3_device_cursors(vault_id,slot_id,instance_id,observed_head_kind,
                        observed_manifest_generation,observed_manifest_digest,observed_through_seq,observed_commit_id,
                        observed_commit_digest,device_name_cached,updated_at,applied_through_seq,applied_commit_id,applied_commit_digest)
                        VALUES (?1,?2,?3,'snapshot',?4,?5,?6,?7,?8,?9,?10,?6,?7,?8)
                        """, params: args)
                }
                try syncStore.recomputeInboundWatermarkInTx(sourceScope: context.sourceScope, sourceActorId: cp.slotId,
                    receivedSeq: cp.throughSeq, now: now)
            }
            _ = try stateStore.reconcileDownloadTasksWithActiveRefsInTx(vaultId: vaultId, bucketFingerprint: bucketFingerprint,
                refs: syncStore.activeBlobRefs(on: db), blindedKeyFn: blindedKeyFn)
            try db.execute("""
                INSERT INTO s3_snapshot_state(vault_id,bucket_fingerprint,last_restored_term,last_restored_snapshot_id,
                  last_restored_meta_digest,last_restored_at,updated_at) VALUES (?,?,?,?,?,?,?)
                ON CONFLICT(vault_id) DO UPDATE SET last_restored_term=excluded.last_restored_term,
                  last_restored_snapshot_id=excluded.last_restored_snapshot_id,last_restored_meta_digest=excluded.last_restored_meta_digest,
                  last_restored_at=excluded.last_restored_at,updated_at=excluded.updated_at
                """, params: [.text(vaultId), .text(bucketFingerprint), .int(meta.primaryTerm), .text(meta.snapshotId),
                    .text(metaDigest), .text(now), .text(now)])
            if advanceRestoreState {
                try stateStore.setRestoreStateInTx(phase: .snapshotAppliedCatchingUp, vaultId: vaultId,
                    bucketFingerprint: bucketFingerprint, snapshotRef: ref)
            }
            return result
        }
    }
}
