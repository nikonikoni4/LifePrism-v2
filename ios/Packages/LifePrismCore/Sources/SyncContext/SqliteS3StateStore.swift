import Foundation
import LifePrismInfra
import LifePrismShared

// MARK: - Key Stores & Pre-Merge Backup Verifier

public final class InMemoryS3KeyStore: S3KeyStorePort, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: S3KeyMaterial] = [:]

    public init() {}

    public func save(keyRef: String, material: S3KeyMaterial) throws {
        let checked = try requireIdentifier(keyRef, label: "key_ref")
        lock.lock()
        items[checked] = material
        lock.unlock()
    }

    public func load(keyRef: String) throws -> S3KeyMaterial? {
        let checked = try requireIdentifier(keyRef, label: "key_ref")
        lock.lock()
        defer { lock.unlock() }
        return items[checked]
    }

    public func delete(keyRef: String) throws {
        let checked = try requireIdentifier(keyRef, label: "key_ref")
        lock.lock()
        items.removeValue(forKey: checked)
        lock.unlock()
    }
}

public final class LocalFileS3KeyStore: S3KeyStorePort, @unchecked Sendable {
    private struct Wire: Codable {
        let vaultId: String
        let rdkB64: String
        let adminPubkeyB64: String
        let localSlotId: String?
        let deviceSeedB64: String?
        let devicePubkeyB64: String?

        enum CodingKeys: String, CodingKey {
            case vaultId = "vault_id"
            case rdkB64 = "rdk_b64"
            case adminPubkeyB64 = "admin_pubkey_b64"
            case localSlotId = "local_slot_id"
            case deviceSeedB64 = "device_seed_b64"
            case devicePubkeyB64 = "device_pubkey_b64"
        }
    }

    private let rootURL: URL
    private let lock = NSLock()
    private let fm = FileManager.default

    public init(rootURL: URL) throws {
        self.rootURL = rootURL.standardizedFileURL
        try fm.createDirectory(at: self.rootURL, withIntermediateDirectories: true)
    }

    func fileURL(for keyRef: String) throws -> URL {
        let checked = try requireIdentifier(keyRef, label: "key_ref")
        let digest = sha256Hex(checked)
        let target = rootURL.appendingPathComponent("\(digest).key.json", isDirectory: false)
        if let vals = try? target.resourceValues(forKeys: [.isSymbolicLinkKey]), vals.isSymbolicLink == true {
            throw SyncCoreError.dataIntegrity(code: "KEYSTORE_SYMLINK", detail: "Symlink forbidden in key store")
        }
        return target
    }

    public func save(keyRef: String, material: S3KeyMaterial) throws {
        let url = try fileURL(for: keyRef)
        let wire = Wire(
            vaultId: material.vaultId,
            rdkB64: material.rdk32B.base64EncodedString(),
            adminPubkeyB64: material.adminPubkey32B.base64EncodedString(),
            localSlotId: material.localSlotId,
            deviceSeedB64: material.deviceSeed32B?.base64EncodedString(),
            devicePubkeyB64: material.devicePubkey32B?.base64EncodedString()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let raw = try encoder.encode(wire)
        lock.lock()
        defer { lock.unlock() }
        let tmp = rootURL.appendingPathComponent(".\(UUID().uuidString).tmp", isDirectory: false)
        do {
            try raw.write(to: tmp, options: .atomic)
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: url)
            }
        } catch {
            try? fm.removeItem(at: tmp)
            throw SyncCoreError.storage(detail: "Failed saving key material: \(error)")
        }
    }

    public func load(keyRef: String) throws -> S3KeyMaterial? {
        let url = try fileURL(for: keyRef)
        lock.lock()
        defer { lock.unlock() }
        guard fm.fileExists(atPath: url.path) else { return nil }
        let raw = try Data(contentsOf: url)
        return try Self.decode(raw, migrating: false)
    }

    static func decode(_ raw: Data, migrating: Bool) throws -> S3KeyMaterial {
        if !migrating, let obj = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
           obj.keys.contains("admin_seed_b64") {
            throw SyncCoreError.dataIntegrity(code: "ADMIN_SEED_PERSISTENCE_FORBIDDEN", detail: "Legacy key requires migration")
        }
        let wire = try JSONDecoder().decode(Wire.self, from: raw)
        return try S3KeyMaterial(
            vaultId: wire.vaultId,
            rdk32B: try decodeStrictBase64(wire.rdkB64, field: "rdk_b64", expectedLen: 32),
            adminPubkey32B: try decodeStrictBase64(wire.adminPubkeyB64, field: "admin_pubkey_b64", expectedLen: 32),
            localSlotId: wire.localSlotId,
            deviceSeed32B: try wire.deviceSeedB64.map { try decodeStrictBase64($0, field: "device_seed_b64", expectedLen: 32) },
            devicePubkey32B: try wire.devicePubkeyB64.map { try decodeStrictBase64($0, field: "device_pubkey_b64", expectedLen: 32) }
        )
    }

    public func delete(keyRef: String) throws {
        let url = try fileURL(for: keyRef)
        lock.lock()
        defer { lock.unlock() }
        try? fm.removeItem(at: url)
    }
}

public final class FailClosedPreMergeBackupVerifier: PreMergeBackupVerifierPort, @unchecked Sendable {
    private let rootURL: URL
    private let fm = FileManager.default

    private let blobProviders: [any SqliteBlobReferenceProviderProtocol]

    public init(backupRootURL: URL, blobProviders: [any SqliteBlobReferenceProviderProtocol] = []) {
        self.blobProviders = blobProviders
        self.rootURL = backupRootURL.standardizedFileURL
    }

    public func verifyReceipt(
        _ receipt: PreMergeSafetyBackupReceipt,
        expectedInstanceId: String,
        expectedSyncSeq: Int64
    ) throws {
        guard utf8Equal(receipt.sourceInstanceId, expectedInstanceId) else {
            throw SyncCoreError.validation(code: "PRE_MERGE_SAFETY_BACKUP_INVALID", detail: "Pre-merge backup instance_id mismatch")
        }
        guard receipt.frozenSyncSeq == expectedSyncSeq else {
            throw SyncCoreError.validation(
                code: "PRE_MERGE_SAFETY_BACKUP_STALE",
                detail: "Pre-merge backup frozen_sync_seq (\(receipt.frozenSyncSeq)) != current_sync_seq (\(expectedSyncSeq))"
            )
        }
        let cleaned = receipt.backupDirRelPath.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
        guard !cleaned.isEmpty, !cleaned.hasPrefix("/"), !cleaned.split(separator: "/").contains("..") else {
            throw SyncCoreError.validation(code: "PRE_MERGE_SAFETY_BACKUP_INVALID", detail: "Backup path must be relative")
        }
        let bundleURL = rootURL.appendingPathComponent(cleaned, isDirectory: true).standardizedFileURL
        guard bundleURL.path.hasPrefix(rootURL.path + "/"),
              bundleURL.resolvingSymlinksInPath().path == rootURL.resolvingSymlinksInPath().appendingPathComponent(cleaned).standardizedFileURL.path else {
            throw SyncCoreError.validation(code: "PRE_MERGE_SAFETY_BACKUP_INVALID", detail: "Backup path escapes root")
        }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: bundleURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw SyncCoreError.validation(code: "PRE_MERGE_SAFETY_BACKUP_REQUIRED", detail: "Pre-merge safety backup directory missing")
        }
        let manifestURL = bundleURL.appendingPathComponent("manifest.json", isDirectory: false)
        guard fm.fileExists(atPath: manifestURL.path),
              (try? manifestURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true
        else {
            throw SyncCoreError.validation(code: "PRE_MERGE_SAFETY_BACKUP_REQUIRED", detail: "Pre-merge safety backup manifest.json missing")
        }
        let rawManifest = try Data(contentsOf: manifestURL)
        guard utf8Equal(sha256Hex(rawManifest), receipt.manifestSha256) else {
            throw SyncCoreError.validation(code: "PRE_MERGE_SAFETY_BACKUP_INVALID", detail: "Pre-merge backup manifest SHA-256 mismatch")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: rawManifest) as? [String: Any],
              (obj["backup_id"] as? String) == receipt.backupId,
              (obj["source_instance_id"] as? String) == expectedInstanceId,
              (obj["frozen_sync_seq"] as? NSNumber)?.int64Value == expectedSyncSeq,
              (obj["db_sha256"] as? String) == receipt.dbSha256
        else {
            throw SyncCoreError.validation(code: "PRE_MERGE_SAFETY_BACKUP_INVALID", detail: "Pre-merge backup manifest contents mismatch receipt")
        }
        let dbCopyURL = bundleURL.appendingPathComponent("lifeprism.db", isDirectory: false)
        guard fm.fileExists(atPath: dbCopyURL.path),
              (try? dbCopyURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true
        else {
            throw SyncCoreError.validation(code: "PRE_MERGE_SAFETY_BACKUP_INVALID", detail: "Pre-merge backup SQLite copy missing")
        }
        let actualDbSha = try streamingSha256Hex(fileURL: dbCopyURL)
        guard utf8Equal(actualDbSha, receipt.dbSha256) else {
            throw SyncCoreError.validation(code: "PRE_MERGE_SAFETY_BACKUP_INVALID", detail: "Pre-merge backup SQLite SHA-256 mismatch")
        }
        let copy = try SqliteDatabase.openReadOnly(path: dbCopyURL.path)
        defer { copy.close() }
        let blobs = try copy.inRead {
            guard try copy.getMeta("instance_id") == expectedInstanceId,
                  try copy.getMeta("current_sync_seq") == String(expectedSyncSeq),
                  (try copy.queryOne("PRAGMA quick_check") { $0.text(0) }) == "ok" else {
                throw SyncCoreError.validation(code: "PRE_MERGE_SAFETY_BACKUP_INVALID", detail: "SQLite identity or sequence mismatch")
            }
            return try backupBlobInventory(db: copy, providers: blobProviders)
        }
        for blob in blobs {
            let file = backupBlobURL(bundleURL, blob)
            let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard file.resolvingSymlinksInPath().path == bundleURL.resolvingSymlinksInPath().appendingPathComponent(backupBlobPath(blob)).path,
                  values?.isRegularFile == true, values?.fileSize == Int(exactly: blob.sizeBytes),
                  try streamingSha256Hex(fileURL: file) == blob.sha256 else {
                throw SyncCoreError.validation(code: "PRE_MERGE_SAFETY_BACKUP_BLOBS_INCOMPLETE", detail: "Blob missing or corrupt")
            }
        }
        let digest = try computeSnapshotRequiredBlobsDigest(blobs)
        guard receipt.blobCount == blobs.count, receipt.blobFilesDigest == digest else {
            throw SyncCoreError.validation(code: "PRE_MERGE_SAFETY_BACKUP_BLOBS_INCOMPLETE", detail: "Blob inventory mismatch")
        }
    }
}

func backupBlobInventory(db: SqliteDatabase, providers: [any SqliteBlobReferenceProviderProtocol]) throws -> [SnapshotRequiredBlob] {
    var result: [String: SnapshotRequiredBlob] = [:]
    for provider in providers {
        for ref in try provider.activeBlobRefs(db: db) {
            let key = ref.partition.rawValue + "/" + ref.sha256
            let blob = try SnapshotRequiredBlob(partition: ref.partition.rawValue, sha256: ref.sha256, sizeBytes: ref.sizeBytes)
            if let old = result[key], old != blob {
                throw SyncCoreError.dataIntegrity(code: "BLOB_SIZE_CONFLICT", detail: "Inconsistent backup blob size")
            }
            result[key] = blob
        }
    }
    return Array(result.values)
}

func backupBlobPath(_ blob: SnapshotRequiredBlob) -> String {
    let dir = blob.partition == "media" ? "media" : "session/snapshots"
    return "\(dir)/\(blob.sha256.prefix(2))/\(blob.sha256)"
}

func backupBlobURL(_ root: URL, _ blob: SnapshotRequiredBlob) -> URL {
    root.appendingPathComponent(backupBlobPath(blob))
}

// MARK: - Isolated `.s3-wal/` and `.s3-partial/` File Staging

public final class LocalS3FileStaging: S3WalFileStagingPort, @unchecked Sendable {
    public let dataDirURL: URL
    public let walRootURL: URL
    public let partialRootURL: URL
    private let fm = FileManager.default

    public init(dataDirURL: URL) throws {
        let base = dataDirURL.standardizedFileURL
        self.dataDirURL = base
        self.walRootURL = base.appendingPathComponent(".s3-wal", isDirectory: true)
        self.partialRootURL = base.appendingPathComponent(".s3-partial", isDirectory: true)
        try fm.createDirectory(at: walRootURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: partialRootURL, withIntermediateDirectories: true)
    }

    private func safeResolve(base: URL, relPath: String) throws -> URL {
        let cleaned = relPath.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
        guard !cleaned.isEmpty, !cleaned.hasPrefix("/"), !cleaned.split(separator: "/").contains("..") else {
            throw SyncCoreError.validation(code: "INVALID_PATH", detail: "Unsafe relative staging path '\(relPath)'")
        }
        let target = base.appendingPathComponent(cleaned, isDirectory: false).standardizedFileURL
        guard target.path.hasPrefix(base.path + "/"),
              target.resolvingSymlinksInPath().path == base.resolvingSymlinksInPath().path + String(target.path.dropFirst(base.path.count)),
              base.resolvingSymlinksInPath().deletingLastPathComponent().path == dataDirURL.resolvingSymlinksInPath().path else {
            throw SyncCoreError.dataIntegrity(code: "PATH_TRAVERSAL", detail: "Staging path escapes root")
        }
        if let vals = try? target.resourceValues(forKeys: [.isSymbolicLinkKey]), vals.isSymbolicLink == true {
            throw SyncCoreError.dataIntegrity(code: "SYMLINK_FORBIDDEN", detail: "Symlink forbidden in staging path")
        }
        return target
    }

    public func resolveWalURL(relPath: String) throws -> URL {
        try safeResolve(base: walRootURL, relPath: relPath)
    }

    public func removePartialDir(relDir: String) {
        guard let dir = try? resolvePartialURL(relPath: relDir) else { return }
        try? fm.removeItem(at: dir)
    }

    public func resolvePartialURL(relPath: String) throws -> URL {
        try safeResolve(base: partialRootURL, relPath: relPath)
    }

