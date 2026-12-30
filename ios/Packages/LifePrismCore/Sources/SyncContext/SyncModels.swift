import Foundation
import LifePrismShared

// MARK: - Domain Sync Models

public struct SyncHello: Sendable, Equatable {
    public let instanceId: String
    public let protocolVersion: Int64
    public let currentSyncSeq: Int64
    public let serverTimeUtc: String
    public let registeredTables: [String]

    public init(
        instanceId: String,
        protocolVersion: Int64,
        currentSyncSeq: Int64,
        serverTimeUtc: String,
        registeredTables: [String]
    ) throws {
        self.instanceId = try requireIdentifier(instanceId, label: "SyncHello instance_id")
        guard protocolVersion >= 1, currentSyncSeq >= 0 else {
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_HELLO",
                detail: "Invalid protocol_version or current_sync_seq"
            )
        }
        self.protocolVersion = protocolVersion
        self.currentSyncSeq = currentSyncSeq
        _ = try parseUtcMicros(serverTimeUtc)
        self.serverTimeUtc = serverTimeUtc
        var seen = Set<[UInt8]>()
        var cleaned: [String] = []
        for raw in registeredTables {
            let tbl = try requireIdentifier(raw, label: "registered_tables entry")
            if !seen.insert(Array(tbl.utf8)).inserted {
                throw SyncCoreError.validation(
                    code: "INVALID_SYNC_HELLO",
                    detail: "Duplicate table '\(tbl)' in SyncHello"
                )
            }
            cleaned.append(tbl)
        }
        cleaned.sort { utf8LessThan($0, $1) }
        self.registeredTables = cleaned
    }
}

public struct SyncCursor: Sendable, Equatable {
    public let peerInstanceId: String
    public let lastPulledSeq: Int64
    public let lastPushedSeq: Int64
    public let lastSyncedAt: String?

    public init(
        peerInstanceId: String,
        lastPulledSeq: Int64 = 0,
        lastPushedSeq: Int64 = 0,
        lastSyncedAt: String? = nil
    ) {
        self.peerInstanceId = peerInstanceId
        self.lastPulledSeq = lastPulledSeq
        self.lastPushedSeq = lastPushedSeq
        self.lastSyncedAt = lastSyncedAt
    }
}

public struct SyncChangesBatch: Sendable, Equatable {
    public let fromInstanceId: String
    public let maxSeq: Int64
    public let tables: [String: [SyncRow]]
    public let creationProofs: [MobileTypeCreationProof]
    public let dependencyHints: [RecordTypeDependencyHint]
    public let encodedWireData: Data?

    public var rowCount: Int {
        tables.values.reduce(0) { $0 + $1.count }
    }

    public init(
        fromInstanceId: String,
        maxSeq: Int64,
        tables: [String: [SyncRow]],
        creationProofs: [MobileTypeCreationProof] = [],
        dependencyHints: [RecordTypeDependencyHint] = [],
        encodedWireData: Data? = nil
    ) throws {
        self.fromInstanceId = try requireIdentifier(fromInstanceId, label: "from_instance_id")
        guard maxSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_BATCH", detail: "max_seq must be >= 0")
        }
        self.maxSeq = maxSeq
        for (tableName, rows) in tables {
            var seenPks = Set<[UInt8]>()
            for row in rows {
                guard utf8Equal(row.table, tableName) else {
                    throw SyncCoreError.validation(
                        code: "INVALID_SYNC_BATCH",
                        detail: "Row table '\(row.table)' does not match batch key '\(tableName)'"
                    )
                }
                guard row.syncSeq <= maxSeq else {
                    throw SyncCoreError.validation(
                        code: "INVALID_SYNC_BATCH",
                        detail: "Row (\(tableName), \(row.pk)) sync_seq \(row.syncSeq) exceeds batch max_seq \(maxSeq)"
                    )
                }
                if !seenPks.insert(Array(row.pk.utf8)).inserted {
                    throw SyncCoreError.validation(
                        code: "INVALID_SYNC_BATCH",
                        detail: "Duplicate pk '\(row.pk)' in table '\(tableName)'"
                    )
                }
            }
        }
        var seenProofs = Set<[UInt8]>()
        for proof in creationProofs {
            if !seenProofs.insert(Array(proof.typePk.utf8)).inserted {
                throw SyncCoreError.validation(
                    code: "INVALID_SYNC_BATCH",
                    detail: "Duplicate creation_proof type_pk '\(proof.typePk)'"
                )
            }
        }
        var seenHints = Set<[UInt8]>()
        for hint in dependencyHints {
            let hkey = Array("\(hint.table)\u{0000}\(hint.pk)".utf8)
            if !seenHints.insert(hkey).inserted {
                throw SyncCoreError.validation(
                    code: "INVALID_SYNC_BATCH",
                    detail: "Duplicate dependency_hint for (\(hint.table), \(hint.pk))"
                )
            }
        }
        self.tables = tables
        self.creationProofs = creationProofs.sorted { utf8LessThan($0.typePk, $1.typePk) }
        self.dependencyHints = dependencyHints.sorted { lhs, rhs in
            let tblCmp = utf8Compare(lhs.table, rhs.table)
            if tblCmp != 0 { return tblCmp < 0 }
            return utf8LessThan(lhs.pk, rhs.pk)
        }
        self.encodedWireData = encodedWireData
    }

    public static func == (lhs: SyncChangesBatch, rhs: SyncChangesBatch) -> Bool {
        utf8Equal(lhs.fromInstanceId, rhs.fromInstanceId)
            && lhs.maxSeq == rhs.maxSeq
            && lhs.tables == rhs.tables
            && lhs.creationProofs == rhs.creationProofs
            && lhs.dependencyHints == rhs.dependencyHints
    }
}

