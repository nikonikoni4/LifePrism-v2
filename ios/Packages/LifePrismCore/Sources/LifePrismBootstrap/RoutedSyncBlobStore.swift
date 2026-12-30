import ChatContext
import Foundation
import LifePrismInfra
import LifePrismShared
import SyncContext

/// Dual-partition content-addressed blob router mirroring Windows `bootstrap._SyncBlobs`.
/// Routes `chat_session_files` snapshots to `session/snapshots/` and all other blobs to `media/`.
/// Preserves CQS: `hasVerified` is pure read-only; semantic snapshot validation failures in
/// `finalizePartial` discard the newly downloaded uninstalled snapshot before rethrowing.
public final class RoutedSyncBlobStore: SyncBlobStoreProtocol, S3PartitionBlobStorePort, @unchecked Sendable {
    public let mediaBlobs: LocalBlobStore
    public let sessionSnapshots: LocalBlobStore
    public let sessionFiles: SessionFilesManager

    public init(
        mediaBlobs: LocalBlobStore,
        sessionSnapshots: LocalBlobStore,
        sessionFiles: SessionFilesManager
    ) {
        self.mediaBlobs = mediaBlobs
        self.sessionSnapshots = sessionSnapshots
        self.sessionFiles = sessionFiles
    }

    private func targetStore(for sha256: String) throws -> LocalBlobStore {
        if try sessionFiles.owns(sha256) {
            return sessionSnapshots
        }
        return mediaBlobs
    }

    public func blobURL(for sha256: String) throws -> URL {
        try targetStore(for: sha256).blobURL(for: sha256)
    }

    public func has(_ sha256: String) throws -> Bool {
        try targetStore(for: sha256).has(sha256)
    }

    public func hasVerified(_ sha256: String, expectedSize: Int64? = nil) throws -> Bool {
        try targetStore(for: sha256).hasVerified(sha256, expectedSize: expectedSize)
    }

    public func statSize(_ sha256: String) throws -> Int64? {
        try targetStore(for: sha256).statSize(sha256)
    }

    public func missingFrom(_ hashes: [String]) throws -> [String] {
        var missing: [String] = []
        var seen = Set<String>()
        for raw in hashes {
            let checked = try validateSha256(raw)
            if !seen.insert(checked).inserted { continue }
            if !(try has(checked)) {
                missing.append(checked)
            }
        }
        return missing
    }

    public func putBytes(_ data: Data) throws -> (sha256: String, sizeBytes: Int64) {
        try mediaBlobs.putBytes(data)
    }

    public func readBytes(_ sha256: String) throws -> Data? {
        try targetStore(for: sha256).readBytes(sha256)
    }

    public func readChunk(_ sha256: String, offset: Int64, length: Int) throws -> Data? {
        try targetStore(for: sha256).readChunk(sha256, offset: offset, length: length)
    }

    public func partialSize(_ sha256: String) throws -> Int64 {
        try targetStore(for: sha256).partialSize(sha256)
    }

    public func writeChunk(_ sha256: String, offset: Int64, data: Data, expectedTotalSize: Int64) throws -> Int64 {
        try targetStore(for: sha256).writeChunk(sha256, offset: offset, data: data, expectedTotalSize: expectedTotalSize)
    }

    public func finalizePartial(_ sha256: String, expectedTotalSize: Int64) throws -> String {
        let store = try targetStore(for: sha256)
        let result = try store.finalizePartial(sha256, expectedTotalSize: expectedTotalSize)
        if store === sessionSnapshots {
            do {
                try sessionFiles.received(sha256: result)
            } catch let err as SyncCoreError {
                if case .validation = err {
                    sessionFiles.discardUninstalledSnapshot(result)
                }
                throw err
            }
        }
        return result
    }

    public func abortPartial(_ sha256: String) throws {
        try targetStore(for: sha256).abortPartial(sha256)
    }

    // MARK: - Explicit-Partition S3PartitionBlobStorePort

    private func storeForPartition(_ partition: BlobPartition) -> LocalBlobStore {
        switch partition {
        case .media: return mediaBlobs
        case .sessionSnapshot: return sessionSnapshots
        }
    }

    public func hasVerifiedInPartition(_ partition: BlobPartition, sha256: String, expectedSize: Int64? = nil) throws -> Bool {
        try storeForPartition(partition).hasVerified(sha256, expectedSize: expectedSize)
    }

    public func openVerifiedSourceReader(
        _ partition: BlobPartition,
        sha256: String,
        expectedSize: Int64
    ) throws -> FileBinaryReader? {
        let store = storeForPartition(partition)
        guard try store.hasVerified(sha256, expectedSize: expectedSize) else {
            return nil
        }
        return try FileBinaryReader(url: try store.blobURL(for: sha256))
    }

    public func readVerifiedSourceSlice(
        _ partition: BlobPartition,
        sha256: String,
        expectedSize: Int64,
        offset: Int64,
        length: Int
    ) throws -> Data? {
        try storeForPartition(partition).readVerifiedChunk(
            sha256,
            offset: offset,
            length: length,
            expectedSize: expectedSize
        )
    }

    public func installStagedPartial(
        partition: BlobPartition,
        stagedURL: URL,
        expectedSha256: String,
        expectedSize: Int64,
        refVersion: String? = nil
    ) throws -> BlobInstallOutcome {
        _ = refVersion
        let checked = try validateSha256(expectedSha256)
        switch partition {
        case .media:
            _ = try mediaBlobs.installStagedFile(from: stagedURL, expectedSha256: checked, expectedSize: expectedSize)
            return .installed
        case .sessionSnapshot:
            try sessionFiles.validateStagedSnapshot(at: stagedURL, expectedSha256: checked)
            _ = try sessionSnapshots.installStagedFile(from: stagedURL, expectedSha256: checked, expectedSize: expectedSize)
            do {
                return try sessionFiles.receivedWithStatus(sha256: checked)
            } catch let err as SyncCoreError {
                if case .validation = err {
                    sessionFiles.discardUninstalledSnapshot(checked)
                }
                throw err
            }
        }
    }

    public func validateSessionSnapshotPartial(stagedURL: URL) throws {
        try sessionFiles.validateJsonlFile(at: stagedURL)
    }
}
