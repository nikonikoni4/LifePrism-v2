import Foundation
import LifePrismInfra
import LifePrismShared

/// OCP table-agnostic sync store orchestrating registered `SqliteSyncTableAdapterProtocol`s,
/// `SqliteBlobReferenceProviderProtocol`s, and post-commit hooks without importing any business context.
public final class SqliteSyncStore: @unchecked Sendable {
    public let db: SqliteDatabase
    public let blobs: any SyncBlobStoreProtocol

    public let orderedAdapters: [any SqliteSyncTableAdapterProtocol]
    public let registeredTables: [String]
    private let adaptersByTable: [String: any SqliteSyncTableAdapterProtocol]
    private let blobProviders: [any SqliteBlobReferenceProviderProtocol]
    private let postHooks: [any SqliteSyncPostHookProtocol]

    /// Diagnostics metric: rows read from SQLite cursors during the most recent `getChangesPage` call.
    public private(set) var lastPageRowsFetchedFromDB: Int = 0

    public var instanceId: String { db.instanceId }

    public init(
        db: SqliteDatabase,
        blobs: any SyncBlobStoreProtocol,
        adapters: [any SqliteSyncTableAdapterProtocol],
        blobProviders: [any SqliteBlobReferenceProviderProtocol] = [],
        postHooks: [any SqliteSyncPostHookProtocol] = []
    ) throws {
        var map: [String: any SqliteSyncTableAdapterProtocol] = [:]
        for adapter in adapters {
            let name = try requireIdentifier(adapter.tableName, label: "SyncTableAdapter tableName")
            guard map[name] == nil else {
                throw SyncCoreError.validation(
                    code: "DUPLICATE_SYNC_ADAPTER",
                    detail: "Duplicate SyncTableAdapter registered for table '\(name)'"
                )
            }
            map[name] = adapter
        }
        self.db = db
        self.blobs = blobs
        self.adaptersByTable = map
        self.orderedAdapters = adapters.sorted { lhs, rhs in
            if lhs.applyOrder != rhs.applyOrder {
                return lhs.applyOrder < rhs.applyOrder
            }
            return utf8LessThan(lhs.tableName, rhs.tableName)
        }
        self.registeredTables = map.keys.sorted { utf8LessThan($0, $1) }
        self.blobProviders = blobProviders
        self.postHooks = postHooks
    }

    public func currentSyncSeq() throws -> Int64 {
        try db.currentSyncSeq()
    }

    public func getCursor(peerInstanceId: String) throws -> SyncCursor {
        let checkedPeer = try requireIdentifier(peerInstanceId, label: "peer_instance_id")
        return try db.inRead {
            try db.queryOne(
                "SELECT peer_instance_id, last_pulled_seq, last_pushed_seq, last_synced_at FROM sync_peer_cursors WHERE peer_instance_id = ?",
                params: [.text(checkedPeer)]
            ) { stmt in
                SyncCursor(
                    peerInstanceId: stmt.text(0),
                    lastPulledSeq: stmt.int64(1),
                    lastPushedSeq: stmt.int64(2),
                    lastSyncedAt: stmt.optionalText(3)
                )
            } ?? SyncCursor(peerInstanceId: checkedPeer)
        }
    }