    public func writeFrozenFile(relPath: String, data: Data) throws -> String {
        let target = try safeResolve(base: walRootURL, relPath: relPath)
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            guard fm.createFile(atPath: tmp.path, contents: nil) else {
                throw SyncCoreError.storage(detail: "Failed creating frozen temp file")
            }
            let fh = try FileHandle(forWritingTo: tmp)
            try fh.write(contentsOf: data)
            try fh.synchronize()
            try fh.close()
            if fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: target)
            }
        } catch let err as SyncCoreError {
            try? fm.removeItem(at: tmp)
            throw err
        } catch {
            try? fm.removeItem(at: tmp)
            throw SyncCoreError.storage(detail: "Failed writing frozen file: \(error)")
        }
        return sha256Hex(data)
    }

    public func readFrozenFile(relPath: String) throws -> Data? {
        let target = try safeResolve(base: walRootURL, relPath: relPath)
        guard fm.fileExists(atPath: target.path) else { return nil }
        guard let vals = try? target.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              vals.isRegularFile == true, vals.isSymbolicLink != true
        else { return nil }
        return try Data(contentsOf: target)
    }

    public func verifyFrozenFile(relPath: String, expectedSha256: String) throws -> Bool {
        let target = try safeResolve(base: walRootURL, relPath: relPath)
        guard fm.fileExists(atPath: target.path) else { return false }
        guard let vals = try? target.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              vals.isRegularFile == true, vals.isSymbolicLink != true
        else { return false }
        let actual = try streamingSha256Hex(fileURL: target)
        return utf8Equal(actual, expectedSha256)
    }

    public func removeWalDir(relDir: String) {
        guard let target = try? safeResolve(base: walRootURL, relPath: relDir), target != walRootURL else { return }
        try? fm.removeItem(at: target)
    }

    public func statPartialFile(relPath: String) throws -> Int64 {
        let target = try safeResolve(base: partialRootURL, relPath: relPath)
        guard fm.fileExists(atPath: target.path) else { return 0 }
        guard let vals = try? target.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              vals.isRegularFile == true, vals.isSymbolicLink != true
        else {
            throw SyncCoreError.dataIntegrity(code: "PARTIAL_INVALID", detail: "Non-regular partial file")
        }
        return Int64(vals.fileSize ?? 0)
    }

    public func appendPartialBytes(relPath: String, data: Data) throws -> Int64 {
        let target = try safeResolve(base: partialRootURL, relPath: relPath)
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: target.path) {
            guard fm.createFile(atPath: target.path, contents: nil) else {
                throw SyncCoreError.storage(detail: "Failed creating partial file")
            }
        }
        let fh = try FileHandle(forWritingTo: target)
        defer { try? fh.close() }
        let endOffset = try fh.seekToEnd()
        if !data.isEmpty {
            try fh.write(contentsOf: data)
        }
        try fh.synchronize()
        return Int64(endOffset) + Int64(data.count)
    }

    public func truncatePartialFile(relPath: String, size: Int64) throws {
        let target = try safeResolve(base: partialRootURL, relPath: relPath)
        guard fm.fileExists(atPath: target.path) else { return }
        let fh = try FileHandle(forWritingTo: target)
        defer { try? fh.close() }
        try fh.truncate(atOffset: UInt64(max(0, size)))
        try fh.synchronize()
    }

    public func deletePartialFile(relPath: String) {
        guard let target = try? safeResolve(base: partialRootURL, relPath: relPath) else { return }
        try? fm.removeItem(at: target)
    }

    public func openPartialReader(relPath: String) throws -> FileBinaryReader {
        let target = try safeResolve(base: partialRootURL, relPath: relPath)
        return try FileBinaryReader(url: target)
    }

    public func openPartialWriter(relPath: String) throws -> FileBinaryWriter {
        let target = try safeResolve(base: partialRootURL, relPath: relPath)
        return try FileBinaryWriter(url: target)
    }
}

// MARK: - SqliteS3StateStore (8 Local-Only Tables)

public final class SqliteS3StateStore: @unchecked Sendable {
    public let db: SqliteDatabase

    let staging: LocalS3FileStaging?
    let partitionBlobs: (any S3PartitionBlobStorePort)?

    public init(db: SqliteDatabase, staging: LocalS3FileStaging? = nil, partitionBlobs: (any S3PartitionBlobStorePort)? = nil) {
        self.staging = staging
        self.partitionBlobs = partitionBlobs
        self.db = db
    }

    private func nowStr() -> String {
        formatUtcMicros(db.clock.nowUtcMicros())
    }

    // MARK: Row Mappers

    private static func mapState(_ stmt: SqliteStatement) -> S3SyncStateRecord {
        S3SyncStateRecord(
            configRevision: stmt.int64(0),
            bucketFingerprint: stmt.optionalText(1),
            vaultId: stmt.optionalText(2),
            localSlotId: stmt.optionalText(3),
            localRole: SyncRole(rawValue: stmt.text(4)) ?? .mobileClient,
            primaryTerm: stmt.int64(5),
            initState: S3InitState(rawValue: stmt.text(6)) ?? .unconfigured,
            keyRef: stmt.optionalText(7),
            localLastPushedSeq: stmt.int64(8),
            localManifestGeneration: stmt.int64(9),
            localManifestEtag: stmt.optionalText(10),
            localManifestBytesSha256: stmt.optionalText(11),
            localLastCommitId: stmt.optionalText(12),
            localLastCommitDigest: stmt.optionalText(13),
            localDeviceNameSynced: stmt.optionalText(14),
            windowsPrimaryFirstPublished: stmt.int64(15) != 0,
            frozenInitVaultRelPath: stmt.optionalText(16),
            frozenInitVaultSha256: stmt.optionalText(17),
            frozenInitRosterRelPath: stmt.optionalText(18),
            frozenInitRosterSha256: stmt.optionalText(19),
            frozenInitRosterDigest: stmt.optionalText(20),
            frozenInitRosterEtag: stmt.optionalText(21),
            readOnlyRestoreOnly: stmt.int64(22) != 0,
            probeConfigRevision: stmt.optionalInt64(23),
            probeBucketFingerprint: stmt.optionalText(24),
            lastCapabilityProbeAt: stmt.optionalText(25),
            capabilityReportJson: stmt.optionalText(26),
            remoteHaltReason: stmt.optionalText(27),
            backupStatus: S3BackupStatus(rawValue: stmt.text(28)) ?? .unconfigured,
            updatedAt: stmt.text(29),
            handoverFreezeState: S3HandoverFreezeState(rawValue: stmt.text(30)) ?? .preparingHandover,
            handoverFreezeTicketJson: stmt.optionalText(31)
        )
    }

    private static let selectStateSQL = """
        SELECT config_revision, bucket_fingerprint, vault_id, local_slot_id, local_role,
               primary_term, init_state, key_ref, local_last_pushed_seq,
               local_manifest_generation, local_manifest_etag, local_manifest_bytes_sha256,
               local_last_commit_id, local_last_commit_digest, local_device_name_synced,
               windows_primary_first_published, frozen_init_vault_rel_path, frozen_init_vault_sha256,
               frozen_init_roster_rel_path, frozen_init_roster_sha256, frozen_init_roster_digest,
               frozen_init_roster_etag, read_only_restore_only, probe_config_revision,
               probe_bucket_fingerprint, last_capability_probe_at, capability_report_json,
               remote_halt_reason, backup_status, updated_at, handover_freeze_state, handover_freeze_ticket_json
        FROM s3_sync_state WHERE id = 1
        """

    private static func mapCursor(_ stmt: SqliteStatement) -> S3DeviceCursorRecord {
        S3DeviceCursorRecord(
            vaultId: stmt.text(0),
            slotId: stmt.text(1),
            instanceId: stmt.text(2),
            observedHeadKind: S3ObservedHeadKind(rawValue: stmt.text(3)) ?? .none,
            observedManifestEtag: stmt.optionalText(4),
            observedManifestGeneration: stmt.int64(5),
            observedManifestDigest: stmt.optionalText(6),
            observedThroughSeq: stmt.int64(7),
            observedCommitId: stmt.optionalText(8),
            observedCommitDigest: stmt.optionalText(9),
            cachedManifestJson: stmt.optionalText(10),
            appliedThroughSeq: stmt.int64(11),
            appliedCommitId: stmt.optionalText(12),
            appliedCommitDigest: stmt.optionalText(13),
            deviceNameCached: stmt.optionalText(14),
            updatedAt: stmt.text(15),
            frozenManifestGeneration: stmt.optionalInt64(16),
            frozenManifestDigest: stmt.optionalText(17)
        )
    }

    private static let selectCursorColumns = """
        vault_id, slot_id, instance_id, observed_head_kind,
        observed_manifest_etag, observed_manifest_generation, observed_manifest_digest,
        observed_through_seq, observed_commit_id, observed_commit_digest,
        cached_manifest_json, applied_through_seq, applied_commit_id,
        applied_commit_digest, device_name_cached, updated_at, frozen_manifest_generation, frozen_manifest_digest
        """

    private static func mapWal(_ stmt: SqliteStatement) throws -> S3OutboxWalRecord {
        let segsRaw = stmt.text(20)
        let blobsRaw = stmt.text(21)
        let segs = try JSONDecoder().decode([S3WalSegmentEntry].self, from: Data(segsRaw.utf8))
        let blobs = try JSONDecoder().decode([S3RequiredBlobDecl].self, from: Data(blobsRaw.utf8))
        return S3OutboxWalRecord(
            walId: stmt.text(0),
            vaultId: stmt.text(1),
            bucketFingerprint: stmt.text(2),
            slotId: stmt.text(3),
            primaryTerm: stmt.int64(4),
            walKind: S3WalKind(rawValue: stmt.text(5)) ?? .data,
            isInitialManifest: stmt.int64(6) != 0,
            expectedManifestEtag: stmt.optionalText(7),
            expectedManifestBytesSha256: stmt.optionalText(8),
            expectedManifestGeneration: stmt.int64(9),
            targetManifestGeneration: stmt.int64(10),
            prevCommitId: stmt.optionalText(11),
            prevCommitDigest: stmt.optionalText(12),
            targetCommitId: stmt.optionalText(13),
            targetCommitDigest: stmt.optionalText(14),
            fromSeqExclusive: stmt.int64(15),
            throughSeqInclusive: stmt.int64(16),
            frozenDeviceName: stmt.text(17),
            frozenManifestRelPath: stmt.text(18),
            frozenManifestBytesSha256: stmt.text(19),
            segments: segs,
            requiredBlobs: blobs,
            state: S3WalState(rawValue: stmt.text(22)) ?? .prepared,
            createdAt: stmt.text(23),
            updatedAt: stmt.text(24)
        )
    }

    private static let selectWalColumns = """
        wal_id, vault_id, bucket_fingerprint, slot_id, primary_term,
        wal_kind, is_initial_manifest, expected_manifest_etag,
        expected_manifest_bytes_sha256, expected_manifest_generation,
        target_manifest_generation, prev_commit_id, prev_commit_digest,
        target_commit_id, target_commit_digest, from_seq_exclusive,
        through_seq_inclusive, frozen_device_name, frozen_manifest_rel_path,
        frozen_manifest_bytes_sha256, segments_manifest_json, required_blobs_json,
        state, created_at, updated_at
        """

    private static func mapBlobTask(_ stmt: SqliteStatement) -> S3BlobTaskRecord {
        S3BlobTaskRecord(
            taskId: stmt.text(0),
            vaultId: stmt.text(1),
            bucketFingerprint: stmt.text(2),
            direction: S3BlobDirection(rawValue: stmt.text(3)) ?? .upload,
            partition: BlobPartition(rawValue: stmt.text(4)) ?? .media,
            plainSha256: stmt.text(5),
            expectedSize: stmt.int64(6),
            blindedRelKey: stmt.text(7),
            sourceVerifiedSha256: stmt.optionalText(8),
            uploadId: stmt.optionalText(9),
            lpb2HeaderB64: stmt.optionalText(10),
            partLayoutJson: stmt.optionalText(11),
            uploadedPartsJson: stmt.text(12),
            remoteEtag: stmt.optionalText(13),
            stagedRelPath: stmt.optionalText(14),
            bytesTransferred: stmt.int64(15),
            state: S3BlobTaskState(rawValue: stmt.text(16)) ?? .pending,
            lastError: stmt.optionalText(17),
            createdAt: stmt.text(18),
            updatedAt: stmt.text(19)
        )
    }

    private static let selectBlobTaskColumns = """
        task_id, vault_id, bucket_fingerprint, direction, partition,
        plain_sha256, expected_size, blinded_rel_key, source_verified_sha256,
        upload_id, lpb2_header_b64, part_layout_json, uploaded_parts_json,
        remote_etag, staged_rel_path, bytes_transferred, state, last_error,
        created_at, updated_at
        """

    private static func mapUploadedBlob(_ stmt: SqliteStatement) -> S3UploadedBlobRecord {
        S3UploadedBlobRecord(
            vaultId: stmt.text(0),
            bucketFingerprint: stmt.text(1),
            partition: BlobPartition(rawValue: stmt.text(2)) ?? .media,
            plainSha256: stmt.text(3),
            blindedRelKey: stmt.text(4),
            plainSize: stmt.int64(5),
            ciphertextSize: stmt.int64(6),
            remoteEtag: stmt.text(7),
            fullVerified: stmt.int64(8) != 0,
            fullVerifiedAt: stmt.optionalText(9),
            lastVerifiedAt: stmt.text(10)
        )
    }

    private static func mapVerification(_ stmt: SqliteStatement) -> S3BackupVerificationRecord {
        S3BackupVerificationRecord(
            verificationId: stmt.text(0),
            vaultId: stmt.text(1),
            bucketFingerprint: stmt.text(2),
            rosterGeneration: stmt.int64(3),
            rosterDigest: stmt.text(4),
            checkpointKind: stmt.text(5),
            checkpointId: stmt.text(6),
            commitDigest: stmt.text(7),
            slotCheckpointsJson: stmt.text(8),
            recoveryProofKind: S3RecoveryProofKind(rawValue: stmt.text(20)) ?? .genesisChain,
            snapshotBaselineRefJson: stmt.optionalText(21),
            historySegmentsVerified: Int(stmt.int64(9)),
            historyChainComplete: stmt.int64(10) != 0,
            requiredBlobsDigest: stmt.text(11),
            requiredBlobCount: Int(stmt.int64(12)),
            verifiedBlobCount: Int(stmt.int64(13)),
            missingBlobCount: Int(stmt.int64(14)),
            corruptBlobCount: Int(stmt.int64(15)),
            missingBlobsJson: stmt.text(16),
            isComplete: stmt.int64(17) != 0,
            invalidationReason: stmt.optionalText(18),
            verifiedAt: stmt.text(19)
        )
    }

