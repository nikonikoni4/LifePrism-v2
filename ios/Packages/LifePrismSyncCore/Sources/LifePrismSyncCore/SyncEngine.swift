import Foundation

public protocol SyncTransportProtocol: Sendable {
    func hello() async throws -> SyncHello
    func pullChanges(clientInstanceId: String, sinceSeq: Int64) async throws -> SyncChangesBatch
    func pushChanges(_ batch: SyncChangesBatch) async throws -> PushAck
    func missingBlobs(_ sha256List: [String]) async throws -> [String]
    func downloadBlobChunk(sha256: String, offset: Int64, length: Int) async throws -> BlobChunk?
    func blobUploadOffset(sha256: String) async throws -> Int64
    func uploadBlobChunk(sha256: String, offset: Int64, data: Data) async throws -> Int64
    func finalizeBlobUpload(sha256: String) async throws
}

/// iOS initiator-side bidirectional sync engine aligned 1:1 with Windows `SyncEngine`.
public actor SyncEngine {
    private let store: SqliteSyncStore
    private let maxBlobBytes: Int64
    private let blobChunkBytes: Int
    private let maxChunkBytes: Int
    private let maxClockSkewSeconds: Int64?
    private let pushBatchMaxBytes: Int
    private var isRunning: Bool = false

    public init(
        store: SqliteSyncStore,
        maxBlobBytes: Int64 = SyncProtocolConstants.defaultMaxBlobBytes,
        blobChunkBytes: Int = SyncProtocolConstants.defaultBlobChunkBytes,
        maxChunkBytes: Int = SyncProtocolConstants.maxBlobChunkBytes,
        maxClockSkewSeconds: Int64? = SyncProtocolConstants.defaultMaxClockSkewSeconds,
        pushBatchMaxBytes: Int = SyncProtocolConstants.defaultPushBatchMaxBytes
    ) {
        self.store = store
        self.maxBlobBytes = maxBlobBytes
        self.blobChunkBytes = min(max(blobChunkBytes, 1), maxChunkBytes)
        self.maxChunkBytes = maxChunkBytes
        self.maxClockSkewSeconds = maxClockSkewSeconds
        self.pushBatchMaxBytes = max(pushBatchMaxBytes, 512)
    }

    public func syncWith(
        transport: any SyncTransportProtocol,
        expectedPeerInstanceId: String? = nil,
        maxRounds: Int = 3,
        syncBlobs: Bool = true,
        onLog: (@Sendable (String) -> Void)? = nil
    ) async throws -> SyncSummary {
        guard !isRunning else {
            throw SyncCoreError.conflict(
                code: "SYNC_IN_PROGRESS",
                detail: "Another sync operation is already running on this SyncEngine"
            )
        }
        guard maxRounds >= 1 && maxRounds <= SyncProtocolConstants.maxSyncRounds else {
            throw SyncCoreError.validation(
                code: "INVALID_MAX_ROUNDS",
                detail: "maxRounds must be in 1...\(SyncProtocolConstants.maxSyncRounds)"
            )
        }
        isRunning = true
        defer { isRunning = false }

        let log = onLog ?? { _ in }
        log("Handshake: GET /sync/v1/hello")
        let peerHello = try await transport.hello()
        guard peerHello.protocolVersion == SyncProtocolConstants.protocolVersion else {
            throw SyncCoreError.validation(
                code: "UNSUPPORTED_SYNC_PROTOCOL",
                detail: "Unsupported peer protocol_version=\(peerHello.protocolVersion)"
            )
        }
        guard !utf8Equal(peerHello.instanceId, store.instanceId) else {
            throw SyncCoreError.validation(code: "SELF_SYNC_FORBIDDEN", detail: "Cannot sync a node with itself")
        }
        if let expectedPeer = expectedPeerInstanceId, !utf8Equal(peerHello.instanceId, expectedPeer) {
            throw SyncCoreError.conflict(
                code: "PEER_INSTANCE_MISMATCH",
                detail: "Connected host instance_id '\(peerHello.instanceId)' does not match paired host '\(expectedPeer)'"
            )
        }

        if let skewLimit = maxClockSkewSeconds {
            let localNow = formatUtcMicros(store.db.clock.nowUtcMicros())
            if try utcAbsDiffExceeds(localNow, peerHello.serverTimeUtc, maxSeconds: skewLimit) {
                throw SyncCoreError.conflict(
                    code: "CLOCK_SKEW_TOO_LARGE",
                    detail: "Clock skew between local (\(localNow)) and host (\(peerHello.serverTimeUtc)) exceeds \(skewLimit)s"
                )
            }
        }

        let localTables = Set(store.registeredTables)
        let peerTables = Set(peerHello.registeredTables)
        guard localTables == peerTables else {
            throw SyncCoreError.conflict(
                code: "SYNC_TABLES_MISMATCH",
                detail: "Sync table schema mismatch: local=\(localTables.sorted()) vs host=\(peerTables.sorted())"
            )
        }

        let peerId = peerHello.instanceId
        let initialCursor = try store.getCursor(peerInstanceId: peerId)
        guard peerHello.currentSyncSeq >= initialCursor.lastPulledSeq else {
            throw SyncCoreError.conflict(
                code: "PEER_SEQ_REGRESSED",
                detail: "Host \(peerId) sync_seq regressed from \(initialCursor.lastPulledSeq) to \(peerHello.currentSyncSeq)"
            )
        }

        log("Handshake OK: host=\(peerId), host_seq=\(peerHello.currentSyncSeq), cursor=(pull:\(initialCursor.lastPulledSeq), push:\(initialCursor.lastPushedSeq))")

        var rounds = 0
        var pulledRows = 0
        var localMutated = 0
        var pushedRows = 0
        var remoteMutated = 0
        var converged = false

        for _ in 0..<maxRounds {
            rounds += 1
            let cursor = try store.getCursor(peerInstanceId: peerId)
            log("Round \(rounds): pull since_seq=\(cursor.lastPulledSeq)")
            let pullBatch = try await transport.pullChanges(
                clientInstanceId: store.instanceId,
                sinceSeq: cursor.lastPulledSeq
            )
            guard utf8Equal(pullBatch.fromInstanceId, peerId) else {
                throw SyncCoreError.conflict(
                    code: "PEER_EPOCH_CHANGED",
                    detail: "Host instance_id changed mid-sync: expected \(peerId), got \(pullBatch.fromInstanceId)"
                )
            }
            guard pullBatch.maxSeq >= cursor.lastPulledSeq else {
                throw SyncCoreError.conflict(
                    code: "PEER_SEQ_REGRESSED",
                    detail: "Host pull max_seq (\(pullBatch.maxSeq)) regressed below \(cursor.lastPulledSeq)"
                )
            }

            pulledRows += pullBatch.rowCount
            let applyRes = try store.applyBatch(pullBatch, advancePullCursor: true)
            localMutated += applyRes.mutated
            log("Round \(rounds): pulled=\(pullBatch.rowCount) rows, local_mutated=\(applyRes.mutated)")

            var needRepull = false
            var hostSeqFloor = pullBatch.maxSeq
            let localSeqTarget = try store.currentSyncSeq()

            while true {
                let pushCursor = try store.getCursor(peerInstanceId: peerId)
                let pushBatch = try store.getChangesSince(
                    sinceSeq: pushCursor.lastPushedSeq,
                    targetPeerId: peerId,
                    maxBytes: pushBatchMaxBytes
                )
                if pushBatch.rowCount == 0 {
                    if pushBatch.maxSeq > pushCursor.lastPushedSeq {
                        try store.advancePushedSeq(peerInstanceId: peerId, seq: pushBatch.maxSeq)
                    }
                    break
                }

                pushedRows += pushBatch.rowCount
                log("Round \(rounds): pushing \(pushBatch.rowCount) rows (seq \(pushCursor.lastPushedSeq)->\(pushBatch.maxSeq))")
                let ack = try await transport.pushChanges(pushBatch)
                guard utf8Equal(ack.hostInstanceId, peerId) else {
                    throw SyncCoreError.conflict(
                        code: "PEER_EPOCH_CHANGED",
                        detail: "Host instance_id changed during push"
                    )
                }
                guard ack.ackedClientSeq <= pushBatch.maxSeq else {
                    throw SyncCoreError.validation(
                        code: "INVALID_PUSH_ACK",
                        detail: "Host acknowledged future seq \(ack.ackedClientSeq) > \(pushBatch.maxSeq)"
                    )
                }
                guard ack.hostCurrentSeq >= hostSeqFloor else {
                    throw SyncCoreError.conflict(
                        code: "PEER_SEQ_REGRESSED",
                        detail: "Host seq regressed during push"
                    )
                }
                let (expectedHostSeq, seqOverflow) = hostSeqFloor.addingReportingOverflow(ack.mutated)
                guard !seqOverflow else {
                    throw SyncCoreError.validation(
                        code: "INVALID_PUSH_ACK",
                        detail: "Host seq arithmetic overflow in PushAck"
                    )
                }

                // All ACK checks passed: now safely advance pushed cursor (NEVER advance last_pulled_seq from PushAck).
                remoteMutated += Int(ack.mutated)
                try store.advancePushedSeq(peerInstanceId: peerId, seq: ack.ackedClientSeq)
                hostSeqFloor = ack.hostCurrentSeq

                if ack.requiresRepull || ack.hostCurrentSeq > expectedHostSeq {
                    needRepull = true
                }
                if ack.ackedClientSeq <= pushCursor.lastPushedSeq {
                    throw SyncCoreError.validation(
                        code: "INVALID_PUSH_ACK",
                        detail: "Host failed to advance acked_client_seq past \(pushCursor.lastPushedSeq)"
                    )
                }
                if pushBatch.maxSeq >= localSeqTarget {
                    break
                }
            }

            if needRepull {
                log("Round \(rounds): host reported concurrent merges/writes, pulling again")
                converged = false
                continue
            }
            converged = true
            break
        }

        let blobSummary = syncBlobs ? try await syncBlobsLocked(transport: transport, onLog: log) : BlobSyncSummary()

        return SyncSummary(
            peerInstanceId: peerId,
            rounds: rounds,
            pulledRows: pulledRows,
            localMutated: localMutated,
            pushedRows: pushedRows,
            remoteMutated: remoteMutated,
            blobsDownloaded: blobSummary.blobsDownloaded,
            blobsUploaded: blobSummary.blobsUploaded,
            bytesDownloaded: blobSummary.bytesDownloaded,
            bytesUploaded: blobSummary.bytesUploaded,
            blobsSkippedMissing: blobSummary.blobsSkippedMissing,
            converged: converged
        )
    }

    public func syncBlobsWith(
        transport: any SyncTransportProtocol,
        onLog: (@Sendable (String) -> Void)? = nil
    ) async throws -> BlobSyncSummary {
        guard !isRunning else {
            throw SyncCoreError.conflict(
                code: "SYNC_IN_PROGRESS",
                detail: "Another sync operation is already running on this SyncEngine"
            )
        }
        isRunning = true
        defer { isRunning = false }
        return try await syncBlobsLocked(transport: transport, onLog: onLog ?? { _ in })
    }

    private func syncBlobsLocked(
        transport: any SyncTransportProtocol,
        onLog log: @Sendable (String) -> Void
    ) async throws -> BlobSyncSummary {
        let activeSizes = try store.activeBlobSizes()
        let activeHashes = activeSizes.keys.sorted { utf8LessThan($0, $1) }

        var needed: [(sha: String, expectedSize: Int64)] = []
        for sha in activeHashes {
            let expectedSize = try resolveExpectedBlobSize(sha: sha, sizes: activeSizes[sha] ?? [])
            if !(try store.blobs.hasVerified(sha, expectedSize: expectedSize)) {
                needed.append((sha: sha, expectedSize: expectedSize))
            }
        }

        var blobsDownloaded = 0
        var blobsSkippedMissing = 0
        var bytesDownloaded: Int64 = 0
        for item in needed {
            log("Downloading blob \(item.sha.prefix(12))... (\(item.expectedSize) bytes)")
            let (completed, count) = try await downloadBlobResumable(
                transport: transport,
                sha256: item.sha,
                expectedSize: item.expectedSize
            )
            bytesDownloaded += count
            if completed {
                blobsDownloaded += 1
            } else {
                blobsSkippedMissing += 1
                log("Blob \(item.sha.prefix(12))... not yet available on host (404)")
            }
        }

        var localPresent: [String] = []
        for sha in activeHashes {
            let expectedSize = try resolveExpectedBlobSize(sha: sha, sizes: activeSizes[sha] ?? [])
            if try store.blobs.hasVerified(sha, expectedSize: expectedSize) {
                localPresent.append(sha)
            }
        }
        let offered = Set(localPresent)
        var rawMissing: [String] = []
        let missingBatchLimit = 10_000
        var idx = 0
        while idx < localPresent.count {
            let end = min(idx + missingBatchLimit, localPresent.count)
            let batch = Array(localPresent[idx..<end])
            rawMissing.append(contentsOf: try await transport.missingBlobs(batch))
            idx = end
        }
        var validatedMissing = Set<String>()
        for raw in rawMissing {
            let checked = try validateSha256(raw)
            guard offered.contains(checked) else {
                throw SyncCoreError.validation(
                    code: "UNREQUESTED_BLOB",
                    detail: "Host requested unoffered blob \(checked)"
                )
            }
            validatedMissing.insert(checked)
        }

        var blobsUploaded = 0
        var bytesUploaded: Int64 = 0
        for sha in validatedMissing.sorted(by: utf8LessThan) {
            let expectedSize = try resolveExpectedBlobSize(sha: sha, sizes: activeSizes[sha] ?? [])
            log("Uploading blob \(sha.prefix(12))... (\(expectedSize) bytes)")
            let (completed, count) = try await uploadBlobResumable(
                transport: transport,
                sha256: sha,
                expectedSize: expectedSize
            )
            bytesUploaded += count
            if completed { blobsUploaded += 1 }
        }

        return BlobSyncSummary(
            blobsDownloaded: blobsDownloaded,
            blobsUploaded: blobsUploaded,
            bytesDownloaded: bytesDownloaded,
            bytesUploaded: bytesUploaded,
            blobsSkippedMissing: blobsSkippedMissing
        )
    }

    private func resolveExpectedBlobSize(sha: String, sizes: Set<Int64>) throws -> Int64 {
        guard sizes.count == 1, let expected = sizes.first else {
            throw SyncCoreError.dataIntegrity(
                code: "BLOB_SIZE_MISMATCH",
                detail: "Blob \(sha) has conflicting active metadata sizes: \(sizes.sorted())"
            )
        }
        guard expected <= maxBlobBytes else {
            throw SyncCoreError.validation(
                code: "BLOB_TOO_LARGE",
                detail: "Blob \(sha) size \(expected) exceeds limit \(maxBlobBytes)"
            )
        }
        return expected
    }

    private func downloadBlobResumable(
        transport: any SyncTransportProtocol,
        sha256: String,
        expectedSize: Int64
    ) async throws -> (Bool, Int64) {
        var offset = try store.blobs.partialSize(sha256)
        if offset > expectedSize {
            try store.blobs.abortPartial(sha256)
            offset = 0
        }

        var totalBytes: Int64 = 0
        if expectedSize == 0 {
            guard let chunk = try await transport.downloadBlobChunk(
                sha256: sha256,
                offset: 0,
                length: blobChunkBytes
            ) else {
                return (false, 0)
            }
            guard utf8Equal(chunk.sha256, sha256), chunk.offset == 0, chunk.totalSize == 0, chunk.data.isEmpty, chunk.eof else {
                try store.blobs.abortPartial(sha256)
                throw SyncCoreError.dataIntegrity(
                    code: "BLOB_SIZE_MISMATCH",
                    detail: "Host sent invalid empty-blob chunk for \(sha256)"
                )
            }
            _ = try store.blobs.finalizePartial(sha256, expectedTotalSize: 0)
            return (true, 0)
        }

        while offset < expectedSize {
            guard let chunk = try await transport.downloadBlobChunk(
                sha256: sha256,
                offset: offset,
                length: blobChunkBytes
            ) else {
                return (false, totalBytes)
            }
            guard utf8Equal(chunk.sha256, sha256),
                  chunk.offset == offset,
                  chunk.totalSize == expectedSize,
                  !chunk.data.isEmpty,
                  chunk.data.count <= maxChunkBytes
            else {
                try store.blobs.abortPartial(sha256)
                throw SyncCoreError.dataIntegrity(
                    code: "BLOB_CHUNK_INVALID",
                    detail: "Invalid chunk for \(sha256) at offset \(offset)"
                )
            }
            do {
                let newOffset = try store.blobs.writeChunk(
                    sha256,
                    offset: offset,
                    data: chunk.data,
                    expectedTotalSize: expectedSize
                )
                totalBytes += Int64(chunk.data.count)
                offset = newOffset
            } catch {
                try? store.blobs.abortPartial(sha256)
                throw error
            }
            if chunk.eof && offset != expectedSize {
                try store.blobs.abortPartial(sha256)
                throw SyncCoreError.dataIntegrity(
                    code: "BLOB_SIZE_MISMATCH",
                    detail: "Premature EOF for blob \(sha256): \(offset) != \(expectedSize)"
                )
            }
            if offset == expectedSize && !chunk.eof {
                try store.blobs.abortPartial(sha256)
                throw SyncCoreError.dataIntegrity(
                    code: "BLOB_SIZE_MISMATCH",
                    detail: "Missing EOF marker on final chunk for blob \(sha256)"
                )
            }
        }

        _ = try store.blobs.finalizePartial(sha256, expectedTotalSize: expectedSize)
        return (true, totalBytes)
    }

    private func uploadBlobResumable(
        transport: any SyncTransportProtocol,
        sha256: String,
        expectedSize: Int64
    ) async throws -> (Bool, Int64) {
        guard let actualSize = try store.blobs.statSize(sha256) else {
            return (false, 0)
        }
        guard actualSize == expectedSize else {
            throw SyncCoreError.dataIntegrity(
                code: "BLOB_SIZE_MISMATCH",
                detail: "Local blob \(sha256) size \(actualSize) != metadata \(expectedSize)"
            )
        }

        var remoteOffset = try await transport.blobUploadOffset(sha256: sha256)
        guard remoteOffset >= 0 && remoteOffset <= expectedSize else {
            throw SyncCoreError.dataIntegrity(
                code: "BLOB_OFFSET_OUT_OF_RANGE",
                detail: "Host returned invalid upload offset \(remoteOffset) for \(sha256)"
            )
        }

        var bytesUploaded: Int64 = 0
        while remoteOffset < expectedSize {
            guard let chunkData = try store.blobs.readChunk(
                sha256,
                offset: remoteOffset,
                length: blobChunkBytes
            ), !chunkData.isEmpty else {
                throw SyncCoreError.dataIntegrity(
                    code: "BLOB_SIZE_MISMATCH",
                    detail: "Local blob \(sha256) truncated during upload at offset \(remoteOffset)"
                )
            }
            let ackedOffset = try await transport.uploadBlobChunk(
                sha256: sha256,
                offset: remoteOffset,
                data: chunkData
            )
            let expectedNext = remoteOffset + Int64(chunkData.count)
            guard ackedOffset == expectedNext else {
                throw SyncCoreError.dataIntegrity(
                    code: "BLOB_OFFSET_MISMATCH",
                    detail: "Host acked offset \(ackedOffset) != expected \(expectedNext)"
                )
            }
            bytesUploaded += Int64(chunkData.count)
            remoteOffset = ackedOffset
        }

        try await transport.finalizeBlobUpload(sha256: sha256)
        return (true, bytesUploaded)
    }
}