    public func advancePushedSeq(peerInstanceId: String, seq: Int64) throws {
        let checkedPeer = try requireIdentifier(peerInstanceId, label: "peer_instance_id")
        guard seq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_SEQ", detail: "seq must be >= 0")
        }
        try db.inTransaction {
            let nowTs = formatUtcMicros(db.clock.nowUtcMicros())
            try db.execute(
                """
                INSERT INTO sync_peer_cursors(peer_instance_id, last_pulled_seq, last_pushed_seq, last_synced_at)
                VALUES (?, 0, ?, ?)
                ON CONFLICT(peer_instance_id) DO UPDATE SET
                    last_pushed_seq = MAX(last_pushed_seq, excluded.last_pushed_seq),
                    last_synced_at = excluded.last_synced_at
                """,
                params: [.text(checkedPeer), .int(seq), .text(nowTs)]
            )
        }
    }

    public func getChangesPage(
        sinceSeq: Int64,
        targetPeerId: String,
        upperSeq: Int64? = nil,
        maxBytes: Int = SyncProtocolConstants.defaultChangesPageBytes,
        hardLimitBytes: Int = SyncProtocolConstants.maxChangesPayloadBytes,
        forPush: Bool = false
    ) throws -> SyncChangesPage {
        guard sinceSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_SEQ", detail: "since_seq must be >= 0")
        }
        if let reqUpper = upperSeq {
            guard reqUpper >= 0 else {
                throw SyncCoreError.validation(code: "INVALID_SYNC_PAGE", detail: "upper_seq must be >= 0")
            }
        }
        guard maxBytes > 0 else {
            throw SyncCoreError.validation(code: "INVALID_PAGE_LIMIT", detail: "maxBytes must be > 0")
        }
        guard hardLimitBytes > 0 else {
            throw SyncCoreError.validation(code: "INVALID_PAGE_LIMIT", detail: "hardLimitBytes must be > 0")
        }
        let peerStr = try requireIdentifier(targetPeerId, label: "target_peer_id")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]

        return try db.inRead {
            let currentSeq = try db.currentSyncSeq()
            let effectiveUpper: Int64
            if let reqUpper = upperSeq {
                guard reqUpper <= currentSeq else {
                    throw SyncCoreError.conflict(
                        code: "PEER_SEQ_REGRESSED",
                        detail: "Requested upper_seq (\(reqUpper)) exceeds local current_seq (\(currentSeq))"
                    )
                }
                guard reqUpper >= sinceSeq else {
                    throw SyncCoreError.validation(
                        code: "INVALID_SYNC_PAGE",
                        detail: "Requested upper_seq (\(reqUpper)) < since_seq (\(sinceSeq))"
                    )
                }
                effectiveUpper = reqUpper
            } else {
                effectiveUpper = currentSeq
            }

            if sinceSeq >= effectiveUpper {
                self.lastPageRowsFetchedFromDB = 0
                let emptyBatch = try SyncChangesBatch(
                    fromInstanceId: instanceId,
                    maxSeq: effectiveUpper,
                    tables: [:]
                )
                let emptyPage = try SyncChangesPage(
                    batch: emptyBatch,
                    upperSeq: effectiveUpper,
                    currentSeq: currentSeq,
                    hasMore: false
                )
                if forPush {
                    let emptyWire = try encoder.encode(SyncChangesBatchWire(from: emptyBatch, hasMore: false))
                    let billedBatch = try SyncChangesBatch(
                        fromInstanceId: instanceId,
                        maxSeq: effectiveUpper,
                        tables: [:],
                        encodedWireData: emptyWire
                    )
                    return try SyncChangesPage(
                        batch: billedBatch,
                        upperSeq: effectiveUpper,
                        currentSeq: currentSeq,
                        hasMore: false,
                        encodedWireData: emptyWire
                    )
                }
                let emptyWire = try encoder.encode(SyncChangesPageWire(from: emptyPage))
                return try SyncChangesPage(
                    batch: emptyBatch,
                    upperSeq: effectiveUpper,
                    currentSeq: currentSeq,
                    hasMore: false,
                    encodedWireData: emptyWire
                )
            }

            let probeBatch = try SyncChangesBatch(
                fromInstanceId: instanceId,
                maxSeq: effectiveUpper,
                tables: [:]
            )
            let probePage = try SyncChangesPage(
                batch: probeBatch,
                upperSeq: effectiveUpper,
                currentSeq: currentSeq,
                hasMore: false
            )
            let envelopeOverhead: Int
            if forPush {
                envelopeOverhead = try encoder.encode(SyncChangesBatchWire(from: probeBatch, hasMore: false)).count
            } else {
                envelopeOverhead = try encoder.encode(SyncChangesPageWire(from: probePage)).count
            }
            let softBudget = min(maxBytes, hardLimitBytes)

            var cursors: [SqliteQueryCursor<SyncRow>] = []
            cursors.reserveCapacity(orderedAdapters.count)
            defer {
                for cursor in cursors {
                    cursor.close()
                }
            }
            for adapter in orderedAdapters {
                let cursor = try adapter.openChangesCursor(
                    db: db,
                    sinceSeq: sinceSeq,
                    upperSeq: effectiveUpper,
                    targetPeerId: peerStr
                )
                cursors.append(cursor)
            }

            var rowsFetched = 0
            var heads: [SyncRow?] = Array(repeating: nil, count: cursors.count)
            for idx in 0..<cursors.count {
                if let first = try cursors[idx].next() {
                    rowsFetched += 1
                    heads[idx] = first
                }
            }

            var selectedRows: [SyncRow] = []
            var tablesSeen = Set<String>()
            var estimatedBytes = envelopeOverhead
            var hasMore = false
            var prevSeq: Int64? = nil

            while true {
                var bestIdx: Int? = nil
                var bestSeq: Int64 = Int64.max
                for idx in 0..<heads.count {
                    if let candidate = heads[idx] {
                        if bestIdx == nil || candidate.syncSeq < bestSeq {
                            bestIdx = idx
                            bestSeq = candidate.syncSeq
                        }
                    }
                }
                guard let chosenIdx = bestIdx, let row = heads[chosenIdx] else {
                    break
                }
                let seq = row.syncSeq

                if let prev = prevSeq {
                    if seq == prev {
                        throw SyncCoreError.dataIntegrity(
                            code: "DUPLICATE_SYNC_SEQ",
                            detail: "Duplicate global sync_seq=\(seq) detected while paginating changes"
                        )
                    }
                    if seq < prev {
                        throw SyncCoreError.dataIntegrity(
                            code: "INVALID_SYNC_SEQ",
                            detail: "Non-monotonic sync_seq=\(seq) < \(prev) in table '\(row.table)'"
                        )
                    }
                }
                for otherIdx in 0..<heads.count where otherIdx != chosenIdx {
                    if let other = heads[otherIdx], other.syncSeq == seq {
                        throw SyncCoreError.dataIntegrity(
                            code: "DUPLICATE_SYNC_SEQ",
                            detail: "Duplicate global sync_seq=\(seq) across tables '\(row.table)' and '\(other.table)'"
                        )
                    }
                }

                let rowBytes = try encoder.encode(SyncRowWire(from: row)).count
                let tableOverhead = tablesSeen.contains(row.table) ? 1 : (row.table.utf8.count + 6)
                let projectedRowTotal = rowBytes + tableOverhead

                if !selectedRows.isEmpty && (
                    estimatedBytes + projectedRowTotal > softBudget
                    || envelopeOverhead + projectedRowTotal > hardLimitBytes
                ) {
                    hasMore = true
                    break
                }

                selectedRows.append(row)
                tablesSeen.insert(row.table)
                estimatedBytes += projectedRowTotal
                prevSeq = seq

                if let nextRow = try cursors[chosenIdx].next() {
                    rowsFetched += 1
                    heads[chosenIdx] = nextRow
                    if nextRow.syncSeq == seq {
                        throw SyncCoreError.dataIntegrity(
                            code: "DUPLICATE_SYNC_SEQ",
                            detail: "Duplicate global sync_seq=\(seq) within table '\(row.table)'"
                        )
                    }
                } else {
                    heads[chosenIdx] = nil
                }
            }

            self.lastPageRowsFetchedFromDB = rowsFetched

            var pageHasMore = hasMore
            while true {
                let pageMaxSeq: Int64 = pageHasMore ? selectedRows[selectedRows.count - 1].syncSeq : effectiveUpper
                let grouped = Self.groupRowsByTable(selectedRows)
                let candidateBatch = try SyncChangesBatch(
                    fromInstanceId: instanceId,
                    maxSeq: pageMaxSeq,
                    tables: grouped
                )
                let candidatePage = try SyncChangesPage(
                    batch: candidateBatch,
                    upperSeq: effectiveUpper,
                    currentSeq: currentSeq,
                    hasMore: pageHasMore
                )
                let wireData: Data
                if forPush {
                    wireData = try encoder.encode(SyncChangesBatchWire(from: candidateBatch, hasMore: false))
                } else {
                    wireData = try encoder.encode(SyncChangesPageWire(from: candidatePage))
                }
                if wireData.count > hardLimitBytes {
                    if selectedRows.count > 1 {
                        selectedRows.removeLast()
                        pageHasMore = true
                        continue
                    }
                    guard let offender = selectedRows.first else {
                        throw SyncCoreError.payloadTooLarge(
                            code: "PAYLOAD_TOO_LARGE",
                            detail: "Sync page envelope (\(wireData.count) bytes) exceeds \(hardLimitBytes)-byte ceiling",
                            limitBytes: hardLimitBytes
                        )
                    }
                    throw SyncCoreError.payloadTooLarge(
                        code: "PAYLOAD_TOO_LARGE",
                        detail: "Single sync row (\(offender.table), \(offender.pk)) encoded wire (\(wireData.count) bytes) exceeds \(hardLimitBytes)-byte ceiling",
                        table: offender.table,
                        pk: offender.pk,
                        syncSeq: offender.syncSeq,
                        limitBytes: hardLimitBytes
                    )
                }
                if selectedRows.count > 1 && wireData.count > maxBytes {
                    selectedRows.removeLast()
                    pageHasMore = true
                    continue
                }
                let finalBatch: SyncChangesBatch
                if forPush {
                    finalBatch = try SyncChangesBatch(
                        fromInstanceId: instanceId,
                        maxSeq: pageMaxSeq,
                        tables: grouped,
                        encodedWireData: wireData
                    )
                } else {
                    finalBatch = candidateBatch
                }
                return try SyncChangesPage(
                    batch: finalBatch,
                    upperSeq: effectiveUpper,
                    currentSeq: currentSeq,
                    hasMore: pageHasMore,
                    encodedWireData: wireData
                )
            }
        }
    }

    public func getChangesSince(
        sinceSeq: Int64,
        targetPeerId: String,
        maxBytes: Int? = nil
    ) throws -> SyncChangesBatch {
        let effectiveMax = maxBytes ?? SyncProtocolConstants.defaultChangesPageBytes
        return try getChangesPage(
            sinceSeq: sinceSeq,
            targetPeerId: targetPeerId,
            upperSeq: nil,
            maxBytes: effectiveMax
        ).batch
    }

    private static func groupRowsByTable(_ rows: [SyncRow]) -> [String: [SyncRow]] {
        var grouped: [String: [SyncRow]] = [:]
        for row in rows {
            grouped[row.table, default: []].append(row)
        }
        return grouped
    }

    public func applyBatch(_ batch: SyncChangesBatch, advancePullCursor: Bool) throws -> BatchApplyResult {
        // Validate unknown tables fail-closed before opening transaction.
        for tbl in batch.tables.keys where adaptersByTable[tbl] == nil {
            throw SyncCoreError.validation(
                code: "UNKNOWN_SYNC_TABLE",
                detail: "Batch contains unregistered table '\(tbl)'"
            )
        }

        var changedKeysByTable: [String: Set<String>] = [:]
        let result: BatchApplyResult = try db.inTransaction {
            var mutated = 0
            var generatedLocalMerges = 0

            for adapter in orderedAdapters {
                guard let rows = batch.tables[adapter.tableName], !rows.isEmpty else {
                    continue
                }
                for row in rows {
                    let outcome = try adapter.applyRow(
                        db: db,
                        row: row,
                        peerInstanceId: batch.fromInstanceId,
                        nextSyncSeq: { try self.db.nextSyncSeq() }
                    )
                    mutated += outcome.mutated
                    generatedLocalMerges += outcome.generatedLocalMerges
                    for (tbl, pks) in outcome.changedKeysByTable {
                        changedKeysByTable[tbl, default: []].formUnion(pks)
                    }
                }
            }

            if advancePullCursor {
                let nowTs = formatUtcMicros(db.clock.nowUtcMicros())
                try db.execute(
                    """
                    INSERT INTO sync_peer_cursors(peer_instance_id, last_pulled_seq, last_pushed_seq, last_synced_at)
                    VALUES (?, ?, 0, ?)
                    ON CONFLICT(peer_instance_id) DO UPDATE SET
                        last_pulled_seq = MAX(last_pulled_seq, excluded.last_pulled_seq),
                        last_synced_at = excluded.last_synced_at
                    """,
                    params: [.text(batch.fromInstanceId), .int(batch.maxSeq), .text(nowTs)]
                )
            }

            let postSeq = try db.currentSyncSeq()
            return BatchApplyResult(
                mutated: mutated,
                generatedLocalMerges: generatedLocalMerges,
                localSyncSeq: postSeq
            )
        }

        var postHookGenerated = 0
        if !changedKeysByTable.isEmpty {
            for hook in postHooks {
                if try hook.onSyncApplied(db: db, changedKeysByTable: changedKeysByTable) {
                    postHookGenerated += 1
                }
            }
        }
        if postHookGenerated > 0 {
            return BatchApplyResult(
                mutated: result.mutated,
                generatedLocalMerges: result.generatedLocalMerges + postHookGenerated,
                localSyncSeq: try db.currentSyncSeq()
            )
        }
        return result
    }

    public func activeBlobSizes() throws -> [String: Set<Int64>] {
        try db.inRead {
            var merged: [String: Set<Int64>] = [:]
            for provider in blobProviders {
                let partial = try provider.activeBlobSizes(db: db)
                for (sha, sizes) in partial {
                    merged[sha, default: []].formUnion(sizes)
                }
            }
            return merged
        }
    }
}