    // MARK: Narrow Snapshot Upload Pin Checker (Injected into SessionFilesManager)

    public func isSnapshotUploadPinnedInTx(db targetDb: SqliteDatabase, sha256: String) throws -> Bool {
        try targetDb.queryOne(
            """
            SELECT 1 FROM s3_blob_pins
            WHERE direction = 'upload'
              AND partition = 'session_snapshot'
              AND plain_sha256 = ?
              AND owner_kind IN ('wal_staging', 'wal', 'snapshot')
              AND state = 'active'
            LIMIT 1
            """,
            params: [.text(sha256)]
        ) { _ in true } ?? false
    }

    public func activeOutboxDestinations() -> [String] {
        guard let st = try? getState(),
              st.initState == .ready,
              !st.readOnlyRestoreOnly,
              st.remoteHaltReason == nil,
              let vid = st.vaultId
        else { return [] }
        return ["s3:\(vid)"]
    }

    // MARK: s3_sync_state & 6-State Init Transitions

    public func getStateInTx() throws -> S3SyncStateRecord? {
        try db.queryOne(Self.selectStateSQL) { Self.mapState($0) }
    }

    public func getState() throws -> S3SyncStateRecord? {
        try db.inRead { try getStateInTx() }
    }

    private func requireStateInTx() throws -> S3SyncStateRecord {
        guard let st = try getStateInTx() else {
            throw SyncCoreError.conflict(code: "S3_NOT_CONFIGURED", detail: "S3 object storage is not configured")
        }
        return st
    }

    public func configureBucket(_ config: S3Config, localRole: SyncRole) throws -> S3SyncStateRecord {
        let fp = try computeBucketFingerprint(config)
        let now = nowStr()
        return try db.inTransaction {
            let existing = try getStateInTx()
            if let ex = existing {
                let nextRev = max(ex.configRevision + 1, config.configRevision)
                // Even the same bucket gets a new revision. Only its own successful probe can enable writes.
                try db.execute(
                    """
                    UPDATE s3_sync_state
                    SET config_revision = ?,
                        bucket_fingerprint = ?,
                        local_role = ?,
                        read_only_restore_only = 1,
                        probe_config_revision = NULL,
                        probe_bucket_fingerprint = NULL,
                        last_capability_probe_at = NULL,
                        capability_report_json = NULL,
                        updated_at = ?
                    WHERE id = 1
                    """,
                    params: [
                        .int(nextRev),
                        .text(fp),
                        .text(localRole.rawValue),
                        .text(now),
                    ]
                )
            } else {
                try db.execute(
                    """
                    INSERT INTO s3_sync_state (
                        id, config_revision, bucket_fingerprint, local_role,
                        primary_term, init_state, read_only_restore_only,
                        backup_status, updated_at
                    ) VALUES (1, ?, ?, ?, 1, 'UNCONFIGURED', 1, 'unconfigured', ?)
                    """,
                    params: [
                        .int(config.configRevision),
                        .text(fp),
                        .text(localRole.rawValue),
                        .text(now),
                    ]
                )
            }
            return try requireStateInTx()
        }
    }

    public func recordCapabilityProbe(
        configRevision: Int64,
        bucketFingerprint: String,
        report: S3CapabilityReport
    ) throws -> S3SyncStateRecord {
        let now = nowStr()
        let reportJsonObj: JSONValue = .object([
            (key: "concurrent_create_race_safe", value: .bool(report.concurrentCreateRaceSafe)),
            (key: "detail", value: .string(report.detail)),
            (key: "failed_checks", value: .array(report.failedChecks.map { .string($0) })),
            (key: "multipart_if_none_match_supported", value: .bool(report.multipartIfNoneMatchSupported)),
            (key: "put_if_match_supported", value: .bool(report.putIfMatchSupported)),
            (key: "put_if_none_match_supported", value: .bool(report.putIfNoneMatchSupported)),
            (key: "range_if_match_supported", value: .bool(report.rangeIfMatchSupported)),
            (key: "read_only_restore_only", value: .bool(report.readOnlyRestoreOnly)),
            (key: "writable", value: .bool(report.writable)),
        ])
        let reportJson = try CanonicalJSON.encodeValue(reportJsonObj)
        return try db.inTransaction {
            let st = try requireStateInTx()
            guard st.configRevision == configRevision && st.bucketFingerprint == bucketFingerprint else {
                throw SyncCoreError.conflict(code: "STALE_CAPABILITY_PROBE", detail: "S3 configuration changed during probe")
            }
            let hasWriteIdentity = st.initState == .unconfigured || (st.localSlotId != nil && st.keyRef != nil)
            let ro: Int64 = report.writable && !report.readOnlyRestoreOnly && hasWriteIdentity ? 0 : 1
            try db.execute(
                """
                UPDATE s3_sync_state
                SET read_only_restore_only = ?,
                    probe_config_revision = ?,
                    probe_bucket_fingerprint = ?,
                    last_capability_probe_at = ?,
                    capability_report_json = ?,
                    updated_at = ?
                WHERE id = 1
                """,
                params: [
                    .int(ro),
                    .int(configRevision),
                    .text(bucketFingerprint),
                    .text(now),
                    .text(reportJson),
                    .text(now),
                ]
            )
            return try requireStateInTx()
        }
    }

    public func saveVaultPrepared(
        vaultId: String,
        localSlotId: String,
        localRole: SyncRole,
        keyRef: String,
        frozenInitVaultRelPath: String,
        frozenInitVaultSha256: String
    ) throws -> S3SyncStateRecord {
        let now = nowStr()
        return try db.inTransaction {
            let st = try requireStateInTx()
            guard st.initState == .unconfigured else {
                throw SyncCoreError.conflict(code: "INVALID_INIT_STATE", detail: "Cannot prepare vault from \(st.initState.rawValue)")
            }
            try db.execute(
                """
                UPDATE s3_sync_state
                SET vault_id = ?, local_slot_id = ?, local_role = ?, primary_term = 1,
                    init_state = 'VAULT_PREPARED', key_ref = ?,
                    frozen_init_vault_rel_path = ?, frozen_init_vault_sha256 = ?,
                    updated_at = ?
                WHERE id = 1
                """,
                params: [
                    .text(vaultId), .text(localSlotId), .text(localRole.rawValue),
                    .text(keyRef), .text(frozenInitVaultRelPath), .text(frozenInitVaultSha256),
                    .text(now),
                ]
            )
            return try requireStateInTx()
        }
    }

    public func markVaultCreated(vaultId: String) throws -> S3SyncStateRecord {
        let now = nowStr()
        return try db.inTransaction {
            let st = try requireStateInTx()
            guard st.vaultId == vaultId && st.initState == .vaultPrepared else {
                throw SyncCoreError.conflict(code: "INVALID_INIT_STATE", detail: "Expected VAULT_PREPARED")
            }
            try db.execute(
                "UPDATE s3_sync_state SET init_state = 'VAULT_CREATED', updated_at = ? WHERE id = 1",
                params: [.text(now)]
            )
            return try requireStateInTx()
        }
    }

    public func saveRosterPrepared(
        vaultId: String,
        frozenInitRosterRelPath: String,
        frozenInitRosterSha256: String,
        frozenInitRosterDigest: String
    ) throws -> S3SyncStateRecord {
        let now = nowStr()
        return try db.inTransaction {
            let st = try requireStateInTx()
            guard st.vaultId == vaultId && st.initState == .vaultCreated else {
                throw SyncCoreError.conflict(code: "INVALID_INIT_STATE", detail: "Expected VAULT_CREATED")
            }
            try db.execute(
                """
                UPDATE s3_sync_state
                SET init_state = 'ROSTER_PREPARED',
                    frozen_init_roster_rel_path = ?,
                    frozen_init_roster_sha256 = ?,
                    frozen_init_roster_digest = ?,
                    updated_at = ?
                WHERE id = 1
                """,
                params: [
                    .text(frozenInitRosterRelPath),
                    .text(frozenInitRosterSha256),
                    .text(frozenInitRosterDigest),
                    .text(now),
                ]
            )
            return try requireStateInTx()
        }
    }

    public func markRosterCreated(vaultId: String, rosterEtag: String) throws -> S3SyncStateRecord {
        let now = nowStr()
        return try db.inTransaction {
            let st = try requireStateInTx()
            guard st.vaultId == vaultId && st.initState == .rosterPrepared else {
                throw SyncCoreError.conflict(code: "INVALID_INIT_STATE", detail: "Expected ROSTER_PREPARED")
            }
            try db.execute(
                """
                UPDATE s3_sync_state
                SET init_state = 'ROSTER_CREATED', frozen_init_roster_etag = ?, updated_at = ?
                WHERE id = 1
                """,
                params: [.text(rosterEtag), .text(now)]
            )
            return try requireStateInTx()
        }
    }

    public func completeInitReadyAtomic(
        vaultId: String,
        checkpoint: RosterCheckpoint,
        rosterEtag: String?,
        outboxStore: SyncPublishOutboxStore,
        adapters: [any SqliteSyncTableAdapterProtocol],
        localRole: SyncRole
    ) throws -> S3SyncStateRecord {
        let now = nowStr()
        return try db.inTransaction {
            let st = try requireStateInTx()
            guard st.vaultId == vaultId, st.initState == .rosterCreated, let fp = st.bucketFingerprint else {
                throw SyncCoreError.conflict(code: "INVALID_INIT_STATE", detail: "Expected ROSTER_CREATED")
            }
            try upsertRosterCheckpointInTx(
                vaultId: vaultId,
                bucketFingerprint: fp,
                checkpoint: checkpoint,
                rosterEtag: rosterEtag,
                now: now
            )
            try db.execute(
                """
                UPDATE s3_sync_state
                SET init_state = 'READY',
                    primary_term = ?,
                    frozen_init_vault_rel_path = NULL,
                    frozen_init_vault_sha256 = NULL,
                    frozen_init_roster_rel_path = NULL,
                    frozen_init_roster_sha256 = NULL,
                    frozen_init_roster_digest = NULL,
                    frozen_init_roster_etag = NULL,
                    backup_status = 'metadata_published',
                    updated_at = ?
                WHERE id = 1
                """,
                params: [.int(checkpoint.primaryTerm), .text(now)]
            )
            _ = try outboxStore.rescanDestinationInTx(
                destinationKey: "s3:\(vaultId)",
                sinceSeq: 0,
                targetPeerId: "s3#\(vaultId)",
                publishRole: localRole,
                adapters: adapters
            )
            return try requireStateInTx()
        }
    }

    public func completeJoinReadyAtomic(
        vaultId: String,
        localSlotId: String?,
        localRole: SyncRole,
        primaryTerm: Int64,
        keyRef: String,
        readOnlyRestoreOnly: Bool,
        checkpoint: RosterCheckpoint,
        rosterEtag: String?,
        restoreMode: Bool,
        invitation: S3MobileJoin?,
        outboxStore: SyncPublishOutboxStore,
        adapters: [any SqliteSyncTableAdapterProtocol]
    ) throws -> S3SyncStateRecord {
        let now = nowStr()
        return try db.inTransaction {
            if let invitation {
                let previous = try requireStateInTx()
                guard previous == invitation.previous, try db.currentSyncSeq() == invitation.sequence,
                      previous.handoverFreezeState == .none, try countUnresolvedDeferredInTx() == 0,
                      (try getRestoreState()?.phase ?? .idle) == .idle, invitation.expectedVault == vaultId,
                      invitation.report.writable, !readOnlyRestoreOnly, localRole == .mobileClient
                else { throw SyncCoreError.conflict(code: "S3_CHANGE_BUSY", detail: "Local changes pending") }
                if let old = previous.vaultId {
                    guard old != vaultId, try countActiveWalsInTx(vaultId: old) == 0,
                          try countPendingOutboxInTx(destinationKey: "s3:" + old) == 0,
                          try db.queryOne("SELECT 1 FROM s3_blob_tasks WHERE vault_id=? AND state NOT IN ('verified','installed','obsolete') LIMIT 1",
                              params: [.text(old)], map: { _ in true }) == nil
                    else { throw SyncCoreError.conflict(code: "S3_CHANGE_BUSY", detail: "Sync this phone first") }
                }
                try db.execute("DELETE FROM s3_sync_state WHERE id = 1")
                let next = try configureBucket(invitation.config, localRole: .mobileClient)
                _ = try recordCapabilityProbe(configRevision: next.configRevision,
                    bucketFingerprint: computeBucketFingerprint(invitation.config), report: invitation.report)
            }
            let st = try requireStateInTx()
            guard st.initState == .unconfigured, let fp = st.bucketFingerprint else {
                throw SyncCoreError.conflict(code: "INVALID_INIT_STATE", detail: "Join requires UNCONFIGURED state")
            }
            try upsertRosterCheckpointInTx(
                vaultId: vaultId,
                bucketFingerprint: fp,
                checkpoint: checkpoint,
                rosterEtag: rosterEtag,
                now: now
            )
            try db.execute(
                """
                UPDATE s3_sync_state
                SET vault_id = ?, local_slot_id = ?, local_role = ?, primary_term = ?,
                    init_state = 'READY', key_ref = ?, read_only_restore_only = ?,
                    local_last_pushed_seq = 0, local_manifest_generation = 0,
                    local_manifest_etag = NULL, local_manifest_bytes_sha256 = NULL,
                    local_last_commit_id = NULL, local_last_commit_digest = NULL,
                    local_device_name_synced = NULL, remote_halt_reason = NULL,
                    backup_status = 'metadata_published', updated_at = ?
                WHERE id = 1
                """,
                params: [
                    .text(vaultId),
                    localSlotId.map { .text($0) } ?? .null,
                    .text(localRole.rawValue),
                    .int(primaryTerm),
                    .text(keyRef),
                    .int(readOnlyRestoreOnly ? 1 : 0),
                    .text(now),
                ]
            )
            if restoreMode {
                _ = try setRestoreStateInTx(phase: .awaitingSnapshot, vaultId: vaultId, bucketFingerprint: fp, snapshotRef: nil)
            }
            if !restoreMode && !readOnlyRestoreOnly && localSlotId != nil {
                _ = try outboxStore.rescanDestinationInTx(
                    destinationKey: "s3:\(vaultId)",
                    sinceSeq: 0,
                    targetPeerId: "s3#\(vaultId)",
                    publishRole: localRole,
                    adapters: adapters
                )
            }
            return try requireStateInTx()
        }
    }

