import Foundation

public enum SyncRole: String, Sendable, Codable, Equatable {
    case windowsPrimary = "windows_primary"
    case mobileClient = "mobile_client"
}

public enum SyncDeferredReasonCode: String, Sendable, Codable, Equatable {
    case missingType = "MISSING_TYPE"
    case staleTypeSchema = "STALE_TYPE_SCHEMA"
    case invalidFieldValue = "INVALID_FIELD_VALUE"
    case immutableFieldViolation = "IMMUTABLE_FIELD_VIOLATION"
    case unverifiedLegacyTypeCreation = "UNVERIFIED_LEGACY_TYPE_CREATION"
}

public enum SyncDeferredStatus: String, Sendable, Codable, Equatable {
    case pending
    case resolved
    case quarantined
}

public enum SyncOutboxPriority: String, Sendable, Codable, Equatable {
    case interactive
    case backgroundActivity = "background_activity"
    case merge
    case lanRelay = "lan_relay"
}

public extension SyncScalar {
    func toJSONValue() -> JSONValue {
        switch self {
        case .null: return .null
        case .bool(let b): return .bool(b)
        case .int(let i): return .int(i)
        case .double(let d): return .double(d == 0.0 ? 0.0 : d)
        case .string(let s): return .string(s)
        }
    }
}

/// Computes the frozen RFC 8785 (JCS) SHA-256 digest of a mobile type creation event.
/// Matches Python `compute_mobile_type_creation_digest` byte-for-byte.
public func computeMobileTypeCreationDigest(_ row: SyncRow) throws -> String {
    let payloadPairs: [(key: String, value: JSONValue)] = row.payloadEntries.map {
        (key: $0.key, value: $0.value.toJSONValue())
    }
    let eventObj: JSONValue = .object([
        (key: "created_at", value: .string(row.createdAt)),
        (key: "creator_instance_id", value: .string(row.updatedBy)),
        (key: "payload", value: .object(payloadPairs)),
        (key: "pk", value: .string(row.pk)),
        (key: "updated_at", value: .string(row.updatedAt)),
        (key: "updated_by", value: .string(row.updatedBy)),
    ])
    return sha256Hex(try CanonicalJSON.encodeValue(eventObj))
}

public struct MobileTypeCreationProof: Sendable, Codable, Equatable {
    public let typePk: String
    public let creatorInstanceId: String
    public let eventDigest: String

    enum CodingKeys: String, CodingKey {
        case typePk = "type_pk"
        case creatorInstanceId = "creator_instance_id"
        case eventDigest = "event_digest"
    }

    public init(typePk: String, creatorInstanceId: String, eventDigest: String) throws {
        self.typePk = try requireIdentifier(typePk, label: "MobileTypeCreationProof type_pk")
        self.creatorInstanceId = try requireIdentifier(
            creatorInstanceId,
            label: "MobileTypeCreationProof creator_instance_id"
        )
        self.eventDigest = try validateSha256(eventDigest, code: "INVALID_CREATION_PROOF")
    }

    public static func forRow(_ row: SyncRow) throws -> MobileTypeCreationProof {
        try MobileTypeCreationProof(
            typePk: row.pk,
            creatorInstanceId: row.updatedBy,
            eventDigest: try computeMobileTypeCreationDigest(row)
        )
    }
}

public struct RecordTypeDependencyHint: Sendable, Codable, Equatable {
    public let table: String
    public let pk: String
    public let dependsOnTable: String
    public let dependsOnPk: String
    public let typeUpdatedAt: String
    public let typeDeletedAt: String?
    public let typeUpdatedBy: String
    public let typeSchemaDigest: String

    enum CodingKeys: String, CodingKey {
        case table
        case pk
        case dependsOnTable = "depends_on_table"
        case dependsOnPk = "depends_on_pk"
        case typeUpdatedAt = "type_updated_at"
        case typeDeletedAt = "type_deleted_at"
        case typeUpdatedBy = "type_updated_by"
        case typeSchemaDigest = "type_schema_digest"
    }

    public init(
        table: String,
        pk: String,
        dependsOnTable: String,
        dependsOnPk: String,
        typeUpdatedAt: String,
        typeDeletedAt: String?,
        typeUpdatedBy: String,
        typeSchemaDigest: String
    ) throws {
        self.table = try requireIdentifier(table, label: "RecordTypeDependencyHint table")
        self.pk = try requireIdentifier(pk, label: "RecordTypeDependencyHint pk")
        self.dependsOnTable = try requireIdentifier(
            dependsOnTable,
            label: "RecordTypeDependencyHint depends_on_table"
        )
        self.dependsOnPk = try requireIdentifier(
            dependsOnPk,
            label: "RecordTypeDependencyHint depends_on_pk"
        )
        _ = try parseUtcMicros(typeUpdatedAt)
        self.typeUpdatedAt = typeUpdatedAt
        if let del = typeDeletedAt {
            _ = try parseUtcMicros(del)
        }
        self.typeDeletedAt = typeDeletedAt
        self.typeUpdatedBy = try requireIdentifier(
            typeUpdatedBy,
            label: "RecordTypeDependencyHint type_updated_by"
        )
        self.typeSchemaDigest = try validateSha256(typeSchemaDigest, code: "INVALID_DEPENDENCY_HINT")
    }
}

