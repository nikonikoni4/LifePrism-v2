import Foundation

/// Three-state local resource lifecycle matching `backend/src/lifeprism/shared/occ.py` and ADR A.
public enum ResourceState: String, Sendable, Equatable {
    case absent = "absent"
    case active = "active"
    case deleted = "deleted"
}

public enum StaleVersionCode: String, Sendable, Equatable {
    case staleVersion = "STALE_VERSION"
    case instanceMismatch = "INSTANCE_MISMATCH"
}

/// Explicit three-state local optimistic concurrency baseline bound to one local SQLite instance.
public struct ExpectedVersion: Sendable, Equatable {
    public let instanceId: String
    public let state: ResourceState
    public let syncSeq: Int64

    public init(instanceId: String, state: ResourceState, syncSeq: Int64) throws {
        self.instanceId = try requireIdentifier(instanceId, label: "expected_instance_id")
        guard syncSeq >= 0 else {
            throw SyncCoreError.validation(
                code: "INVALID_EXPECTED_VERSION",
                detail: "expected_sync_seq must be >= 0, got \(syncSeq)"
            )
        }
        switch state {
        case .absent:
            guard syncSeq == 0 else {
                throw SyncCoreError.validation(
                    code: "INVALID_EXPECTED_VERSION",
                    detail: "expected_sync_seq must be 0 when expected_state is 'absent'"
                )
            }
        case .active, .deleted:
            guard syncSeq >= 1 else {
                throw SyncCoreError.validation(
                    code: "INVALID_EXPECTED_VERSION",
                    detail: "expected_sync_seq must be >= 1 when expected_state is '\(state.rawValue)'"
                )
            }
        }
        self.state = state
        self.syncSeq = syncSeq
    }

    public static func absent(instanceId: String) throws -> ExpectedVersion {
        try ExpectedVersion(instanceId: instanceId, state: .absent, syncSeq: 0)
    }

    public static func active(instanceId: String, syncSeq: Int64) throws -> ExpectedVersion {
        try ExpectedVersion(instanceId: instanceId, state: .active, syncSeq: syncSeq)
    }

    public static func deleted(instanceId: String, syncSeq: Int64) throws -> ExpectedVersion {
        try ExpectedVersion(instanceId: instanceId, state: .deleted, syncSeq: syncSeq)
    }

    public static func fromSnapshot<Payload: Sendable & Equatable>(
        _ snapshot: VersionSnapshot<Payload>
    ) throws -> ExpectedVersion {
        try ExpectedVersion(
            instanceId: snapshot.instanceId,
            state: snapshot.state,
            syncSeq: snapshot.syncSeq
        )
    }

    public static func == (lhs: ExpectedVersion, rhs: ExpectedVersion) -> Bool {
        utf8Equal(lhs.instanceId, rhs.instanceId)
            && lhs.state == rhs.state
            && lhs.syncSeq == rhs.syncSeq
    }
}

/// Authoritative in-transaction resource state snapshot used for OCC checks, reads, and conflict recovery.
public struct VersionSnapshot<Payload: Sendable & Equatable>: Sendable, Equatable {
    public let resourceType: String
    public let resourceId: String
    public let instanceId: String
    public let state: ResourceState
    public let syncSeq: Int64
    public let deletedAt: String?
    public let latest: Payload?

    public init(
        resourceType: String,
        resourceId: String,
        instanceId: String,
        state: ResourceState,
        syncSeq: Int64,
        deletedAt: String? = nil,
        latest: Payload? = nil
    ) throws {
        self.resourceType = try requireIdentifier(resourceType, label: "resource_type")
        self.resourceId = try requireIdentifier(resourceId, label: "resource_id")
        self.instanceId = try requireIdentifier(instanceId, label: "instance_id")
        guard syncSeq >= 0 else {
            throw SyncCoreError.validation(
                code: "INVALID_VERSION_SNAPSHOT",
                detail: "sync_seq must be >= 0"
            )
        }
        if let deletedAt = deletedAt {
            _ = try parseUtcMicros(deletedAt)
        }
        switch state {
        case .absent:
            guard syncSeq == 0, deletedAt == nil, latest == nil else {
                throw SyncCoreError.validation(
                    code: "INVALID_VERSION_SNAPSHOT",
                    detail: "Absent VersionSnapshot must have sync_seq == 0, deleted_at == nil, latest == nil"
                )
            }
        case .active:
            guard syncSeq >= 1, deletedAt == nil else {
                throw SyncCoreError.validation(
                    code: "INVALID_VERSION_SNAPSHOT",
                    detail: "Active VersionSnapshot must have sync_seq >= 1 and deleted_at == nil"
                )
            }
        case .deleted:
            guard syncSeq >= 1, deletedAt != nil, latest == nil else {
                throw SyncCoreError.validation(
                    code: "INVALID_VERSION_SNAPSHOT",
                    detail: "Deleted VersionSnapshot must have sync_seq >= 1, non-nil deleted_at, latest == nil"
                )
            }
        }
        self.state = state
        self.syncSeq = syncSeq
        self.deletedAt = deletedAt
        self.latest = latest
    }

    public func toExpectedVersion() throws -> ExpectedVersion {
        try ExpectedVersion.fromSnapshot(self)
    }

