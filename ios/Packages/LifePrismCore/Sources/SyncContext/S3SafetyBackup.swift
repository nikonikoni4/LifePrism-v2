import Foundation
import LifePrismInfra
import LifePrismShared

public final class S3SafetyBackup: @unchecked Sendable {
    private let root: URL
    private let db: SqliteDatabase
    private let providers: [any SqliteBlobReferenceProviderProtocol]
    private let verifier: FailClosedPreMergeBackupVerifier
    private let mutable: [String: String]
    private let fm = FileManager.default
    private var backups: URL { root.appendingPathComponent("pre_merge_backups") }
    private var invalid: SyncCoreError { .storage(detail: "Invalid safety backup file") }

    public init(root: URL, db: SqliteDatabase, providers: [any SqliteBlobReferenceProviderProtocol], mutable: [String: String]) {
        self.root = root.resolvingSymlinksInPath()
        self.db = db
        self.providers = providers
        self.mutable = mutable
        self.verifier = FailClosedPreMergeBackupVerifier(backupRootURL: self.root.appendingPathComponent("pre_merge_backups"), blobProviders: providers)
    }

    private func copy(_ path: String, from source: URL, to target: URL, immutable: Bool = false) throws {
        guard !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { throw invalid }
        let src = source.appendingPathComponent(path)
        let dest = target.appendingPathComponent(path)
        guard src.resolvingSymlinksInPath().path == src.path,
              try src.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw invalid }
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        if immutable {
            do { try fm.linkItem(at: src, to: dest); return } catch { /* Cross-volume copy. */ }
        }
        try fm.copyItem(at: src, to: dest)
    }

    public func create() throws -> PreMergeSafetyBackupReceipt {
        let id = UUID().uuidString.lowercased()
        let folder = backups.appendingPathComponent(id)
        guard backups.resolvingSymlinksInPath().path == backups.path else { throw invalid }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var complete = false
        defer { if !complete { try? fm.removeItem(at: folder) } }
        let file = folder.appendingPathComponent("lifeprism.db")
        try db.backupToFile(destinationURL: file)
        let snapshot = try SqliteDatabase.openReadOnly(path: file.path)
        defer { snapshot.close() }
        let seq = try snapshot.currentSyncSeq()
        let blobs = try snapshot.inRead { try backupBlobInventory(db: snapshot, providers: providers) }
        var files: [String: String] = [:]
        for blob in blobs {
            let path = backupBlobPath(blob)
            try copy(path, from: root, to: folder, immutable: true)
            files[path] = blob.sha256
        }
        for (subtree, ext) in mutable {
            let directory = root.appendingPathComponent(subtree)
            guard fm.fileExists(atPath: directory.path) else { continue }
            guard directory.resolvingSymlinksInPath().path == directory.path else { throw invalid }
            for relative in try fm.subpathsOfDirectory(atPath: directory.path) where relative.hasSuffix(ext) {
                let path = subtree + "/" + relative
                try copy(path, from: root, to: folder)
                files[path] = try streamingSha256Hex(fileURL: folder.appendingPathComponent(path))
            }
        }
        let dbHash = try streamingSha256Hex(fileURL: file)
        let manifest: [String: Any] = ["backup_id": id, "source_instance_id": db.instanceId,
            "frozen_sync_seq": seq, "db_sha256": dbHash, "files": files]
        let bytes = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        try bytes.write(to: folder.appendingPathComponent("manifest.json"), options: .atomic)
        let receipt = try PreMergeSafetyBackupReceipt(backupId: id, backupDirRelPath: id,
            sourceInstanceId: db.instanceId, frozenSyncSeq: seq, dbSha256: dbHash,
            manifestSha256: sha256Hex(bytes), createdAt: formatUtcMicros(db.clock.nowUtcMicros()),
            blobFilesDigest: computeSnapshotRequiredBlobsDigest(blobs), blobCount: blobs.count)
        try verifier.verifyReceipt(receipt, expectedInstanceId: db.instanceId, expectedSyncSeq: seq)
        try JSONEncoder().encode(receipt).write(to: folder.appendingPathComponent("receipt.json"), options: .atomic)
        complete = true
        return receipt
    }

    public func restore(_ receipt: PreMergeSafetyBackupReceipt, to destination: URL) throws {
        try verifier.verifyReceipt(receipt, expectedInstanceId: db.instanceId, expectedSyncSeq: receipt.frozenSyncSeq)
        let folder = backups.appendingPathComponent(receipt.backupDirRelPath)
        let data = try Data(contentsOf: folder.appendingPathComponent("manifest.json"))
        guard sha256Hex(data) == receipt.manifestSha256,
              let manifest = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var files = manifest["files"] as? [String: String] else { throw invalid }
        files["lifeprism.db"] = receipt.dbSha256
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        do {
            for (path, hash) in files {
                try copy(path, from: folder, to: destination)
                guard try streamingSha256Hex(fileURL: destination.appendingPathComponent(path)) == hash else { throw invalid }
            }
        } catch {
            try? fm.removeItem(at: destination)
            throw error
        }
    }
}