/// Returns true iff `localTypeRow` has reached or surpassed the sender's declared type version.
/// Matches Python `lww_type_version_reached` using strict UTF-8 byte order on strings.
public func lwwTypeVersionReached(
    localTypeRow: SyncRow,
    hint: RecordTypeDependencyHint
) -> Bool {
    let localDigest = localTypeRow.canonicalHash()
    if utf8Equal(localDigest, hint.typeSchemaDigest) {
        return true
    }
    let tsCmp = utf8Compare(localTypeRow.updatedAt, hint.typeUpdatedAt)
    if tsCmp != 0 { return tsCmp > 0 }
    let localDel = localTypeRow.isDeleted ? 1 : 0
    let hintDel = hint.typeDeletedAt != nil ? 1 : 0
    if localDel != hintDel { return localDel > hintDel }
    let actorCmp = utf8Compare(localTypeRow.updatedBy, hint.typeUpdatedBy)
    if actorCmp != 0 { return actorCmp > 0 }
    return utf8Compare(localDigest, hint.typeSchemaDigest) >= 0
}

public struct SyncPublishItem: Sendable, Equatable {
    public let row: SyncRow
    public let creationProof: MobileTypeCreationProof?
    public let dependencyHint: RecordTypeDependencyHint?

    public init(
        row: SyncRow,
        creationProof: MobileTypeCreationProof? = nil,
        dependencyHint: RecordTypeDependencyHint? = nil
    ) {
        self.row = row
        self.creationProof = creationProof
        self.dependencyHint = dependencyHint
    }
}

public struct SyncApplyContext: Sendable, Equatable {
    public let peerInstanceId: String
    public let trustedRole: SyncRole
    public let channelPeerId: String
    public let sourceScope: String
    public let sourceActorId: String
    public let restoreMode: Bool
    public let commitId: String?
    public let creationProofs: [String: MobileTypeCreationProof]
    public let dependencyHints: [String: RecordTypeDependencyHint]
    public let isDeferredReplay: Bool
    public let receivedAt: String?

    public static func hintKey(table: String, pk: String) -> String {
        "\(table)\u{0000}\(pk)"
    }

    public init(
        peerInstanceId: String,
        trustedRole: SyncRole,
        channelPeerId: String,
        sourceScope: String,
        sourceActorId: String,
        restoreMode: Bool = false,
        commitId: String? = nil,
        creationProofs: [String: MobileTypeCreationProof] = [:],
        dependencyHints: [String: RecordTypeDependencyHint] = [:],
        isDeferredReplay: Bool = false,
        receivedAt: String? = nil
    ) throws {
        self.peerInstanceId = try requireIdentifier(peerInstanceId, label: "SyncApplyContext peerInstanceId")
        self.trustedRole = trustedRole
        self.channelPeerId = try requireIdentifier(channelPeerId, label: "SyncApplyContext channelPeerId")
        self.sourceScope = try requireIdentifier(sourceScope, label: "SyncApplyContext sourceScope")
        self.sourceActorId = try requireIdentifier(sourceActorId, label: "SyncApplyContext sourceActorId")
        self.restoreMode = restoreMode
        self.commitId = commitId
        self.creationProofs = creationProofs
        self.dependencyHints = dependencyHints
        self.isDeferredReplay = isDeferredReplay
        if let rec = receivedAt {
            _ = try parseUtcMicros(rec)
        }
        self.receivedAt = receivedAt
    }

    public func dependencyHint(table: String, pk: String) -> RecordTypeDependencyHint? {
        dependencyHints[Self.hintKey(table: table, pk: pk)]
    }

    public func with(
        creationProofs: [String: MobileTypeCreationProof]? = nil,
        dependencyHints: [String: RecordTypeDependencyHint]? = nil,
        receivedAt: String? = nil
    ) throws -> SyncApplyContext {
        try SyncApplyContext(
            peerInstanceId: peerInstanceId,
            trustedRole: trustedRole,
            channelPeerId: channelPeerId,
            sourceScope: sourceScope,
            sourceActorId: sourceActorId,
            restoreMode: restoreMode,
            commitId: commitId,
            creationProofs: creationProofs ?? self.creationProofs,
            dependencyHints: dependencyHints ?? self.dependencyHints,
            isDeferredReplay: isDeferredReplay,
            receivedAt: receivedAt ?? self.receivedAt
        )
    }

    public static func forLanPull(
        peerInstanceId: String,
        trustedRole: SyncRole,
        creationProofs: [MobileTypeCreationProof] = [],
        dependencyHints: [RecordTypeDependencyHint] = []
    ) throws -> SyncApplyContext {
        let proofMap = Dictionary(uniqueKeysWithValues: creationProofs.map { ($0.typePk, $0) })
        let hintMap = Dictionary(
            uniqueKeysWithValues: dependencyHints.map { (Self.hintKey(table: $0.table, pk: $0.pk), $0) }
        )
        return try SyncApplyContext(
            peerInstanceId: peerInstanceId,
            trustedRole: trustedRole,
            channelPeerId: peerInstanceId,
            sourceScope: "lan_pull:\(peerInstanceId)",
            sourceActorId: peerInstanceId,
            creationProofs: proofMap,
            dependencyHints: hintMap
        )
    }