    public func clearRestoringBootstrapState() throws {
        try db.inTransaction {
            try db.execute("DELETE FROM local_meta WHERE key = 'bootstrap_state'")
        }
    }

    // MARK: Halt & Manual Reset

    public func setRemoteHalt(reason: String, haltWalId: String? = nil) throws {
        let checked = try requireIdentifier(reason, label: "remote_halt_reason")
        let now = nowStr()
        try db.inTransaction {
            guard let st = try getStateInTx() else { return }
            try db.execute(
                """
                UPDATE s3_sync_state
                SET remote_halt_reason = ?, backup_status = 'halted', updated_at = ?
                WHERE id = 1
                """,
                params: [.text(checked), .text(now)]
            )
            if let wid = haltWalId {
                try db.execute(
                    """
                    UPDATE s3_outbox_commits
                    SET state = 'HALTED', updated_at = ?
                    WHERE wal_id = ? AND state NOT IN ('CONFIRMED', 'ABANDONED')
                    """,
                    params: [.text(now), .text(wid)]
                )
            }
            if let vid = st.vaultId {
                try invalidateCompleteVerificationsInTx(vaultId: vid, reason: checked)
            }
        }
    }

    public func resetHaltedStateForRejoin() throws -> [String] {
        let now = nowStr()
        return try db.inTransaction {
            guard let st = try getStateInTx() else { return [] }
            var dirs: [String] = try db.queryAll(
                "SELECT wal_id FROM s3_outbox_commits WHERE state NOT IN ('CONFIRMED', 'ABANDONED')"
            ) { $0.text(0) }
            try db.execute(
                """
                UPDATE s3_outbox_commits
                SET state = 'ABANDONED', updated_at = ?
                WHERE state NOT IN ('CONFIRMED', 'ABANDONED')
                """,
                params: [.text(now)]
            )
            try db.execute(
                "UPDATE s3_blob_pins SET state = 'released', updated_at = ? WHERE state = 'active'",
                params: [.text(now)]
            )
            if let vid = st.vaultId {
                dirs.append("init/\(vid)")
                try invalidateCompleteVerificationsInTx(vaultId: vid, reason: "MANUAL_RESET")
            }
            try db.execute(
                """
                UPDATE s3_sync_state
                SET vault_id = NULL, local_slot_id = NULL, init_state = 'UNCONFIGURED',
                    key_ref = NULL, local_last_pushed_seq = 0, local_manifest_generation = 0,
                    local_manifest_etag = NULL, local_manifest_bytes_sha256 = NULL,
                    local_last_commit_id = NULL, local_last_commit_digest = NULL,
                    local_device_name_synced = NULL, windows_primary_first_published = 0,
                    frozen_init_vault_rel_path = NULL, frozen_init_vault_sha256 = NULL,
                    frozen_init_roster_rel_path = NULL, frozen_init_roster_sha256 = NULL,
                    frozen_init_roster_digest = NULL, frozen_init_roster_etag = NULL,
                    remote_halt_reason = NULL, backup_status = 'unconfigured', updated_at = ?
                WHERE id = 1
                """,
                params: [.text(now)]
            )
            return dirs
        }
    }

    // MARK: Roster Checkpoints

    private func upsertRosterCheckpointInTx(
        vaultId: String,
        bucketFingerprint: String,
        checkpoint: RosterCheckpoint,
        rosterEtag: String?,
        now: String
    ) throws {
        if let old = try getRosterCheckpoint(vaultId: vaultId)?.checkpoint {
            guard checkpoint.rosterGeneration >= old.rosterGeneration,
                  checkpoint.primaryTerm >= old.primaryTerm,
                  checkpoint.rosterGeneration != old.rosterGeneration || checkpoint.rosterDigest == old.rosterDigest else {
                throw SyncCoreError.dataIntegrity(code: "ROSTER_ROLLBACK_OR_FORK", detail: "Refusing stale roster checkpoint")
            }
        }
        let canonical = String(decoding: try checkpoint.verifiedRoster.toCanonicalBytes(), as: UTF8.self)
        try db.execute(
            """
            INSERT INTO s3_roster_checkpoints (
                vault_id, bucket_fingerprint, roster_generation, roster_digest,
                primary_term, active_primary_slot_id, verified_roster_json,
                roster_etag, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(vault_id) DO UPDATE SET
                bucket_fingerprint = excluded.bucket_fingerprint,
                roster_generation = excluded.roster_generation,
                roster_digest = excluded.roster_digest,
                primary_term = excluded.primary_term,
                active_primary_slot_id = excluded.active_primary_slot_id,
                verified_roster_json = excluded.verified_roster_json,
                roster_etag = excluded.roster_etag,
                updated_at = excluded.updated_at
            """,
            params: [
                .text(vaultId),
                .text(bucketFingerprint),
                .int(checkpoint.rosterGeneration),
                .text(checkpoint.rosterDigest),
                .int(checkpoint.primaryTerm),
                .text(checkpoint.activePrimarySlotId),
                .text(canonical),
                rosterEtag.map { .text($0) } ?? .null,
                .text(now),
            ]
        )
    }

    public func getRosterCheckpoint(vaultId: String) throws -> (checkpoint: RosterCheckpoint, etag: String?)? {
        try db.inRead {
            try db.queryOne(
                """
                SELECT vault_id, roster_generation, roster_digest, primary_term,
                       active_primary_slot_id, verified_roster_json, roster_etag
                FROM s3_roster_checkpoints WHERE vault_id = ?
                """,
                params: [.text(vaultId)]
            ) { stmt in
                let roster = try DeviceRoster.fromBytes(Data(stmt.text(5).utf8))
                let cp = try RosterCheckpoint(
                    vaultId: stmt.text(0),
                    rosterGeneration: stmt.int64(1),
                    rosterDigest: stmt.text(2),
                    primaryTerm: stmt.int64(3),
                    activePrimarySlotId: stmt.text(4),
                    verifiedRoster: roster
                )
                return (cp, stmt.optionalText(6))
            }
        }
    }

    public func saveRosterCheckpoint(
        vaultId: String,
        bucketFingerprint: String,
        checkpoint: RosterCheckpoint,
        rosterEtag: String?
    ) throws {
        let now = nowStr()
        try db.inTransaction {
            try upsertRosterCheckpointInTx(
                vaultId: vaultId,
                bucketFingerprint: bucketFingerprint,
                checkpoint: checkpoint,
                rosterEtag: rosterEtag,
                now: now
            )
        }
    }

    // MARK: Device Cursors

    public func getDeviceCursor(vaultId: String, slotId: String) throws -> S3DeviceCursorRecord? {
        try db.inRead {
            try db.queryOne(
                "SELECT \(Self.selectCursorColumns) FROM s3_device_cursors WHERE vault_id = ? AND slot_id = ?",
                params: [.text(vaultId), .text(slotId)]
            ) { Self.mapCursor($0) }
        }
    }

    public func listDeviceCursors(vaultId: String) throws -> [S3DeviceCursorRecord] {
        try db.inRead {
            try db.queryAll(
                "SELECT \(Self.selectCursorColumns) FROM s3_device_cursors WHERE vault_id = ? ORDER BY slot_id ASC",
                params: [.text(vaultId)]
            ) { Self.mapCursor($0) }
        }
    }

    public func saveObservedManifest(
        vaultId: String,
        slotId: String,
        instanceId: String,
        manifestEtag: String,
        manifestGeneration: Int64,
        manifestDigest: String,
        throughSeq: Int64,
        lastCommitId: String?,
        lastCommitDigest: String?,
        cachedManifestJson: String,
        deviceName: String
    ) throws -> S3DeviceCursorRecord {
        let now = nowStr()
        return try db.inTransaction {
            try db.execute(
                """
                INSERT INTO s3_device_cursors (
                    vault_id, slot_id, instance_id, observed_head_kind,
                    observed_manifest_etag, observed_manifest_generation,
                    observed_manifest_digest, observed_through_seq,
                    observed_commit_id, observed_commit_digest,
                    cached_manifest_json, applied_through_seq,
                    applied_commit_id, applied_commit_digest,
                    device_name_cached, updated_at
                ) VALUES (?, ?, ?, 'manifest', ?, ?, ?, ?, ?, ?, ?, 0, NULL, NULL, ?, ?)
                ON CONFLICT(vault_id, slot_id) DO UPDATE SET
                    instance_id = excluded.instance_id,
                    observed_head_kind = 'manifest',
                    observed_manifest_etag = excluded.observed_manifest_etag,
                    observed_manifest_generation = excluded.observed_manifest_generation,
                    observed_manifest_digest = excluded.observed_manifest_digest,
                    observed_through_seq = excluded.observed_through_seq,
                    observed_commit_id = excluded.observed_commit_id,
                    observed_commit_digest = excluded.observed_commit_digest,
                    cached_manifest_json = excluded.cached_manifest_json,
                    device_name_cached = excluded.device_name_cached,
                    updated_at = excluded.updated_at
                """,
                params: [
                    .text(vaultId), .text(slotId), .text(instanceId),
                    .text(manifestEtag), .int(manifestGeneration), .text(manifestDigest),
                    .int(throughSeq),
                    lastCommitId.map { .text($0) } ?? .null,
                    lastCommitDigest.map { .text($0) } ?? .null,
                    .text(cachedManifestJson), .text(deviceName), .text(now),
                ]
            )
            let maybeRow = try db.queryOne(
                "SELECT \(Self.selectCursorColumns) FROM s3_device_cursors WHERE vault_id = ? AND slot_id = ?",
                params: [.text(vaultId), .text(slotId)]
            ) { Self.mapCursor($0) }
            guard let row = maybeRow else {
                throw SyncCoreError.dataIntegrity(code: "CURSOR_MISSING", detail: "Cursor missing after upsert")
            }
            return row
        }
    }

    public func saveObservedFinalCheckpoint(
        vaultId: String,
        slotId: String,
        instanceId: String,
        throughSeq: Int64,
        lastCommitId: String?,
        lastCommitDigest: String?,
        frozenManifestGeneration: Int64?,
        frozenManifestDigest: String?,
        deviceName: String?
    ) throws -> S3DeviceCursorRecord {
        let now = nowStr()
        return try db.inTransaction {
            try db.execute(
                """
                INSERT INTO s3_device_cursors (
                    vault_id, slot_id, instance_id, observed_head_kind,
                    observed_manifest_etag, observed_manifest_generation,
                    observed_manifest_digest, observed_through_seq,
                    observed_commit_id, observed_commit_digest,
                    cached_manifest_json, applied_through_seq,
                    applied_commit_id, applied_commit_digest,
                    device_name_cached, updated_at, frozen_manifest_generation, frozen_manifest_digest
                ) VALUES (?, ?, ?, 'final_checkpoint', NULL, 0, NULL, ?, ?, ?, NULL, 0, NULL, NULL, ?, ?, ?, ?)
                ON CONFLICT(vault_id, slot_id) DO UPDATE SET
                    instance_id = excluded.instance_id,
                    observed_head_kind = 'final_checkpoint',
                    observed_manifest_etag = NULL, observed_manifest_generation = 0,
                    observed_manifest_digest = NULL, cached_manifest_json = NULL,
                    device_name_cached = COALESCE(excluded.device_name_cached, device_name_cached),
                    frozen_manifest_generation = excluded.frozen_manifest_generation,
                    frozen_manifest_digest = excluded.frozen_manifest_digest,
                    observed_through_seq = excluded.observed_through_seq,
                    observed_commit_id = excluded.observed_commit_id,
                    observed_commit_digest = excluded.observed_commit_digest,
                    updated_at = excluded.updated_at
                """,
                params: [
                    .text(vaultId), .text(slotId), .text(instanceId),
                    .int(throughSeq), lastCommitId.map(SqliteValue.text) ?? .null,
                    lastCommitDigest.map(SqliteValue.text) ?? .null,
                    deviceName.map(SqliteValue.text) ?? .null, .text(now),
                    frozenManifestGeneration.map(SqliteValue.int) ?? .null,
                    frozenManifestDigest.map(SqliteValue.text) ?? .null,
                ]
            )
            let maybeRow = try db.queryOne(
                "SELECT \(Self.selectCursorColumns) FROM s3_device_cursors WHERE vault_id = ? AND slot_id = ?",
                params: [.text(vaultId), .text(slotId)]
            ) { Self.mapCursor($0) }
            guard let row = maybeRow else {
                throw SyncCoreError.dataIntegrity(code: "CURSOR_MISSING", detail: "Cursor missing after final_checkpoint upsert")
            }
            return row
        }
    }

    public func updateAppliedCursorInTx(
        vaultId: String,
        slotId: String,
        appliedThroughSeq: Int64,
        appliedCommitId: String,
        appliedCommitDigest: String
    ) throws {
        let now = nowStr()
        let exists: Bool = try db.queryOne(
            "SELECT 1 FROM s3_device_cursors WHERE vault_id = ? AND slot_id = ?",
            params: [.text(vaultId), .text(slotId)]
        ) { _ in true } ?? false
        guard exists else {
            throw SyncCoreError.dataIntegrity(code: "CURSOR_MISSING", detail: "Observed cursor missing before applied update for \(slotId)")
        }
        try db.execute(
            """
            UPDATE s3_device_cursors
            SET applied_through_seq = ?, applied_commit_id = ?, applied_commit_digest = ?, updated_at = ?
            WHERE vault_id = ? AND slot_id = ?
            """,
            params: [
                .int(appliedThroughSeq), .text(appliedCommitId), .text(appliedCommitDigest),
                .text(now), .text(vaultId), .text(slotId),
            ]
        )
    }

    // MARK: WAL Commits & Pins

    public func getActiveWal(vaultId: String, slotId: String) throws -> S3OutboxWalRecord? {
        try db.inRead {
            try db.queryOne(
                """
                SELECT \(Self.selectWalColumns) FROM s3_outbox_commits
                WHERE vault_id = ? AND slot_id = ? AND state NOT IN ('CONFIRMED', 'ABANDONED')
                """,
                params: [.text(vaultId), .text(slotId)]
            ) { try Self.mapWal($0) }
        }
    }

