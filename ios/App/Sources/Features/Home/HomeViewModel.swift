import ActivityContext
import DiaryContext
import Foundation
import LifePrismBootstrap
import LifePrismShared
import MoodContext
import RecordsContext
import SwiftUI
import TimeBlocksContext
import ValuesContext

struct HomeDiaryDayDot: Identifiable, Sendable, Equatable {
    var id: String { dateKey }
    let dateKey: String
    let dayNumber: Int
    let written: Bool
    let isToday: Bool
}

struct HomeSnapshot: Sendable {
    let todayKey: String
    let layout: HomeLayoutConfig
    let todayDiary: DiaryEntry?
    let diaryStreak: Int
    let recentSevenDays: [HomeDiaryDayDot]
    let todayMoods: [MoodEntry]
    let activitySummary: ActivityDailySummary?
    let activitySunburst: SunburstTreeResult?
    let todayTimeBlocks: [TimeBlock]
    let todayActivitySegments: [ActivityTimelineSegment]
    let activityCategories: [ActivityCategory]
    let activeCommitmentCount: Int
    let topCommitmentTitle: String?
    let coreValueCount: Int
    let topValueTitle: String?
    let topValueEssence: String?
    let totalRecordCount: Int
    let latestRecordTitle: String?
    let latestRecordSubtitle: String?
    let manualRecordTypes: [CustomRecordType]
    let recordWidgetsById: [String: HomeRecordWidgetSnapshot]
}

enum HomeGridRow: Identifiable, Equatable {
    case full(HomeWidgetItem)
    case pair(HomeWidgetItem, HomeWidgetItem)

    var id: String {
        switch self {
        case .full(let item): return "full-\(item.id)"
        case .pair(let a, let b): return "pair-\(a.id)-\(b.id)"
        }
    }
}

@MainActor
final class HomeViewModel: ObservableObject {
    @Published private(set) var snapshot: HomeSnapshot?
    @Published private(set) var isLoading: Bool = false
    @Published var loadError: String?

    var todayKey: String {
        snapshot?.todayKey ?? todayLocalDateString()
    }

    var layout: HomeLayoutConfig {
        snapshot?.layout ?? .default
    }

    var manualRecordTypes: [CustomRecordType] {
        snapshot?.manualRecordTypes ?? []
    }

    /// V3 auto-pairing rule: two adjacent half-width cards sit side-by-side;
    /// an unpaired half-width card automatically expands to fill the full row.
    /// Deleted custom record widgets without a resolved snapshot are skipped.
    var rows: [HomeGridRow] {
        let cfg = layout
        let recordSnaps = snapshot?.recordWidgetsById ?? [:]
        let visibleItems = cfg.items.filter { item in
            switch item {
            case .module:
                return true
            case .record(let id, _, _):
                return recordSnaps[id] != nil
            }
        }

        var out: [HomeGridRow] = []
        var i = 0
        while i < visibleItems.count {
            let current = visibleItems[i]
            if cfg.isWide(current) {
                out.append(.full(current))
                i += 1
            } else if i + 1 < visibleItems.count, !cfg.isWide(visibleItems[i + 1]) {
                out.append(.pair(current, visibleItems[i + 1]))
                i += 2
            } else {
                out.append(.full(current))
                i += 1
            }
        }
        return out
    }

