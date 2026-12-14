import Foundation

public protocol SyncTransportProtocol: Sendable {
    func hello() async throws -> SyncHello
    func pullChanges(
        clientInstanceId: String,
        sinceSeq: Int64,
        upperSeq: Int64?,
        maxBytes: Int?
    ) async throws -> SyncChangesPage
    func pushChanges(_ batch: SyncChangesBatch) async throws -> PushAck
    func missingBlobs(_ sha256List: [String]) async throws -> [String]
    func downloadBlobChunk(sha256: String, offset: Int64, length: Int) async throws -> BlobChunk?
    func blobUploadOffset(sha256: String) async throws -> Int64
    func uploadBlobChunk(sha256: String, offset: Int64, data: Data) async throws -> Int64
    func finalizeBlobUpload(sha256: String) async throws
}

/// Pure production validator for received pull pages against round cursor, upper_seq, and monotonic host floor.
/// Shared by `SyncEngine` and cross-language golden fixture tests.
public func validatePullPageInContext(
    _ page: SyncChangesPage,
    peerId: String,
    sinceSeq: Int64,
    expectedUpperSeq: Int64?,
    observedHostSeqFloor: Int64 = 0
) throws -> Int64 {
    let pullBatch = page.batch
    guard utf8Equal(pullBatch.fromInstanceId, peerId) else {
        throw SyncCoreError.conflict(
            code: "PEER_EPOCH_CHANGED",
            detail: "Host instance_id changed mid-sync: expected \(peerId), got \(pullBatch.fromInstanceId)"
        )
    }
    guard pullBatch.maxSeq >= sinceSeq else {
        throw SyncCoreError.conflict(
            code: "PEER_SEQ_REGRESSED",
            detail: "Host pull max_seq (\(pullBatch.maxSeq)) regressed below \(sinceSeq)"
        )
    }
    guard page.currentSeq >= observedHostSeqFloor else {
        throw SyncCoreError.conflict(
            code: "PEER_SEQ_REGRESSED",
            detail: "Host current_seq (\(page.currentSeq)) regressed below observed floor (\(observedHostSeqFloor))"
        )
    }
    let settledUpper: Int64
    if let fixedUpper = expectedUpperSeq {
        guard page.upperSeq == fixedUpper else {
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_PAGE",
                detail: "Host changed upper_seq mid-round from \(fixedUpper) to \(page.upperSeq)"
            )
        }
        settledUpper = fixedUpper
    } else {
        guard page.upperSeq >= sinceSeq else {
            throw SyncCoreError.conflict(
                code: "PEER_SEQ_REGRESSED",
                detail: "Host upper_seq (\(page.upperSeq)) regressed below \(sinceSeq)"
            )
        }
        settledUpper = page.upperSeq
    }

    var seenSeqs = Set<Int64>()
    var maxRowSeq: Int64 = -1
    for rows in pullBatch.tables.values {
        for row in rows {
            guard row.syncSeq > sinceSeq && row.syncSeq <= pullBatch.maxSeq else {
                throw SyncCoreError.validation(
                    code: "INVALID_SYNC_PAGE",
                    detail: "Host returned row (\(row.table), \(row.pk)) with out-of-range sync_seq=\(row.syncSeq) for window (\(sinceSeq), \(pullBatch.maxSeq)]"
                )
            }
            guard seenSeqs.insert(row.syncSeq).inserted else {
                throw SyncCoreError.validation(
                    code: "INVALID_SYNC_PAGE",
                    detail: "Host returned duplicate global sync_seq=\(row.syncSeq) in pull page"
                )
            }
            if row.syncSeq > maxRowSeq {
                maxRowSeq = row.syncSeq
            }
        }
    }

    if page.hasMore {
        guard pullBatch.rowCount > 0 && pullBatch.maxSeq > sinceSeq else {
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_PAGE",
                detail: "Host returned has_more=true without forward progress (since_seq=\(sinceSeq), max_seq=\(pullBatch.maxSeq), rows=\(pullBatch.rowCount))"
            )
        }
        guard maxRowSeq == pullBatch.maxSeq else {
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_PAGE",
                detail: "Host intermediate pull page max_seq (\(pullBatch.maxSeq)) != max row sync_seq (\(maxRowSeq))"
            )
        }
        guard pullBatch.maxSeq < settledUpper else {
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_PAGE",
                detail: "Host intermediate pull page (has_more=true) must have max_seq (\(pullBatch.maxSeq)) < upper_seq (\(settledUpper))"
            )
        }
    } else {
        guard pullBatch.maxSeq == settledUpper else {
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_PAGE",
                detail: "Final pull page max_seq (\(pullBatch.maxSeq)) != upper_seq (\(settledUpper))"
            )
        }
    }

    return settledUpper
}

