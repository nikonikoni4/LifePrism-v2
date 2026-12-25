import Foundation
import LifePrismInfra
import LifePrismShared

public enum HomeModuleKind: String, Sendable, Codable, CaseIterable, Identifiable {
    case recentDiary = "diary"
    case recentTimeline = "timeline"
    case moodOverview = "mood"
    case commitments = "commitments"
    case syncConnection = "sync"
    case activitySunburst = "activity"
    case customRecords = "records"
    case valuesField = "values"

    public var id: String { rawValue }
}

public enum HomeRecordWidgetMode: String, Sendable, Codable, CaseIterable, Equatable {
    case recent
    case trend
    case photos
}

public struct HomeRecordWidgetConfig: Sendable, Codable, Equatable {
    public static let allowedDays: [Int] = [7, 30, 90]

    public var typeId: String
    public var mode: HomeRecordWidgetMode
    public var trendFieldKey: String?
    public var highlightFieldKeys: [String]
    public var days: Int

    public init(
        typeId: String,
        mode: HomeRecordWidgetMode = .recent,
        trendFieldKey: String? = nil,
        highlightFieldKeys: [String] = [],
        days: Int = 30
    ) {
        self.typeId = typeId
        self.mode = mode
        if mode == .trend,
           let raw = trendFieldKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            self.trendFieldKey = raw
        } else {
            self.trendFieldKey = nil
        }
        var seen = Set<String>()
        var deduped: [String] = []
        for key in highlightFieldKeys {
            if seen.insert(key).inserted {
                deduped.append(key)
                if deduped.count == 2 { break }
            }
        }
        self.highlightFieldKeys = deduped
        self.days = Self.allowedDays.contains(days) ? days : 30
    }

    enum CodingKeys: String, CodingKey {
        case typeId
        case mode
        case trendFieldKey
        case highlightFieldKeys
        case days
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let typeId = try c.decode(String.self, forKey: .typeId)
        let mode = try c.decodeIfPresent(HomeRecordWidgetMode.self, forKey: .mode) ?? .recent
        let trendFieldKey = try c.decodeIfPresent(String.self, forKey: .trendFieldKey)
        let highlights = try c.decodeIfPresent([String].self, forKey: .highlightFieldKeys) ?? []
        let days = try c.decodeIfPresent(Int.self, forKey: .days) ?? 30
        self.init(
            typeId: typeId,
            mode: mode,
            trendFieldKey: trendFieldKey,
            highlightFieldKeys: highlights,
            days: days
        )
    }
}

public enum HomeWidgetItem: Sendable, Equatable, Identifiable {
    case module(HomeModuleKind)
    case record(id: String, config: HomeRecordWidgetConfig, isWide: Bool)

    public var id: String {
        switch self {
        case .module(let kind): return "mod:\(kind.rawValue)"
        case .record(let id, _, _): return "rec:\(id)"
        }
    }

    public var recordWidgetId: String? {
        if case .record(let id, _, _) = self { return id }
        return nil
    }

    public var recordConfig: HomeRecordWidgetConfig? {
        if case .record(_, let config, _) = self { return config }
        return nil
    }
}

extension HomeWidgetItem: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind
        case module
        case id
        case config
        case isWide
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        switch kind {
        case "module":
            let mod = try c.decode(HomeModuleKind.self, forKey: .module)
            self = .module(mod)
        case "record":
            let id = try c.decode(String.self, forKey: .id)
            let config = try c.decode(HomeRecordWidgetConfig.self, forKey: .config)
            let isWide = try c.decodeIfPresent(Bool.self, forKey: .isWide) ?? false
            self = .record(id: id, config: config, isWide: isWide)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: c,
                debugDescription: "Unknown HomeWidgetItem kind '\(kind)'"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .module(let mod):
            try c.encode("module", forKey: .kind)
            try c.encode(mod, forKey: .module)
        case .record(let id, let config, let isWide):
            try c.encode("record", forKey: .kind)
            try c.encode(id, forKey: .id)
            try c.encode(config, forKey: .config)
            try c.encode(isWide, forKey: .isWide)
        }
    }
}

