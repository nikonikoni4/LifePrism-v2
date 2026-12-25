import Foundation
import LifePrismInfra
import LifePrismShared

public enum HomeModuleKind: String, Sendable, Codable, CaseIterable, Identifiable {
    case recentDiary = "diary"
    case moodOverview = "mood"
    case commitments = "commitments"
    case syncConnection = "sync"
    case activitySunburst = "activity"
    case customRecords = "records"
    case valuesField = "values"

    public var id: String { rawValue }
}

public struct HomeLayoutConfig: Sendable, Codable, Equatable {
    public var enabledModules: [HomeModuleKind]
    public var lastBrowseModuleId: String?
    public var wideModules: [HomeModuleKind]

    public static let defaultWideModules: [HomeModuleKind] = [
        .recentDiary,
        .syncConnection,
        .activitySunburst,
    ]

    public static let `default` = HomeLayoutConfig(
        enabledModules: [.recentDiary, .moodOverview, .commitments, .syncConnection, .activitySunburst],
        lastBrowseModuleId: nil,
        wideModules: defaultWideModules
    )

    public init(
        enabledModules: [HomeModuleKind],
        lastBrowseModuleId: String? = nil,
        wideModules: [HomeModuleKind] = HomeLayoutConfig.defaultWideModules
    ) {
        self.enabledModules = enabledModules
        self.lastBrowseModuleId = lastBrowseModuleId
        self.wideModules = wideModules
    }

    public func isWide(_ module: HomeModuleKind) -> Bool {
        if module == .recentDiary || module == .activitySunburst {
            return true
        }
        return wideModules.contains(module)
    }

    enum CodingKeys: String, CodingKey {
        case enabledModules
        case lastBrowseModuleId
        case wideModules
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.enabledModules = try container.decode([HomeModuleKind].self, forKey: .enabledModules)
        self.lastBrowseModuleId = try container.decodeIfPresent(String.self, forKey: .lastBrowseModuleId)
        self.wideModules = try container.decodeIfPresent([HomeModuleKind].self, forKey: .wideModules)
            ?? Self.defaultWideModules
    }
}

/// Device-local preference store backed by SQLite `app_preferences` (never synced across devices).
public final class HomeLayoutStore: @unchecked Sendable {
    private static let layoutKey = "home_layout_v1"

    public let db: SqliteDatabase

    public init(db: SqliteDatabase) {
        self.db = db
    }

    public func loadLayout() throws -> HomeLayoutConfig {
        try db.inRead {
            let raw: String? = try db.queryOne(
                "SELECT value FROM app_preferences WHERE key = ?",
                params: [.text(Self.layoutKey)]
            ) { $0.text(0) }
            guard let raw = raw,
                  let data = raw.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(HomeLayoutConfig.self, from: data)
            else {
                return .default
            }
            return decoded
        }
    }

    public func saveLayout(_ config: HomeLayoutConfig) throws {
        let data = try JSONEncoder().encode(config)
        guard let str = String(data: data, encoding: .utf8) else {
            throw SyncCoreError.storage(detail: "Failed to UTF-8 encode HomeLayoutConfig")
        }
        try db.inTransaction {
            let nowTs = formatUtcMicros(db.clock.nowUtcMicros())
            try db.execute(
                """
                INSERT INTO app_preferences(key, value, updated_at)
                VALUES (?, ?, ?)
                ON CONFLICT(key) DO UPDATE SET
                    value = excluded.value,
                    updated_at = excluded.updated_at
                """,
                params: [.text(Self.layoutKey), .text(str), .text(nowTs)]
            )
        }
    }
}
