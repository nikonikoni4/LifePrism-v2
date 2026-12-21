import Foundation
import LifePrismInfra
import LifePrismShared

/// Read-only query service for Windows computer activity synced to iOS (Decision A1: zero local mutations).
public final class ActivityQueryService: @unchecked Sendable {
    public let db: SqliteDatabase
    public let repo: SqliteActivityRepository

    public init(db: SqliteDatabase, repo: SqliteActivityRepository? = nil) {
        self.db = db
        self.repo = repo ?? SqliteActivityRepository(db: db)
    }

    public func listCategories() throws -> [ActivityCategory] {
        try db.inRead { try repo.listCategories(includeDeleted: false) }
    }

    public func listTimeline(startUtc: String, endUtc: String) throws -> [ActivityTimelineSegment] {
        let startUs = try parseUtcMicros(startUtc)
        let endUs = try parseUtcMicros(endUtc)
        guard endUs > startUs else { return [] }
        return try db.inRead {
            let rows = try repo.listOverlappingActivity(startUtc: startUtc, endUtc: endUtc)
            let cats = try repo.listCategories(includeDeleted: false)
            let catMap = Dictionary(uniqueKeysWithValues: cats.map { ($0.id, $0) })
            let labels = try repo.listActiveLabels()
            let labelMap = Dictionary(uniqueKeysWithValues: labels.map { ($0.id, $0) })

            var segments: [ActivityTimelineSegment] = []
            segments.reserveCapacity(rows.count)
            for row in rows {
                let s = max(startUs, try parseUtcMicros(row.startedAt))
                let e = min(endUs, try parseUtcMicros(row.endedAt))
                guard e > s else { continue }
                let durSec = Double(e - s) / 1_000_000.0
                let label = labelMap[row.id]
                let cat = label.flatMap { catMap[$0.categoryId] }
                let sub = label.flatMap { $0.subcategoryId.flatMap { catMap[$0] } }
                segments.append(
                    ActivityTimelineSegment(
                        id: row.id,
                        app: row.app,
                        title: row.title,
                        startedAt: formatUtcMicros(s),
                        endedAt: formatUtcMicros(e),
                        durationSeconds: durSec,
                        categoryId: cat?.id,
                        categoryName: cat?.name ?? "未分类",
                        categoryColor: cat?.color ?? "#94A3B8",
                        subcategoryId: sub?.id,
                        subcategoryName: sub?.name
                    )
                )
            }
            return segments
        }
    }

    public func dailySummary(
        dateString: String,
        timeZone: TimeZone = .autoupdatingCurrent
    ) throws -> ActivityDailySummary {
        let bounds = try localDayUtcBounds(dateString: dateString, timeZone: timeZone)
        let segments = try listTimeline(startUtc: bounds.startUtc, endUtc: bounds.endUtc)
        var totalSeconds = 0.0
        var appTotals: [String: Double] = [:]
        var catInfo: [String: (name: String, color: String, total: Double, subs: [String: (name: String, color: String, total: Double)])] = [:]

        for seg in segments {
            totalSeconds += seg.durationSeconds
            appTotals[seg.app, default: 0.0] += seg.durationSeconds

            let catKey = seg.categoryId ?? "__uncategorized__"
            var entry = catInfo[catKey] ?? (name: seg.categoryName, color: seg.categoryColor, total: 0.0, subs: [:])
            entry.total += seg.durationSeconds
            if let subId = seg.subcategoryId, let subName = seg.subcategoryName {
                var subEntry = entry.subs[subId] ?? (name: subName, color: seg.categoryColor, total: 0.0)
                subEntry.total += seg.durationSeconds
                entry.subs[subId] = subEntry
            }
            catInfo[catKey] = entry
        }

        let categories = catInfo.map { key, val in
            CategoryDurationSummary(
                id: key,
                name: val.name,
                color: val.color,
                durationSeconds: val.total,
                children: val.subs.map { subKey, subVal in
                    SubcategoryDurationSummary(
                        id: subKey,
                        name: subVal.name,
                        color: subVal.color,
                        durationSeconds: subVal.total
                    )
                }.sorted { $0.durationSeconds > $1.durationSeconds }
            )
        }.sorted { $0.durationSeconds > $1.durationSeconds }

        let topApps = appTotals
            .map { (app: $0.key, durationSeconds: $0.value) }
            .sorted { $0.durationSeconds > $1.durationSeconds }

        return ActivityDailySummary(
            dateString: dateString,
            totalSeconds: totalSeconds,
            categories: categories,
            topApps: topApps,
            segmentCount: segments.count
        )
    }

    public func hasAnyActivity() throws -> Bool {
        try db.inRead { try repo.hasAnyWindowActivity() }
    }