    public func acquireWalStagingPins(vaultId: String, walId: String, blobs: [S3RequiredBlobDecl]) throws {
        guard !blobs.isEmpty else { return }
        let now = nowStr()
        try db.inTransaction {
            for b in blobs {
                try db.execute(
                    """
                    INSERT INTO s3_blob_pins (
                        pin_id, vault_id, direction, partition, plain_sha256,
                        expected_size, owner_kind, owner_id, ref_version,
                        local_sync_seq, state, created_at, updated_at
                    ) VALUES (?, ?, 'upload', ?, ?, ?, 'wal_staging', ?, ?, NULL, 'active', ?, ?)
                    ON CONFLICT(vault_id, direction, partition, plain_sha256, owner_kind, owner_id)
                    DO UPDATE SET
                        expected_size = excluded.expected_size,
                        ref_version = excluded.ref_version,
                        state = 'active',
                        updated_at = excluded.updated_at
                    """,
                    params: [
                        .text(UUIDv7Generator.shared.next()),
                        .text(vaultId), .text(b.partition.rawValue), .text(b.sha256),
                        .int(b.sizeBytes), .text(walId), .text(b.refVersion),
                        .text(now), .text(now),
                    ]
                )
            }
        }
    }

    public func releaseWalStagingPins(vaultId: String, walId: String) throws {
        let now = nowStr()
        try db.inTransaction {
            try db.execute(
                """
                UPDATE s3_blob_pins
                SET state = 'released', updated_at = ?
                WHERE vault_id = ? AND direction = 'upload'
                  AND owner_kind = 'wal_staging' AND owner_id = ? AND state = 'active'
                """,
                params: [.text(now), .text(vaultId), .text(walId)]
            )
        }
    }

    @discardableResult
    public func cleanupOrphanWalStagingPins(vaultId: String) throws -> Int {
        let now = nowStr()
        return try db.inTransaction {
            let count: Int64 = try db.queryOne(
                """
                SELECT COUNT(*) FROM s3_blob_pins
                WHERE vault_id = ? AND direction = 'upload'
                  AND owner_kind = 'wal_staging' AND state = 'active'
                """,
                params: [.text(vaultId)]
            ) { $0.int64(0) } ?? 0
            try db.execute(
                """
                UPDATE s3_blob_pins
                SET state = 'released', updated_at = ?
                WHERE vault_id = ? AND direction = 'upload'
                  AND owner_kind = 'wal_staging' AND state = 'active'
                """,
                params: [.text(now), .text(vaultId)]
            )
            return Int(count)
        }
    }

    public func registerPreparedWalAtomic(
        wal: S3OutboxWalRecord,
        blindedKeysBySha: [String: String],
        expectedPushedSeq: Int64,
        expectedManifestGeneration: Int64,
        expectedManifestEtag: String?
    ) throws -> S3OutboxWalRecord {
        let now = nowStr()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let segsJson = String(decoding: try encoder.encode(wal.segments), as: UTF8.self)
        let blobsJson = String(decoding: try encoder.encode(wal.requiredBlobs), as: UTF8.self)

        return try db.inTransaction {
            guard let st = try getStateInTx(),
                  st.vaultId == wal.vaultId,
                  st.localSlotId == wal.slotId,
                  st.initState == .ready,
                  st.remoteHaltReason == nil,
                  st.localLastPushedSeq == expectedPushedSeq,
                  st.localManifestGeneration == expectedManifestGeneration,
                  st.localManifestEtag == expectedManifestEtag
            else {
                throw SyncCoreError.conflict(code: "WAL_STATE_DRIFT", detail: "Local S3 state changed while freezing WAL")
            }
            let existing: Bool = try db.queryOne(
                """
                SELECT 1 FROM s3_outbox_commits
                WHERE vault_id = ? AND slot_id = ? AND state NOT IN ('CONFIRMED', 'ABANDONED')
                """,
                params: [.text(wal.vaultId), .text(wal.slotId)]
            ) { _ in true } ?? false
            guard !existing else {
                throw SyncCoreError.conflict(code: "WAL_SLOT_OCCUPIED", detail: "Active WAL already occupies slot")
            }

            try db.execute(
                """
                UPDATE s3_blob_pins
                SET owner_kind = 'wal', updated_at = ?
                WHERE vault_id = ? AND direction = 'upload'
                  AND owner_kind = 'wal_staging' AND owner_id = ? AND state = 'active'
                """,
                params: [.text(now), .text(wal.vaultId), .text(wal.walId)]
            )
            for b in wal.requiredBlobs {
                guard let relKey = blindedKeysBySha[b.sha256] else {
                    throw SyncCoreError.dataIntegrity(code: "BLINDED_KEY_MISSING", detail: "Missing blinded key for \(b.sha256)")
                }
                _ = try upsertBlobTaskInTx(
                    vaultId: wal.vaultId,
                    bucketFingerprint: wal.bucketFingerprint,
                    direction: .upload,
                    partition: b.partition,
                    plainSha256: b.sha256,
                    expectedSize: b.sizeBytes,
                    blindedRelKey: relKey,
                    reactivateIfFailedOrCorrupt: true,
                    now: now
                )
            }

            try db.execute(
                """
                INSERT INTO s3_outbox_commits (
                    wal_id, vault_id, bucket_fingerprint, slot_id, primary_term,
                    wal_kind, is_initial_manifest, expected_manifest_etag,
                    expected_manifest_bytes_sha256, expected_manifest_generation,
                    target_manifest_generation, prev_commit_id, prev_commit_digest,
                    target_commit_id, target_commit_digest,
                    from_seq_exclusive, through_seq_inclusive, frozen_device_name,
                    frozen_manifest_rel_path, frozen_manifest_bytes_sha256,
                    segments_manifest_json, required_blobs_json, state,
                    created_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'PREPARED', ?, ?)
                """,
                params: [
                    .text(wal.walId), .text(wal.vaultId), .text(wal.bucketFingerprint),
                    .text(wal.slotId), .int(wal.primaryTerm), .text(wal.walKind.rawValue),
                    .int(wal.isInitialManifest ? 1 : 0),
                    wal.expectedManifestEtag.map { .text($0) } ?? .null,
                    wal.expectedManifestBytesSha256.map { .text($0) } ?? .null,
                    .int(wal.expectedManifestGeneration), .int(wal.targetManifestGeneration),
                    wal.prevCommitId.map { .text($0) } ?? .null,
                    wal.prevCommitDigest.map { .text($0) } ?? .null,
                    wal.targetCommitId.map { .text($0) } ?? .null,
                    wal.targetCommitDigest.map { .text($0) } ?? .null,
                    .int(wal.fromSeqExclusive), .int(wal.throughSeqInclusive),
                    .text(wal.frozenDeviceName), .text(wal.frozenManifestRelPath),
                    .text(wal.frozenManifestBytesSha256), .text(segsJson), .text(blobsJson),
                    .text(now), .text(now),
                ]
            )
            let maybeSaved = try db.queryOne(
                "SELECT \(Self.selectWalColumns) FROM s3_outbox_commits WHERE wal_id = ?",
                params: [.text(wal.walId)]
            ) { try Self.mapWal($0) }
            guard let saved = maybeSaved else {
                throw SyncCoreError.dataIntegrity(code: "WAL_MISSING", detail: "WAL missing after insert")
            }
            return saved
        }
    }

    public func updateWalState(walId: String, state: S3WalState) throws {
        let now = nowStr()
        try db.inTransaction {
            try db.execute(
                "UPDATE s3_outbox_commits SET state = ?, updated_at = ? WHERE wal_id = ?",
                params: [.text(state.rawValue), .text(now), .text(walId)]
            )
        }
    }

    public func confirmWalAtomic(
        wal: S3OutboxWalRecord,
        remoteEtag: String,
        outboxStore: SyncPublishOutboxStore,
        haltReasonAfter: String? = nil
    ) throws -> S3SyncStateRecord {
        let now = nowStr()
        return try db.inTransaction {
            guard let st = try getStateInTx(), st.vaultId == wal.vaultId else {
                throw SyncCoreError.conflict(code: "S3_STATE_MISSING", detail: "S3 state missing during WAL confirm")
            }
            let firstPub: Int64 = (st.windowsPrimaryFirstPublished || (st.localRole == .windowsPrimary && wal.walKind == .data)) ? 1 : 0
            let newStatus: S3BackupStatus = haltReasonAfter != nil ? .halted : .metadataPublished
            try db.execute(
                """
                UPDATE s3_sync_state
                SET local_last_pushed_seq = ?,
                    local_manifest_generation = ?,
                    local_manifest_etag = ?,
                    local_manifest_bytes_sha256 = ?,
                    local_last_commit_id = ?,
                    local_last_commit_digest = ?,
                    local_device_name_synced = ?,
                    windows_primary_first_published = ?,
                    remote_halt_reason = COALESCE(?, remote_halt_reason),
                    backup_status = ?,
                    updated_at = ?
                WHERE id = 1
                """,
                params: [
                    .int(wal.throughSeqInclusive),
                    .int(wal.targetManifestGeneration),
                    .text(remoteEtag),
                    .text(wal.frozenManifestBytesSha256),
                    wal.targetCommitId.map { .text($0) } ?? .null,
                    wal.targetCommitDigest.map { .text($0) } ?? .null,
                    .text(wal.frozenDeviceName),
                    .int(firstPub),
                    haltReasonAfter.map { .text($0) } ?? .null,
                    .text(newStatus.rawValue),
                    .text(now),
                ]
            )
            try db.execute(
                "UPDATE s3_outbox_commits SET state = 'CONFIRMED', updated_at = ? WHERE wal_id = ?",
                params: [.text(now), .text(wal.walId)]
            )
            try db.execute(
                """
                UPDATE s3_blob_pins
                SET state = 'released', updated_at = ?
                WHERE vault_id = ? AND direction = 'upload'
                  AND owner_kind IN ('wal', 'wal_staging') AND owner_id = ? AND state = 'active'
                """,
                params: [.text(now), .text(wal.vaultId), .text(wal.walId)]
            )
            if wal.throughSeqInclusive > 0 {
                _ = try outboxStore.confirmThroughSeqInTx(destinationKey: "s3:\(wal.vaultId)", maxSeq: wal.throughSeqInclusive)
            }
            try invalidateCompleteVerificationsInTx(
                vaultId: wal.vaultId,
                reason: haltReasonAfter ?? "NEW_PUBLISH_COMMITTED"
            )
            return try requireStateInTx()
        }
    }

    // MARK: Blob Tasks, Pins & Uploaded Cache

    @discardableResult
    public func upsertBlobTaskInTx(
        vaultId: String,
        bucketFingerprint: String,
        direction: S3BlobDirection,
        partition: BlobPartition,
        plainSha256: String,
        expectedSize: Int64,
        blindedRelKey: String,
        reactivateIfFailedOrCorrupt: Bool = true,
        now: String? = nil
    ) throws -> S3BlobTaskRecord {
        let ts = now ?? nowStr()
        let existing: S3BlobTaskRecord? = try db.queryOne(
            """
            SELECT \(Self.selectBlobTaskColumns) FROM s3_blob_tasks
            WHERE vault_id = ? AND bucket_fingerprint = ?
              AND direction = ? AND partition = ? AND plain_sha256 = ?
            """,
            params: [
                .text(vaultId), .text(bucketFingerprint),
                .text(direction.rawValue), .text(partition.rawValue), .text(plainSha256),
            ]
        ) { Self.mapBlobTask($0) }

        if let ex = existing {
            var resetDownload = direction == .download && ex.state == .obsolete
            if direction == .download, ex.state == .installed, let partitionBlobs {
                resetDownload = try !partitionBlobs.hasVerifiedInPartition(partition, sha256: plainSha256, expectedSize: expectedSize)
            }
            if resetDownload, let path = ex.stagedRelPath { staging?.deletePartialFile(relPath: path) }
            if resetDownload || (reactivateIfFailedOrCorrupt && (ex.state == .failed || ex.state == .corrupt)) {
                try db.execute(
                    """
                    UPDATE s3_blob_tasks
                    SET expected_size = ?, blinded_rel_key = ?, state = 'pending',
                        remote_etag = CASE WHEN state IN ('obsolete','installed') THEN NULL ELSE remote_etag END,
                        staged_rel_path = CASE WHEN state IN ('obsolete','installed') THEN NULL ELSE staged_rel_path END,
                        bytes_transferred = CASE WHEN state IN ('obsolete','installed') THEN 0 ELSE bytes_transferred END,
                        last_error = NULL, updated_at = ?
                    WHERE task_id = ?
                    """,
                    params: [.int(expectedSize), .text(blindedRelKey), .text(ts), .text(ex.taskId)]
                )
                let maybeUpdated = try db.queryOne(
                    "SELECT \(Self.selectBlobTaskColumns) FROM s3_blob_tasks WHERE task_id = ?",
                    params: [.text(ex.taskId)]
                ) { Self.mapBlobTask($0) }
                guard let updated = maybeUpdated else {
                    throw SyncCoreError.dataIntegrity(code: "BLOB_TASK_MISSING", detail: "Task missing after update")
                }
                return updated
            }
            return ex
        }

        let tid = UUIDv7Generator.shared.next()
        try db.execute(
            """
            INSERT INTO s3_blob_tasks (
                task_id, vault_id, bucket_fingerprint, direction, partition,
                plain_sha256, expected_size, blinded_rel_key,
                uploaded_parts_json, bytes_transferred, state, created_at, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, '[]', 0, 'pending', ?, ?)
            """,
            params: [
                .text(tid), .text(vaultId), .text(bucketFingerprint),
                .text(direction.rawValue), .text(partition.rawValue),
                .text(plainSha256), .int(expectedSize), .text(blindedRelKey),
                .text(ts), .text(ts),
            ]
        )
        let maybeCreated = try db.queryOne(
            "SELECT \(Self.selectBlobTaskColumns) FROM s3_blob_tasks WHERE task_id = ?",
            params: [.text(tid)]
        ) { Self.mapBlobTask($0) }
        guard let created = maybeCreated else {
            throw SyncCoreError.dataIntegrity(code: "BLOB_TASK_MISSING", detail: "Task missing after insert")
        }
        return created
    }