public struct SyncChangesPage: Sendable, Equatable {
    public let batch: SyncChangesBatch
    public let upperSeq: Int64
    public let currentSeq: Int64
    public let hasMore: Bool
    public let encodedWireData: Data?

    public init(
        batch: SyncChangesBatch,
        upperSeq: Int64,
        currentSeq: Int64,
        hasMore: Bool,
        encodedWireData: Data? = nil
    ) throws {
        guard upperSeq >= 0, currentSeq >= 0 else {
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_PAGE",
                detail: "SyncChangesPage upper_seq (\(upperSeq)) and current_seq (\(currentSeq)) must be >= 0"
            )
        }
        guard batch.maxSeq <= upperSeq else {
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_PAGE",
                detail: "SyncChangesPage max_seq (\(batch.maxSeq)) exceeds upper_seq (\(upperSeq))"
            )
        }
        guard upperSeq <= currentSeq else {
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_PAGE",
                detail: "SyncChangesPage upper_seq (\(upperSeq)) exceeds current_seq (\(currentSeq))"
            )
        }
        if hasMore {
            guard batch.rowCount > 0 else {
                throw SyncCoreError.validation(
                    code: "INVALID_SYNC_PAGE",
                    detail: "SyncChangesPage with has_more=true must contain at least one row"
                )
            }
        } else {
            guard batch.maxSeq == upperSeq else {
                throw SyncCoreError.validation(
                    code: "INVALID_SYNC_PAGE",
                    detail: "Final SyncChangesPage (has_more=false) must advance max_seq (\(batch.maxSeq)) to upper_seq (\(upperSeq))"
                )
            }
        }
        self.batch = batch
        self.upperSeq = upperSeq
        self.currentSeq = currentSeq
        self.hasMore = hasMore
        self.encodedWireData = encodedWireData
    }

    public static func == (lhs: SyncChangesPage, rhs: SyncChangesPage) -> Bool {
        lhs.batch == rhs.batch
            && lhs.upperSeq == rhs.upperSeq
            && lhs.currentSeq == rhs.currentSeq
            && lhs.hasMore == rhs.hasMore
    }
}

public struct PushAck: Sendable, Equatable {
    public let hostInstanceId: String
    public let ackedClientSeq: Int64
    public let mutated: Int64
    public let hostCurrentSeq: Int64
    public let requiresRepull: Bool

    public init(
        hostInstanceId: String,
        ackedClientSeq: Int64,
        mutated: Int64,
        hostCurrentSeq: Int64,
        requiresRepull: Bool
    ) {
        self.hostInstanceId = hostInstanceId
        self.ackedClientSeq = ackedClientSeq
        self.mutated = mutated
        self.hostCurrentSeq = hostCurrentSeq
        self.requiresRepull = requiresRepull
    }
}

public struct BlobChunk: Sendable, Equatable {
    public let sha256: String
    public let offset: Int64
    public let totalSize: Int64
    public let data: Data
    public let eof: Bool

