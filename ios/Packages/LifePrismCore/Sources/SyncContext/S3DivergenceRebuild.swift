import Foundation
import LifePrismInfra
import LifePrismShared

private struct RebuildJournal: Codable {
    let id: UUID
    var swapping = false
    var completedSteps = 0

    static let location = "divergence-rebuild/active_rebuild.json"
    static let entries = ["media", "session/snapshots", "session/chat", "lifeprism.db"]
    var archive: String { "divergence-archives/" + id.uuidString }
    var staged: String { "divergence-rebuild/" + id.uuidString + "/staged" }

    func persist(_ staging: LocalS3FileStaging) throws {
        let url = try staging.resolveWalURL(relPath: Self.location)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.synchronize()
    }

    mutating func finish(_ staging: LocalS3FileStaging) throws {
        let fm = FileManager.default
        guard swapping, (0...Self.entries.count).contains(completedSteps) else {
            throw SyncCoreError.storage(detail: "Invalid rebuild journal")
        }
        for i in completedSteps..<Self.entries.count {
            let name = Self.entries[i]
            let source = try staging.resolveWalURL(relPath: "\(staged)/\(name)")
            let old = try staging.resolveWalURL(relPath: "\(archive)/original/\(name)")
            let live = staging.dataDirURL.appendingPathComponent(name)
            guard live.resolvingSymlinksInPath().path == staging.dataDirURL.resolvingSymlinksInPath().appendingPathComponent(name).path else {
                throw SyncCoreError.storage(detail: "Unsafe live path")
            }
            try fm.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
            if name == "lifeprism.db" {
                for suffix in ["-wal", "-shm", "-journal"] {
                    let side = URL(fileURLWithPath: live.path + suffix)
                    if fm.fileExists(atPath: side.path) {
                        try fm.moveItem(at: side, to: URL(fileURLWithPath: old.path + suffix))
                    }
                }
            }
            if fm.fileExists(atPath: source.path) {
                if !fm.fileExists(atPath: old.path), fm.fileExists(atPath: live.path) {
                    try fm.moveItem(at: live, to: old)
                }
                // AppPaths may have recreated an empty directory after the first rename.
                if fm.fileExists(atPath: live.path), name != "lifeprism.db",
                   try fm.contentsOfDirectory(atPath: live.path).isEmpty { try fm.removeItem(at: live) }
                try fm.moveItem(at: source, to: live)
            }
            guard fm.fileExists(atPath: live.path), fm.fileExists(atPath: old.path) else {
                throw SyncCoreError.storage(detail: "Incomplete rebuild swap")
            }
            completedSteps += 1
            try persist(staging)
        }
        try fm.moveItem(at: staging.resolveWalURL(relPath: Self.location),
                        to: staging.resolveWalURL(relPath: "\(archive)/completed.json"))
    }
}

extension SqliteS3EngineBackend {
    public static func recoverDatabaseSwapBeforeOpen(staging: LocalS3FileStaging) throws {
        guard let bytes = try staging.readFrozenFile(relPath: RebuildJournal.location) else { return }
        var journal = try JSONDecoder().decode(RebuildJournal.self, from: bytes)
        if journal.swapping { try journal.finish(staging) }
    }

    @discardableResult
    public func recoverIncompleteFreezeOnStartup() throws -> (revertedFreeze: Bool, notes: [String]) {
        if let staging = stateStore.staging, let bytes = try staging.readFrozenFile(relPath: RebuildJournal.location) {
            let journal = try JSONDecoder().decode(RebuildJournal.self, from: bytes)
            if journal.swapping {
                db.close()
                try Self.recoverDatabaseSwapBeforeOpen(staging: staging)
                try db.reopen()
                try onDatabaseReopened?()
                return (false, ["SWAP_RECOVERED"])
            }
            // Before the swap boundary the live directories have never moved.
            try FileManager.default.moveItem(at: staging.resolveWalURL(relPath: RebuildJournal.location),
                to: staging.resolveWalURL(relPath: "divergence-rebuild/\(journal.id.uuidString).aborted.json"))
        }
        guard let state = try getState(), [.preparingHandover, .preparingRetirement].contains(state.handoverFreezeState)
        else { return (false, []) }
        _ = try stateStore.setHandoverFreezeState(.none)
        return (true, [state.handoverFreezeState.rawValue])
    }

