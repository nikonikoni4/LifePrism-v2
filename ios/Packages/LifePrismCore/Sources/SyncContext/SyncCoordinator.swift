import Foundation
import LifePrismShared

public struct S3LeaseToken: Sendable, Equatable {
    public let ownerId: String
    public let leaseGeneration: Int64

    public init(ownerId: String, leaseGeneration: Int64) {
        self.ownerId = ownerId
        self.leaseGeneration = leaseGeneration
    }
}

public struct LanSyncSessionLease: Sendable, Equatable {
    public let sessionId: String
    public let peerInstanceId: String
    public let leaseGeneration: Int64
    public let expiresAt: String
    public let ttlSeconds: Double

    public init(
        sessionId: String,
        peerInstanceId: String,
        leaseGeneration: Int64,
        expiresAt: String,
        ttlSeconds: Double
    ) {
        self.sessionId = sessionId
        self.peerInstanceId = peerInstanceId
        self.leaseGeneration = leaseGeneration
        self.expiresAt = expiresAt
        self.ttlSeconds = ttlSeconds
    }
}

public enum SyncChannelState: String, Sendable, Equatable {
    case idle = "IDLE"
    case s3Active = "S3_ACTIVE"
    case lanActive = "LAN_ACTIVE"
    case draining = "DRAINING"
}

public enum SyncLanMode: String, Sendable, Equatable {
    case session
    case legacy
    case client
}

public struct SyncCoordinatorSnapshot: Sendable, Equatable {
    public let state: SyncChannelState
    public let s3Enabled: Bool
    public let generation: Int64
    public let ownerId: String?
    public let lanMode: SyncLanMode?
    public let lanSessionId: String?
    public let lanPeerId: String?
    public let inFlightCount: Int
    public let commitPermitsActive: Int
}

/// Single-channel mutual exclusion & generation-fenced LAN session lease coordinator.
/// Mirrors Python `SyncCoordinator` 1:1 using a short `NSLock`-protected state core
/// (zero actor hops inside SQLite transactions; lock order is strictly `DB lock -> Coordinator lock`).
public final class SyncCoordinator: @unchecked Sendable {
    private enum DrainTarget {
        case idle
        case s3
        case lanSession
        case lanClient
    }

    private let clock: any SyncClock
    private let lock = NSLock()

    private var _s3Enabled: Bool
    private var state: SyncChannelState = .idle
    private var nextGeneration: Int64 = 0

    private var ownerId: String?
    private var generation: Int64 = 0
    private var lanMode: SyncLanMode?
    private var lanSessionId: String?
    private var lanPeerId: String?
    private var lanExpiresAtUs: Int64?
    private var lanTtlSeconds: Double = SyncProtocolConstants.defaultLanSessionTtlSeconds

    private var inFlightCount: Int = 0
    private var commitPermitsActive: Int = 0

    private var drainTarget: DrainTarget = .idle
    private var drainOwnerId: String?
    private var drainGeneration: Int64 = 0
    private var drainContinuation: CheckedContinuation<Void, Never>?

    public init(clock: any SyncClock = SystemSyncClock(), s3Enabled: Bool = false) {
        self.clock = clock
        self._s3Enabled = s3Enabled
    }

