import Foundation
import LifePrismInfra
import LifePrismShared

extension SqliteS3StateStore {
    public func getRestoreState() throws -> S3RestoreStateRecord? {
        try db.inRead {
            try db.queryOne("""
                SELECT phase,vault_id,bucket_fingerprint,snapshot_term,snapshot_id,snapshot_meta_digest,started_at,updated_at
                FROM s3_restore_state WHERE id=1
                """) { s in
                guard let phase = S3RestorePhase(rawValue: s.text(0)) else {
                    throw SyncCoreError.storage(detail: "Invalid restore phase")
                }
                return S3RestoreStateRecord(phase: phase, vaultId: s.optionalText(1), bucketFingerprint: s.optionalText(2),
                    snapshotTerm: s.optionalInt64(3), snapshotId: s.optionalText(4), snapshotMetaDigest: s.optionalText(5),
                    startedAt: s.optionalText(6), updatedAt: s.text(7))
            }
        }
    }

    @discardableResult
    public func setRestoreStateInTx(phase: S3RestorePhase, vaultId: String?, bucketFingerprint: String?,
                                    snapshotRef: SnapshotAuthorizedRef?) throws -> S3RestoreStateRecord {
        let now = formatUtcMicros(db.clock.nowUtcMicros())
        let old = try getRestoreState()
        let started = phase == .idle ? nil : (old?.startedAt ?? now)
        try db.execute("""
            INSERT OR REPLACE INTO s3_restore_state
            (id,phase,vault_id,bucket_fingerprint,snapshot_term,snapshot_id,snapshot_meta_digest,started_at,updated_at)
            VALUES (1,?,?,?,?,?,?,?,?)
            """, params: [.text(phase.rawValue), vaultId.map(SqliteValue.text) ?? .null,
                bucketFingerprint.map(SqliteValue.text) ?? .null, snapshotRef.map { .int($0.primaryTerm) } ?? .null,
                snapshotRef.map { .text($0.snapshotId) } ?? .null, snapshotRef.map { .text($0.metaDigest) } ?? .null,
                started.map(SqliteValue.text) ?? .null, .text(now)])
        if phase == .idle {
            try db.execute("DELETE FROM local_meta WHERE key='bootstrap_state' AND value='restoring'")
        } else {
            try db.setMeta("bootstrap_state", value: "restoring")
        }
        guard let result = try getRestoreState() else { throw SyncCoreError.storage(detail: "Missing restore state") }
        return result
    }

    public func setHandoverFreezeState(_ phase: S3HandoverFreezeState, ticketJson: String? = nil) throws -> S3SyncStateRecord {
        try db.inTransaction {
            guard (phase == .frozenForRetirement) == (ticketJson != nil) else {
                throw SyncCoreError.storage(detail: "Freeze state and ticket disagree")
            }
            try db.execute("UPDATE s3_sync_state SET handover_freeze_state=?,handover_freeze_ticket_json=?,updated_at=? WHERE id=1",
                params: [.text(phase.rawValue), ticketJson.map(SqliteValue.text) ?? .null, .text(formatUtcMicros(db.clock.nowUtcMicros()))])
            guard let result = try getStateInTx() else { throw SyncCoreError.storage(detail: "Missing S3 state") }
            return result
        }
    }

    public func getSnapshotState(vaultId: String) throws -> S3SnapshotStateRecord? {
        try db.inRead {
            try db.queryOne("""
                SELECT vault_id,bucket_fingerprint,last_published_term,last_published_snapshot_id,last_published_meta_digest,
                       last_published_latest_etag,last_published_local_seq,last_published_at,last_restored_term,
                       last_restored_snapshot_id,last_restored_meta_digest,last_restored_at,updated_at
                FROM s3_snapshot_state WHERE vault_id=?
                """, params: [.text(vaultId)]) { s in
                S3SnapshotStateRecord(vaultId: s.text(0), bucketFingerprint: s.text(1), lastPublishedTerm: s.optionalInt64(2),
                    lastPublishedSnapshotId: s.optionalText(3), lastPublishedMetaDigest: s.optionalText(4),
                    lastPublishedLatestEtag: s.optionalText(5), lastPublishedLocalSeq: s.optionalInt64(6),
                    lastPublishedAt: s.optionalText(7), lastRestoredTerm: s.optionalInt64(8), lastRestoredSnapshotId: s.optionalText(9),
                    lastRestoredMetaDigest: s.optionalText(10), lastRestoredAt: s.optionalText(11), updatedAt: s.text(12))
            }
        }
    }

    func reconcileDownloadTasksWithActiveRefsInTx(vaultId: String, bucketFingerprint: String,
        refs: [ActiveBlobRef], blindedKeyFn: (String) throws -> String) throws -> Int {
        let now = formatUtcMicros(db.clock.nowUtcMicros())
        let active = Set(refs.map { $0.partition.rawValue + "/" + $0.sha256 })
        try db.execute("UPDATE s3_blob_pins SET state='released',updated_at=? WHERE vault_id=? AND direction='download' AND state='active' AND owner_kind='business_row'",
            params: [.text(now), .text(vaultId)])
        var obsolete = 0
        for task in try listBlobTasks(vaultId: vaultId, direction: .download)
            where task.bucketFingerprint == bucketFingerprint && task.state != .obsolete &&
                !active.contains(task.partition.rawValue + "/" + task.plainSha256) {
            if let path = task.stagedRelPath { staging?.deletePartialFile(relPath: path) }
            try db.execute("""
                UPDATE s3_blob_tasks SET state='obsolete',staged_rel_path=NULL,bytes_transferred=0,
                    remote_etag=NULL,last_error=NULL,updated_at=? WHERE task_id=?
                """, params: [.text(now), .text(task.taskId)])
            obsolete += 1
        }
        try syncDownloadTasksForWinningRefsInTx(vaultId: vaultId, bucketFingerprint: bucketFingerprint,
            changedByTable: [:], winningRefs: refs, blindedKeyFn: blindedKeyFn)
        try db.execute("""
            UPDATE s3_blob_pins SET state='released',updated_at=? WHERE direction='download' AND vault_id=? AND EXISTS
            (SELECT 1 FROM s3_blob_tasks t WHERE t.vault_id=s3_blob_pins.vault_id AND t.bucket_fingerprint=?
             AND t.direction='download' AND t.partition=s3_blob_pins.partition AND t.plain_sha256=s3_blob_pins.plain_sha256
             AND t.state='installed')
            """, params: [.text(now), .text(vaultId), .text(bucketFingerprint)])
        return obsolete
    }
}