public struct HomeLayoutConfig: Sendable, Codable, Equatable {
    public var enabledModules: [HomeModuleKind]
    public var lastBrowseModuleId: String?
    public var wideModules: [HomeModuleKind]
    public var items: [HomeWidgetItem]

    public static let defaultWideModules: [HomeModuleKind] = [
        .recentDiary,
        .recentTimeline,
        .syncConnection,
        .activitySunburst,
    ]

    public static let `default` = HomeLayoutConfig(
        enabledModules: [.recentDiary, .recentTimeline, .moodOverview, .commitments, .syncConnection, .activitySunburst],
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
        self.items = enabledModules.map { .module($0) }
    }

    public init(
        items: [HomeWidgetItem],
        lastBrowseModuleId: String? = nil,
        wideModules: [HomeModuleKind] = HomeLayoutConfig.defaultWideModules
    ) {
        var seenModules = Set<HomeModuleKind>()
        var seenRecordIds = Set<String>()
        var normalizedItems: [HomeWidgetItem] = []
        var modules: [HomeModuleKind] = []
        for item in items {
            switch item {
            case .module(let kind):
                if seenModules.insert(kind).inserted {
                    normalizedItems.append(item)
                    modules.append(kind)
                }
            case .record(let id, _, _):
                if seenRecordIds.insert(id).inserted {
                    normalizedItems.append(item)
                }
            }
        }
        self.items = normalizedItems
        self.enabledModules = modules
        self.lastBrowseModuleId = lastBrowseModuleId
        self.wideModules = wideModules
    }

    public func isWide(_ module: HomeModuleKind) -> Bool {
        if module == .recentDiary || module == .recentTimeline || module == .activitySunburst {
            return true
        }
        return wideModules.contains(module)
    }

    public func isWide(_ item: HomeWidgetItem) -> Bool {
        switch item {
        case .module(let kind):
            return isWide(kind)
        case .record(_, _, let wide):
            return wide
        }
    }

    public var recordWidgets: [(id: String, config: HomeRecordWidgetConfig, isWide: Bool)] {
        items.compactMap { item in
            if case .record(let id, let config, let isWide) = item {
                return (id: id, config: config, isWide: isWide)
            }
            return nil
        }
    }

    /// Removes custom record widget instances whose bound type has been deleted or is absent.
    /// Archived types remain present in `existingManualTypeIds` and are kept for read-only display.
    public func pruningDeletedRecordWidgets(
        existingManualTypeIds: Set<String>
    ) -> (config: HomeLayoutConfig, prunedCount: Int) {
        var pruned = 0
        let kept = items.filter { item in
            if case .record(_, let config, _) = item, !existingManualTypeIds.contains(config.typeId) {
                pruned += 1
                return false
            }
            return true
        }
        guard pruned > 0 else { return (self, 0) }
        return (
            HomeLayoutConfig(
                items: kept,
                lastBrowseModuleId: lastBrowseModuleId,
                wideModules: wideModules
            ),
            pruned
        )
    }

    enum CodingKeys: String, CodingKey {
        case enabledModules
        case lastBrowseModuleId
        case wideModules
        case items
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let lastBrowse = try container.decodeIfPresent(String.self, forKey: .lastBrowseModuleId)
        let wide = try container.decodeIfPresent([HomeModuleKind].self, forKey: .wideModules)
            ?? Self.defaultWideModules
        if let decodedItems = try container.decodeIfPresent([HomeWidgetItem].self, forKey: .items) {
            self.init(items: decodedItems, lastBrowseModuleId: lastBrowse, wideModules: wide)
        } else {
            let legacyModules = try container.decode([HomeModuleKind].self, forKey: .enabledModules)
            self.init(enabledModules: legacyModules, lastBrowseModuleId: lastBrowse, wideModules: wide)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(enabledModules, forKey: .enabledModules)
        try container.encodeIfPresent(lastBrowseModuleId, forKey: .lastBrowseModuleId)
        try container.encode(wideModules, forKey: .wideModules)
        try container.encode(items, forKey: .items)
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