    public init(sha256: String, offset: Int64, totalSize: Int64, data: Data, eof: Bool) {
        self.sha256 = sha256
        self.offset = offset
        self.totalSize = totalSize
        self.data = data
        self.eof = eof
    }
}

public struct BlobSyncSummary: Sendable, Equatable {
    public let blobsDownloaded: Int
    public let blobsUploaded: Int
    public let bytesDownloaded: Int64
    public let bytesUploaded: Int64
    public let blobsSkippedMissing: Int

    public init(
        blobsDownloaded: Int = 0,
        blobsUploaded: Int = 0,
        bytesDownloaded: Int64 = 0,
        bytesUploaded: Int64 = 0,
        blobsSkippedMissing: Int = 0
    ) {
        self.blobsDownloaded = blobsDownloaded
        self.blobsUploaded = blobsUploaded
        self.bytesDownloaded = bytesDownloaded
        self.bytesUploaded = bytesUploaded
        self.blobsSkippedMissing = blobsSkippedMissing
    }
}

public struct SyncSummary: Sendable, Equatable {
    /// The peer receipt reports row convergence separately from local file availability.
    public var isComplete: Bool { converged && blobsSkippedMissing == 0 }

    public let peerInstanceId: String
    public let rounds: Int
    public let pulledRows: Int
    public let localMutated: Int
    public let pushedRows: Int
    public let remoteMutated: Int
    public let blobsDownloaded: Int
    public let blobsUploaded: Int
    public let bytesDownloaded: Int64
    public let bytesUploaded: Int64
    public let blobsSkippedMissing: Int
    public let pullPages: Int
    public let pushPages: Int
    public let stopReason: SyncStopReason
    public let converged: Bool

    public init(
        peerInstanceId: String,
        rounds: Int,
        pulledRows: Int,
        localMutated: Int,
        pushedRows: Int,
        remoteMutated: Int,
        blobsDownloaded: Int,
        blobsUploaded: Int,
        bytesDownloaded: Int64,
        bytesUploaded: Int64,
        blobsSkippedMissing: Int = 0,
        pullPages: Int = 0,
        pushPages: Int = 0,
        stopReason: SyncStopReason = .converged,
        converged: Bool
    ) {
        self.peerInstanceId = peerInstanceId
        self.rounds = rounds
        self.pulledRows = pulledRows
        self.localMutated = localMutated
        self.pushedRows = pushedRows
        self.remoteMutated = remoteMutated
        self.blobsDownloaded = blobsDownloaded
        self.blobsUploaded = blobsUploaded
        self.bytesDownloaded = bytesDownloaded
        self.bytesUploaded = bytesUploaded
        self.blobsSkippedMissing = blobsSkippedMissing
        self.pullPages = pullPages
        self.pushPages = pushPages
        self.stopReason = stopReason
        self.converged = converged
    }
}

// MARK: - Wire DTOs (1:1 with `backend/src/lifeprism/adapters/sync/wire.py`)

public struct PairClaimRequestWire: Sendable, Codable {
    public let pairCode: String
    public let displayName: String
    public let clientInstanceId: String

    enum CodingKeys: String, CodingKey {
        case pairCode = "pair_code"
        case displayName = "display_name"
        case clientInstanceId = "client_instance_id"
    }

    public init(pairCode: String, displayName: String, clientInstanceId: String) {
        self.pairCode = pairCode
        self.displayName = displayName
        self.clientInstanceId = clientInstanceId
    }
}

public struct PairClaimResponseWire: Sendable, Codable, Equatable {
    public let peerId: String
    public let peerInstanceId: String
    public let displayName: String
    public let bearerToken: String
    public let hostInstanceId: String
    public let protocolVersion: Int64
    public let createdAt: String

    enum CodingKeys: String, CodingKey {
        case peerId = "peer_id"
        case peerInstanceId = "peer_instance_id"
        case displayName = "display_name"
        case bearerToken = "bearer_token"
        case hostInstanceId = "host_instance_id"
        case protocolVersion = "protocol_version"
        case createdAt = "created_at"
    }
}

public struct SyncHelloWire: Sendable, Codable {
    public let instanceId: String
    public let protocolVersion: Int64
    public let currentSyncSeq: Int64
    public let serverTimeUtc: String
    public let registeredTables: [String]

