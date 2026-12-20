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
}