/// Pure production validator for `PushAck` bounds and monotonic host sequence floor.
/// Returns `true` if the ack requires another pull round (`needRepull`).
public func validatePushAck(
    _ ack: PushAck,
    peerId: String,
    prevPushedSeq: Int64,
    sentMaxSeq: Int64,
    hostSeqFloor: Int64
) throws -> Bool {
    guard utf8Equal(ack.hostInstanceId, peerId) else {
        throw SyncCoreError.conflict(
            code: "PEER_EPOCH_CHANGED",
            detail: "Host instance_id changed during push"
        )
    }
    guard ack.ackedClientSeq <= sentMaxSeq else {
        throw SyncCoreError.validation(
            code: "INVALID_PUSH_ACK",
            detail: "Host acknowledged future seq \(ack.ackedClientSeq) > \(sentMaxSeq)"
        )
    }
    guard ack.ackedClientSeq == sentMaxSeq else {
        throw SyncCoreError.validation(
            code: "INVALID_PUSH_ACK",
            detail: "Host partially acknowledged client seq \(ack.ackedClientSeq) < sent \(sentMaxSeq)"
        )
    }
    guard ack.ackedClientSeq > prevPushedSeq else {
        throw SyncCoreError.validation(
            code: "INVALID_PUSH_ACK",
            detail: "Host failed to advance acked_client_seq past \(prevPushedSeq)"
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
    guard ack.hostCurrentSeq >= expectedHostSeq else {
        throw SyncCoreError.validation(
            code: "INVALID_PUSH_ACK",
            detail: "Host host_current_seq (\(ack.hostCurrentSeq)) < expected floor + mutated (\(expectedHostSeq))"
        )
    }
    return ack.requiresRepull || ack.hostCurrentSeq > expectedHostSeq
}

/// iOS initiator-side bidirectional sync engine aligned 1:1 with Windows `SyncEngine` (Protocol v2).
public actor SyncEngine {
    private let store: SqliteSyncStore
    private let maxBlobBytes: Int64
    private let blobChunkBytes: Int
    private let maxChunkBytes: Int
    private let maxClockSkewSeconds: Int64?
    private let pullPageMaxBytes: Int
    private let pushBatchMaxBytes: Int
    private let maxPullPagesPerRound: Int
    private let maxPushPagesPerRound: Int
    private let hardPayloadLimitBytes: Int
    private var isRunning: Bool = false

    public init(
        store: SqliteSyncStore,
        maxBlobBytes: Int64 = SyncProtocolConstants.defaultMaxBlobBytes,
        blobChunkBytes: Int = SyncProtocolConstants.defaultBlobChunkBytes,
        maxChunkBytes: Int = SyncProtocolConstants.maxBlobChunkBytes,
        maxClockSkewSeconds: Int64? = SyncProtocolConstants.defaultMaxClockSkewSeconds,
        pullPageMaxBytes: Int = SyncProtocolConstants.defaultChangesPageBytes,
        pushBatchMaxBytes: Int = SyncProtocolConstants.defaultPushBatchMaxBytes,
        maxPullPagesPerRound: Int = SyncProtocolConstants.maxPullPagesPerRound,
        maxPushPagesPerRound: Int = SyncProtocolConstants.maxPushPagesPerRound,
        hardPayloadLimitBytes: Int = SyncProtocolConstants.maxChangesPayloadBytes
    ) {
        self.store = store
        self.maxBlobBytes = maxBlobBytes
        self.blobChunkBytes = min(max(blobChunkBytes, 1), maxChunkBytes)
        self.maxChunkBytes = maxChunkBytes
        self.maxClockSkewSeconds = maxClockSkewSeconds
        self.pullPageMaxBytes = max(pullPageMaxBytes, 512)
        self.pushBatchMaxBytes = max(pushBatchMaxBytes, 512)
        self.maxPullPagesPerRound = max(maxPullPagesPerRound, 1)
        self.maxPushPagesPerRound = max(maxPushPagesPerRound, 1)
        self.hardPayloadLimitBytes = max(hardPayloadLimitBytes, 1024)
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
                detail: "Unsupported peer protocol_version=\(peerHello.protocolVersion) (local requires v\(SyncProtocolConstants.protocolVersion)); please upgrade both Windows and iOS clients to compatible versions"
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
        var pullPages = 0
        var pushPages = 0
        var pulledRows = 0
        var localMutated = 0
        var pushedRows = 0
        var remoteMutated = 0
        var converged = false
        var stopReason: SyncStopReason = .roundLimit
        var observedHostSeqFloor: Int64 = peerHello.currentSyncSeq

        for _ in 0..<maxRounds {
            rounds += 1
            var roundUpperSeq: Int64? = nil
            var pullFinished = false

            for _ in 0..<maxPullPagesPerRound {
                let cursor = try store.getCursor(peerInstanceId: peerId)
                log("Round \(rounds): pull page since_seq=\(cursor.lastPulledSeq), upper_seq=\(roundUpperSeq.map(String.init) ?? "auto")")
                let page = try await transport.pullChanges(
                    clientInstanceId: store.instanceId,
                    sinceSeq: cursor.lastPulledSeq,
                    upperSeq: roundUpperSeq,
                    maxBytes: pullPageMaxBytes
                )
                roundUpperSeq = try validatePullPageInContext(
                    page,
                    peerId: peerId,
                    sinceSeq: cursor.lastPulledSeq,
                    expectedUpperSeq: roundUpperSeq,
                    observedHostSeqFloor: observedHostSeqFloor
                )
                let pullBatch = page.batch
                pullPages += 1
                pulledRows += pullBatch.rowCount
                observedHostSeqFloor = page.currentSeq
                let applyRes = try store.applyBatch(pullBatch, advancePullCursor: true)
                localMutated += applyRes.mutated
                log("Round \(rounds): pull page #\(pullPages) rows=\(pullBatch.rowCount), max_seq=\(pullBatch.maxSeq)/\(page.upperSeq), has_more=\(page.hasMore), local_mutated=\(applyRes.mutated)")

                if !page.hasMore {
                    pullFinished = true
                    break
                }
            }

            guard pullFinished, let settledUpperSeq = roundUpperSeq else {
                converged = false
                stopReason = .pullPageLimit
                log("Round \(rounds): reached maxPullPagesPerRound (\(maxPullPagesPerRound)); progress saved, resume on next sync")
                break
            }

            var needRepull = observedHostSeqFloor > settledUpperSeq
            var hostSeqFloor = observedHostSeqFloor
            let localUpperSeq = try store.currentSyncSeq()
            var pushFinished = false

            for _ in 0..<maxPushPagesPerRound {
                let pushCursor = try store.getCursor(peerInstanceId: peerId)
                let pushPage = try store.getChangesPage(
                    sinceSeq: pushCursor.lastPushedSeq,
                    targetPeerId: peerId,
                    upperSeq: localUpperSeq,
                    maxBytes: pushBatchMaxBytes,
                    hardLimitBytes: hardPayloadLimitBytes,
                    forPush: true
                )
                let pushBatch = pushPage.batch
                if pushBatch.rowCount == 0 {
                    if pushBatch.maxSeq > pushCursor.lastPushedSeq {
                        try store.advancePushedSeq(peerInstanceId: peerId, seq: pushBatch.maxSeq)
                    }
                    pushFinished = true
                    break
                }

                pushPages += 1
                pushedRows += pushBatch.rowCount
                log("Round \(rounds): pushing page #\(pushPages) rows=\(pushBatch.rowCount) (seq \(pushCursor.lastPushedSeq)->\(pushBatch.maxSeq)/\(localUpperSeq))")
                let ack = try await transport.pushChanges(pushBatch)
                let ackNeedsRepull = try validatePushAck(
                    ack,
                    peerId: peerId,
                    prevPushedSeq: pushCursor.lastPushedSeq,
                    sentMaxSeq: pushBatch.maxSeq,
                    hostSeqFloor: hostSeqFloor
                )

                // All ACK checks passed: now safely advance pushed cursor (NEVER advance last_pulled_seq from PushAck).
                remoteMutated += Int(ack.mutated)
                try store.advancePushedSeq(peerInstanceId: peerId, seq: ack.ackedClientSeq)
                hostSeqFloor = ack.hostCurrentSeq
                observedHostSeqFloor = ack.hostCurrentSeq

                if ackNeedsRepull {
                    needRepull = true
                }
                if !pushPage.hasMore {
                    pushFinished = true
                    break
                }
            }

            if !pushFinished {
                converged = false
                stopReason = .pushPageLimit
                log("Round \(rounds): reached maxPushPagesPerRound (\(maxPushPagesPerRound)); progress saved, resume on next sync")
                break
            }

            if try store.currentSyncSeq() > localUpperSeq {
                needRepull = true
            }

            if needRepull {
                log("Round \(rounds): host or local reported concurrent writes/merges, pulling again")
                converged = false
                stopReason = .roundLimit
                continue
            }
            converged = true
            stopReason = .converged
            break
        }

        let runBlobs = syncBlobs && stopReason != .pullPageLimit && stopReason != .pushPageLimit
        let blobSummary = runBlobs ? try await syncBlobsLocked(transport: transport, onLog: log) : BlobSyncSummary()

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
            pullPages: pullPages,
            pushPages: pushPages,
            stopReason: stopReason,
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