    public func runIsolatedDivergenceRebuild(preMergeReceipt: PreMergeSafetyBackupReceipt,
        rebuildExecutor: IsolatedDivergenceRebuildExecutor, replacementSlotId: String?,
        replacementDeviceSeed32B: Data?, replacementDevicePubkey32B: Data?,
        verifyOwnSlotRemoteFn: VerifyOwnSlotRemoteFn) async throws -> S3DivergenceRejoinReport {
        guard let staging = stateStore.staging, let verifier = backupVerifier,
              let st = try getState(), st.handoverFreezeState == .none, let vault = st.vaultId,
              let fp = st.bucketFingerprint, let slot = st.localSlotId, let keyRef = st.keyRef,
              let seed = try getRosterCheckpoint(vaultId: vault), try staging.readFrozenFile(relPath: RebuildJournal.location) == nil else {
            throw SyncCoreError.conflict(code: "REBUILD_NOT_READY", detail: "Missing rebuild anchor or unfinished rebuild")
        }
        guard replacementSlotId == nil, replacementDeviceSeed32B == nil, replacementDevicePubkey32B == nil else {
            throw SyncCoreError.conflict(code: "REPLACEMENT_REQUIRES_REGISTRATION", detail: "Register a replacement after read-only recovery")
        }
        let oldId = instanceId
        _ = try stateStore.setHandoverFreezeState(.preparingHandover)
        var journal = RebuildJournal(id: UUID())
        let fm = FileManager.default
        do {
            let oldSeq = try currentSyncSeq()
            try verifier.verifyReceipt(preMergeReceipt, expectedInstanceId: oldId, expectedSyncSeq: oldSeq)
            try journal.persist(staging)
            let dir = try staging.resolveWalURL(relPath: journal.staged)
            let result = try await rebuildExecutor(dir, vault, fp, seed.checkpoint, seed.etag)
            guard result.report.restoreCompleted, result.latestCheckpoint.rosterGeneration >= seed.checkpoint.rosterGeneration else {
                throw SyncCoreError.storage(detail: "Isolated restore incomplete")
            }
            let staged = try SqliteDatabase(path: dir.appendingPathComponent("lifeprism.db").path, devicePrefix: "ios", clock: db.clock)
            defer { staged.close() }
            let oldRows = try db.withReadOnlySnapshot { try syncStore.exportAllSnapshotTables(on: $0) }
            let restored = try staged.inRead { try syncStore.exportAllSnapshotTables(on: staged) }
            var differences: [JSONValue] = []
            for table in oldRows.keys.sorted(by: utf8LessThan) {
                let old = Dictionary(grouping: oldRows[table] ?? [], by: { Data($0.pk.utf8) })
                let new = Dictionary(grouping: restored[table] ?? [], by: { Data($0.pk.utf8) })
                for pk in Set(old.keys).union(new.keys).sorted(by: { $0.lexicographicallyPrecedes($1) }) {
                    let before = old[pk]?.first
                    let after = new[pk]?.first
                    if before != after {
                        differences.append(.object([(key: "old", value: before.map(syncRowToJSONValue) ?? .null),
                            (key: "restored", value: after.map(syncRowToJSONValue) ?? .null)]))
                    }
                }
            }
            let path = journal.archive + "/diverged_rows.json"
            let diff = Data(try CanonicalJSON.encodeValue(.array(differences)).utf8)
            _ = try staging.writeFrozenFile(relPath: path, data: diff)
            try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: staging.resolveWalURL(relPath: path).path)
            _ = try staging.writeFrozenFile(relPath: journal.archive + "/backup-receipt.json", data: JSONEncoder().encode(preMergeReceipt))
            let own = try await verifyOwnSlotRemoteFn(result.latestCheckpoint, slot, oldId)
            let floor = max(oldSeq, own.throughSeq, try staged.currentSyncSeq())
            let oldName = try db.inRead { try db.getMeta("device_name") }
            try staged.inTransaction {
                try staged.setMeta("instance_id", value: oldId)
                try staged.setMeta("current_sync_seq", value: String(floor))
                if let oldName { try staged.setMeta("device_name", value: oldName) }
                try staged.execute("DELETE FROM sync_peer_cursors")
                try staged.execute("DELETE FROM sync_inbound_watermarks WHERE source_scope='lan' OR source_scope LIKE 'lan:%'")
                if own.stillActive {
                    guard !st.readOnlyRestoreOnly, st.probeBucketFingerprint == fp, st.probeConfigRevision == st.configRevision else {
                        throw SyncCoreError.storage(detail: "Writable rebuild requires a matching prior capability probe")
                    }
                    let replayed = try SqliteS3StateStore(db: staged).getDeviceCursor(vaultId: vault, slotId: slot)
                    guard (replayed?.appliedThroughSeq ?? 0) == own.throughSeq,
                          replayed?.appliedCommitId == own.lastCommitId, replayed?.appliedCommitDigest == own.lastCommitDigest,
                          (replayed?.observedManifestGeneration ?? 0) == own.manifestGeneration else {
                        throw SyncCoreError.storage(detail: "Own slot advanced while rebuilding")
                    }
                    try staged.execute("DELETE FROM s3_device_cursors WHERE vault_id=? AND slot_id=?", params: [.text(vault), .text(slot)])
                    try staged.execute("""
                        UPDATE s3_sync_state SET local_slot_id=?,key_ref=?,local_role=?,local_manifest_generation=?,
                        local_manifest_etag=?,local_manifest_bytes_sha256=?,local_last_pushed_seq=?,local_last_commit_id=?,
                        local_last_commit_digest=?,local_device_name_synced=?,read_only_restore_only=0,init_state='READY',
                        probe_config_revision=?,probe_bucket_fingerprint=?,last_capability_probe_at=?,capability_report_json=? WHERE id=1
                        """, params: [.text(slot), .text(keyRef), .text(st.localRole.rawValue), .int(own.manifestGeneration),
                            own.manifestEtag.map(SqliteValue.text) ?? .null, own.manifestBytesSha256.map(SqliteValue.text) ?? .null,
                            .int(own.throughSeq), own.lastCommitId.map(SqliteValue.text) ?? .null,
                            own.lastCommitDigest.map(SqliteValue.text) ?? .null, own.deviceName.map(SqliteValue.text) ?? .null,
                            .int(st.configRevision), .text(fp), st.lastCapabilityProbeAt.map(SqliteValue.text) ?? .null,
                            st.capabilityReportJson.map(SqliteValue.text) ?? .null])
                }
            }
            staged.close()
            guard try currentSyncSeq() == oldSeq, try getState()?.handoverFreezeState == .preparingHandover else {
                throw SyncCoreError.storage(detail: "Original database changed during rebuild")
            }
            try verifier.verifyReceipt(preMergeReceipt, expectedInstanceId: oldId, expectedSyncSeq: oldSeq)
            journal.swapping = true
            try journal.persist(staging)
            db.close()
            try journal.finish(staging)
            try db.reopen()
            try onDatabaseReopened?()
            return S3DivergenceRejoinReport(rebuildId: journal.id.uuidString, quarantineArchiveRelPath: journal.archive,
                quarantinedRowCount: differences.count, restoredOwnSlot: own.stillActive, localSlotId: own.stillActive ? slot : nil,
                restoredManifestGeneration: own.manifestGeneration, currentSyncSeq: floor, restoreReport: result.report)
        } catch {
            if !journal.swapping { _ = try recoverIncompleteFreezeOnStartup() }
            throw error
        }
    }
}