    public static func == (lhs: VersionSnapshot<Payload>, rhs: VersionSnapshot<Payload>) -> Bool {
        let deletedEq: Bool
        switch (lhs.deletedAt, rhs.deletedAt) {
        case (nil, nil): deletedEq = true
        case (let a?, let b?): deletedEq = utf8Equal(a, b)
        default: deletedEq = false
        }
        return utf8Equal(lhs.resourceType, rhs.resourceType)
            && utf8Equal(lhs.resourceId, rhs.resourceId)
            && utf8Equal(lhs.instanceId, rhs.instanceId)
            && lhs.state == rhs.state
            && lhs.syncSeq == rhs.syncSeq
            && deletedEq
            && lhs.latest == rhs.latest
    }
}

public typealias DiaryVersionSnapshot = VersionSnapshot<DiaryEntry>

public struct DiaryDeleteResult: Sendable, Equatable {
    public let deleted: Bool
    public let instanceId: String
    public let resourceState: ResourceState
    public let syncSeq: Int64
    public let deletedAt: String?

    public init(
        deleted: Bool,
        instanceId: String,
        resourceState: ResourceState,
        syncSeq: Int64,
        deletedAt: String?
    ) {
        self.deleted = deleted
        self.instanceId = instanceId
        self.resourceState = resourceState
        self.syncSeq = syncSeq
        self.deletedAt = deletedAt
    }
}

/// Extensible typed payload carried atomically inside `SyncCoreError.staleVersion`.
public enum OccConflictPayload: Sendable, Equatable {
    case none
    case diary(DiaryEntry)
}

/// Structured in-transaction OCC conflict context captured at the exact moment verification fails.
public struct StaleVersionContext: Sendable, Equatable {
    public let code: StaleVersionCode
    public let resourceType: String
    public let resourceId: String
    public let expected: ExpectedVersion
    public let actualInstanceId: String
    public let actualState: ResourceState
    public let actualSyncSeq: Int64
    public let actualDeletedAt: String?
    public let latestPayload: OccConflictPayload

    public init(
        code: StaleVersionCode,
        resourceType: String,
        resourceId: String,
        expected: ExpectedVersion,
        actualInstanceId: String,
        actualState: ResourceState,
        actualSyncSeq: Int64,
        actualDeletedAt: String? = nil,
        latestPayload: OccConflictPayload = .none
    ) {
        self.code = code
        self.resourceType = resourceType
        self.resourceId = resourceId
        self.expected = expected
        self.actualInstanceId = actualInstanceId
        self.actualState = actualState
        self.actualSyncSeq = actualSyncSeq
        self.actualDeletedAt = actualDeletedAt
        self.latestPayload = latestPayload
    }

    public var latestDiary: DiaryEntry? {
        if case .diary(let entry) = latestPayload {
            return entry
        }
        return nil
    }

    public func actualExpectedVersion() throws -> ExpectedVersion {
        try ExpectedVersion(
            instanceId: actualInstanceId,
            state: actualState,
            syncSeq: actualSyncSeq
        )
    }

    public var detail: String {
        switch code {
        case .instanceMismatch:
            return "\(resourceType) '\(resourceId)' belongs to instance '\(actualInstanceId)', not '\(expected.instanceId)'"
        case .staleVersion:
            return "\(resourceType) '\(resourceId)' version mismatch (expected \(expected.state.rawValue)@\(expected.syncSeq), actual \(actualState.rawValue)@\(actualSyncSeq))"
        }
    }
}

/// Validate instance identity first (`INSTANCE_MISMATCH`), then local three-state baseline (`STALE_VERSION`).
public func verifyExpectedVersion<Payload: Sendable & Equatable>(
    expected: ExpectedVersion,
    actual: VersionSnapshot<Payload>,
    mapLatest: (Payload) -> OccConflictPayload
) throws {
    let payload: OccConflictPayload = actual.latest.map(mapLatest) ?? .none
    if !utf8Equal(expected.instanceId, actual.instanceId) {
        throw SyncCoreError.staleVersion(
            StaleVersionContext(
                code: .instanceMismatch,
                resourceType: actual.resourceType,
                resourceId: actual.resourceId,
                expected: expected,
                actualInstanceId: actual.instanceId,
                actualState: actual.state,
                actualSyncSeq: actual.syncSeq,
                actualDeletedAt: actual.deletedAt,
                latestPayload: payload
            )
        )
    }
    if expected.state != actual.state || expected.syncSeq != actual.syncSeq {
        throw SyncCoreError.staleVersion(
            StaleVersionContext(
                code: .staleVersion,
                resourceType: actual.resourceType,
                resourceId: actual.resourceId,
                expected: expected,
                actualInstanceId: actual.instanceId,
                actualState: actual.state,
                actualSyncSeq: actual.syncSeq,
                actualDeletedAt: actual.deletedAt,
                latestPayload: payload
            )
        )
    }
}

public func verifyExpectedDiaryVersion(
    expected: ExpectedVersion,
    actual: DiaryVersionSnapshot
) throws {
    try verifyExpectedVersion(expected: expected, actual: actual) { .diary($0) }
}