    enum CodingKeys: String, CodingKey {
        case instanceId = "instance_id"
        case protocolVersion = "protocol_version"
        case currentSyncSeq = "current_sync_seq"
        case serverTimeUtc = "server_time_utc"
        case registeredTables = "registered_tables"
    }

    public func toDomain() throws -> SyncHello {
        try SyncHello(
            instanceId: instanceId,
            protocolVersion: protocolVersion,
            currentSyncSeq: currentSyncSeq,
            serverTimeUtc: serverTimeUtc,
            registeredTables: registeredTables
        )
    }
}

public struct SyncRowWire: Sendable, Codable {
    public let table: String
    public let pk: String
    public let payload: [String: SyncScalar]
    public let createdAt: String
    public let updatedAt: String
    public let updatedBy: String
    public let deletedAt: String?
    public let receivedFromPeer: String?
    public let syncSeq: Int64

    enum CodingKeys: String, CodingKey {
        case table
        case pk
        case payload
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case updatedBy = "updated_by"
        case deletedAt = "deleted_at"
        case receivedFromPeer = "received_from_peer"
        case syncSeq = "sync_seq"
    }

    public init(from row: SyncRow) {
        self.table = row.table
        self.pk = row.pk
        var dict: [String: SyncScalar] = [:]
        dict.reserveCapacity(row.payloadEntries.count)
        for entry in row.payloadEntries {
            dict[entry.key] = entry.value
        }
        self.payload = dict
        self.createdAt = row.createdAt
        self.updatedAt = row.updatedAt
        self.updatedBy = row.updatedBy
        self.deletedAt = row.deletedAt
        self.receivedFromPeer = row.receivedFromPeer
        self.syncSeq = row.syncSeq
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.table = try c.decode(String.self, forKey: .table)
        self.pk = try c.decode(String.self, forKey: .pk)
        self.payload = try c.decode([String: SyncScalar].self, forKey: .payload)
        self.createdAt = try c.decode(String.self, forKey: .createdAt)
        self.updatedAt = try c.decode(String.self, forKey: .updatedAt)
        self.updatedBy = try c.decode(String.self, forKey: .updatedBy)
        self.deletedAt = try c.decodeIfPresent(String.self, forKey: .deletedAt)
        self.receivedFromPeer = try c.decodeIfPresent(String.self, forKey: .receivedFromPeer)
        self.syncSeq = try c.decodeIfPresent(Int64.self, forKey: .syncSeq) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(table, forKey: .table)
        try c.encode(pk, forKey: .pk)
        try c.encode(payload, forKey: .payload)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(updatedBy, forKey: .updatedBy)
        try c.encode(deletedAt, forKey: .deletedAt)
        try c.encode(receivedFromPeer, forKey: .receivedFromPeer)
        try c.encode(syncSeq, forKey: .syncSeq)
    }

    public func toDomain() throws -> SyncRow {
        try SyncRow(
            table: table,
            pk: pk,
            payloadDict: payload,
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt,
            receivedFromPeer: receivedFromPeer,
            syncSeq: syncSeq
        )
    }
}

public struct SyncChangesBatchWire: Sendable, Codable {
    public let fromInstanceId: String
    public let maxSeq: Int64
    public let tables: [String: [SyncRowWire]]
    public let creationProofs: [MobileTypeCreationProof]
    public let dependencyHints: [RecordTypeDependencyHint]
    public let hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case fromInstanceId = "from_instance_id"
        case maxSeq = "max_seq"
        case tables
        case creationProofs = "creation_proofs"
        case dependencyHints = "dependency_hints"
        case hasMore = "has_more"
    }

    public init(from batch: SyncChangesBatch, hasMore: Bool = false) {
        self.fromInstanceId = batch.fromInstanceId
        self.maxSeq = batch.maxSeq
        self.tables = batch.tables.mapValues { $0.map { SyncRowWire(from: $0) } }
        self.creationProofs = batch.creationProofs
        self.dependencyHints = batch.dependencyHints
        self.hasMore = hasMore
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.fromInstanceId = try c.decode(String.self, forKey: .fromInstanceId)
        self.maxSeq = try c.decode(Int64.self, forKey: .maxSeq)
        self.tables = try c.decode([String: [SyncRowWire]].self, forKey: .tables)
        self.creationProofs = try c.decodeIfPresent([MobileTypeCreationProof].self, forKey: .creationProofs) ?? []
        self.dependencyHints = try c.decodeIfPresent([RecordTypeDependencyHint].self, forKey: .dependencyHints) ?? []
        self.hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
    }

    public func toDomain() throws -> SyncChangesBatch {
        if hasMore {
            throw SyncCoreError.validation(
                code: "UNSUPPORTED_PAGINATION",
                detail: "Push batches MUST set has_more=false; use SyncChangesPageWire for paginated pull responses"
            )
        }
        var domainTables: [String: [SyncRow]] = [:]
        domainTables.reserveCapacity(tables.count)
        for (tbl, wireRows) in tables {
            domainTables[tbl] = try wireRows.map { try $0.toDomain() }
        }
        return try SyncChangesBatch(
            fromInstanceId: fromInstanceId,
            maxSeq: maxSeq,
            tables: domainTables,
            creationProofs: creationProofs,
            dependencyHints: dependencyHints
        )
    }
}