    public func getBlobTask(
        vaultId: String,
        bucketFingerprint: String,
        direction: S3BlobDirection,
        partition: BlobPartition,
        plainSha256: String
    ) throws -> S3BlobTaskRecord? {
        try db.inRead {
            try db.queryOne(
                """
                SELECT \(Self.selectBlobTaskColumns) FROM s3_blob_tasks
                WHERE vault_id = ? AND bucket_fingerprint = ?
                  AND direction = ? AND partition = ? AND plain_sha256 = ?
                """,
                params: [
                    .text(vaultId), .text(bucketFingerprint),
                    .text(direction.rawValue), .text(partition.rawValue), .text(plainSha256),
                ]
            ) { Self.mapBlobTask($0) }
        }
    }

    public func listBlobTasks(
        vaultId: String,
        direction: S3BlobDirection? = nil,
        states: [S3BlobTaskState]? = nil
    ) throws -> [S3BlobTaskRecord] {
        var sql = "SELECT \(Self.selectBlobTaskColumns) FROM s3_blob_tasks WHERE vault_id = ?"
        var params: [SqliteValue] = [.text(vaultId)]
        if let dir = direction {
            sql += " AND direction = ?"
            params.append(.text(dir.rawValue))
        }
        if let stList = states, !stList.isEmpty {
            let placeholders = Array(repeating: "?", count: stList.count).joined(separator: ",")
            sql += " AND state IN (\(placeholders))"
            params.append(contentsOf: stList.map { .text($0.rawValue) })
        }
        sql += " ORDER BY created_at ASC, task_id ASC"
        return try db.inRead {
            try db.queryAll(sql, params: params) { Self.mapBlobTask($0) }
        }
    }

    public func updateBlobTask(taskId: String, patch: S3BlobTaskPatch) throws {
        var sets: [String] = ["updated_at = ?"]
        var params: [SqliteValue] = [.text(nowStr())]
        if let st = patch.state {
            sets.append("state = ?")
            params.append(.text(st.rawValue))
        }
        if let sv = patch.sourceVerifiedSha256 {
            sets.append("source_verified_sha256 = ?")
            params.append(sv.map { .text($0) } ?? .null)
        }
        if let uid = patch.uploadId {
            sets.append("upload_id = ?")
            params.append(uid.map { .text($0) } ?? .null)
        }
        if let hdr = patch.lpb2HeaderB64 {
            sets.append("lpb2_header_b64 = ?")
            params.append(hdr.map { .text($0) } ?? .null)
        }
        if let pl = patch.partLayoutJson {
            sets.append("part_layout_json = ?")
            params.append(pl.map { .text($0) } ?? .null)
        }
        if let up = patch.uploadedPartsJson {
            sets.append("uploaded_parts_json = ?")
            params.append(.text(up))
        }
        if let etag = patch.remoteEtag {
            sets.append("remote_etag = ?")
            params.append(etag.map { .text($0) } ?? .null)
        }
        if let sp = patch.stagedRelPath {
            sets.append("staged_rel_path = ?")
            params.append(sp.map { .text($0) } ?? .null)
        }
        if let bt = patch.bytesTransferred {
            sets.append("bytes_transferred = ?")
            params.append(.int(bt))
        }
        if let le = patch.lastError {
            sets.append("last_error = ?")
            params.append(le.map { .text($0) } ?? .null)
        }
        params.append(.text(taskId))
        try db.inTransaction {
            try db.execute(
                "UPDATE s3_blob_tasks SET \(sets.joined(separator: ", ")) WHERE task_id = ?",
                params: params
            )
        }
    }

    public func syncDownloadTasksForWinningRefsInTx(
        vaultId: String,
        bucketFingerprint: String,
        changedByTable: [String: Set<String>],
        winningRefs: [ActiveBlobRef],
        blindedKeyFn: (String) throws -> String
    ) throws {
        let now = nowStr()
        var releasedPairs = Set<String>()
        var winningByOwner: [String: Set<String>] = [:]
        for ref in winningRefs {
            let ownerId = "\(ref.ownerTable):\(ref.ownerPk)"
            winningByOwner[ownerId, default: []].insert("\(ref.partition.rawValue)|\(ref.sha256)")
        }

        for tbl in changedByTable.keys.sorted(by: utf8LessThan) {
            for pk in (changedByTable[tbl] ?? []).sorted(by: utf8LessThan) {
                let ownerId = "\(tbl):\(pk)"
                let activePairs = winningByOwner[ownerId] ?? []
                let pins: [(pinId: String, pair: String)] = try db.queryAll(
                    """
                    SELECT pin_id, partition, plain_sha256 FROM s3_blob_pins
                    WHERE vault_id = ? AND direction = 'download'
                      AND owner_kind = 'business_row' AND owner_id = ? AND state = 'active'
                    """,
                    params: [.text(vaultId), .text(ownerId)]
                ) { ($0.text(0), "\($0.text(1))|\($0.text(2))") }
                for p in pins where !activePairs.contains(p.pair) {
                    releasedPairs.insert(p.pair)
                    try db.execute(
                        "UPDATE s3_blob_pins SET state = 'released', updated_at = ? WHERE pin_id = ?",
                        params: [.text(now), .text(p.pinId)]
                    )
                }
            }
        }

        for ref in winningRefs {
            let ownerId = "\(ref.ownerTable):\(ref.ownerPk)"
            let relKey = try blindedKeyFn(ref.sha256)
            _ = try upsertBlobTaskInTx(
                vaultId: vaultId,
                bucketFingerprint: bucketFingerprint,
                direction: .download,
                partition: ref.partition,
                plainSha256: ref.sha256,
                expectedSize: ref.sizeBytes,
                blindedRelKey: relKey,
                reactivateIfFailedOrCorrupt: true,
                now: now
            )
            try db.execute(
                """
                INSERT INTO s3_blob_pins (
                    pin_id, vault_id, direction, partition, plain_sha256,
                    expected_size, owner_kind, owner_id, ref_version,
                    local_sync_seq, state, created_at, updated_at
                ) VALUES (?, ?, 'download', ?, ?, ?, 'business_row', ?, ?, ?, 'active', ?, ?)
                ON CONFLICT(vault_id, direction, partition, plain_sha256, owner_kind, owner_id)
                DO UPDATE SET
                    expected_size = excluded.expected_size,
                    ref_version = excluded.ref_version,
                    local_sync_seq = excluded.local_sync_seq,
                    state = 'active',
                    updated_at = excluded.updated_at
                """,
                params: [
                    .text(UUIDv7Generator.shared.next()),
                    .text(vaultId), .text(ref.partition.rawValue), .text(ref.sha256),
                    .int(ref.sizeBytes), .text(ownerId), .text(ref.refVersion),
                    ref.localSyncSeq.map { .int($0) } ?? .null,
                    .text(now), .text(now),
                ]
            )
        }
        // Check only changed owners here. A full inventory and file audit belongs to restore.
        for pair in releasedPairs {
            let pieces = pair.split(separator: "|")
            guard pieces.count == 2, let partition = BlobPartition(rawValue: String(pieces[0])) else { continue }
            let sha = String(pieces[1])
            let pinned = try db.queryOne("""
                SELECT 1 FROM s3_blob_pins WHERE vault_id=? AND direction='download' AND partition=?
                  AND plain_sha256=? AND state='active' LIMIT 1
                """, params: [.text(vaultId), .text(partition.rawValue), .text(sha)]) { $0.int64(0) }
            guard pinned == nil, let task = try getBlobTask(vaultId: vaultId, bucketFingerprint: bucketFingerprint,
                direction: .download, partition: partition, plainSha256: sha), task.state != .installed else { continue }
            if let path = task.stagedRelPath { staging?.deletePartialFile(relPath: path) }
            try db.execute("""
                UPDATE s3_blob_tasks SET state='obsolete',remote_etag=NULL,staged_rel_path=NULL,
                  last_error=NULL,bytes_transferred=0,updated_at=? WHERE task_id=?
                """, params: [.text(now), .text(task.taskId)])
        }
    }

    public func releaseDownloadPinsForBlob(vaultId: String, partition: BlobPartition, plainSha256: String) throws {
        let now = nowStr()
        try db.inTransaction {
            try db.execute(
                """
                UPDATE s3_blob_pins
                SET state = 'released', updated_at = ?
                WHERE vault_id = ? AND direction = 'download'
                  AND partition = ? AND plain_sha256 = ? AND state = 'active'
                """,
                params: [.text(now), .text(vaultId), .text(partition.rawValue), .text(plainSha256)]
            )
        }
    }

    public func upsertUploadedBlob(
        vaultId: String,
        bucketFingerprint: String,
        partition: BlobPartition,
        plainSha256: String,
        blindedRelKey: String,
        plainSize: Int64,
        ciphertextSize: Int64,
        remoteEtag: String,
        fullVerified: Bool
    ) throws {
        let now = nowStr()
        let fv: Int64 = fullVerified ? 1 : 0
        try db.inTransaction {
            try db.execute(
                """
                INSERT INTO s3_uploaded_blobs (
                    vault_id, bucket_fingerprint, partition, plain_sha256,
                    blinded_rel_key, plain_size, ciphertext_size, remote_etag,
                    full_verified, full_verified_at, last_verified_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(vault_id, bucket_fingerprint, partition, plain_sha256) DO UPDATE SET
                    blinded_rel_key = excluded.blinded_rel_key,
                    plain_size = excluded.plain_size,
                    ciphertext_size = excluded.ciphertext_size,
                    remote_etag = excluded.remote_etag,
                    full_verified = CASE
                        WHEN excluded.remote_etag != s3_uploaded_blobs.remote_etag THEN excluded.full_verified
                        WHEN excluded.full_verified = 1 THEN 1
                        ELSE s3_uploaded_blobs.full_verified
                    END,
                    full_verified_at = CASE
                        WHEN excluded.remote_etag != s3_uploaded_blobs.remote_etag THEN excluded.full_verified_at
                        WHEN excluded.full_verified = 1 THEN excluded.full_verified_at
                        ELSE s3_uploaded_blobs.full_verified_at
                    END,
                    last_verified_at = excluded.last_verified_at
                """,
                params: [
                    .text(vaultId), .text(bucketFingerprint), .text(partition.rawValue),
                    .text(plainSha256), .text(blindedRelKey), .int(plainSize),
                    .int(ciphertextSize), .text(remoteEtag), .int(fv),
                    fullVerified ? .text(now) : .null, .text(now),
                ]
            )
        }
    }

    public func getUploadedBlob(
        vaultId: String,
        bucketFingerprint: String,
        partition: BlobPartition,
        plainSha256: String
    ) throws -> S3UploadedBlobRecord? {
        try db.inRead {
            try db.queryOne(
                """
                SELECT vault_id, bucket_fingerprint, partition, plain_sha256,
                       blinded_rel_key, plain_size, ciphertext_size, remote_etag,
                       full_verified, full_verified_at, last_verified_at
                FROM s3_uploaded_blobs
                WHERE vault_id = ? AND bucket_fingerprint = ?
                  AND partition = ? AND plain_sha256 = ?
                """,
                params: [
                    .text(vaultId), .text(bucketFingerprint),
                    .text(partition.rawValue), .text(plainSha256),
                ]
            ) { Self.mapUploadedBlob($0) }
        }
    }

    // MARK: Backup Verifications & Auto-Invalidation

    public func onLocalSyncSeqCommittedInTx(db targetDb: SqliteDatabase, prevSeq: Int64, lastSeq: Int64) throws {
        guard lastSeq > prevSeq else { return }
        try onSyncMutationInTx(db: targetDb, reason: "LOCAL_WRITE_COMMITTED")
    }

    public func onSyncMutationInTx(db targetDb: SqliteDatabase, reason: String) throws {
        let maybeVault: String? = try targetDb.queryOne(
            "SELECT vault_id FROM s3_sync_state WHERE id = 1 AND vault_id IS NOT NULL"
        ) { $0.text(0) }
        if let vid = maybeVault {
            try invalidateCompleteVerificationsInTx(on: targetDb, vaultId: vid, reason: reason)
        }
    }

    public func invalidateCompleteVerificationsInTx(vaultId: String, reason: String) throws {
        try invalidateCompleteVerificationsInTx(on: db, vaultId: vaultId, reason: reason)
    }

    private func invalidateCompleteVerificationsInTx(on targetDb: SqliteDatabase, vaultId: String, reason: String) throws {
        try targetDb.execute(
            """
            UPDATE s3_backup_verifications
            SET is_complete = 0, invalidation_reason = ?
            WHERE vault_id = ? AND is_complete = 1
            """,
            params: [.text(reason), .text(vaultId)]
        )
        try targetDb.execute(
            """
            UPDATE s3_sync_state
            SET backup_status = CASE
                WHEN backup_status = 'backup_complete' THEN 'metadata_published'
                ELSE backup_status
            END,
            updated_at = ?
            WHERE id = 1 AND vault_id = ? AND remote_halt_reason IS NULL
            """,
            params: [.text(nowStr()), .text(vaultId)]
        )
    }

