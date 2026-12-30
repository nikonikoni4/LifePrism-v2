import Foundation
import LifePrismInfra
import LifePrismShared

private let maxDrainPasses = 16

/// OCP table-agnostic sync store orchestrating registered `SqliteSyncTableAdapterProtocol`s,
/// `SqliteBlobReferenceProviderProtocol`s, deferred dependency queue, inbound dual watermarks,
/// publish outbox, and post-commit hooks without importing any business context.
public final class SqliteSyncStore: @unchecked Sendable {
    public let db: SqliteDatabase
    public let blobs: any SyncBlobStoreProtocol

    public let orderedAdapters: [any SqliteSyncTableAdapterProtocol]
    public let registeredTables: [String]
    private let adaptersByTable: [String: any SqliteSyncTableAdapterProtocol]
    private let blobProviders: [any SqliteBlobReferenceProviderProtocol]
    private let blobProvidersByTable: [String: any SqliteBlobReferenceProviderProtocol]
    private let acceptedCreationRegistries: [any SqliteAcceptedCreationRegistryProtocol]
    private let postHooks: [any SqliteSyncPostHookProtocol]
    private let outboxStore: SyncPublishOutboxStore?
    private var outboxDestinationsProvider: (@Sendable () -> [String])?
    private var onMutatedInTx: ((SqliteDatabase, String) throws -> Void)?
    private let localRole: SyncRole

    /// Diagnostics metric: rows read from SQLite cursors during the most recent `getChangesPage` call.
    public private(set) var lastPageRowsFetchedFromDB: Int = 0

    public var instanceId: String { db.instanceId }

    public init(
        db: SqliteDatabase,
        blobs: any SyncBlobStoreProtocol,
        adapters: [any SqliteSyncTableAdapterProtocol],
        blobProviders: [any SqliteBlobReferenceProviderProtocol] = [],
        acceptedCreationRegistries: [any SqliteAcceptedCreationRegistryProtocol] = [],
        postHooks: [any SqliteSyncPostHookProtocol] = [],
        outboxStore: SyncPublishOutboxStore? = nil,
        outboxDestinationsProvider: (@Sendable () -> [String])? = nil,
        localRole: SyncRole = .mobileClient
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
        self.blobProvidersByTable = Dictionary(uniqueKeysWithValues: blobProviders.map { ($0.tableName, $0) })
        self.acceptedCreationRegistries = acceptedCreationRegistries
        self.postHooks = postHooks
        self.outboxStore = outboxStore
        self.outboxDestinationsProvider = outboxDestinationsProvider
        self.localRole = localRole
    }

    public func setOutboxDestinationsProvider(_ provider: (@Sendable () -> [String])?) {
        self.outboxDestinationsProvider = provider
    }

    public func setOnMutatedInTx(_ hook: ((SqliteDatabase, String) throws -> Void)?) {
        self.onMutatedInTx = hook
    }