public struct SyncChangesPageWire: Sendable, Codable {
    public let fromInstanceId: String
    public let maxSeq: Int64
    public let upperSeq: Int64
    public let currentSeq: Int64
    public let tables: [String: [SyncRowWire]]
    public let creationProofs: [MobileTypeCreationProof]
    public let dependencyHints: [RecordTypeDependencyHint]
    public let hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case fromInstanceId = "from_instance_id"
        case maxSeq = "max_seq"
        case upperSeq = "upper_seq"
        case currentSeq = "current_seq"
        case tables
        case creationProofs = "creation_proofs"
        case dependencyHints = "dependency_hints"
        case hasMore = "has_more"
    }

    public init(from page: SyncChangesPage) {
        self.fromInstanceId = page.batch.fromInstanceId
        self.maxSeq = page.batch.maxSeq
        self.upperSeq = page.upperSeq
        self.currentSeq = page.currentSeq
        self.tables = page.batch.tables.mapValues { $0.map { SyncRowWire(from: $0) } }
        self.creationProofs = page.batch.creationProofs
        self.dependencyHints = page.batch.dependencyHints
        self.hasMore = page.hasMore
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.fromInstanceId = try c.decode(String.self, forKey: .fromInstanceId)
        self.maxSeq = try c.decode(Int64.self, forKey: .maxSeq)
        self.upperSeq = try c.decode(Int64.self, forKey: .upperSeq)
        self.currentSeq = try c.decode(Int64.self, forKey: .currentSeq)
        self.tables = try c.decode([String: [SyncRowWire]].self, forKey: .tables)
        self.creationProofs = try c.decodeIfPresent([MobileTypeCreationProof].self, forKey: .creationProofs) ?? []
        self.dependencyHints = try c.decodeIfPresent([RecordTypeDependencyHint].self, forKey: .dependencyHints) ?? []
        self.hasMore = try c.decode(Bool.self, forKey: .hasMore)
    }

    public func toDomain() throws -> SyncChangesPage {
        var domainTables: [String: [SyncRow]] = [:]
        domainTables.reserveCapacity(tables.count)
        for (tbl, wireRows) in tables {
            domainTables[tbl] = try wireRows.map { try $0.toDomain() }
        }
        let batch = try SyncChangesBatch(
            fromInstanceId: fromInstanceId,
            maxSeq: maxSeq,
            tables: domainTables,
            creationProofs: creationProofs,
            dependencyHints: dependencyHints
        )
        return try SyncChangesPage(
            batch: batch,
            upperSeq: upperSeq,
            currentSeq: currentSeq,
            hasMore: hasMore
        )
    }
}

public struct PushAckWire: Sendable, Codable {
    public let hostInstanceId: String
    public let ackedClientSeq: Int64
    public let mutated: Int64
    public let hostCurrentSeq: Int64
    public let requiresRepull: Bool

    enum CodingKeys: String, CodingKey {
        case hostInstanceId = "host_instance_id"
        case ackedClientSeq = "acked_client_seq"
        case mutated
        case hostCurrentSeq = "host_current_seq"
        case requiresRepull = "requires_repull"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.hostInstanceId = try c.decode(String.self, forKey: .hostInstanceId)
        self.ackedClientSeq = try c.decode(Int64.self, forKey: .ackedClientSeq)
        self.mutated = try c.decode(Int64.self, forKey: .mutated)
        self.hostCurrentSeq = try c.decode(Int64.self, forKey: .hostCurrentSeq)
        self.requiresRepull = try c.decodeIfPresent(Bool.self, forKey: .requiresRepull) ?? false
    }

