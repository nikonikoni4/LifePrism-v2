import CryptoKit
import Foundation
import LifePrismShared

/// Content-addressed immutable SHA-256 local blob storage with resumable chunked staging.
public final class LocalBlobStore: SyncBlobStoreProtocol, @unchecked Sendable {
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
        return isRegularFile(at: url)
    }

    /// Pure read-only verification that a blob exists as a regular file, matches optional expected size,
    /// and passes streaming SHA-256 verification. Never mutates or deletes files on disk (CQS).
    public func hasVerified(_ sha256: String, expectedSize: Int64? = nil) throws -> Bool {
        let checked = try validateSha256(sha256)
        let url = try blobURL(for: checked)
        lock.lock()
        defer { lock.unlock() }
        return verifyRegularFileLocked(url, expectedSha: checked, expectedSize: expectedSize)
    }

    private func isRegularFile(at url: URL) -> Bool {
        guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
            return false
        }
        return vals.isRegularFile == true && vals.isSymbolicLink != true
    }

    private func verifyRegularFileLocked(_ url: URL, expectedSha: String, expectedSize: Int64?) -> Bool {
        guard isRegularFile(at: url) else { return false }
        if let expectedSize = expectedSize {
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let actualSize = (attrs[.size] as? NSNumber)?.int64Value,
                  actualSize == expectedSize
            else {
                return false
            }
        }
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data?
            do {
                chunk = try fh.read(upToCount: 65_536)
            } catch {
                return false
            }
            guard let slice = chunk, !slice.isEmpty else { break }
            hasher.update(data: slice)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return utf8Equal(digest, expectedSha)
    }

    private func commitTempFileAtomicallyLocked(tempURL: URL, targetURL: URL, expectedSha: String, expectedSize: Int64) throws {
        try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: targetURL.path) {
            if verifyRegularFileLocked(targetURL, expectedSha: expectedSha, expectedSize: expectedSize) {
                try? fm.removeItem(at: tempURL)
                return
            }
            _ = try fm.replaceItemAt(targetURL, withItemAt: tempURL)
            return
        }
        try fm.moveItem(at: tempURL, to: targetURL)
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
        let sizeBytes = Int64(data.count)
        let target = try blobURL(for: digest)
        lock.lock()
        defer { lock.unlock() }

        if verifyRegularFileLocked(target, expectedSha: digest, expectedSize: sizeBytes) {
            if let stalePart = try? partialURL(for: digest) {
                try? fm.removeItem(at: stalePart)
            }
            return (digest, sizeBytes)
        }
        let shardDir = target.deletingLastPathComponent()
        try fm.createDirectory(at: shardDir, withIntermediateDirectories: true)
        let tmp = shardDir.appendingPathComponent(".\(digest).\(UUID().uuidString).tmp")
        do {
            try data.write(to: tmp, options: .atomic)
            try commitTempFileAtomicallyLocked(
                tempURL: tmp,
                targetURL: target,
                expectedSha: digest,
                expectedSize: sizeBytes
            )
            if let stalePart = try? partialURL(for: digest) {
                try? fm.removeItem(at: stalePart)
            }
        } catch {
            try? fm.removeItem(at: tmp)
            throw SyncCoreError.storage(detail: "Failed to persist blob \(digest): \(error)")
        }
        return (digest, sizeBytes)
    }

    /// Stream an existing local regular file into content-addressed storage without loading it into memory.
    public func putFile(at sourceURL: URL, maxBytes: Int64? = nil) throws -> (sha256: String, sizeBytes: Int64) {
        guard isRegularFile(at: sourceURL) else {
            throw SyncCoreError.validation(code: "INVALID_BLOB_SOURCE", detail: "Source file is missing or not a regular file")
        }
        let tmp = partialDirURL.appendingPathComponent(".ingest.\(UUID().uuidString).tmp")
        var totalSize: Int64 = 0
        var hasher = SHA256()
        do {
            fm.createFile(atPath: tmp.path, contents: nil)
            let reader = try FileHandle(forReadingFrom: sourceURL)
            defer { try? reader.close() }
            let writer = try FileHandle(forWritingTo: tmp)
            defer { try? writer.close() }
            while true {
                guard let chunk = try reader.read(upToCount: 65_536), !chunk.isEmpty else { break }
                totalSize += Int64(chunk.count)
                if let limit = maxBytes, totalSize > limit {
                    throw SyncCoreError.validation(
                        code: "BLOB_TOO_LARGE",
                        detail: "Blob size \(totalSize) exceeds limit \(limit)"
                    )
                }
                hasher.update(data: chunk)
                try writer.write(contentsOf: chunk)
            }
            try writer.synchronize()
        } catch let err as SyncCoreError {
            try? fm.removeItem(at: tmp)
            throw err
        } catch {
            try? fm.removeItem(at: tmp)
            throw SyncCoreError.storage(detail: "Failed to ingest blob file: \(error)")
        }

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let target = try blobURL(for: digest)
        lock.lock()
        defer { lock.unlock() }
        do {
            try commitTempFileAtomicallyLocked(
                tempURL: tmp,
                targetURL: target,
                expectedSha: digest,
                expectedSize: totalSize
            )
            if let stalePart = try? partialURL(for: digest) {
                try? fm.removeItem(at: stalePart)
            }
            return (digest, totalSize)
        } catch {
            try? fm.removeItem(at: tmp)
            throw SyncCoreError.storage(detail: "Failed to commit ingested blob \(digest): \(error)")
        }
    }

    public func deleteBlob(_ sha256: String) {
        guard let url = try? blobURL(for: sha256) else { return }
        lock.lock()
        defer { lock.unlock() }
        try? fm.removeItem(at: url)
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

    public func readVerifiedChunk(
        _ sha256: String,
        offset: Int64,
        length: Int,
        expectedSize: Int64
    ) throws -> Data? {
        guard try hasVerified(sha256, expectedSize: expectedSize) else {
            return nil
        }
        return try readChunk(sha256, offset: offset, length: length)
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
        let (nextOffset, overflow) = offset.addingReportingOverflow(Int64(data.count))
        guard !overflow && nextOffset <= expectedTotalSize else {
            throw SyncCoreError.dataIntegrity(
                code: "BLOB_SIZE_MISMATCH",
                detail: "Chunk end exceeds expected total size \(expectedTotalSize)"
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

    /// Verify partial file size and streaming SHA-256 without committing (read-only pre-check).
    public func verifyPartial(_ sha256: String, expectedTotalSize: Int64) throws -> URL? {
        let checked = try validateSha256(sha256)
        let partURL = try partialURL(for: checked)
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
            return nil
        }
        guard fm.fileExists(atPath: partURL.path) else {
            throw SyncCoreError.dataIntegrity(
                code: "BLOB_INCOMPLETE",
                detail: "Missing partial file for \(checked)"
            )
        }
        guard verifyRegularFileLocked(partURL, expectedSha: checked, expectedSize: expectedTotalSize) else {
            try? fm.removeItem(at: partURL)
            throw SyncCoreError.dataIntegrity(
                code: "BLOB_HASH_MISMATCH",
                detail: "Partial blob failed size/SHA-256 verification for \(checked)"
            )
        }
        return partURL
    }

    /// Stream-verify an external staged plaintext file and install it atomically into this partition.
    public func installStagedFile(
        from stagedURL: URL,
        expectedSha256: String,
        expectedSize: Int64
    ) throws -> String {
        let checked = try validateSha256(expectedSha256)
        guard isRegularFile(at: stagedURL) else {
            throw SyncCoreError.validation(code: "INVALID_BLOB_SOURCE", detail: "Staged blob file missing or non-regular")
        }
        let targetURL = try blobURL(for: checked)
        let shardDir = targetURL.deletingLastPathComponent()
        try fm.createDirectory(at: shardDir, withIntermediateDirectories: true)
        let tmp = shardDir.appendingPathComponent(".\(checked).\(UUID().uuidString).tmp")
        var total: Int64 = 0
        var hasher = SHA256()
        do {
            fm.createFile(atPath: tmp.path, contents: nil)
            let reader = try FileHandle(forReadingFrom: stagedURL)
            defer { try? reader.close() }
            let writer = try FileHandle(forWritingTo: tmp)
            defer { try? writer.close() }
            while true {
                guard let slice = try reader.read(upToCount: 65_536), !slice.isEmpty else { break }
                total += Int64(slice.count)
                if total > expectedSize {
                    throw SyncCoreError.dataIntegrity(
                        code: "BLOB_SIZE_MISMATCH",
                        detail: "Staged file exceeds expected size \(expectedSize)"
                    )
                }
                hasher.update(data: slice)
                try writer.write(contentsOf: slice)
            }
            try writer.synchronize()
            guard total == expectedSize else {
                throw SyncCoreError.dataIntegrity(
                    code: "BLOB_SIZE_MISMATCH",
                    detail: "Staged file size \(total) != expected \(expectedSize)"
                )
            }
            let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard utf8Equal(digest, checked) else {
                throw SyncCoreError.dataIntegrity(
                    code: "BLOB_HASH_MISMATCH",
                    detail: "Staged file SHA-256 mismatch: expected \(checked), got \(digest)"
                )
            }
            lock.lock()
            defer { lock.unlock() }
            try commitTempFileAtomicallyLocked(
                tempURL: tmp,
                targetURL: targetURL,
                expectedSha: checked,
                expectedSize: expectedSize
            )
            return checked
        } catch let err as SyncCoreError {
            try? fm.removeItem(at: tmp)
            throw err
        } catch {
            try? fm.removeItem(at: tmp)
            throw SyncCoreError.storage(detail: "Failed to install staged blob \(checked): \(error)")
        }
    }

    public func finalizePartial(_ sha256: String, expectedTotalSize: Int64) throws -> String {
        try finalizePartial(sha256, expectedTotalSize: expectedTotalSize, commitPermitFactory: nil)
    }

    public func finalizePartial(
        _ sha256: String,
        expectedTotalSize: Int64,
        commitPermitFactory: (() throws -> (() -> Void))?
    ) throws -> String {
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
            let releasePermit = try commitPermitFactory?()
            defer { releasePermit?() }
            if !verifyRegularFileLocked(targetURL, expectedSha: checked, expectedSize: 0) {
                let shardDir = targetURL.deletingLastPathComponent()
                try fm.createDirectory(at: shardDir, withIntermediateDirectories: true)
                let tmp = shardDir.appendingPathComponent(".\(checked).\(UUID().uuidString).tmp")
                try Data().write(to: tmp, options: .atomic)
                try commitTempFileAtomicallyLocked(tempURL: tmp, targetURL: targetURL, expectedSha: checked, expectedSize: 0)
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

        let releasePermit = try commitPermitFactory?()
        defer { releasePermit?() }
        try commitTempFileAtomicallyLocked(
            tempURL: partURL,
            targetURL: targetURL,
            expectedSha: checked,
            expectedSize: expectedTotalSize
        )
        return checked
    }

    public func abortPartial(_ sha256: String) throws {
        let url = try partialURL(for: sha256)
        lock.lock()
        defer { lock.unlock() }
        try? fm.removeItem(at: url)
    }
}
