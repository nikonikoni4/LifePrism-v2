import Foundation
import LifePrismInfra
import LifePrismShared
import SyncContext

public enum SyncChannel: String, CaseIterable, Sendable {
    case cloud, lan

    /// Browsing the setup page for an unconfigured method must not redirect the home action.
    public static func active(preferred: Self?, cloud: Bool, lan: Bool) -> Self {
        if preferred == .lan && lan { return .lan }
        return cloud ? .cloud : .lan
    }
}

/// The last completed attempt, separate from connection probes, invitations and live progress.
public struct SyncActivity: Codable, Equatable, Sendable {
    public enum Outcome: Codable, Equatable, Sendable {
        case success, failed, cancelled
        case partial(files: Int)

        public static func lan(_ summary: SyncSummary) -> Self {
            summary.isComplete ? .success : .partial(files: summary.blobsSkippedMissing)
        }

        public static func cloud(_ pull: S3PullReport, pending: Int) -> Self {
            pull.blobsDeferred == 0 && pending == 0 ? .success : .partial(files: pull.blobsDeferred)
        }
    }

    public private(set) var outcome: Outcome?
    public private(set) var lastSuccess: Date?
    public private(set) var problemAt: Date?

    public init() {}

    public mutating func record(_ result: Outcome, at date: Date) {
        outcome = result
        switch result {
        case .success:
            lastSuccess = date
            problemAt = nil
        case .failed, .partial:
            problemAt = date
        case .cancelled:
            problemAt = nil
        }
    }
}

/// Device-only UI metadata. No new tables, sync sequence increments, credentials or error payloads.
public struct SyncActivityStore: Sendable {
    public enum Target: Sendable, Equatable {
        case cloud(vaultID: String)
        case lan(hostID: String, peerID: String)

        fileprivate var preferenceKey: String {
            switch self {
            case .cloud(let vault): return "sync_activity_v1.cloud." + sha256Hex(vault)
            case .lan(let host, let peer):
                return "sync_activity_v1.lan." + sha256Hex("\(host.utf8.count):\(host)\(peer)")
            }
        }
    }

    private let db: SqliteDatabase

    public init(db: SqliteDatabase) { self.db = db }

    public func load(_ target: Target) throws -> SyncActivity {
        try db.inRead { try read(target) }
    }

    private func read(_ target: Target) throws -> SyncActivity {
        let raw = try db.queryOne("SELECT value FROM app_preferences WHERE key = ?",
                                  params: [.text(target.preferenceKey)]) { $0.text(0) }
        guard let raw, let value = try? JSONDecoder().decode(SyncActivity.self, from: Data(raw.utf8))
        else { return SyncActivity() }
        return value
    }

    @discardableResult
    public func record(_ result: SyncActivity.Outcome, for target: Target, at date: Date) throws -> SyncActivity {
        try db.inTransaction {
            var value = try read(target)
            value.record(result, at: date)
            let json = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
            try db.execute("""
                INSERT INTO app_preferences(key, value, updated_at) VALUES (?, ?, ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
                """, params: [.text(target.preferenceKey), .text(json), .text(formatUtcMicros(db.clock.nowUtcMicros()))])
            return value
        }
    }
}
