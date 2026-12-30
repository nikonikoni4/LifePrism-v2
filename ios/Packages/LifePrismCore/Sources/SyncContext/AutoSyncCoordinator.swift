import Foundation
import LifePrismShared

/// A pure scheduling policy. The owner samples committed outbox versions, never pre-commit hooks.
public struct AutoSyncCoordinator: Sendable {
    public enum Work: Equatable, Sendable { case pull, sync }
    public private(set) var paused = false
    private var lastPull: TimeInterval?
    private var due: TimeInterval?
    private var version: Int64 = 0
    private var failures = 0
    private var retry: TimeInterval = 0
    private var interrupted: Work?

    public init() {}

    public mutating func next(now: TimeInterval, active: Bool, pending: Int64) -> Work? {
        guard !paused, now >= retry else { return nil }
        if pending == 0 { due = nil }
        else if pending != version { due = now + 8 }
        version = pending
        if let interrupted { return interrupted }
        if active && (lastPull.map { now - $0 >= 15 } ?? true) {
            return pending > 0 ? .sync : .pull
        }
        if let due, now >= due { return .sync }
        return nil
    }

    public mutating func completed(_ work: Work, now: TimeInterval) {
        reset()
        lastPull = now
        if work == .sync { due = nil; version = 0 }
    }

    public mutating func failed(_ work: Work, now: TimeInterval, transient: Bool) {
        guard transient else { paused = true; return }
        interrupted = work
        retry = now + [30.0, 120, 300, 900][min(failures, 3)]
        failures += 1
    }

    public mutating func reset() {
        failures = 0
        retry = 0
        interrupted = nil
        paused = false
    }
}