    public func recordLocalSyncSeqOutboxInTx(db targetDb: SqliteDatabase, prevSeq: Int64, lastSeq: Int64) throws {
        guard let outbox = outboxStore,
              let provider = outboxDestinationsProvider,
              lastSeq > prevSeq
        else { return }
        let destinations = provider()
        guard !destinations.isEmpty else { return }
        let now = formatUtcMicros(targetDb.clock.nowUtcMicros())
        for dest in destinations {
            let destPeer = dest.replacingOccurrences(of: ":", with: "#")
            for adapter in orderedAdapters {
                let cursor = try adapter.openPublishCursor(
                    db: targetDb,
                    sinceSeq: prevSeq,
                    upperSeq: lastSeq,
                    targetPeerId: destPeer,
                    publishRole: localRole
                )
                defer { cursor.close() }
                while let item = try cursor.next() {
                    guard item.row.syncSeq >= 1 else { continue }
                    try outbox.recordPendingInTx(
                        destinationKey: dest,
                        tableName: item.row.table,
                        pk: item.row.pk,
                        syncSeq: item.row.syncSeq,
                        priority: adapter.outboxPriority,
                        createdAt: now
                    )
                }
            }
        }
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

    public func getInboundWatermark(
        sourceScope: String,
        sourceActorId: String
    ) throws -> SyncInboundWatermark {
        let scope = try requireIdentifier(sourceScope, label: "source_scope")
        let actor = try requireIdentifier(sourceActorId, label: "source_actor_id")
        return try db.inRead {
            try db.queryOne(
                """
                SELECT source_scope, source_actor_id, received_through_seq, resolved_through_seq, updated_at
                FROM sync_inbound_watermarks
                WHERE source_scope = ? AND source_actor_id = ?
                """,
                params: [.text(scope), .text(actor)]
            ) { stmt in
                SyncInboundWatermark(
                    sourceScope: stmt.text(0),
                    sourceActorId: stmt.text(1),
                    receivedThroughSeq: stmt.int64(2),
                    resolvedThroughSeq: stmt.int64(3),
                    updatedAt: stmt.text(4)
                )
            } ?? SyncInboundWatermark(sourceScope: scope, sourceActorId: actor)
        }
    }

    public func listDeferredRows(
        status: SyncDeferredStatus? = nil,
        sourceScope: String? = nil
    ) throws -> [SyncDeferredRow] {
        var sql = """
        SELECT deferred_id, source_scope, source_actor_id, commit_id, table_name, pk,
               row_sync_seq, trusted_role, channel_peer_id, depends_on_table, depends_on_pk,
               reason_code, status, last_error, created_at, updated_at
        FROM sync_deferred_rows WHERE 1=1
        """
        var params: [SqliteValue] = []
        if let status = status {
            sql += " AND status = ?"
            params.append(.text(status.rawValue))
        }
        if let scope = sourceScope {
            sql += " AND source_scope = ?"
            params.append(.text(scope))
        }
        sql += " ORDER BY row_sync_seq ASC, created_at ASC, deferred_id ASC"
        return try db.inRead {
            try db.queryAll(sql, params: params) { stmt in
                SyncDeferredRow(
                    deferredId: stmt.text(0),
                    sourceScope: stmt.text(1),
                    sourceActorId: stmt.text(2),
                    commitId: stmt.optionalText(3),
                    tableName: stmt.text(4),
                    pk: stmt.text(5),
                    rowSyncSeq: stmt.int64(6),
                    trustedRole: SyncRole(rawValue: stmt.text(7)) ?? .mobileClient,
                    channelPeerId: stmt.text(8),
                    dependsOnTable: stmt.text(9),
                    dependsOnPk: stmt.text(10),
                    reasonCode: SyncDeferredReasonCode(rawValue: stmt.text(11)) ?? .missingType,
                    status: SyncDeferredStatus(rawValue: stmt.text(12)) ?? .pending,
                    lastError: stmt.optionalText(13),
                    createdAt: stmt.text(14),
                    updatedAt: stmt.text(15)
                )
            }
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
        forPush: Bool = false,
        publishRole: SyncRole = .mobileClient
    ) throws -> SyncChangesPage {
        try db.inRead {
            try getChangesPage(
                on: db,
                sinceSeq: sinceSeq,
                targetPeerId: targetPeerId,
                upperSeq: upperSeq,
                maxBytes: maxBytes,
                hardLimitBytes: hardLimitBytes,
                forPush: forPush,
                publishRole: publishRole
            )
        }
    }

    /// Snapshot-safe variant reading from any caller-provided `SqliteDatabase` (including read-only WAL snapshots).
    public func getChangesPage(
        on targetDb: SqliteDatabase,
        sinceSeq: Int64,
        targetPeerId: String,
        upperSeq: Int64? = nil,
        maxBytes: Int = SyncProtocolConstants.defaultChangesPageBytes,
        hardLimitBytes: Int = SyncProtocolConstants.maxChangesPayloadBytes,
        forPush: Bool = false,
        publishRole: SyncRole = .mobileClient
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

        return try targetDb.inRead {
            let currentSeq = try targetDb.currentSyncSeq()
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

            var cursors: [SqliteQueryCursor<SyncPublishItem>] = []
            cursors.reserveCapacity(orderedAdapters.count)
            defer {
                for cursor in cursors {
                    cursor.close()
                }
            }
            for adapter in orderedAdapters {
                let cursor = try adapter.openPublishCursor(
                    db: targetDb,
                    sinceSeq: sinceSeq,
                    upperSeq: effectiveUpper,
                    targetPeerId: peerStr,
                    publishRole: publishRole
                )
                cursors.append(cursor)
            }

            var rowsFetched = 0
            var heads: [SyncPublishItem?] = Array(repeating: nil, count: cursors.count)
            for idx in 0..<cursors.count {
                if let first = try cursors[idx].next() {
                    rowsFetched += 1
                    heads[idx] = first
                }
            }

            var selectedItems: [SyncPublishItem] = []
            var tablesSeen = Set<String>()
            var estimatedBytes = envelopeOverhead
            var hasMore = false
            var prevSeq: Int64? = nil

            while true {
                var bestIdx: Int? = nil
                var bestSeq: Int64 = Int64.max
                for idx in 0..<heads.count {
                    if let candidate = heads[idx] {
                        if bestIdx == nil || candidate.row.syncSeq < bestSeq {
                            bestIdx = idx
                            bestSeq = candidate.row.syncSeq
                        }
                    }
                }
                guard let chosenIdx = bestIdx, let item = heads[chosenIdx] else {
                    break
                }
                let row = item.row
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
                    if let other = heads[otherIdx], other.row.syncSeq == seq {
                        throw SyncCoreError.dataIntegrity(
                            code: "DUPLICATE_SYNC_SEQ",
                            detail: "Duplicate global sync_seq=\(seq) across tables '\(row.table)' and '\(other.row.table)'"
                        )
                    }
                }

                let rowBytes = try encoder.encode(SyncRowWire(from: row)).count
                let tableOverhead = tablesSeen.contains(row.table) ? 1 : (row.table.utf8.count + 6)
                let proofBytes = try item.creationProof.map { try encoder.encode($0).count + 1 } ?? 0
                let hintBytes = try item.dependencyHint.map { try encoder.encode($0).count + 1 } ?? 0
                let projectedItemTotal = rowBytes + tableOverhead + proofBytes + hintBytes

                if !selectedItems.isEmpty && (
                    estimatedBytes + projectedItemTotal > softBudget
                    || envelopeOverhead + projectedItemTotal > hardLimitBytes
                ) {
                    hasMore = true
                    break
                }

                selectedItems.append(item)
                tablesSeen.insert(row.table)
                estimatedBytes += projectedItemTotal
                prevSeq = seq

                if let nextItem = try cursors[chosenIdx].next() {
                    rowsFetched += 1
                    heads[chosenIdx] = nextItem
                    if nextItem.row.syncSeq == seq {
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
                let pageMaxSeq: Int64 = pageHasMore
                    ? selectedItems[selectedItems.count - 1].row.syncSeq
                    : effectiveUpper
                let selectedRows = selectedItems.map(\.row)
                let selectedProofs = selectedItems.compactMap(\.creationProof)
                let selectedHints = selectedItems.compactMap(\.dependencyHint)
                let grouped = Self.groupRowsByTable(selectedRows)
                let candidateBatch = try SyncChangesBatch(
                    fromInstanceId: instanceId,
                    maxSeq: pageMaxSeq,
                    tables: grouped,
                    creationProofs: selectedProofs,
                    dependencyHints: selectedHints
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
                    if selectedItems.count > 1 {
                        selectedItems.removeLast()
                        pageHasMore = true
                        continue
                    }
                    guard let offender = selectedItems.first?.row else {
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
                if selectedItems.count > 1 && wireData.count > maxBytes {
                    selectedItems.removeLast()
                    pageHasMore = true
                    continue
                }
                let finalBatch: SyncChangesBatch
                if forPush {
                    finalBatch = try SyncChangesBatch(
                        fromInstanceId: instanceId,
                        maxSeq: pageMaxSeq,
                        tables: grouped,
                        creationProofs: selectedProofs,
                        dependencyHints: selectedHints,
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
        maxBytes: Int? = nil,
        publishRole: SyncRole = .mobileClient
    ) throws -> SyncChangesBatch {
        let effectiveMax = maxBytes ?? SyncProtocolConstants.defaultChangesPageBytes
        return try getChangesPage(
            sinceSeq: sinceSeq,
            targetPeerId: targetPeerId,
            upperSeq: nil,
            maxBytes: effectiveMax,
            publishRole: publishRole
        ).batch
    }

    private static func groupRowsByTable(_ rows: [SyncRow]) -> [String: [SyncRow]] {
        var grouped: [String: [SyncRow]] = [:]
        for row in rows {
            grouped[row.table, default: []].append(row)
        }
        return grouped
    }

    public func recomputeInboundWatermarkInTx(
        sourceScope: String,
        sourceActorId: String,
        receivedSeq: Int64?,
        now: String
    ) throws {
        let prevReceived: Int64 = try db.queryOne(
            """
            SELECT received_through_seq
            FROM sync_inbound_watermarks
            WHERE source_scope = ? AND source_actor_id = ?
            """,
            params: [.text(sourceScope), .text(sourceActorId)]
        ) { $0.int64(0) } ?? 0
        let effectiveReceived = receivedSeq.map { max(prevReceived, $0) } ?? prevReceived
        let minUnresolved: Int64? = try db.queryOne(
            """
            SELECT MIN(row_sync_seq)
            FROM sync_deferred_rows
            WHERE source_scope = ? AND source_actor_id = ?
              AND status IN ('pending', 'quarantined')
            """,
            params: [.text(sourceScope), .text(sourceActorId)]
        ) { $0.optionalInt64(0) } ?? nil
        let resolved: Int64
        if let minSeq = minUnresolved {
            resolved = min(effectiveReceived, max(0, minSeq - 1))
        } else {
            resolved = effectiveReceived
        }
        try db.execute(
            """
            INSERT INTO sync_inbound_watermarks
            (source_scope, source_actor_id, received_through_seq, resolved_through_seq, updated_at)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(source_scope, source_actor_id) DO UPDATE SET
                received_through_seq = excluded.received_through_seq,
                resolved_through_seq = excluded.resolved_through_seq,
                updated_at = excluded.updated_at
            """,
            params: [
                .text(sourceScope),
                .text(sourceActorId),
                .int(effectiveReceived),
                .int(resolved),
                .text(now),
            ]
        )
    }

    private func enqueueDeferredInTx(
        row: SyncRow,
        batchMaxSeq: Int64,
        context: SyncApplyContext,
        dep: DeferredSyncDependencyError,
        now: String
    ) throws -> SyncDeferredStatus {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        let rawRowData = try encoder.encode(SyncRowWire(from: row))
        let rawRowJson = String(decoding: rawRowData, as: UTF8.self)
        let rawRowDigest = sha256Hex(rawRowJson)
        let rowSeq: Int64 = row.syncSeq >= 1 ? row.syncSeq : max(1, batchMaxSeq)

        let authProofJson: String
        if let proof = context.creationProofs[row.pk] {
            let pData = try encoder.encode(proof)
            authProofJson = String(decoding: pData, as: UTF8.self)
        } else {
            authProofJson = "{}"
        }
        let hint = dep.requiredHint ?? context.dependencyHint(table: row.table, pk: row.pk)
        let status: SyncDeferredStatus = dep.quarantine ? .quarantined : .pending

        try db.execute(
            """
            INSERT INTO sync_deferred_rows (
                deferred_id, source_scope, source_actor_id, peer_instance_id, commit_id,
                table_name, pk, row_sync_seq, raw_row_json, raw_row_digest,
                trusted_role, channel_peer_id, auth_proof_json,
                depends_on_table, depends_on_pk,
                required_type_updated_at, required_type_deleted_at,
                required_type_updated_by, required_type_digest,
                reason_code, status, last_error, created_at, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(source_scope, source_actor_id, table_name, pk, row_sync_seq, raw_row_digest)
            DO UPDATE SET
                peer_instance_id = COALESCE(excluded.peer_instance_id, sync_deferred_rows.peer_instance_id),
                status = CASE
                    WHEN excluded.status = 'quarantined' THEN 'quarantined'
                    ELSE sync_deferred_rows.status
                END,
                reason_code = CASE
                    WHEN excluded.status = 'quarantined' THEN excluded.reason_code
                    ELSE sync_deferred_rows.reason_code
                END,
                last_error = CASE
                    WHEN excluded.status = 'quarantined' THEN excluded.last_error
                    ELSE sync_deferred_rows.last_error
                END,
                updated_at = CASE
                    WHEN excluded.status = 'quarantined' THEN excluded.updated_at
                    ELSE sync_deferred_rows.updated_at
                END
            """,
            params: [
                .text(UUIDv7Generator.shared.next()),
                .text(context.sourceScope),
                .text(context.sourceActorId),
                .text(context.peerInstanceId),
                context.commitId.map { .text($0) } ?? .null,
                .text(row.table),
                .text(row.pk),
                .int(rowSeq),
                .text(rawRowJson),
                .text(rawRowDigest),
                .text(context.trustedRole.rawValue),
                .text(context.channelPeerId),
                .text(authProofJson),
                .text(dep.dependsOnTable),
                .text(dep.dependsOnPk),
                hint.map { .text($0.typeUpdatedAt) } ?? .null,
                hint?.typeDeletedAt.map { .text($0) } ?? .null,
                hint.map { .text($0.typeUpdatedBy) } ?? .null,
                hint.map { .text($0.typeSchemaDigest) } ?? .null,
                .text(dep.reasonCode.rawValue),
                .text(status.rawValue),
                .text(dep.detail),
                .text(now),
                .text(now),
            ]
        )
        return status
    }

    private func recordOutboxForAppliedRangeInTx(
        context: SyncApplyContext,
        touchedTables: [String],
        seqBefore: Int64,
        seqAfter: Int64,
        now: String
    ) throws {
        guard let outbox = outboxStore,
              let provider = outboxDestinationsProvider,
              seqAfter > seqBefore,
              !touchedTables.isEmpty
        else { return }
        let destinations = provider()
        guard !destinations.isEmpty else { return }
        let isLan = context.sourceScope.hasPrefix("lan_")
        let sortedTables = Array(Set(touchedTables)).sorted(by: utf8LessThan)
        for dest in destinations {
            let destPeer = dest.replacingOccurrences(of: ":", with: "#")
            for tableName in sortedTables {
                guard let adapter = adaptersByTable[tableName] else { continue }
                let cursor = try adapter.openPublishCursor(
                    db: db,
                    sinceSeq: seqBefore,
                    upperSeq: seqAfter,
                    targetPeerId: destPeer,
                    publishRole: localRole
                )
                defer { cursor.close() }
                while let item = try cursor.next() {
                    let row = item.row
                    guard row.syncSeq >= 1 else { continue }
                    let isLocalMerge = row.receivedFromPeer == nil
                    if utf8Equal(dest, context.sourceScope) && !isLocalMerge {
                        continue
                    }
                    let priority: SyncOutboxPriority
                    if isLocalMerge {
                        priority = .merge
                    } else if isLan {
                        priority = .lanRelay
                    } else {
                        continue
                    }
                    try outbox.recordPendingInTx(
                        destinationKey: dest,
                        tableName: row.table,
                        pk: row.pk,
                        syncSeq: row.syncSeq,
                        priority: priority,
                        createdAt: now
                    )
                }
            }
        }
    }

    /// Pure in-transaction batch merge with ZERO internal commit, deferred drain, or post-hooks.
    public func exportAllSnapshotTables(on source: SqliteDatabase) throws -> [String: [SyncRow]] {
        var result: [String: [SyncRow]] = [:]
        for adapter in orderedAdapters {
            let cursor = try adapter.openSnapshotCursor(db: source)
            defer { cursor.close() }
            var rows: [SyncRow] = []
            while let row = try cursor.next() { rows.append(row) }
            result[adapter.tableName] = rows
        }
        return result
    }

    public func listAllAcceptedCreations(on source: SqliteDatabase) throws -> [AcceptedMobileTypeCreationRecord] {
        try acceptedCreationRegistries.flatMap { try $0.listAllAccepted(db: source) }
    }

    public func applySnapshotInTransaction(
        tables: [String: [SyncRow]],
        acceptedCreationRecords: [AcceptedMobileTypeCreationRecord],
        applyContext: SyncApplyContext
    ) throws -> BatchApplyResult {
        guard applyContext.trustedRole == .windowsPrimary,
              Set(tables.keys).isSubset(of: Set(registeredTables)) else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT", detail: "Unexpected signer or table")
        }
        return try db.suppressSyncSeqOutboxHook {
            var changed: [String: Set<String>] = [:]
            var mutations = 0
            var merges = 0
            func apply(_ adapter: any SqliteSyncTableAdapterProtocol) throws {
                for row in tables[adapter.tableName] ?? [] {
                    try adapter.validateRow(row)
                    let result = try adapter.applyRowWithContext(
                        db: db, row: row, context: applyContext, nextSyncSeq: { try self.db.nextSyncSeq() }
                    )
                    mutations += result.mutated
                    merges += result.generatedLocalMerges
                    for (name, keys) in result.changedKeysByTable { changed[name, default: []].formUnion(keys) }
                }
            }
            if let types = adaptersByTable["custom_record_types"] { try apply(types) }
            for registry in acceptedCreationRegistries {
                try registry.restoreAcceptedInTx(db: db, records: acceptedCreationRecords)
            }
            for adapter in orderedAdapters where adapter.tableName != "custom_record_types" { try apply(adapter) }
            if mutations > 0 { try onMutatedInTx?(db, "SNAPSHOT_APPLIED") }
            return BatchApplyResult(mutated: mutations, generatedLocalMerges: merges,
                                    localSyncSeq: try db.currentSyncSeq(), deferredCount: 0,
                                    quarantinedCount: 0, changedKeysByTable: changed)
        }
    }

    public func applyBatchInTransaction(
        _ batch: SyncChangesBatch,
        advancePullCursor: Bool = false,
        applyContext: SyncApplyContext? = nil,
        acceptedCreationRecords: [AcceptedMobileTypeCreationRecord] = []
    ) throws -> BatchApplyResult {
        for (tbl, rows) in batch.tables {
            guard let adapter = adaptersByTable[tbl] else {
                throw SyncCoreError.validation(
                    code: "UNKNOWN_SYNC_TABLE",
                    detail: "Batch contains unregistered table '\(tbl)'"
                )
            }
            for row in rows {
                try adapter.validateRow(row)
            }
        }

        let nowTs = formatUtcMicros(db.clock.nowUtcMicros())
        let ctx: SyncApplyContext
        if let provided = applyContext {
            let proofs = provided.creationProofs.isEmpty
                ? Dictionary(uniqueKeysWithValues: batch.creationProofs.map { ($0.typePk, $0) })
                : provided.creationProofs
            let hints = provided.dependencyHints.isEmpty
                ? Dictionary(uniqueKeysWithValues: batch.dependencyHints.map {
                    (SyncApplyContext.hintKey(table: $0.table, pk: $0.pk), $0)
                })
                : provided.dependencyHints
            ctx = try provided.with(
                creationProofs: proofs,
                dependencyHints: hints,
                receivedAt: provided.receivedAt ?? nowTs
            )
        } else {
            ctx = try SyncApplyContext.forLanPull(
                peerInstanceId: batch.fromInstanceId,
                trustedRole: .windowsPrimary,
                creationProofs: batch.creationProofs,
                dependencyHints: batch.dependencyHints
            ).with(receivedAt: nowTs)
        }

        if !acceptedCreationRecords.isEmpty && ctx.trustedRole != .windowsPrimary {
            throw SyncCoreError.validation(
                code: "UNAUTHORIZED_ACCEPTED_TYPE_CREATIONS",
                detail: "Only windows_primary segments may carry accepted_mobile_type_creations"
            )
        }

        return try db.suppressSyncSeqOutboxHook {
            let seqBeforeBatch = try db.currentSyncSeq()
            var mutated = 0
            var generatedLocalMerges = 0
            var deferredCount = 0
            var quarantinedCount = 0
            var changedKeysByTable: [String: Set<String>] = [:]

            for adapter in orderedAdapters {
                guard let rows = batch.tables[adapter.tableName], !rows.isEmpty else {
                    continue
                }
                for row in rows {
                    let outcome: TableApplyOutcome
                    do {
                        outcome = try adapter.applyRowWithContext(
                            db: db,
                            row: row,
                            context: ctx,
                            nextSyncSeq: { try self.db.nextSyncSeq() }
                        )
                    } catch let dep as DeferredSyncDependencyError {
                        let status = try enqueueDeferredInTx(
                            row: row,
                            batchMaxSeq: batch.maxSeq,
                            context: ctx,
                            dep: dep,
                            now: nowTs
                        )
                        if status == .quarantined {
                            quarantinedCount += 1
                        } else {
                            deferredCount += 1
                        }
                        continue
                    }

                    mutated += outcome.mutated
                    generatedLocalMerges += outcome.generatedLocalMerges
                    for (tbl, pks) in outcome.changedKeysByTable {
                        changedKeysByTable[tbl, default: []].formUnion(pks)
                    }
                }
            }

            if !acceptedCreationRecords.isEmpty {
                for registry in acceptedCreationRegistries {
                    try registry.restoreAcceptedInTx(db: db, records: acceptedCreationRecords)
                }
            }

            let seqAfterBatch = try db.currentSyncSeq()
            try recordOutboxForAppliedRangeInTx(
                context: ctx,
                touchedTables: Array(changedKeysByTable.keys),
                seqBefore: seqBeforeBatch,
                seqAfter: seqAfterBatch,
                now: nowTs
            )
            try recomputeInboundWatermarkInTx(
                sourceScope: ctx.sourceScope,
                sourceActorId: ctx.sourceActorId,
                receivedSeq: batch.maxSeq,
                now: nowTs
            )

            if advancePullCursor {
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

            if let hook = onMutatedInTx, (mutated > 0 || deferredCount > 0 || quarantinedCount > 0) {
                try hook(db, "SYNC_BATCH_APPLIED")
            }

            let postSeq = try db.currentSyncSeq()
            return BatchApplyResult(
                mutated: mutated,
                generatedLocalMerges: generatedLocalMerges,
                localSyncSeq: postSeq,
                deferredCount: deferredCount,
                quarantinedCount: quarantinedCount,
                changedKeysByTable: changedKeysByTable
            )
        }
    }

    public func applyBatch(
        _ batch: SyncChangesBatch,
        advancePullCursor: Bool,
        applyContext: SyncApplyContext? = nil,
        beforeCommit: (() throws -> (() -> Void))? = nil
    ) throws -> BatchApplyResult {
        let result: BatchApplyResult = try db.inTransaction(beforeCommit: beforeCommit) {
            try applyBatchInTransaction(
                batch,
                advancePullCursor: advancePullCursor,
                applyContext: applyContext
            )
        }

        var changedKeysByTable = result.changedKeysByTable
        var finalMutated = result.mutated
        var finalMerges = result.generatedLocalMerges
        var finalQuarantined = result.quarantinedCount
        var finalSeq = result.localSyncSeq

        if !changedKeysByTable.isEmpty {
            let drained = try drainDeferredRows(dependsOnFilter: changedKeysByTable)
            finalMutated += drained.result.mutated
            finalMerges += drained.result.generatedLocalMerges
            finalQuarantined += drained.result.quarantinedCount
            finalSeq = max(finalSeq, drained.result.localSyncSeq)
            for (tbl, pks) in drained.changedKeysByTable {
                changedKeysByTable[tbl, default: []].formUnion(pks)
            }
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
            finalMerges += postHookGenerated
            finalSeq = try db.currentSyncSeq()
        }
        return BatchApplyResult(
            mutated: finalMutated,
            generatedLocalMerges: finalMerges,
            localSyncSeq: finalSeq,
            deferredCount: result.deferredCount,
            quarantinedCount: finalQuarantined,
            changedKeysByTable: changedKeysByTable
        )
    }

    @discardableResult
    public func drainDeferredRows(
        dependsOnTable: String? = nil,
        dependsOnPk: String? = nil,
        dependsOnFilter: [String: Set<String>]? = nil
    ) throws -> (result: BatchApplyResult, changedKeysByTable: [String: Set<String>]) {
        var totalMutated = 0
        var totalMerges = 0
        var totalQuarantined = 0
        var allChanged: [String: Set<String>] = [:]
        var curTable = dependsOnTable
        var curPk = dependsOnPk
        var activeFilter = dependsOnFilter

        for _ in 0..<maxDrainPasses {
            let candidates: [String] = try db.inRead {
                if let t = curTable, let p = curPk {
                    return try db.queryAll(
                        """
                        SELECT deferred_id FROM sync_deferred_rows
                        WHERE status = 'pending' AND depends_on_table = ? AND depends_on_pk = ?
                        ORDER BY row_sync_seq ASC, created_at ASC, deferred_id ASC
                        """,
                        params: [.text(t), .text(p)]
                    ) { $0.text(0) }
                } else if let filter = activeFilter {
                    var ids: [String] = []
                    for tbl in filter.keys.sorted(by: utf8LessThan) {
                        for pk in (filter[tbl] ?? []).sorted(by: utf8LessThan) {
                            let found = try db.queryAll(
                                """
                                SELECT deferred_id FROM sync_deferred_rows
                                WHERE status = 'pending' AND depends_on_table = ? AND depends_on_pk = ?
                                ORDER BY row_sync_seq ASC, created_at ASC, deferred_id ASC
                                """,
                                params: [.text(tbl), .text(pk)]
                            ) { $0.text(0) }
                            ids.append(contentsOf: found)
                        }
                    }
                    return ids
                } else {
                    return try db.queryAll(
                        """
                        SELECT deferred_id FROM sync_deferred_rows
                        WHERE status = 'pending'
                        ORDER BY row_sync_seq ASC, created_at ASC, deferred_id ASC
                        """
                    ) { $0.text(0) }
                }
            }
            if candidates.isEmpty { break }

            var seen = Set<String>()
            var passChanged: [String: Set<String>] = [:]
            var resolvedAny = false

            for deferredId in candidates {
                guard seen.insert(deferredId).inserted else { continue }
                let step = try drainOneDeferredRow(deferredId: deferredId)
                if step.resolved { resolvedAny = true }
                totalMutated += step.mutated
                totalMerges += step.merges
                totalQuarantined += step.quarantined
                for (tbl, pks) in step.changed {
                    allChanged[tbl, default: []].formUnion(pks)
                    passChanged[tbl, default: []].formUnion(pks)
                }
            }

            if !resolvedAny || passChanged.isEmpty {
                break
            }
            curTable = nil
            curPk = nil
            activeFilter = passChanged
        }

        let res = BatchApplyResult(
            mutated: totalMutated,
            generatedLocalMerges: totalMerges,
            localSyncSeq: try currentSyncSeq(),
            deferredCount: 0,
            quarantinedCount: totalQuarantined
        )
        return (res, allChanged)
    }

    private struct DeferredRecordRaw {
        let sourceScope: String
        let sourceActorId: String
        let peerInstanceId: String?
        let commitId: String?
        let tableName: String
        let pk: String
        let rawRowJson: String
        let trustedRole: SyncRole
        let channelPeerId: String
        let authProofJson: String
        let dependsOnTable: String
        let dependsOnPk: String
        let requiredTypeUpdatedAt: String?
        let requiredTypeDeletedAt: String?
        let requiredTypeUpdatedBy: String?
        let requiredTypeDigest: String?
    }

    private func drainOneDeferredRow(
        deferredId: String
    ) throws -> (resolved: Bool, mutated: Int, merges: Int, quarantined: Int, changed: [String: Set<String>]) {
        let nowTs = formatUtcMicros(db.clock.nowUtcMicros())
        return try db.inTransaction {
            let maybeRec: DeferredRecordRaw? = try db.queryOne(
                """
                SELECT source_scope, source_actor_id, peer_instance_id, commit_id, table_name, pk,
                       raw_row_json, trusted_role, channel_peer_id, auth_proof_json,
                       depends_on_table, depends_on_pk,
                       required_type_updated_at, required_type_deleted_at,
                       required_type_updated_by, required_type_digest
                FROM sync_deferred_rows
                WHERE deferred_id = ? AND status = 'pending'
                """,
                params: [.text(deferredId)]
            ) { stmt in
                DeferredRecordRaw(
                    sourceScope: stmt.text(0),
                    sourceActorId: stmt.text(1),
                    peerInstanceId: stmt.optionalText(2),
                    commitId: stmt.optionalText(3),
                    tableName: stmt.text(4),
                    pk: stmt.text(5),
                    rawRowJson: stmt.text(6),
                    trustedRole: SyncRole(rawValue: stmt.text(7)) ?? .mobileClient,
                    channelPeerId: stmt.text(8),
                    authProofJson: stmt.text(9),
                    dependsOnTable: stmt.text(10),
                    dependsOnPk: stmt.text(11),
                    requiredTypeUpdatedAt: stmt.optionalText(12),
                    requiredTypeDeletedAt: stmt.optionalText(13),
                    requiredTypeUpdatedBy: stmt.optionalText(14),
                    requiredTypeDigest: stmt.optionalText(15)
                )
            }
            guard let rec = maybeRec else {
                return (false, 0, 0, 0, [:])
            }

            guard let adapter = adaptersByTable[rec.tableName] else {
                try db.execute(
                    "UPDATE sync_deferred_rows SET status = 'quarantined', last_error = ?, updated_at = ? WHERE deferred_id = ?",
                    params: [.text("Unregistered table '\(rec.tableName)'"), .text(nowTs), .text(deferredId)]
                )
                try recomputeInboundWatermarkInTx(
                    sourceScope: rec.sourceScope,
                    sourceActorId: rec.sourceActorId,
                    receivedSeq: nil,
                    now: nowTs
                )
                return (false, 0, 0, 1, [:])
            }

            let row = try JSONDecoder().decode(SyncRowWire.self, from: Data(rec.rawRowJson.utf8)).toDomain()
            var proofMap: [String: MobileTypeCreationProof] = [:]
            if rec.authProofJson != "{}",
               let proof = try? JSONDecoder().decode(MobileTypeCreationProof.self, from: Data(rec.authProofJson.utf8))
            {
                proofMap[proof.typePk] = proof
            }
            var hintMap: [String: RecordTypeDependencyHint] = [:]
            if let tUpd = rec.requiredTypeUpdatedAt,
               let tBy = rec.requiredTypeUpdatedBy,
               let tDig = rec.requiredTypeDigest
            {
                let hint = try RecordTypeDependencyHint(
                    table: rec.tableName,
                    pk: rec.pk,
                    dependsOnTable: rec.dependsOnTable,
                    dependsOnPk: rec.dependsOnPk,
                    typeUpdatedAt: tUpd,
                    typeDeletedAt: rec.requiredTypeDeletedAt,
                    typeUpdatedBy: tBy,
                    typeSchemaDigest: tDig
                )
                hintMap[SyncApplyContext.hintKey(table: hint.table, pk: hint.pk)] = hint
            }

            let ctx = try SyncApplyContext(
                peerInstanceId: rec.peerInstanceId ?? rec.sourceActorId,
                trustedRole: rec.trustedRole,
                channelPeerId: rec.channelPeerId,
                sourceScope: rec.sourceScope,
                sourceActorId: rec.sourceActorId,
                commitId: rec.commitId,
                creationProofs: proofMap,
                dependencyHints: hintMap,
                isDeferredReplay: true,
                receivedAt: nowTs
            )

            let seqBeforeReplay = try db.currentSyncSeq()
            let outcome: TableApplyOutcome
            do {
                // Nested inTransaction opens an independent SAVEPOINT inside SqliteDatabase.
                outcome = try db.suppressSyncSeqOutboxHook {
                    try db.inTransaction {
                        try adapter.applyRowWithContext(
                            db: db,
                            row: row,
                            context: ctx,
                            nextSyncSeq: { try self.db.nextSyncSeq() }
                        )
                    }
                }
            } catch let dep as DeferredSyncDependencyError {
                if dep.quarantine {
                    try db.execute(
                        """
                        UPDATE sync_deferred_rows
                        SET status = 'quarantined', reason_code = ?, last_error = ?, updated_at = ?
                        WHERE deferred_id = ?
                        """,
                        params: [.text(dep.reasonCode.rawValue), .text(dep.detail), .text(nowTs), .text(deferredId)]
                    )
                    try recomputeInboundWatermarkInTx(
                        sourceScope: rec.sourceScope,
                        sourceActorId: rec.sourceActorId,
                        receivedSeq: nil,
                        now: nowTs
                    )
                    return (false, 0, 0, 1, [:])
                }
                try db.execute(
                    """
                    UPDATE sync_deferred_rows
                    SET reason_code = ?, last_error = ?, updated_at = ?
                    WHERE deferred_id = ?
                    """,
                    params: [.text(dep.reasonCode.rawValue), .text(dep.detail), .text(nowTs), .text(deferredId)]
                )
                return (false, 0, 0, 0, [:])
            } catch let err as SyncCoreError {
                let reason: SyncDeferredReasonCode = err.code == "IMMUTABLE_FIELD_VIOLATION"
                    ? .immutableFieldViolation
                    : .invalidFieldValue
                try db.execute(
                    """
                    UPDATE sync_deferred_rows
                    SET status = 'quarantined', reason_code = ?, last_error = ?, updated_at = ?
                    WHERE deferred_id = ?
                    """,
                    params: [.text(reason.rawValue), .text(err.detail), .text(nowTs), .text(deferredId)]
                )
                try recomputeInboundWatermarkInTx(
                    sourceScope: rec.sourceScope,
                    sourceActorId: rec.sourceActorId,
                    receivedSeq: nil,
                    now: nowTs
                )
                return (false, 0, 0, 1, [:])
            }

            let seqAfterReplay = try db.currentSyncSeq()
            if outcome.mutated > 0 && seqAfterReplay > seqBeforeReplay {
                try recordOutboxForAppliedRangeInTx(
                    context: ctx,
                    touchedTables: Array(outcome.changedKeysByTable.keys),
                    seqBefore: seqBeforeReplay,
                    seqAfter: seqAfterReplay,
                    now: nowTs
                )
            }
            try db.execute(
                "UPDATE sync_deferred_rows SET status = 'resolved', last_error = NULL, updated_at = ? WHERE deferred_id = ?",
                params: [.text(nowTs), .text(deferredId)]
            )
            try recomputeInboundWatermarkInTx(
                sourceScope: rec.sourceScope,
                sourceActorId: rec.sourceActorId,
                receivedSeq: nil,
                now: nowTs
            )
            if let hook = onMutatedInTx, outcome.mutated > 0 {
                try hook(db, "DEFERRED_ROW_RESOLVED")
            }
            return (true, outcome.mutated, outcome.generatedLocalMerges, 0, outcome.changedKeysByTable)
        }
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

    public func activeBlobRefs(on targetDb: SqliteDatabase) throws -> [ActiveBlobRef] {
        try targetDb.inRead {
            var refs: [ActiveBlobRef] = []
            for provider in blobProviders {
                refs.append(contentsOf: try provider.activeBlobRefs(db: targetDb))
            }
            refs.sort { lhs, rhs in
                if lhs.partition != rhs.partition { return lhs.partition < rhs.partition }
                if lhs.ownerTable != rhs.ownerTable { return utf8LessThan(lhs.ownerTable, rhs.ownerTable) }
                if lhs.ownerPk != rhs.ownerPk { return utf8LessThan(lhs.ownerPk, rhs.ownerPk) }
                return utf8LessThan(lhs.sha256, rhs.sha256)
            }
            return refs
        }
    }

    public func activeBlobRefs() throws -> [ActiveBlobRef] {
        try activeBlobRefs(on: db)
    }

    public func activeBlobRefsForChangedInTx(changedByTable: [String: Set<String>]) throws -> [ActiveBlobRef] {
        var refs: [ActiveBlobRef] = []
        for tableName in changedByTable.keys.sorted(by: utf8LessThan) {
            guard let provider = blobProvidersByTable[tableName],
                  let pks = changedByTable[tableName],
                  !pks.isEmpty
            else { continue }
            refs.append(contentsOf: try provider.activeBlobRefsForPks(db: db, pks: Array(pks)))
        }
        refs.sort { lhs, rhs in
            if lhs.partition != rhs.partition { return lhs.partition < rhs.partition }
            if lhs.ownerTable != rhs.ownerTable { return utf8LessThan(lhs.ownerTable, rhs.ownerTable) }
            if lhs.ownerPk != rhs.ownerPk { return utf8LessThan(lhs.ownerPk, rhs.ownerPk) }
            return utf8LessThan(lhs.sha256, rhs.sha256)
        }
        return refs
    }

    public func extractBlobRefs(from row: SyncRow) throws -> [ActiveBlobRef] {
        guard let provider = blobProvidersByTable[row.table] else { return [] }
        return try provider.extractBlobRefs(from: row)
    }

    public func listAcceptedCreationsForTables(
        on targetDb: SqliteDatabase,
        tables: [String: [SyncRow]]
    ) throws -> [AcceptedMobileTypeCreationRecord] {
        try targetDb.inRead {
            var out: [AcceptedMobileTypeCreationRecord] = []
            for registry in acceptedCreationRegistries {
                guard let rows = tables[registry.tableName], !rows.isEmpty else { continue }
                let pks = rows.map(\.pk)
                out.append(contentsOf: try registry.listAcceptedForTypePks(db: targetDb, typePks: pks))
            }
            out.sort { utf8LessThan($0.typePk, $1.typePk) }
            return out
        }
    }
}