extension SqliteS3EngineBackend {
    public func getBootstrapState() throws -> String? { try db.inRead { try db.getMeta("bootstrap_state") } }
    public func getRestoreState() throws -> S3RestoreStateRecord? { try stateStore.getRestoreState() }
    public func getSnapshotState(vaultId: String) throws -> S3SnapshotStateRecord? { try stateStore.getSnapshotState(vaultId: vaultId) }
    public func countUnresolvedDeferred() throws -> Int { try db.inRead { try stateStore.countUnresolvedDeferredInTx() } }

    public func setRestoreStateAtomic(phase: S3RestorePhase, vaultId: String?, bucketFingerprint: String?,
                                      snapshotRef: SnapshotAuthorizedRef?) throws -> S3RestoreStateRecord {
        try db.inTransaction {
            try stateStore.setRestoreStateInTx(phase: phase, vaultId: vaultId, bucketFingerprint: bucketFingerprint, snapshotRef: snapshotRef)
        }
    }

    public func setHandoverFreezeState(_ freezeState: S3HandoverFreezeState, ticketJson: String?) throws -> S3SyncStateRecord {
        try stateStore.setHandoverFreezeState(freezeState, ticketJson: ticketJson)
    }

    @discardableResult
    public func reconcileDownloadTasksWithActiveRefs(vaultId: String, bucketFingerprint: String,
        blindedKeyFn: (String) throws -> String) throws -> Int {
        try db.inTransaction {
            try stateStore.reconcileDownloadTasksWithActiveRefsInTx(vaultId: vaultId, bucketFingerprint: bucketFingerprint,
                refs: syncStore.activeBlobRefs(on: db), blindedKeyFn: blindedKeyFn)
        }
    }

    public func evaluateRestoreCompletionAtomic(vaultId: String, bucketFingerprint: String, allSlotsCaughtUp: Bool,
        sideEffectsCompleted: Bool, runningSessionsCount: Int, downloadBlobsEnabled: Bool) throws -> (completed: Bool, reason: String?) {
        try db.inTransaction {
            guard let st = try stateStore.getStateInTx(), st.initState == .ready, st.vaultId == vaultId,
                  st.bucketFingerprint == bucketFingerprint else { return (false, "NOT_READY") }
            if let reason = st.remoteHaltReason { return (false, reason) }
            guard let rs = try getRestoreState(), rs.phase == .snapshotAppliedCatchingUp, rs.vaultId == vaultId,
                  rs.bucketFingerprint == bucketFingerprint else { return (false, "RESTORE_PHASE_NOT_CATCHING_UP") }
            guard allSlotsCaughtUp else { return (false, "REMOTE_SLOTS_NOT_CAUGHT_UP") }
            guard try stateStore.countUnresolvedDeferredInTx() == 0 else { return (false, "DEFERRED_ROWS_PENDING") }
            guard try stateStore.countActiveWalsInTx(vaultId: vaultId) == 0 else { return (false, "ACTIVE_WAL_PENDING") }
            guard downloadBlobsEnabled else { return (false, "BLOBS_DOWNLOAD_DISABLED") }
            let tasks = try stateStore.listBlobTasks(vaultId: vaultId, direction: .download).filter { $0.bucketFingerprint == bucketFingerprint }
            guard tasks.allSatisfy({ $0.state == .installed || $0.state == .obsolete }) else { return (false, "ACTIVE_BLOBS_NOT_INSTALLED") }
            let installed = Set(tasks.filter { $0.state == .installed }.map { $0.partition.rawValue + "/" + $0.plainSha256 })
            for ref in try syncStore.activeBlobRefs(on: db) {
                guard installed.contains(ref.partition.rawValue + "/" + ref.sha256) else { return (false, "ACTIVE_BLOBS_NOT_INSTALLED") }
                guard try stateStore.partitionBlobs?.hasVerifiedInPartition(ref.partition, sha256: ref.sha256, expectedSize: ref.sizeBytes) == true
                else { return (false, "ACTIVE_BLOBS_MISSING_ON_DISK") }
            }
            guard sideEffectsCompleted else { return (false, "SIDE_EFFECTS_PENDING") }
            guard runningSessionsCount == 0 else { return (false, "ACTIVE_CHAT_SESSION_RUNNING") }
            try stateStore.setRestoreStateInTx(phase: .idle, vaultId: nil, bucketFingerprint: nil, snapshotRef: nil)
            if st.localSlotId != nil && !st.readOnlyRestoreOnly {
                _ = try outboxStore.rescanDestinationInTx(destinationKey: "s3:\(vaultId)", sinceSeq: st.localLastPushedSeq,
                    targetPeerId: "s3#\(vaultId)", publishRole: st.localRole, adapters: syncStore.orderedAdapters)
            }
            return (true, nil)
        }
    }
}