    public static func forLanPush(
        peerInstanceId: String,
        trustedRole: SyncRole = .mobileClient,
        creationProofs: [MobileTypeCreationProof] = [],
        dependencyHints: [RecordTypeDependencyHint] = []
    ) throws -> SyncApplyContext {
        let proofMap = Dictionary(uniqueKeysWithValues: creationProofs.map { ($0.typePk, $0) })
        let hintMap = Dictionary(
            uniqueKeysWithValues: dependencyHints.map { (Self.hintKey(table: $0.table, pk: $0.pk), $0) }
        )
        return try SyncApplyContext(
            peerInstanceId: peerInstanceId,
            trustedRole: trustedRole,
            channelPeerId: peerInstanceId,
            sourceScope: "lan_push:\(peerInstanceId)",
            sourceActorId: peerInstanceId,
            creationProofs: proofMap,
            dependencyHints: hintMap
        )
    }
}

public struct DeferredSyncDependencyError: Error, LocalizedError, Sendable, Equatable {
    public let reasonCode: SyncDeferredReasonCode
    public let dependsOnTable: String
    public let dependsOnPk: String
    public let detail: String
    public let quarantine: Bool
    public let requiredHint: RecordTypeDependencyHint?

    public init(
        reasonCode: SyncDeferredReasonCode,
        dependsOnTable: String,
        dependsOnPk: String,
        detail: String,
        quarantine: Bool = false,
        requiredHint: RecordTypeDependencyHint? = nil
    ) {
        self.reasonCode = reasonCode
        self.dependsOnTable = dependsOnTable
        self.dependsOnPk = dependsOnPk
        self.detail = detail
        self.quarantine = quarantine
        self.requiredHint = requiredHint
    }

    public var errorDescription: String? {
        "[\(reasonCode.rawValue)] \(detail)"
    }
}

public struct SyncInboundWatermark: Sendable, Equatable {
    public let sourceScope: String
    public let sourceActorId: String
    public let receivedThroughSeq: Int64
    public let resolvedThroughSeq: Int64
    public let updatedAt: String?

    public init(
        sourceScope: String,
        sourceActorId: String,
        receivedThroughSeq: Int64 = 0,
        resolvedThroughSeq: Int64 = 0,
        updatedAt: String? = nil
    ) {
        self.sourceScope = sourceScope
        self.sourceActorId = sourceActorId
        self.receivedThroughSeq = receivedThroughSeq
        self.resolvedThroughSeq = resolvedThroughSeq
        self.updatedAt = updatedAt
    }
}

public struct SyncDeferredRow: Sendable, Equatable {
    public let deferredId: String
    public let sourceScope: String
    public let sourceActorId: String
    public let commitId: String?
    public let tableName: String
    public let pk: String
    public let rowSyncSeq: Int64
    public let trustedRole: SyncRole
    public let channelPeerId: String
    public let dependsOnTable: String
    public let dependsOnPk: String
    public let reasonCode: SyncDeferredReasonCode
    public let status: SyncDeferredStatus
    public let lastError: String?
    public let createdAt: String
    public let updatedAt: String

    public init(
        deferredId: String,
        sourceScope: String,
        sourceActorId: String,
        commitId: String?,
        tableName: String,
        pk: String,
        rowSyncSeq: Int64,
        trustedRole: SyncRole,
        channelPeerId: String,
        dependsOnTable: String,
        dependsOnPk: String,
        reasonCode: SyncDeferredReasonCode,
        status: SyncDeferredStatus,
        lastError: String?,
        createdAt: String,
        updatedAt: String
    ) {
        self.deferredId = deferredId
        self.sourceScope = sourceScope
        self.sourceActorId = sourceActorId
        self.commitId = commitId
        self.tableName = tableName
        self.pk = pk
        self.rowSyncSeq = rowSyncSeq
        self.trustedRole = trustedRole
        self.channelPeerId = channelPeerId
        self.dependsOnTable = dependsOnTable
        self.dependsOnPk = dependsOnPk
        self.reasonCode = reasonCode
        self.status = status
        self.lastError = lastError
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct SyncPublishOutboxItem: Sendable, Equatable {
    public let destinationKey: String
    public let tableName: String
    public let pk: String
    public let syncSeq: Int64
    public let priority: SyncOutboxPriority
    public let createdAt: String

    public init(
        destinationKey: String,
        tableName: String,
        pk: String,
        syncSeq: Int64,
        priority: SyncOutboxPriority,
        createdAt: String
    ) {
        self.destinationKey = destinationKey
        self.tableName = tableName
        self.pk = pk
        self.syncSeq = syncSeq
        self.priority = priority
        self.createdAt = createdAt
    }
}
