import ChatContext
import Foundation
import LifePrismInfra
import LifePrismShared

/// Dual-partition content-addressed blob router mirroring Windows `bootstrap._SyncBlobs`.
/// Routes `chat_session_files` snapshots to `session/snapshots/` and all other blobs to `media/`.
/// Preserves CQS: `hasVerified` is pure read-only; semantic snapshot validation failures in
/// `finalizePartial` discard the newly downloaded uninstalled snapshot before rethrowing.
public final class RoutedSyncBlobStore: SyncBlobStoreProtocol, @unchecked Sendable {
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
}