    public func toDomain() throws -> PushAck {
        _ = try requireIdentifier(hostInstanceId, label: "host_instance_id")
        guard ackedClientSeq >= 0, mutated >= 0, hostCurrentSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_PUSH_ACK", detail: "Negative counters in PushAck")
        }
        return PushAck(
            hostInstanceId: hostInstanceId,
            ackedClientSeq: ackedClientSeq,
            mutated: mutated,
            hostCurrentSeq: hostCurrentSeq,
            requiresRepull: requiresRepull
        )
    }
}

public struct MissingBlobsRequestWire: Sendable, Codable {
    public let sha256List: [String]

    enum CodingKeys: String, CodingKey {
        case sha256List = "sha256_list"
    }

    public init(sha256List: [String]) {
        self.sha256List = sha256List
    }
}

public struct MissingBlobsResponseWire: Sendable, Codable {
    public let missing: [String]
}

public struct BlobUploadOffsetResponseWire: Sendable, Codable {
    public let sha256: String
    public let offset: Int64
}

public struct BlobChunkAckResponseWire: Sendable, Codable {
    public let sha256: String
    public let nextOffset: Int64

    enum CodingKeys: String, CodingKey {
        case sha256
        case nextOffset = "next_offset"
    }
}

public struct BlobFinalizeResponseWire: Sendable, Codable {
    public let sha256: String
    public let committed: Bool
}

public struct LanSessionAcquireRequestWire: Sendable, Codable {
    public let ttlSeconds: Double

    enum CodingKeys: String, CodingKey {
        case ttlSeconds = "ttl_seconds"
    }

    public init(ttlSeconds: Double = SyncProtocolConstants.defaultLanSessionTtlSeconds) {
        self.ttlSeconds = ttlSeconds
    }
}

public struct LanSessionLeaseResponseWire: Sendable, Codable {
    public let sessionId: String
    public let peerInstanceId: String
    public let leaseGeneration: Int64
    public let expiresAt: String
    public let ttlSeconds: Double

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case peerInstanceId = "peer_instance_id"
        case leaseGeneration = "lease_generation"
        case expiresAt = "expires_at"
        case ttlSeconds = "ttl_seconds"
    }

    public func toDomain() throws -> LanSyncSessionLease {
        _ = try requireIdentifier(sessionId, label: "session_id")
        _ = try requireIdentifier(peerInstanceId, label: "peer_instance_id")
        guard leaseGeneration >= 1 else {
            throw SyncCoreError.validation(code: "INVALID_SESSION_LEASE", detail: "lease_generation must be >= 1")
        }
        _ = try parseUtcMicros(expiresAt)
        return LanSyncSessionLease(
            sessionId: sessionId,
            peerInstanceId: peerInstanceId,
            leaseGeneration: leaseGeneration,
            expiresAt: expiresAt,
            ttlSeconds: ttlSeconds
        )
    }
}

public struct LanSessionHeartbeatRequestWire: Sendable, Codable {
    public let sessionId: String
    public let leaseGeneration: Int64
    public let ttlSeconds: Double?

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case leaseGeneration = "lease_generation"
        case ttlSeconds = "ttl_seconds"
    }

    public init(sessionId: String, leaseGeneration: Int64, ttlSeconds: Double? = nil) {
        self.sessionId = sessionId
        self.leaseGeneration = leaseGeneration
        self.ttlSeconds = ttlSeconds
    }
}

public struct LanSessionReleaseRequestWire: Sendable, Codable {
    public let sessionId: String
    public let leaseGeneration: Int64

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case leaseGeneration = "lease_generation"
    }

    public init(sessionId: String, leaseGeneration: Int64) {
        self.sessionId = sessionId
        self.leaseGeneration = leaseGeneration
    }
}

public struct ErrorEnvelopeWire: Sendable, Codable {
    public let code: String?
    public let detail: String?
    public let table: String?
    public let pk: String?
    public let syncSeq: Int64?
    public let limitBytes: Int?

    enum CodingKeys: String, CodingKey {
        case code
        case detail
        case table
        case pk
        case syncSeq = "sync_seq"
        case limitBytes = "limit_bytes"
    }
}