    func load(store: AppStore) async {
        isLoading = true
        defer { isLoading = false }
        let today = todayLocalDateString()

        do {
            let snap: HomeSnapshot = try await store.runOnStorage { c in
                let loadedLayout = try c.homeLayout.loadLayout()
                let recordResult = try c.loadHomeRecordWidgets(layout: loadedLayout, todayKey: today)
                let layout = recordResult.layout

                let diaries = try c.diary.listActiveDiaries()
                let byDate = Dictionary(uniqueKeysWithValues: diaries.map { ($0.date, $0) })
                let todayDiary = byDate[today]

                // Current diary streak ending today (or yesterday if today hasn't been written yet)
                var streak = 0
                var cursor = today
                if (byDate[cursor]?.wordCount ?? 0) == 0 {
                    cursor = DateFormatters.shiftDateString(today, byDays: -1)
                }
                while (byDate[cursor]?.wordCount ?? 0) > 0 {
                    streak += 1
                    cursor = DateFormatters.shiftDateString(cursor, byDays: -1)
                }

                // Last 7 days dot row (oldest -> today)
                let dots: [HomeDiaryDayDot] = (0..<7).map { idx in
                    let key = DateFormatters.shiftDateString(today, byDays: idx - 6)
                    let dayNum = Int(key.suffix(2)) ?? 1
                    let written = (byDate[key]?.wordCount ?? 0) > 0
                    return HomeDiaryDayDot(
                        dateKey: key,
                        dayNumber: dayNum,
                        written: written,
                        isToday: key == today
                    )
                }

                // Today's mood entries
                let bounds = try localDayUtcBounds(dateString: today)
                let todayMoods = try c.mood
                    .listEntries(startTime: bounds.startUtc, endTime: bounds.endUtc)
                    .sorted { utf8LessThan($0.occurredAt, $1.occurredAt) }

                // Today's Windows computer activity (read-only) & standalone manual time blocks
                let activity = try? c.activity.dailySummary(dateString: today)
                let todayActivitySegments = (try? c.activity.listTimeline(startUtc: bounds.startUtc, endUtc: bounds.endUtc)) ?? []
                let activityCategories = (try? c.activity.listCategories()) ?? []
                let activitySunburst: SunburstTreeResult? = {
                    guard !todayActivitySegments.isEmpty || !activityCategories.isEmpty else { return nil }
                    let events = DayActivityEvent.fromSegments(todayActivitySegments, dateString: today)
                    let lookup = TimeCategoryLookup(categories: activityCategories)
                    return SunburstTreeBuilder.build(
                        events: events,
                        lookup: lookup,
                        includeIdle: false
                    )
                }()
                let todayTimeBlocks = (try? c.timeBlocks.listBlocks(startUtc: bounds.startUtc, endUtc: bounds.endUtc)) ?? []

                // Active commitments
                let commitments = try c.commitments.listCommitments(status: .active)

                // Values universe
                let universe = try c.values.getUniverse(seedDefaults: true)
                let firstVal = universe.values.first?.value

                // Legacy aggregate custom records summary (only needed when legacy module stays enabled)
                let hasLegacyRecordsModule = layout.items.contains(.module(.customRecords))
                let legacyRecords = hasLegacyRecordsModule ? (try c.records.listRecords()) : []
                let latestRec = legacyRecords.first

                return HomeSnapshot(
                    todayKey: today,
                    layout: layout,
                    todayDiary: todayDiary,
                    diaryStreak: streak,
                    recentSevenDays: dots,
                    todayMoods: todayMoods,
                    activitySummary: activity,
                    activitySunburst: activitySunburst,
                    todayTimeBlocks: todayTimeBlocks,
                    todayActivitySegments: todayActivitySegments,
                    activityCategories: activityCategories,
                    activeCommitmentCount: commitments.count,
                    topCommitmentTitle: commitments.first?.content,
                    coreValueCount: universe.values.count,
                    topValueTitle: firstVal?.keyword,
                    topValueEssence: firstVal?.essence,
                    totalRecordCount: legacyRecords.count,
                    latestRecordTitle: latestRec.map { $0.type?.name ?? "已删除类型" },
                    latestRecordSubtitle: latestRec.map { item in
                        let body = item.record.contentMd.trimmingCharacters(in: .whitespacesAndNewlines)
                        return body.isEmpty ? item.record.valueSnapshot : body
                    },
                    manualRecordTypes: recordResult.manualTypes,
                    recordWidgetsById: recordResult.snapshotsById
                )
            }
            self.snapshot = snap
            self.loadError = nil
        } catch {
            self.loadError = error.localizedDescription
            store.logs.append("Home reload failed: \(error.localizedDescription)")
        }
    }

    func saveLayout(_ config: HomeLayoutConfig, store: AppStore) async {
        do {
            try await store.runOnStorageVoid { c in
                try c.homeLayout.saveLayout(config)
            }
            await load(store: store)
            store.showToast("已更新首页布局")
        } catch {
            store.showToast("保存布局失败：\(error.localizedDescription)")
        }
    }

    func updateRecordWidget(id: String, config: HomeRecordWidgetConfig, store: AppStore) async {
        let current = layout
        let nextItems = current.items.map { item -> HomeWidgetItem in
            if case .record(let itemId, _, let isWide) = item, itemId == id {
                return .record(id: itemId, config: config, isWide: isWide)
            }
            return item
        }
        let updated = HomeLayoutConfig(
            items: nextItems,
            lastBrowseModuleId: current.lastBrowseModuleId,
            wideModules: current.wideModules
        )
        await saveLayout(updated, store: store)
    }
}

extension HomeModuleKind {
    var displayTitle: String {
        switch self {
        case .recentDiary: return "今日日记"
        case .recentTimeline: return "时间线"
        case .moodOverview: return "今日心情"
        case .commitments: return "承诺清单"
        case .syncConnection: return "设备同步"
        case .activitySunburst: return "电脑活动"
        case .customRecords: return "自定义记录"
        case .valuesField: return "个人价值场"
        }
    }

    var systemImage: String {
        switch self {
        case .recentDiary: return "book.closed"
        case .recentTimeline: return "clock"
        case .moodOverview: return "face.smiling"
        case .commitments: return "checklist"
        case .syncConnection: return "arrow.triangle.2.circlepath"
        case .activitySunburst: return "desktopcomputer"
        case .customRecords: return "square.stack.3d.up"
        case .valuesField: return "safari"
        }
    }

    var supportsHalfWidth: Bool {
        self != .recentDiary && self != .recentTimeline && self != .activitySunburst
    }
}

extension HomeRecordWidgetMode {
    var displayTitle: String {
        switch self {
        case .recent: return "最近记录"
        case .trend: return "数值趋势"
        case .photos: return "照片回顾"
        }
    }

    var configDescription: String {
        switch self {
        case .recent: return "半宽显示最新记录，整行另列最近三条。"
        case .trend: return "半宽显示最新数值，整行另附近期折线图。"
        case .photos: return "半宽显示最新记录，整行另附最近三张照片。"
        }
    }
}