    public func recordBackupVerificationInTx(
        record: S3BackupVerificationRecord,
        newBackupStatus: S3BackupStatus
    ) throws {
        try db.execute(
            """
            INSERT INTO s3_backup_verifications (
                verification_id, vault_id, bucket_fingerprint,
                roster_generation, roster_digest,
                checkpoint_kind, checkpoint_id, commit_digest,
                slot_checkpoints_json, history_segments_verified,
                history_chain_complete, required_blobs_digest,
                required_blob_count, verified_blob_count,
                missing_blob_count, corrupt_blob_count,
                missing_blobs_json, is_complete, invalidation_reason, verified_at, recovery_proof_kind, snapshot_baseline_ref_json
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            params: [
                .text(record.verificationId), .text(record.vaultId), .text(record.bucketFingerprint),
                .int(record.rosterGeneration), .text(record.rosterDigest),
                .text(record.checkpointKind), .text(record.checkpointId), .text(record.commitDigest),
                .text(record.slotCheckpointsJson), .int(Int64(record.historySegmentsVerified)),
                .int(record.historyChainComplete ? 1 : 0), .text(record.requiredBlobsDigest),
                .int(Int64(record.requiredBlobCount)), .int(Int64(record.verifiedBlobCount)),
                .int(Int64(record.missingBlobCount)), .int(Int64(record.corruptBlobCount)),
                .text(record.missingBlobsJson), .int(record.isComplete ? 1 : 0),
                record.invalidationReason.map { .text($0) } ?? .null,
                .text(record.verifiedAt), .text(record.recoveryProofKind.rawValue),
                record.snapshotBaselineRefJson.map(SqliteValue.text) ?? .null,
            ]
        )
        try db.execute(
            "UPDATE s3_sync_state SET backup_status = ?, updated_at = ? WHERE id = 1 AND vault_id = ?",
            params: [.text(newBackupStatus.rawValue), .text(record.verifiedAt), .text(record.vaultId)]
        )
    }

    public func getLatestBackupVerification(vaultId: String) throws -> S3BackupVerificationRecord? {
        try db.inRead {
            try db.queryOne(
                """
                SELECT verification_id, vault_id, bucket_fingerprint,
                       roster_generation, roster_digest,
                       checkpoint_kind, checkpoint_id, commit_digest,
                       slot_checkpoints_json, history_segments_verified,
                       history_chain_complete, required_blobs_digest,
                       required_blob_count, verified_blob_count,
                       missing_blob_count, corrupt_blob_count,
                       missing_blobs_json, is_complete, invalidation_reason, verified_at, recovery_proof_kind, snapshot_baseline_ref_json
                FROM s3_backup_verifications
                WHERE vault_id = ?
                ORDER BY verified_at DESC, verification_id DESC
                LIMIT 1
                """,
                params: [.text(vaultId)]
            ) { Self.mapVerification($0) }
        }
    }

    public func updateBackupStatus(_ status: S3BackupStatus) throws {
        try db.inTransaction {
            try db.execute(
                "UPDATE s3_sync_state SET backup_status = ?, updated_at = ? WHERE id = 1",
                params: [.text(status.rawValue), .text(nowStr())]
            )
        }
    }

    public func countUnresolvedDeferredInTx() throws -> Int {
        let count: Int64 = try db.queryOne(
            "SELECT COUNT(*) FROM sync_deferred_rows WHERE status IN ('pending', 'quarantined')"
        ) { $0.int64(0) } ?? 0
        return Int(count)
    }

    public func countPendingOutboxInTx(destinationKey: String) throws -> Int {
        let count: Int64 = try db.queryOne(
            "SELECT COUNT(*) FROM sync_publish_outbox WHERE destination_key = ?",
            params: [.text(destinationKey)]
        ) { $0.int64(0) } ?? 0
        return Int(count)
    }

    public func countActiveWalsInTx(vaultId: String) throws -> Int {
        let count: Int64 = try db.queryOne(
            "SELECT COUNT(*) FROM s3_outbox_commits WHERE vault_id = ? AND state NOT IN ('CONFIRMED', 'ABANDONED')",
            params: [.text(vaultId)]
        ) { $0.int64(0) } ?? 0
        return Int(count)
    }
}

// MARK: - SqliteS3EngineBackend

public final class SqliteS3EngineBackend: S3EngineBackendPort, @unchecked Sendable {
    public let db: SqliteDatabase
    public let syncStore: SqliteSyncStore
    public let stateStore: SqliteS3StateStore
    public let outboxStore: SyncPublishOutboxStore
    let backupVerifier: (any PreMergeBackupVerifierPort)?
    let onDatabaseReopened: (@Sendable () throws -> Void)?

    public init(
        db: SqliteDatabase,
        syncStore: SqliteSyncStore,
        stateStore: SqliteS3StateStore,
        outboxStore: SyncPublishOutboxStore,
        backupVerifier: (any PreMergeBackupVerifierPort)? = nil,
        onDatabaseReopened: (@Sendable () throws -> Void)? = nil
    ) {
        self.backupVerifier = backupVerifier
        self.onDatabaseReopened = onDatabaseReopened
        self.db = db
        self.syncStore = syncStore
        self.stateStore = stateStore
        self.outboxStore = outboxStore
    }

    public var instanceId: String { syncStore.instanceId }
    public var registeredTables: [String] { syncStore.registeredTables }

    public func currentSyncSeq() throws -> Int64 { try syncStore.currentSyncSeq() }
    public func getState() throws -> S3SyncStateRecord? { try stateStore.getState() }

    public func configureBucket(_ config: S3Config, localRole: SyncRole) throws -> S3SyncStateRecord {
        try stateStore.configureBucket(config, localRole: localRole)
    }

    public func recordCapabilityProbe(
        configRevision: Int64,
        bucketFingerprint: String,
        report: S3CapabilityReport
    ) throws -> S3SyncStateRecord {
        try stateStore.recordCapabilityProbe(
            configRevision: configRevision,
            bucketFingerprint: bucketFingerprint,
            report: report
        )
    }

    public func saveVaultPrepared(
        vaultId: String,
        localSlotId: String,
        localRole: SyncRole,
        keyRef: String,
        frozenInitVaultRelPath: String,
        frozenInitVaultSha256: String
    ) throws -> S3SyncStateRecord {
        try stateStore.saveVaultPrepared(
            vaultId: vaultId,
            localSlotId: localSlotId,
            localRole: localRole,
            keyRef: keyRef,
            frozenInitVaultRelPath: frozenInitVaultRelPath,
            frozenInitVaultSha256: frozenInitVaultSha256
        )
    }

    public func markVaultCreated(vaultId: String) throws -> S3SyncStateRecord {
        try stateStore.markVaultCreated(vaultId: vaultId)
    }

    public func saveRosterPrepared(
        vaultId: String,
        frozenInitRosterRelPath: String,
        frozenInitRosterSha256: String,
        frozenInitRosterDigest: String
    ) throws -> S3SyncStateRecord {
        try stateStore.saveRosterPrepared(
            vaultId: vaultId,
            frozenInitRosterRelPath: frozenInitRosterRelPath,
            frozenInitRosterSha256: frozenInitRosterSha256,
            frozenInitRosterDigest: frozenInitRosterDigest
        )
    }

    public func markRosterCreated(vaultId: String, rosterEtag: String) throws -> S3SyncStateRecord {
        try stateStore.markRosterCreated(vaultId: vaultId, rosterEtag: rosterEtag)
    }

    public func completeInitReadyAtomic(
        vaultId: String,
        checkpoint: RosterCheckpoint,
        rosterEtag: String?,
        localRole: SyncRole
    ) throws -> S3SyncStateRecord {
        try stateStore.completeInitReadyAtomic(
            vaultId: vaultId,
            checkpoint: checkpoint,
            rosterEtag: rosterEtag,
            outboxStore: outboxStore,
            adapters: syncStore.orderedAdapters,
            localRole: localRole
        )
    }

    public func completeJoinReadyAtomic(
        vaultId: String,
        localSlotId: String?,
        localRole: SyncRole,
        primaryTerm: Int64,
        keyRef: String,
        readOnlyRestoreOnly: Bool,
        checkpoint: RosterCheckpoint,
        rosterEtag: String?,
        restoreMode: Bool,
        invitation: S3MobileJoin? = nil
    ) throws -> S3SyncStateRecord {
        try stateStore.completeJoinReadyAtomic(
            vaultId: vaultId,
            localSlotId: localSlotId,
            localRole: localRole,
            primaryTerm: primaryTerm,
            keyRef: keyRef,
            readOnlyRestoreOnly: readOnlyRestoreOnly,
            checkpoint: checkpoint,
            rosterEtag: rosterEtag,
            restoreMode: restoreMode,
            invitation: invitation,
            outboxStore: outboxStore,
            adapters: syncStore.orderedAdapters
        )
    }

    public func clearRestoringBootstrapState() throws {
        try stateStore.clearRestoringBootstrapState()
    }

    public func setRemoteHalt(reason: String, haltWalId: String?) throws {
        try stateStore.setRemoteHalt(reason: reason, haltWalId: haltWalId)
    }

    public func resetHaltedStateForRejoin() throws -> [String] {
        try stateStore.resetHaltedStateForRejoin()
    }

    public func getRosterCheckpoint(vaultId: String) throws -> (checkpoint: RosterCheckpoint, etag: String?)? {
        try stateStore.getRosterCheckpoint(vaultId: vaultId)
    }

    public func saveRosterCheckpoint(
        vaultId: String,
        bucketFingerprint: String,
        checkpoint: RosterCheckpoint,
        rosterEtag: String?
    ) throws {
        try stateStore.saveRosterCheckpoint(
            vaultId: vaultId,
            bucketFingerprint: bucketFingerprint,
            checkpoint: checkpoint,
            rosterEtag: rosterEtag
        )
    }

    public func getDeviceCursor(vaultId: String, slotId: String) throws -> S3DeviceCursorRecord? {
        try stateStore.getDeviceCursor(vaultId: vaultId, slotId: slotId)
    }

    public func listDeviceCursors(vaultId: String) throws -> [S3DeviceCursorRecord] {
        try stateStore.listDeviceCursors(vaultId: vaultId)
    }

    public func saveObservedManifest(
        vaultId: String,
        slotId: String,
        instanceId: String,
        manifestEtag: String,
        manifestGeneration: Int64,
        manifestDigest: String,
        throughSeq: Int64,
        lastCommitId: String?,
        lastCommitDigest: String?,
        cachedManifestJson: String,
        deviceName: String
    ) throws -> S3DeviceCursorRecord {
        try stateStore.saveObservedManifest(
            vaultId: vaultId,
            slotId: slotId,
            instanceId: instanceId,
            manifestEtag: manifestEtag,
            manifestGeneration: manifestGeneration,
            manifestDigest: manifestDigest,
            throughSeq: throughSeq,
            lastCommitId: lastCommitId,
            lastCommitDigest: lastCommitDigest,
            cachedManifestJson: cachedManifestJson,
            deviceName: deviceName
        )
    }

    public func saveObservedFinalCheckpoint(
        vaultId: String,
        slotId: String,
        instanceId: String,
        throughSeq: Int64,
        lastCommitId: String?,
        lastCommitDigest: String?,
        frozenManifestGeneration: Int64?,
        frozenManifestDigest: String?,
        deviceName: String?
    ) throws -> S3DeviceCursorRecord {
        try stateStore.saveObservedFinalCheckpoint(
            vaultId: vaultId,
            slotId: slotId,
            instanceId: instanceId,
            throughSeq: throughSeq,
            lastCommitId: lastCommitId,
            lastCommitDigest: lastCommitDigest, frozenManifestGeneration: frozenManifestGeneration,
            frozenManifestDigest: frozenManifestDigest, deviceName: deviceName
        )
    }

    public func getActiveWal(vaultId: String, slotId: String) throws -> S3OutboxWalRecord? {
        try stateStore.getActiveWal(vaultId: vaultId, slotId: slotId)
    }

    /// Captures bounded publish pages on an independent read-only MVCC SQLite connection (zero write lock).
    public func capturePublishSnapshot(
        vaultId: String,
        sinceSeq: Int64,
        publishRole: SyncRole,
        segmentSoftBudgetBytes: Int
    ) throws -> PublishSnapshotBundle {
        let targetPeer = "s3#\(vaultId)"
        return try db.withReadOnlySnapshot { roDb in
            let upperSeq = try roDb.currentSyncSeq()
            if upperSeq <= sinceSeq {
                return PublishSnapshotBundle(upperSeq: upperSeq, slices: [], allRequiredBlobs: [])
            }
            var slices: [PublishSegmentSlice] = []
            var allBlobs: [String: S3RequiredBlobDecl] = [:]
            var cursorSeq = sinceSeq
            while cursorSeq < upperSeq {
                let page = try syncStore.getChangesPage(
                    on: roDb,
                    sinceSeq: cursorSeq,
                    targetPeerId: targetPeer,
                    upperSeq: upperSeq,
                    maxBytes: segmentSoftBudgetBytes,
                    forPush: true,
                    publishRole: publishRole
                )
                var segThrough = page.batch.maxSeq
                if segThrough <= cursorSeq {
                    segThrough = upperSeq
                }
                var acceptedWire: [S3AcceptedCreationWire] = []
                if publishRole == .windowsPrimary && !page.batch.tables.isEmpty {
                    let records = try syncStore.listAcceptedCreationsForTables(on: roDb, tables: page.batch.tables)
                    acceptedWire = try records.map {
                        try S3AcceptedCreationWire(
                            typePk: $0.typePk,
                            creatorInstanceId: $0.creatorInstanceId,
                            eventDigest: $0.eventDigest,
                            acceptedAt: $0.acceptedAt
                        )
                    }
                }
                var segBlobsMap: [String: S3RequiredBlobDecl] = [:]
                for (_, rows) in page.batch.tables {
                    for row in rows {
                        for ref in try syncStore.extractBlobRefs(from: row) {
                            let decl = try S3RequiredBlobDecl(
                                partition: ref.partition,
                                sha256: ref.sha256,
                                sizeBytes: ref.sizeBytes,
                                refVersion: ref.refVersion
                            )
                            let k = "\(decl.partition.rawValue)|\(decl.sha256)|\(decl.refVersion)"
                            segBlobsMap[k] = decl
                            allBlobs[k] = decl
                        }
                    }
                }
                let sortedSegBlobs = segBlobsMap.keys.sorted(by: utf8LessThan).compactMap { segBlobsMap[$0] }
                slices.append(
                    PublishSegmentSlice(
                        fromSeqExclusive: cursorSeq,
                        throughSeq: segThrough,
                        page: page,
                        acceptedCreations: acceptedWire,
                        requiredBlobs: sortedSegBlobs
                    )
                )
                cursorSeq = segThrough
                if !page.hasMore { break }
            }
            let sortedAll = allBlobs.keys.sorted(by: utf8LessThan).compactMap { allBlobs[$0] }
            return PublishSnapshotBundle(upperSeq: upperSeq, slices: slices, allRequiredBlobs: sortedAll)
        }
    }

    public func acquireWalStagingPins(vaultId: String, walId: String, blobs: [S3RequiredBlobDecl]) throws {
        try stateStore.acquireWalStagingPins(vaultId: vaultId, walId: walId, blobs: blobs)
    }

    public func releaseWalStagingPins(vaultId: String, walId: String) throws {
        try stateStore.releaseWalStagingPins(vaultId: vaultId, walId: walId)
    }

    @discardableResult
    public func cleanupOrphanWalStagingPins(vaultId: String) throws -> Int {
        try stateStore.cleanupOrphanWalStagingPins(vaultId: vaultId)
    }

    public func registerPreparedWalAtomic(
        wal: S3OutboxWalRecord,
        blindedKeysBySha: [String: String],
        expectedPushedSeq: Int64,
        expectedManifestGeneration: Int64,
        expectedManifestEtag: String?
    ) throws -> S3OutboxWalRecord {
        try stateStore.registerPreparedWalAtomic(
            wal: wal,
            blindedKeysBySha: blindedKeysBySha,
            expectedPushedSeq: expectedPushedSeq,
            expectedManifestGeneration: expectedManifestGeneration,
            expectedManifestEtag: expectedManifestEtag
        )
    }

    public func updateWalState(walId: String, state: S3WalState) throws {
        try stateStore.updateWalState(walId: walId, state: state)
    }

    public func confirmWalAtomic(
        wal: S3OutboxWalRecord,
        remoteEtag: String,
        haltReasonAfter: String?
    ) throws -> S3SyncStateRecord {
        try stateStore.confirmWalAtomic(
            wal: wal,
            remoteEtag: remoteEtag,
            outboxStore: outboxStore,
            haltReasonAfter: haltReasonAfter
        )
    }

    public func extractBlobRefs(from row: SyncRow) throws -> [S3RequiredBlobDecl] {
        try syncStore.extractBlobRefs(from: row).map {
            try S3RequiredBlobDecl(
                partition: $0.partition,
                sha256: $0.sha256,
                sizeBytes: $0.sizeBytes,
                refVersion: $0.refVersion
            )
        }
    }

    public func activeBlobRefs() throws -> [S3RequiredBlobDecl] {
        try syncStore.activeBlobRefs().map {
            try S3RequiredBlobDecl(
                partition: $0.partition,
                sha256: $0.sha256,
                sizeBytes: $0.sizeBytes,
                refVersion: $0.refVersion
            )
        }
    }

    public func applyRemoteSegmentAtomic(
        vaultId: String,
        bucketFingerprint: String,
        slotId: String,
        signerInstanceId: String,
        trustedRole: SyncRole,
        segment: DeviceSegmentPayload,
        commitDigest: String,
        blindedKeyFn: (String) throws -> String,
        restoreMode: Bool
    ) throws -> BatchApplyResult {
        let batch = try SyncChangesBatch(
            fromInstanceId: signerInstanceId,
            maxSeq: segment.throughSeq,
            tables: segment.tables,
            creationProofs: segment.creationProofs,
            dependencyHints: segment.dependencyHints
        )
        let proofMap = Dictionary(uniqueKeysWithValues: segment.creationProofs.map { ($0.typePk, $0) })
        let hintMap = Dictionary(uniqueKeysWithValues: segment.dependencyHints.map {
            (SyncApplyContext.hintKey(table: $0.table, pk: $0.pk), $0)
        })
        let ctx = try SyncApplyContext(
            peerInstanceId: signerInstanceId,
            trustedRole: trustedRole,
            channelPeerId: "s3#\(vaultId)",
            sourceScope: "s3:\(vaultId)",
            sourceActorId: slotId,
            restoreMode: restoreMode,
            commitId: segment.commitId,
            creationProofs: proofMap,
            dependencyHints: hintMap
        )
        let acceptedRecords = segment.acceptedMobileTypeCreations.map {
            AcceptedMobileTypeCreationRecord(
                typePk: $0.typePk,
                creatorInstanceId: $0.creatorInstanceId,
                eventDigest: $0.eventDigest,
                acceptedAt: $0.acceptedAt
            )
        }
        return try db.inTransaction {
            let res = try syncStore.applyBatchInTransaction(
                batch,
                advancePullCursor: false,
                applyContext: ctx,
                acceptedCreationRecords: acceptedRecords
            )
            if !res.changedKeysByTable.isEmpty {
                let winningRefs = try syncStore.activeBlobRefsForChangedInTx(changedByTable: res.changedKeysByTable)
                try stateStore.syncDownloadTasksForWinningRefsInTx(
                    vaultId: vaultId,
                    bucketFingerprint: bucketFingerprint,
                    changedByTable: res.changedKeysByTable,
                    winningRefs: winningRefs,
                    blindedKeyFn: blindedKeyFn
                )
            }
            try stateStore.updateAppliedCursorInTx(
                vaultId: vaultId,
                slotId: slotId,
                appliedThroughSeq: segment.throughSeq,
                appliedCommitId: segment.commitId,
                appliedCommitDigest: commitDigest
            )
            if res.mutated > 0 || res.deferredCount > 0 || res.quarantinedCount > 0 {
                try stateStore.invalidateCompleteVerificationsInTx(vaultId: vaultId, reason: "REMOTE_SEGMENT_APPLIED")
            }
            return res
        }
    }

    public func drainDeferredRows(dependsOnFilter: [String: Set<String>]?) throws -> BatchApplyResult {
        try syncStore.drainDeferredRows(dependsOnFilter: dependsOnFilter).result
    }

    public func getBlobTask(
        vaultId: String,
        bucketFingerprint: String,
        direction: S3BlobDirection,
        partition: BlobPartition,
        plainSha256: String
    ) throws -> S3BlobTaskRecord? {
        try stateStore.getBlobTask(
            vaultId: vaultId,
            bucketFingerprint: bucketFingerprint,
            direction: direction,
            partition: partition,
            plainSha256: plainSha256
        )
    }

    public func listBlobTasks(
        vaultId: String,
        direction: S3BlobDirection?,
        states: [S3BlobTaskState]?
    ) throws -> [S3BlobTaskRecord] {
        try stateStore.listBlobTasks(vaultId: vaultId, direction: direction, states: states)
    }

    public func updateBlobTask(taskId: String, patch: S3BlobTaskPatch) throws {
        try stateStore.updateBlobTask(taskId: taskId, patch: patch)
    }

    public func releaseDownloadPinsForBlob(vaultId: String, partition: BlobPartition, plainSha256: String) throws {
        try stateStore.releaseDownloadPinsForBlob(vaultId: vaultId, partition: partition, plainSha256: plainSha256)
    }

    public func upsertUploadedBlob(
        vaultId: String,
        bucketFingerprint: String,
        partition: BlobPartition,
        plainSha256: String,
        blindedRelKey: String,
        plainSize: Int64,
        ciphertextSize: Int64,
        remoteEtag: String,
        fullVerified: Bool
    ) throws {
        try stateStore.upsertUploadedBlob(
            vaultId: vaultId,
            bucketFingerprint: bucketFingerprint,
            partition: partition,
            plainSha256: plainSha256,
            blindedRelKey: blindedRelKey,
            plainSize: plainSize,
            ciphertextSize: ciphertextSize,
            remoteEtag: remoteEtag,
            fullVerified: fullVerified
        )
    }

    public func getUploadedBlob(
        vaultId: String,
        bucketFingerprint: String,
        partition: BlobPartition,
        plainSha256: String
    ) throws -> S3UploadedBlobRecord? {
        try stateStore.getUploadedBlob(
            vaultId: vaultId,
            bucketFingerprint: bucketFingerprint,
            partition: partition,
            plainSha256: plainSha256
        )
    }

    public func finalizeBackupVerificationAtomic(
        vaultId: String,
        bucketFingerprint: String,
        mode: BackupVerifyMode,
        startSeq: Int64,
        rosterGeneration: Int64,
        rosterDigest: String,
        activePrimarySlotId: String,
        checkpointKind: String,
        checkpointId: String,
        commitDigest: String,
        slotCheckpointsJson: String,
        recoveryProofKind: S3RecoveryProofKind,
        snapshotBaselineRefJson: String?,
        historySegmentsVerified: Int,
        historyChainComplete: Bool,
        frozenRequiredBlobsDigest: String,
        requiredBlobCount: Int,
        verifiedBlobCount: Int,
        missingBlobCount: Int,
        corruptBlobCount: Int,
        missingBlobsJson: String,
        unconsumedRemoteCommits: Bool,
        remoteDriftedDuringVerify: Bool,
        sideEffectsReport: SideEffectReconcileReport,
        runningSessionsCount: Int,
        failureReason: String?
    ) throws -> (S3BackupVerificationRecord, S3BackupStatus) {
        let nowTs = formatUtcMicros(db.clock.nowUtcMicros())
        return try db.inTransaction {
            let st = try stateStore.getStateInTx()
            let curSeq = try db.currentSyncSeq()
            let pendingOutbox = try stateStore.countPendingOutboxInTx(destinationKey: "s3:\(vaultId)")
            let activeWals = try stateStore.countActiveWalsInTx(vaultId: vaultId)
            let unresolvedDeferred = try stateStore.countUnresolvedDeferredInTx()

            let curRefs = try syncStore.activeBlobRefs(on: db)
            let curDeclsVal: JSONValue = .array(curRefs.map { r in
                .object([
                    (key: "partition", value: .string(r.partition.rawValue)),
                    (key: "ref_version", value: .string(r.refVersion)),
                    (key: "sha256", value: .string(r.sha256)),
                    (key: "size_bytes", value: .int(r.sizeBytes)),
                ])
            })
            let recomputedBlobsDigest = sha256Hex(try CanonicalJSON.encodeValue(curDeclsVal))

            var primaryPublishedOk = false
            if let st = st {
                if st.localRole == .windowsPrimary {
                    primaryPublishedOk = st.windowsPrimaryFirstPublished
                } else {
                    let appliedSeq: Int64 = try db.queryOne(
                        "SELECT applied_through_seq FROM s3_device_cursors WHERE vault_id = ? AND slot_id = ?",
                        params: [.text(vaultId), .text(activePrimarySlotId)]
                    ) { $0.int64(0) } ?? 0
                    primaryPublishedOk = appliedSeq >= 1
                }
            }

            var unpublished = false
            if let st, !st.readOnlyRestoreOnly, st.localLastPushedSeq < curSeq {
                let page = try syncStore.getChangesPage(on: db, sinceSeq: st.localLastPushedSeq,
                    targetPeerId: "s3#\(vaultId)", upperSeq: curSeq, forPush: true, publishRole: st.localRole)
                unpublished = page.batch.tables.values.contains { !$0.isEmpty }
            }
            let proofValid = recoveryProofKind == .genesisChain
                ? historyChainComplete && snapshotBaselineRefJson == nil
                : !historyChainComplete && snapshotBaselineRefJson != nil
            let restoring = try db.getMeta("bootstrap_state") == "restoring"
            var invalidation = failureReason
            if invalidation == nil {
                if st == nil || st?.initState != .ready {
                    invalidation = "NOT_READY"
                } else if let halt = st?.remoteHaltReason {
                    invalidation = halt
                } else if restoring {
                    invalidation = "RESTORE_IN_PROGRESS"
                } else if mode != .certify {
                    invalidation = "PATROL_ONLY"
                } else if sideEffectsReport.status != .completed || sideEffectsReport.remainingCount > 0 {
                    invalidation = "SIDE_EFFECTS_PENDING"
                } else if runningSessionsCount > 0 {
                    invalidation = "ACTIVE_CHAT_SESSION_RUNNING"
                } else if remoteDriftedDuringVerify {
                    invalidation = "REMOTE_STATE_CHANGED_DURING_VERIFY"
                } else if unconsumedRemoteCommits {
                    invalidation = "UNCONSUMED_REMOTE_COMMITS"
                } else if curSeq != startSeq {
                    invalidation = "LOCAL_WRITE_DURING_VERIFY"
                } else if unpublished {
                    invalidation = "UNPUBLISHED_LOCAL_SEQ"
                } else if pendingOutbox > 0 {
                    invalidation = "OUTBOX_PENDING"
                } else if activeWals > 0 {
                    invalidation = "ACTIVE_WAL_PENDING"
                } else if unresolvedDeferred > 0 {
                    invalidation = "DEFERRED_ROWS_PENDING"
                } else if !primaryPublishedOk {
                    invalidation = "PRIMARY_FIRST_PUBLISH_REQUIRED"
                } else if !utf8Equal(recomputedBlobsDigest, frozenRequiredBlobsDigest) {
                    invalidation = "REQUIRED_BLOBS_CHANGED_DURING_VERIFY"
                } else if !proofValid {
                    invalidation = "HISTORY_CHAIN_INCOMPLETE"
                } else if verifiedBlobCount != requiredBlobCount || missingBlobCount != 0 || corruptBlobCount != 0 {
                    invalidation = "BLOBS_INCOMPLETE_OR_CORRUPT"
                }
            }

            let isComplete = (invalidation == nil)
            let newStatus: S3BackupStatus
            if st == nil || st?.initState != .ready {
                newStatus = .unconfigured
            } else if st?.remoteHaltReason != nil {
                newStatus = .halted
            } else if isComplete {
                newStatus = .backupComplete
            } else if missingBlobCount > 0 || corruptBlobCount > 0 {
                newStatus = .blobsPending
            } else if verifiedBlobCount == requiredBlobCount && proofValid {
                newStatus = .blobsVerified
            } else {
                newStatus = .metadataPublished
            }

            let record = S3BackupVerificationRecord(
                verificationId: UUIDv7Generator.shared.next(),
                vaultId: vaultId,
                bucketFingerprint: bucketFingerprint,
                rosterGeneration: rosterGeneration,
                rosterDigest: rosterDigest,
                checkpointKind: checkpointKind,
                checkpointId: checkpointId,
                commitDigest: commitDigest,
                slotCheckpointsJson: slotCheckpointsJson,
                recoveryProofKind: recoveryProofKind, snapshotBaselineRefJson: snapshotBaselineRefJson,
                historySegmentsVerified: historySegmentsVerified,
                historyChainComplete: historyChainComplete,
                requiredBlobsDigest: frozenRequiredBlobsDigest,
                requiredBlobCount: requiredBlobCount,
                verifiedBlobCount: verifiedBlobCount,
                missingBlobCount: missingBlobCount,
                corruptBlobCount: corruptBlobCount,
                missingBlobsJson: missingBlobsJson,
                isComplete: isComplete,
                invalidationReason: invalidation,
                verifiedAt: nowTs
            )
            try stateStore.recordBackupVerificationInTx(record: record, newBackupStatus: newStatus)
            return (record, newStatus)
        }
    }

    public func getLatestBackupVerification(vaultId: String) throws -> S3BackupVerificationRecord? {
        try stateStore.getLatestBackupVerification(vaultId: vaultId)
    }

    public func updateBackupStatus(_ status: S3BackupStatus) throws {
        try stateStore.updateBackupStatus(status)
    }
}