    public var s3Enabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _s3Enabled
    }

    public func snapshotState() -> SyncCoordinatorSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return SyncCoordinatorSnapshot(
            state: state,
            s3Enabled: _s3Enabled,
            generation: generation,
            ownerId: ownerId,
            lanMode: lanMode,
            lanSessionId: lanSessionId,
            lanPeerId: lanPeerId,
            inFlightCount: inFlightCount,
            commitPermitsActive: commitPermitsActive
        )
    }

    private func allocGenerationLocked() -> Int64 {
        nextGeneration += 1
        return nextGeneration
    }

    private func isLanSessionExpiredLocked(nowUs: Int64) -> Bool {
        state == .lanActive
            && lanMode == .session
            && lanExpiresAtUs != nil
            && nowUs >= (lanExpiresAtUs ?? Int64.max)
    }

    private func resetToIdleLocked() -> CheckedContinuation<Void, Never>? {
        state = .idle
        ownerId = nil
        lanMode = nil
        lanSessionId = nil
        lanPeerId = nil
        lanExpiresAtUs = nil
        drainTarget = .idle
        drainOwnerId = nil
        drainGeneration = 0
        let cont = drainContinuation
        drainContinuation = nil
        return cont
    }

    private func maybeFinishDrainLocked() -> CheckedContinuation<Void, Never>? {
        guard state == .draining, inFlightCount == 0, commitPermitsActive == 0 else {
            return nil
        }
        if drainTarget == .idle && drainOwnerId == nil {
            return resetToIdleLocked()
        }
        let cont = drainContinuation
        drainContinuation = nil
        return cont
    }

    private func cleanupAbortedDrainLocked(expectedOwner: String, expectedGen: Int64) {
        guard state == .draining, drainOwnerId == expectedOwner, drainGeneration == expectedGen else {
            return
        }
        // Cancellation/timeout safety: NEVER zero counts!
        if inFlightCount == 0 && commitPermitsActive == 0 {
            _ = resetToIdleLocked()
        } else {
            drainTarget = .idle
            drainOwnerId = nil
            drainGeneration = 0
            drainContinuation = nil
        }
    }

    private func awaitDrain(
        expectedOwner: String,
        expectedGen: Int64,
        drainTimeoutSeconds: TimeInterval
    ) async throws {
        guard drainTimeoutSeconds >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_TIMEOUT", detail: "drainTimeoutSeconds must be >= 0")
        }
        // Use monotonic uptime for wait-timeout so a frozen/stepped logical SyncClock never spins forever.
        let timeoutNs = UInt64(max(0.0, drainTimeoutSeconds) * 1_000_000_000.0)
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ timeoutNs

        while true {
            if Task.isCancelled {
                lock.withLock {
                    cleanupAbortedDrainLocked(expectedOwner: expectedOwner, expectedGen: expectedGen)
                }
                throw CancellationError()
            }
            let remainingNs: UInt64? = try lock.withLock {
                let stillOwned = (state == .draining && drainOwnerId == expectedOwner && drainGeneration == expectedGen)
                let drained = (inFlightCount == 0 && commitPermitsActive == 0)
                if !stillOwned {
                    throw SyncCoreError.conflict(code: "SYNC_CHANNEL_BUSY", detail: "Sync channel drain state changed unexpectedly")
                }
                if drained {
                    return nil
                }
                let nowNs = DispatchTime.now().uptimeNanoseconds
                if nowNs >= deadlineNs {
                    cleanupAbortedDrainLocked(expectedOwner: expectedOwner, expectedGen: expectedGen)
                    throw SyncCoreError.conflict(code: "SYNC_CHANNEL_DRAIN_TIMEOUT", detail: "Timed out draining in-flight LAN sync operations")
                }
                return deadlineNs - nowNs
            }
            guard let remNs = remainingNs else {
                return
            }

            let sleepNs = min(remNs, 100_000_000)
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let resumeNow: Bool = self.lock.withLock {
                            if self.state != .draining
                                || self.drainOwnerId != expectedOwner
                                || self.drainGeneration != expectedGen
                                || (self.inFlightCount == 0 && self.commitPermitsActive == 0)
                            {
                                return true
                            }
                            self.drainContinuation = cont
                            return false
                        }
                        if resumeNow {
                            cont.resume()
                        }
                    }
                }
                group.addTask {
                    try? await Task.sleep(nanoseconds: sleepNs)
                    let cont: CheckedContinuation<Void, Never>? = self.lock.withLock {
                        let c = self.drainContinuation
                        self.drainContinuation = nil
                        return c
                    }
                    cont?.resume()
                }
                await group.next()
                group.cancelAll()
            }
        }
    }

    public func setS3Enabled(_ enabled: Bool, drainTimeoutSeconds: TimeInterval = 5.0) async throws {
        let step: (cont: CheckedContinuation<Void, Never>?, wait: (owner: String, gen: Int64)?) = lock.withLock {
            _s3Enabled = enabled
            if enabled && state == .lanActive && lanMode == .legacy {
                if inFlightCount == 0 && commitPermitsActive == 0 {
                    return (resetToIdleLocked(), nil)
                }
                let gen = allocGenerationLocked()
                let owner = "enable-s3-\(gen)"
                state = .draining
                drainTarget = .idle
                drainOwnerId = owner
                drainGeneration = gen
                return (nil, (owner, gen))
            }
            return (nil, nil)
        }
        step.cont?.resume()

        if let info = step.wait {
            try await awaitDrain(expectedOwner: info.owner, expectedGen: info.gen, drainTimeoutSeconds: drainTimeoutSeconds)
            let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                (state == .draining && drainOwnerId == info.owner && drainGeneration == info.gen)
                    ? resetToIdleLocked()
                    : nil
            }
            cont?.resume()
        }
    }

    /// Synchronous setter used during startup bootstrap when no in-flight operations exist yet.
    public func setS3EnabledImmediate(_ enabled: Bool) {
        lock.lock()
        _s3Enabled = enabled
        if enabled && state == .lanActive && lanMode == .legacy && inFlightCount == 0 && commitPermitsActive == 0 {
            _ = resetToIdleLocked()
        }
        lock.unlock()
    }

    // MARK: - S3 Exclusive Channel Lease

    public func acquireS3(ownerId reqOwner: String, drainTimeoutSeconds: TimeInterval = 5.0) async throws -> S3LeaseToken {
        let checkedOwner = try requireIdentifier(reqOwner, label: "owner_id")
        enum Step { case granted(S3LeaseToken), drain(Int64) }
        let step: Step = try lock.withLock {
            let nowUs = clock.nowUtcMicros()
            if state == .idle {
                let gen = allocGenerationLocked()
                state = .s3Active
                ownerId = checkedOwner
                generation = gen
                return .granted(S3LeaseToken(ownerId: checkedOwner, leaseGeneration: gen))
            }
            if state == .draining || state == .s3Active {
                throw SyncCoreError.conflict(code: "SYNC_CHANNEL_BUSY", detail: "Sync channel is busy with another operation")
            }
            let canPreempt = isLanSessionExpiredLocked(nowUs: nowUs) || (lanMode == .legacy && _s3Enabled)
            guard canPreempt else {
                throw SyncCoreError.conflict(code: "SYNC_CHANNEL_BUSY", detail: "An active LAN sync session currently holds the sync channel")
            }
            let gen = allocGenerationLocked()
            if inFlightCount == 0 && commitPermitsActive == 0 {
                state = .s3Active
                ownerId = checkedOwner
                generation = gen
                lanMode = nil
                lanSessionId = nil
                lanPeerId = nil
                lanExpiresAtUs = nil
                drainTarget = .idle
                drainOwnerId = nil
                drainGeneration = 0
                return .granted(S3LeaseToken(ownerId: checkedOwner, leaseGeneration: gen))
            }
            state = .draining
            drainTarget = .s3
            drainOwnerId = checkedOwner
            drainGeneration = gen
            return .drain(gen)
        }
        switch step {
        case .granted(let tok):
            return tok
        case .drain(let g):
            try await awaitDrain(expectedOwner: checkedOwner, expectedGen: g, drainTimeoutSeconds: drainTimeoutSeconds)
            return try lock.withLock {
                guard state == .draining, drainOwnerId == checkedOwner, drainGeneration == g, inFlightCount == 0, commitPermitsActive == 0 else {
                    throw SyncCoreError.conflict(code: "SYNC_CHANNEL_BUSY", detail: "Sync channel drain state changed unexpectedly")
                }
                state = .s3Active
                ownerId = checkedOwner
                generation = g
                lanMode = nil
                lanSessionId = nil
                lanPeerId = nil
                lanExpiresAtUs = nil
                drainTarget = .idle
                drainOwnerId = nil
                drainGeneration = 0
                return S3LeaseToken(ownerId: checkedOwner, leaseGeneration: g)
            }
        }
    }

    public func releaseS3(_ token: S3LeaseToken) {
        lock.lock()
        let cont: CheckedContinuation<Void, Never>?
        if state == .s3Active && ownerId == token.ownerId && generation == token.leaseGeneration {
            cont = resetToIdleLocked()
        } else {
            cont = nil
        }
        lock.unlock()
        cont?.resume()
    }

    public func withS3Lease<T>(
        ownerId: String,
        drainTimeoutSeconds: TimeInterval = 5.0,
        _ body: (S3LeaseToken) async throws -> T
    ) async throws -> T {
        let token = try await acquireS3(ownerId: ownerId, drainTimeoutSeconds: drainTimeoutSeconds)
        do {
            let result = try await body(token)
            releaseS3(token)
            return result
        } catch {
            releaseS3(token)
            throw error
        }
    }

    // MARK: - Initiator-Side Local LAN Client Lease

    public func acquireLanClient(ownerId reqOwner: String, drainTimeoutSeconds: TimeInterval = 5.0) async throws -> Int64 {
        let checkedOwner = try requireIdentifier(reqOwner, label: "owner_id")
        enum Step { case granted(Int64), drain(Int64) }
        let step: Step = try lock.withLock {
            let nowUs = clock.nowUtcMicros()
            if state == .idle {
                let gen = allocGenerationLocked()
                state = .lanActive
                lanMode = .client
                ownerId = checkedOwner
                generation = gen
                return .granted(gen)
            }
            if isLanSessionExpiredLocked(nowUs: nowUs) {
                let gen = allocGenerationLocked()
                if inFlightCount == 0 && commitPermitsActive == 0 {
                    state = .lanActive
                    lanMode = .client
                    ownerId = checkedOwner
                    generation = gen
                    lanSessionId = nil
                    lanPeerId = nil
                    lanExpiresAtUs = nil
                    return .granted(gen)
                }
                state = .draining
                drainTarget = .lanClient
                drainOwnerId = checkedOwner
                drainGeneration = gen
                return .drain(gen)
            }
            throw SyncCoreError.conflict(code: "SYNC_CHANNEL_BUSY", detail: "Sync channel is busy with another operation")
        }
        switch step {
        case .granted(let g):
            return g
        case .drain(let g):
            try await awaitDrain(expectedOwner: checkedOwner, expectedGen: g, drainTimeoutSeconds: drainTimeoutSeconds)
            return try lock.withLock {
                guard state == .draining, drainOwnerId == checkedOwner, drainGeneration == g, inFlightCount == 0, commitPermitsActive == 0 else {
                    throw SyncCoreError.conflict(code: "SYNC_CHANNEL_BUSY", detail: "Sync channel drain state changed unexpectedly")
                }
                state = .lanActive
                lanMode = .client
                ownerId = checkedOwner
                generation = g
                lanSessionId = nil
                lanPeerId = nil
                lanExpiresAtUs = nil
                drainTarget = .idle
                drainOwnerId = nil
                drainGeneration = 0
                return g
            }
        }
    }

    public func releaseLanClient(ownerId reqOwner: String, leaseGeneration: Int64) {
        lock.lock()
        let cont: CheckedContinuation<Void, Never>?
        if state == .lanActive && lanMode == .client && ownerId == reqOwner && generation == leaseGeneration {
            cont = resetToIdleLocked()
        } else {
            cont = nil
        }
        lock.unlock()
        cont?.resume()
    }

    public func withLanClientLease<T>(
        ownerId: String,
        drainTimeoutSeconds: TimeInterval = 5.0,
        _ body: (Int64) async throws -> T
    ) async throws -> T {
        let gen = try await acquireLanClient(ownerId: ownerId, drainTimeoutSeconds: drainTimeoutSeconds)
        do {
            let result = try await body(gen)
            releaseLanClient(ownerId: ownerId, leaseGeneration: gen)
            return result
        } catch {
            releaseLanClient(ownerId: ownerId, leaseGeneration: gen)
            throw error
        }
    }

    // MARK: - Host-Side Explicit LAN Session Lease & Synchronous Commit Permit

    private func grantLanSessionLocked(
        peer: String,
        ttlSeconds: Double,
        nowUs: Int64,
        preallocatedGen: Int64? = nil
    ) -> LanSyncSessionLease {
        let gen = preallocatedGen ?? allocGenerationLocked()
        let sid = UUIDv7Generator.shared.next()
        let expiresUs = nowUs + Int64(ttlSeconds * 1_000_000.0)
        state = .lanActive
        lanMode = .session
        ownerId = "lan-peer:\(peer)"
        generation = gen
        lanSessionId = sid
        lanPeerId = peer
        lanExpiresAtUs = expiresUs
        lanTtlSeconds = ttlSeconds
        drainTarget = .idle
        drainOwnerId = nil
        drainGeneration = 0
        return LanSyncSessionLease(
            sessionId: sid,
            peerInstanceId: peer,
            leaseGeneration: gen,
            expiresAt: formatUtcMicros(expiresUs),
            ttlSeconds: ttlSeconds
        )
    }

    public func acquireLanSession(
        peerInstanceId: String,
        ttlSeconds: Double = SyncProtocolConstants.defaultLanSessionTtlSeconds,
        drainTimeoutSeconds: TimeInterval = 5.0
    ) async throws -> LanSyncSessionLease {
        let checkedPeer = try requireIdentifier(peerInstanceId, label: "peer_instance_id")
        guard ttlSeconds >= SyncProtocolConstants.minLanSessionTtlSeconds
            && ttlSeconds <= SyncProtocolConstants.maxLanSessionTtlSeconds
        else {
            throw SyncCoreError.validation(code: "INVALID_SESSION_TTL", detail: "ttlSeconds out of range")
        }

        enum Step { case granted(LanSyncSessionLease), drain(owner: String, gen: Int64) }
        let step: Step = try lock.withLock {
            let nowUs = clock.nowUtcMicros()
            if state == .idle {
                return .granted(grantLanSessionLocked(peer: checkedPeer, ttlSeconds: ttlSeconds, nowUs: nowUs))
            }
            if state == .s3Active || state == .draining {
                throw SyncCoreError.conflict(code: "SYNC_CHANNEL_BUSY", detail: "Sync channel is busy with another operation")
            }
            let samePeer = (lanMode == .session && lanPeerId == checkedPeer)
            let expired = isLanSessionExpiredLocked(nowUs: nowUs)
            guard samePeer || expired else {
                throw SyncCoreError.conflict(code: "SYNC_CHANNEL_BUSY", detail: "Sync channel is currently held by another LAN sync operation")
            }
            let gen = allocGenerationLocked()
            if inFlightCount == 0 && commitPermitsActive == 0 {
                return .granted(grantLanSessionLocked(peer: checkedPeer, ttlSeconds: ttlSeconds, nowUs: nowUs, preallocatedGen: gen))
            }
            let owner = "lan-peer:\(checkedPeer)"
            state = .draining
            drainTarget = .lanSession
            drainOwnerId = owner
            drainGeneration = gen
            return .drain(owner: owner, gen: gen)
        }
        switch step {
        case .granted(let lease):
            return lease
        case .drain(let owner, let gen):
            try await awaitDrain(expectedOwner: owner, expectedGen: gen, drainTimeoutSeconds: drainTimeoutSeconds)
            return try lock.withLock {
                guard state == .draining, drainOwnerId == owner, drainGeneration == gen, inFlightCount == 0, commitPermitsActive == 0 else {
                    throw SyncCoreError.conflict(code: "SYNC_CHANNEL_BUSY", detail: "Sync channel drain state changed unexpectedly")
                }
                return grantLanSessionLocked(peer: checkedPeer, ttlSeconds: ttlSeconds, nowUs: clock.nowUtcMicros(), preallocatedGen: gen)
            }
        }
    }

    public func heartbeatLanSession(
        sessionId: String,
        peerInstanceId: String,
        leaseGeneration: Int64,
        ttlSeconds: Double? = nil
    ) throws -> LanSyncSessionLease {
        lock.lock()
        defer { lock.unlock() }
        let nowUs = clock.nowUtcMicros()
        guard state == .lanActive,
              lanMode == .session,
              lanSessionId == sessionId,
              lanPeerId == peerInstanceId,
              generation == leaseGeneration,
              let exp = lanExpiresAtUs,
              nowUs < exp
        else {
            throw SyncCoreError.conflict(code: "LAN_SESSION_EXPIRED", detail: "LAN sync session has expired or been superseded")
        }
        let effectiveTtl = ttlSeconds ?? lanTtlSeconds
        guard effectiveTtl >= SyncProtocolConstants.minLanSessionTtlSeconds
            && effectiveTtl <= SyncProtocolConstants.maxLanSessionTtlSeconds
        else {
            throw SyncCoreError.validation(code: "INVALID_SESSION_TTL", detail: "ttlSeconds out of range")
        }
        let newExp = nowUs + Int64(effectiveTtl * 1_000_000.0)
        lanExpiresAtUs = newExp
        lanTtlSeconds = effectiveTtl
        return LanSyncSessionLease(
            sessionId: sessionId,
            peerInstanceId: peerInstanceId,
            leaseGeneration: leaseGeneration,
            expiresAt: formatUtcMicros(newExp),
            ttlSeconds: effectiveTtl
        )
    }

    public func releaseLanSession(
        sessionId: String,
        peerInstanceId: String,
        leaseGeneration: Int64,
        drainTimeoutSeconds: TimeInterval = 5.0
    ) async throws {
        enum Step { case done(CheckedContinuation<Void, Never>?), drain(owner: String, gen: Int64) }
        let step: Step = lock.withLock {
            guard state == .lanActive,
                  lanMode == .session,
                  lanSessionId == sessionId,
                  lanPeerId == peerInstanceId,
                  generation == leaseGeneration
            else {
                return .done(nil)
            }
            if inFlightCount == 0 && commitPermitsActive == 0 {
                return .done(resetToIdleLocked())
            }
            let gen = allocGenerationLocked()
            let owner = "release:\(sessionId)"
            state = .draining
            drainTarget = .idle
            drainOwnerId = owner
            drainGeneration = gen
            return .drain(owner: owner, gen: gen)
        }
        switch step {
        case .done(let cont):
            cont?.resume()
        case .drain(let owner, let gen):
            try await awaitDrain(expectedOwner: owner, expectedGen: gen, drainTimeoutSeconds: drainTimeoutSeconds)
            let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                (state == .draining && drainOwnerId == owner && drainGeneration == gen)
                    ? resetToIdleLocked()
                    : nil
            }
            cont?.resume()
        }
    }

    /// Synchronous non-revocable commit permit held across SQLite COMMIT / irreversible file replace.
    /// Returns a release closure matching `SqliteDatabase.inTransaction(beforeCommit:)` and `LocalBlobStore.finalizePartial`.
    public func acquireLanCommitPermit(
        sessionId: String,
        peerInstanceId: String,
        leaseGeneration: Int64
    ) throws -> (() -> Void) {
        lock.lock()
        let nowUs = clock.nowUtcMicros()
        guard state == .lanActive,
              lanMode == .session,
              lanSessionId == sessionId,
              lanPeerId == peerInstanceId,
              generation == leaseGeneration,
              let exp = lanExpiresAtUs,
              nowUs < exp
        else {
            lock.unlock()
            throw SyncCoreError.conflict(code: "LAN_SESSION_EXPIRED", detail: "LAN sync session expired before irreversible commit")
        }
        commitPermitsActive += 1
        lock.unlock()

        let released = LockedBool(false)
        return { [weak self] in
            guard released.compareAndSwapFalseToTrue(), let self else { return }
            self.lock.lock()
            self.commitPermitsActive -= 1
            let cont = self.maybeFinishDrainLocked()
            self.lock.unlock()
            cont?.resume()
        }
    }

    /// Tracks an in-flight explicit LAN session operation.
    public func withLanOperation<T>(
        sessionId: String,
        peerInstanceId: String,
        leaseGeneration: Int64,
        _ body: () throws -> T
    ) throws -> T {
        lock.lock()
        let nowUs = clock.nowUtcMicros()
        guard state == .lanActive,
              lanMode == .session,
              lanSessionId == sessionId,
              lanPeerId == peerInstanceId,
              generation == leaseGeneration,
              let exp = lanExpiresAtUs,
              nowUs < exp
        else {
            lock.unlock()
            throw SyncCoreError.conflict(code: "LAN_SESSION_EXPIRED", detail: "LAN sync session has expired or is not active")
        }
        inFlightCount += 1
        lock.unlock()
        defer {
            lock.lock()
            inFlightCount -= 1
            let cont = maybeFinishDrainLocked()
            lock.unlock()
            cont?.resume()
        }
        return try body()
    }

    /// Tracks a sessionless legacy LAN request when S3 is disabled; fails closed with `LAN_SESSION_REQUIRED` when S3 is enabled.
    public func withLegacyLanOperation<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        if _s3Enabled {
            lock.unlock()
            throw SyncCoreError.conflict(
                code: "LAN_SESSION_REQUIRED",
                detail: "Explicit LAN sync session headers are required when object storage sync is enabled"
            )
        }
        if state == .idle {
            state = .lanActive
            lanMode = .legacy
            ownerId = "legacy-lan"
            generation = allocGenerationLocked()
        } else if !(state == .lanActive && lanMode == .legacy) {
            lock.unlock()
            throw SyncCoreError.conflict(code: "SYNC_CHANNEL_BUSY", detail: "Sync channel is busy with another operation")
        }
        inFlightCount += 1
        lock.unlock()
        defer {
            lock.lock()
            inFlightCount -= 1
            let cont: CheckedContinuation<Void, Never>?
            if state == .lanActive && lanMode == .legacy && inFlightCount == 0 && commitPermitsActive == 0 {
                cont = resetToIdleLocked()
            } else {
                cont = maybeFinishDrainLocked()
            }
            lock.unlock()
            cont?.resume()
        }
        return try body()
    }
}

private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ initial: Bool) { self.value = initial }

    func compareAndSwapFalseToTrue() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if value { return false }
        value = true
        return true
    }
}
