import CryptoKit
import Foundation

/// Content-addressed immutable SHA-256 local blob storage with resumable chunked staging.
public final class LocalBlobStore: @unchecked Sendable {
    public let rootURL: URL
    private let partialDirURL: URL
    private let lock = NSLock()
    private let fm = FileManager.default

    public init(rootURL: URL) throws {
        self.rootURL = rootURL
        self.partialDirURL = rootURL.appendingPathComponent(".partial", isDirectory: true)
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: partialDirURL, withIntermediateDirectories: true)
    }

    public func blobURL(for sha256: String) throws -> URL {
        let checked = try validateSha256(sha256)
        let shard = String(checked.prefix(2))
        return rootURL
            .appendingPathComponent(shard, isDirectory: true)
            .appendingPathComponent(checked, isDirectory: false)
    }

    private func partialURL(for sha256: String) throws -> URL {
        let checked = try validateSha256(sha256)
        return partialDirURL.appendingPathComponent("\(checked).part", isDirectory: false)
    }

    public func has(_ sha256: String) throws -> Bool {
        let url = try blobURL(for: sha256)
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
    }

    public func statSize(_ sha256: String) throws -> Int64? {
        let url = try blobURL(for: sha256)
        guard try has(sha256) else { return nil }
        let attrs = try fm.attributesOfItem(atPath: url.path)
        guard let size = attrs[.size] as? NSNumber else { return nil }
        return size.int64Value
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
        let digest = sha256Hex(data)
        let target = try blobURL(for: digest)
        lock.lock()
        defer { lock.unlock() }

        if fm.fileExists(atPath: target.path) {
            return (digest, Int64(data.count))
        }
        let shardDir = target.deletingLastPathComponent()
        try fm.createDirectory(at: shardDir, withIntermediateDirectories: true)
        let tmp = shardDir.appendingPathComponent(".\(digest).\(UUID().uuidString).tmp")
        do {
            try data.write(to: tmp, options: .atomic)
            if fm.fileExists(atPath: target.path) {
                try? fm.removeItem(at: tmp)
            } else {
                try fm.moveItem(at: tmp, to: target)
            }
        } catch {
            try? fm.removeItem(at: tmp)
            throw SyncCoreError.storage(detail: "Failed to persist blob \(digest): \(error)")
        }
        return (digest, Int64(data.count))
    }

    public func readBytes(_ sha256: String) throws -> Data? {
        let url = try blobURL(for: sha256)
        guard try has(sha256) else { return nil }
        let data = try Data(contentsOf: url)
        let actual = sha256Hex(data)
        guard utf8Equal(actual, sha256) else {
            throw SyncCoreError.dataIntegrity(
                code: "BLOB_CORRUPTED",
                detail: "Local blob \(sha256) failed SHA-256 verification (got \(actual))"
            )
        }
        return data
    }

    public func readChunk(_ sha256: String, offset: Int64, length: Int) throws -> Data? {
        guard offset >= 0, length > 0 else {
            throw SyncCoreError.validation(code: "INVALID_CHUNK", detail: "Invalid chunk offset/length")
        }
        let url = try blobURL(for: sha256)
        guard try has(sha256) else { return nil }
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        try fh.seek(toOffset: UInt64(offset))
        return try fh.read(upToCount: length) ?? Data()
    }

    public func partialSize(_ sha256: String) throws -> Int64 {
        let url = try partialURL(for: sha256)
        lock.lock()
        defer { lock.unlock() }
        guard fm.fileExists(atPath: url.path) else { return 0 }
        let attrs = try fm.attributesOfItem(atPath: url.path)
        return (attrs[.size] as? NSNumber)?.int64Value ?? 0
    }

    public func writeChunk(
        _ sha256: String,
        offset: Int64,
        data: Data,
        expectedTotalSize: Int64
    ) throws -> Int64 {
        let checked = try validateSha256(sha256)
        guard offset >= 0, !data.isEmpty, expectedTotalSize >= 0 else {
            throw SyncCoreError.validation(code: "BLOB_CHUNK_INVALID", detail: "Invalid chunk write parameters")
        }
        let nextOffset = offset + Int64(data.count)
        guard nextOffset <= expectedTotalSize else {
            throw SyncCoreError.dataIntegrity(
                code: "BLOB_SIZE_MISMATCH",
                detail: "Chunk end \(nextOffset) exceeds expected total size \(expectedTotalSize)"
            )
        }

        let partURL = try partialURL(for: checked)
        lock.lock()
        defer { lock.unlock() }

        let currentSize: Int64
        if fm.fileExists(atPath: partURL.path) {
            let attrs = try fm.attributesOfItem(atPath: partURL.path)
            currentSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        } else {
            currentSize = 0
        }
        guard offset == currentSize else {
            throw SyncCoreError.dataIntegrity(
                code: "BLOB_OFFSET_MISMATCH",
                detail: "Expected contiguous offset \(currentSize), got \(offset) for \(checked)"
            )
        }

        if !fm.fileExists(atPath: partURL.path) {
            fm.createFile(atPath: partURL.path, contents: nil)
        }
        let fh = try FileHandle(forWritingTo: partURL)
        defer { try? fh.close() }
        try fh.seek(toOffset: UInt64(offset))
        try fh.write(contentsOf: data)
        return nextOffset
    }

    public func finalizePartial(_ sha256: String, expectedTotalSize: Int64) throws -> String {
        let checked = try validateSha256(sha256)
        let partURL = try partialURL(for: checked)
        let targetURL = try blobURL(for: checked)
        lock.lock()
        defer { lock.unlock() }

        if expectedTotalSize == 0 {
            let emptyDigest = sha256Hex(Data())
            guard utf8Equal(checked, emptyDigest) else {
                try? fm.removeItem(at: partURL)
                throw SyncCoreError.dataIntegrity(
                    code: "BLOB_HASH_MISMATCH",
                    detail: "Zero-byte blob hash mismatch for \(checked)"
                )
            }
            if !fm.fileExists(atPath: targetURL.path) {
                try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: targetURL, options: .atomic)
            }
            try? fm.removeItem(at: partURL)
            return checked
        }

        guard fm.fileExists(atPath: partURL.path) else {
            throw SyncCoreError.dataIntegrity(
                code: "BLOB_INCOMPLETE",
                detail: "Missing partial file for \(checked)"
            )
        }

        let attrs = try fm.attributesOfItem(atPath: partURL.path)
        let actualSize = (attrs[.size] as? NSNumber)?.int64Value ?? -1
        guard actualSize == expectedTotalSize else {
            try? fm.removeItem(at: partURL)
            throw SyncCoreError.dataIntegrity(
                code: "BLOB_SIZE_MISMATCH",
                detail: "Staged blob size \(actualSize) != expected \(expectedTotalSize) for \(checked)"
            )
        }

        // Stream hash verification in 64 KiB chunks so large videos never spike iOS memory.
        var hasher = SHA256()
        let fh = try FileHandle(forReadingFrom: partURL)
        defer { try? fh.close() }
        while true {
            guard let slice = try fh.read(upToCount: 65_536), !slice.isEmpty else { break }
            hasher.update(data: slice)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard utf8Equal(digest, checked) else {
            try? fm.removeItem(at: partURL)
            throw SyncCoreError.dataIntegrity(
                code: "BLOB_HASH_MISMATCH",
                detail: "Finalized blob SHA-256 mismatch: expected \(checked), got \(digest)"
            )
        }

        try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: targetURL.path) {
            try? fm.removeItem(at: partURL)
        } else {
            try fm.moveItem(at: partURL, to: targetURL)
        }
        return checked
    }

    public func abortPartial(_ sha256: String) throws {
        let url = try partialURL(for: sha256)
        lock.lock()
        defer { lock.unlock() }
        try? fm.removeItem(at: url)
    }
}