    /// Computes per-day active totals (keyed by `"total"`, `categoryId`, `subcategoryId`) across an inclusive local date range `[startDate, endDate]`.
    /// Mirrors desktop `dashboardData.ts` `loadTrend`, accurately clipping cross-midnight windows at local day boundaries.
    public func dailyTrendTotals(
        startDate: String,
        endDate: String,
        timeZone: TimeZone = .autoupdatingCurrent
    ) throws -> [String: [String: Double]] {
        let checkedStart = try validateLocalDate(startDate)
        let checkedEnd = try validateLocalDate(endDate)
        guard checkedStart <= checkedEnd else { return [:] }

        let firstBounds = try localDayUtcBounds(dateString: checkedStart, timeZone: timeZone)
        let lastBounds = try localDayUtcBounds(dateString: checkedEnd, timeZone: timeZone)

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone

        // Precompute exact UTC bounds for each local day in the window (typically 30 days)
        var dayBoundsList: [(dateKey: String, startUs: Int64, endUs: Int64)] = []
        var cursorDate = Date(timeIntervalSince1970: Double(try parseUtcMicros(firstBounds.startUtc)) / 1_000_000.0)
        var safety = 0
        while safety < 400 {
            let key = todayLocalDateString(date: cursorDate, timeZone: timeZone)
            let b = try localDayUtcBounds(dateString: key, timeZone: timeZone)
            dayBoundsList.append((key, try parseUtcMicros(b.startUtc), try parseUtcMicros(b.endUtc)))
            if key >= checkedEnd { break }
            guard let next = cal.date(byAdding: .day, value: 1, to: cursorDate) else { break }
            cursorDate = next
            safety += 1
        }
        guard !dayBoundsList.isEmpty else { return [:] }

        let (rows, labelMap): ([WindowActivity], [String: ActivityLabel]) = try db.inRead {
            let actRows = try repo.listOverlappingActivity(startUtc: firstBounds.startUtc, endUtc: lastBounds.endUtc)
            let labels = try repo.listActiveLabels()
            return (actRows, Dictionary(uniqueKeysWithValues: labels.map { ($0.id, $0) }))
        }

        var totals: [String: [String: Double]] = [:]
        var dayStartIdx = 0
        for row in rows {
            let rowStartUs = try parseUtcMicros(row.startedAt)
            let rowEndUs = try parseUtcMicros(row.endedAt)
            guard rowEndUs > rowStartUs else { continue }

            // Because rows are ordered by started_at ASC, advance dayStartIdx monotonically
            while dayStartIdx < dayBoundsList.count && dayBoundsList[dayStartIdx].endUs <= rowStartUs {
                dayStartIdx += 1
            }
            let label = labelMap[row.id]
            var i = dayStartIdx
            while i < dayBoundsList.count {
                let d = dayBoundsList[i]
                if d.startUs >= rowEndUs { break }
                let s = max(rowStartUs, d.startUs)
                let e = min(rowEndUs, d.endUs)
                if e > s {
                    let sec = Double(e - s) / 1_000_000.0
                    var map = totals[d.dateKey] ?? [:]
                    map["total", default: 0.0] += sec
                    if let catId = label?.categoryId {
                        map[catId, default: 0.0] += sec
                    }
                    if let subId = label?.subcategoryId {
                        map[subId, default: 0.0] += sec
                    }
                    totals[d.dateKey] = map
                }
                i += 1
            }
        }
        return totals
    }

    public func listActiveDateKeys(
        year: Int,
        month: Int,
        timeZone: TimeZone = .autoupdatingCurrent
    ) throws -> Set<String> {
        guard year >= 1 && year <= 9999 && month >= 1 && month <= 12 else { return [] }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        guard let monthStart = cal.date(from: DateComponents(year: year, month: month, day: 1, hour: 0, minute: 0, second: 0)),
              let nextMonthStart = cal.date(byAdding: .month, value: 1, to: monthStart)
        else { return [] }

        let monthStartUs = Int64((monthStart.timeIntervalSince1970 * 1_000_000.0).rounded())
        let monthEndUs = Int64((nextMonthStart.timeIntervalSince1970 * 1_000_000.0).rounded())
        let rows = try db.inRead {
            try repo.listOverlappingActivity(
                startUtc: formatUtcMicros(monthStartUs),
                endUtc: formatUtcMicros(monthEndUs)
            )
        }

        var keys = Set<String>()
        for row in rows {
            let sUs = max(monthStartUs, try parseUtcMicros(row.startedAt))
            let eUs = min(monthEndUs, try parseUtcMicros(row.endedAt))
            guard eUs > sUs else { continue }
            var cursor = Date(timeIntervalSince1970: Double(sUs) / 1_000_000.0)
            let endDate = Date(timeIntervalSince1970: Double(max(sUs, eUs - 1_000)) / 1_000_000.0)
            let endKey = todayLocalDateString(date: endDate, timeZone: timeZone)
            var guardCount = 0
            while guardCount < 40 {
                let dayKey = todayLocalDateString(date: cursor, timeZone: timeZone)
                keys.insert(dayKey)
                if dayKey >= endKey { break }
                guard let nextDay = cal.date(byAdding: .day, value: 1, to: cursor) else { break }
                cursor = nextDay
                guardCount += 1
            }
        }
        return keys
    }
}
