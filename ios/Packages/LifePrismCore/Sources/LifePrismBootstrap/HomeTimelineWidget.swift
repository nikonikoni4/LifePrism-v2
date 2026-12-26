import ActivityContext
import Foundation
import LifePrismShared
import TimeBlocksContext

public enum HomeTimelineConstants {
    public static let defaultWindowHours = 4
    public static let maxCategoriesPerHour = 3
}

public struct HomeTimelineWindow: Sendable, Equatable {
    public let startHour: Int
    public let endHour: Int
    public let nowMinutesOfDay: Double
    public let nowUtcMicros: Int64?
    public let subtitle: String
    public let nowLabel: String

    public var hourCount: Int { max(1, endHour - startHour) }
    public var nowHourFloat: Double { nowMinutesOfDay / 60.0 }

    public init(
        startHour: Int,
        endHour: Int,
        nowMinutesOfDay: Double,
        subtitle: String,
        nowLabel: String,
        nowUtcMicros: Int64? = nil
    ) {
        self.startHour = startHour
        self.endHour = endHour
        self.nowMinutesOfDay = nowMinutesOfDay
        self.subtitle = subtitle
        self.nowLabel = nowLabel
        self.nowUtcMicros = nowUtcMicros
    }

    /// Resolves the integer-hour-aligned recent window ending at the current ongoing hour.
    /// Clamps cleanly to `00:00` when `now` falls in the early morning before `windowHours`.
    public static func resolve(
        now: Date = Date(),
        windowHours: Int = HomeTimelineConstants.defaultWindowHours,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> HomeTimelineWindow {
        let clampedHours = max(1, min(24, windowHours))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let comps = cal.dateComponents([.hour, .minute], from: now)
        let hour = max(0, min(23, comps.hour ?? 0))
        let minute = max(0, min(59, comps.minute ?? 0))
        let endHour = min(24, hour + 1)
        let startHour = max(0, endHour - clampedHours)
        let nowMinutes = Double(hour * 60 + minute)
        let nowLabel = String(format: "%02d:%02d", hour, minute)
        let subtitle = String(format: "%02d:00 – %@", startHour, nowLabel)
        return HomeTimelineWindow(
            startHour: startHour,
            endHour: endHour,
            nowMinutesOfDay: nowMinutes,
            subtitle: subtitle,
            nowLabel: nowLabel,
            nowUtcMicros: Int64(floor(now.timeIntervalSince1970 / 60)) * 60_000_000
        )
    }

    /// Suppresses integer hour labels that would visually collide with the red current-time tag.
    public static func shouldShowHourTick(
        hour: Int,
        window: HomeTimelineWindow,
        hourHeight: Double
    ) -> Bool {
        guard hourHeight > 0 else { return true }
        let idx = hour - window.startHour
        let totalHeight = Double(window.hourCount) * hourHeight
        let tickTop: Double
        if idx <= 0 {
            tickTop = 4.0
        } else if idx >= window.hourCount {
            tickTop = totalHeight - 11.0
        } else {
            tickTop = Double(idx) * hourHeight - 5.0
        }
        let nowY = max(0.0, min(totalHeight, (window.nowHourFloat - Double(window.startHour)) * hourHeight))
        return abs(tickTop - (nowY - 5.0)) >= 11.0
    }
}

public struct HomeTimelineBlockSlice: Sendable, Equatable, Identifiable {
    public let id: String
    public let content: String
    public let color: String
    public let visibleStartHour: Double
    public let visibleEndHour: Double
    public let clippedTop: Bool
    public let clippedBottom: Bool
    public let lane: Int
    public let laneCount: Int

    public init(
        id: String,
        content: String,
        color: String,
        visibleStartHour: Double,
        visibleEndHour: Double,
        clippedTop: Bool,
        clippedBottom: Bool,
        lane: Int,
        laneCount: Int
    ) {
        self.id = id
        self.content = content
        self.color = color
        self.visibleStartHour = visibleStartHour
        self.visibleEndHour = visibleEndHour
        self.clippedTop = clippedTop
        self.clippedBottom = clippedBottom
        self.lane = lane
        self.laneCount = laneCount
    }
}

public struct HomeTimelinePcCategoryBar: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let softColor: String
    public let durationSec: Double
    public let pct: Double

    public init(id: String, name: String, softColor: String, durationSec: Double, pct: Double) {
        self.id = id
        self.name = name
        self.softColor = softColor
        self.durationSec = durationSec
        self.pct = pct
    }
}

public struct HomeTimelinePcHourRow: Sendable, Equatable, Identifiable {
    public var id: Int { hour }
    public let hour: Int
    public let categories: [HomeTimelinePcCategoryBar]
    public let usedSec: Double
    public let emptyPct: Double

    public init(hour: Int, categories: [HomeTimelinePcCategoryBar], usedSec: Double, emptyPct: Double) {
        self.hour = hour
        self.categories = categories
        self.usedSec = usedSec
        self.emptyPct = emptyPct
    }
}

public struct HomeTimelineSnapshot: Sendable, Equatable {
    public let window: HomeTimelineWindow
    public let timeBlocks: [HomeTimelineBlockSlice]
    public let pcHours: [HomeTimelinePcHourRow]

    public var hasVisibleTimeBlocks: Bool { !timeBlocks.isEmpty }
    public var hasVisiblePcActivity: Bool { pcHours.contains { $0.usedSec > 0 } }
    public var isEmpty: Bool { !hasVisibleTimeBlocks && !hasVisiblePcActivity }

    public init(
        window: HomeTimelineWindow,
        timeBlocks: [HomeTimelineBlockSlice],
        pcHours: [HomeTimelinePcHourRow]
    ) {
        self.window = window
        self.timeBlocks = timeBlocks
        self.pcHours = pcHours
    }
}

public enum HomeTimelineSlicer {
    public static func build(
        timeBlocks: [TimeBlock],
        activitySegments: [ActivityTimelineSegment],
        categories: [ActivityCategory],
        dateString: String,
        now: Date = Date(),
        windowHours: Int = HomeTimelineConstants.defaultWindowHours,
        maxCategoriesPerHour: Int = HomeTimelineConstants.maxCategoriesPerHour,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> HomeTimelineSnapshot {
        let window = HomeTimelineWindow.resolve(now: now, windowHours: windowHours, timeZone: timeZone)
        let blockSlices = sliceTimeBlocks(
            timeBlocks,
            dateString: dateString,
            window: window,
            timeZone: timeZone
        )
        let pcHours = slicePcActivity(
            activitySegments,
            categories: categories,
            dateString: dateString,
            window: window,
            maxCategoriesPerHour: maxCategoriesPerHour,
            timeZone: timeZone
        )
        return HomeTimelineSnapshot(
            window: window,
            timeBlocks: blockSlices,
            pcHours: pcHours
        )
    }

    /// Clips active time blocks to `[window.startHour, min(window.endHour, now)]` and computes
    /// greedy overlap lanes strictly within the visible window.
    public static func sliceTimeBlocks(
        _ blocks: [TimeBlock],
        dateString: String,
        window: HomeTimelineWindow,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> [HomeTimelineBlockSlice] {
        let periods = clockPeriods(dateString, window, timeZone)
        struct Candidate {
            let id: String
            let block: TimeBlock
            let visStart: Double
            let visEnd: Double
            let clippedTop: Bool
            let clippedBottom: Bool
        }

        var candidates: [Candidate] = []
        for block in blocks where !block.isDeleted {
            guard let sUs = try? parseUtcMicros(block.startedAt),
                  let eUs = try? parseUtcMicros(block.endedAt)
            else { continue }
            for (index, period) in periods.enumerated() {
                let start = max(sUs, period.start, period.origin + Int64(window.startHour) * hourUs)
                let end = min(eUs, period.cutoff, period.origin + Int64(window.endHour) * hourUs)
                guard end > start else { continue }
                candidates.append(Candidate(
                    id: index > 0 && sUs < period.start ? block.id + "@" + String(period.start) : block.id,
                    block: block,
                    visStart: Double(start - period.origin) / Double(hourUs),
                    visEnd: Double(end - period.origin) / Double(hourUs),
                    clippedTop: start > sUs,
                    clippedBottom: end < eUs
                ))
            }
        }

        candidates.sort { lhs, rhs in
            if lhs.visStart != rhs.visStart { return lhs.visStart < rhs.visStart }
            if lhs.visEnd != rhs.visEnd { return lhs.visEnd > rhs.visEnd }
            return utf8LessThan(lhs.id, rhs.id)
        }

        var clusters: [(items: [Candidate], maxEnd: Double)] = []
        for item in candidates {
            if let lastIdx = clusters.indices.last, item.visStart < clusters[lastIdx].maxEnd - 1e-6 {
                clusters[lastIdx].items.append(item)
                clusters[lastIdx].maxEnd = max(clusters[lastIdx].maxEnd, item.visEnd)
            } else {
                clusters.append((items: [item], maxEnd: item.visEnd))
            }
        }

        var out: [HomeTimelineBlockSlice] = []
        out.reserveCapacity(candidates.count)
        for cluster in clusters {
            var laneEnds: [Double] = []
            var placed: [(item: Candidate, lane: Int)] = []
            for item in cluster.items {
                if let existingLane = laneEnds.firstIndex(where: { $0 <= item.visStart + 1e-6 }) {
                    laneEnds[existingLane] = item.visEnd
                    placed.append((item, existingLane))
                } else {
                    let lane = laneEnds.count
                    laneEnds.append(item.visEnd)
                    placed.append((item, lane))
                }
            }
            let laneCount = max(1, laneEnds.count)
            for entry in placed {
                out.append(
                    HomeTimelineBlockSlice(
                        id: entry.item.id,
                        content: entry.item.block.content,
                        color: entry.item.block.color,
                        visibleStartHour: entry.item.visStart,
                        visibleEndHour: entry.item.visEnd,
                        clippedTop: entry.item.clippedTop,
                        clippedBottom: entry.item.clippedBottom,
                        lane: entry.lane,
                        laneCount: laneCount
                    )
                )
            }
        }
        return out
    }

    private static let hourUs: Int64 = 3_600_000_000

    private struct ClockPeriod {
        let start: Int64
        let end: Int64
        let origin: Int64
        let cutoff: Int64
    }

    // Each constant-offset interval maps linearly to the local clock. A repeated
    // hour has two UTC intervals and a skipped hour has none.
    private static func clockPeriods(
        _ day: String, _ window: HomeTimelineWindow, _ zone: TimeZone
    ) -> [ClockPeriod] {
        guard let bounds = try? localDayUtcBounds(dateString: day, timeZone: zone),
              let start = try? parseUtcMicros(bounds.startUtc),
              let end = try? parseUtcMicros(bounds.endUtc),
              let midnight = try? parseUtcMicros(day + "T00:00:00.000000Z")
        else { return [] }
        func origin(at seconds: Int64) -> Int64 {
            let date = Date(timeIntervalSince1970: Double(seconds))
            return midnight - Int64(zone.secondsFromGMT(for: date)) * 1_000_000
        }
        func period(_ lower: Int64, _ upper: Int64, _ base: Int64) -> ClockPeriod {
            let now = window.nowUtcMicros ?? (base + Int64(window.nowMinutesOfDay * 60_000_000))
            return ClockPeriod(start: lower, end: upper, origin: base, cutoff: min(upper, now))
        }
        var left = start / 1_000_000
        var right = end / 1_000_000 - 1
        let first = origin(at: left)
        let last = origin(at: right)
        if first == last { return [period(start, end, first)] }
        while right - left > 1 {
            let mid = left + (right - left) / 2
            if origin(at: mid) == first { left = mid } else { right = mid }
        }
        let transition = right * 1_000_000
        return [period(start, transition, first), period(transition, end, last)]
    }

    /// Computes main-category 1-hour thumbnail bars strictly for `[window.startHour, window.endHour)`
    /// clipped to `now`.
    public static func slicePcActivity(
        _ segments: [ActivityTimelineSegment],
        categories: [ActivityCategory],
        dateString: String,
        window: HomeTimelineWindow,
        maxCategoriesPerHour: Int = HomeTimelineConstants.maxCategoriesPerHour,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> [HomeTimelinePcHourRow] {
        let periods = clockPeriods(dateString, window, timeZone)
        guard !periods.isEmpty else { return [] }

        let resolvedTree = ActivityColorTransform.buildCategoryTree(categories)
        var catInfoById: [String: (name: String, color: String)] = [:]
        for parent in resolvedTree {
            catInfoById[parent.id] = (parent.name, parent.color)
            for sub in parent.subcategories {
                catInfoById[sub.id] = (sub.name, sub.color)
            }
        }

        let intervals = segments.compactMap { segment -> (start: Int64, end: Int64, category: String)? in
            guard let start = try? parseUtcMicros(segment.startedAt),
                  let end = try? parseUtcMicros(segment.endedAt), end > start
            else { return nil }
            return (start, end, segment.categoryId ?? "")
        }

        let maxVisibleCats = max(1, maxCategoriesPerHour)
        var rows: [HomeTimelinePcHourRow] = []
        rows.reserveCapacity(window.hourCount)

        for hour in window.startHour..<window.endHour {
            var totals: [String: Double] = [:]
            var spanSec = 0.0
            for period in periods {
                let start = max(period.start, period.origin + Int64(hour) * hourUs)
                let fullEnd = min(period.end, period.origin + Int64(hour + 1) * hourUs)
                spanSec += Double(max(0, fullEnd - start)) / 1_000_000
                let end = min(fullEnd, period.cutoff)
                guard end > start else { continue }
                for segment in intervals {
                    let overlap = min(segment.end, end) - max(segment.start, start)
                    if overlap > 0 {
                        totals[segment.category, default: 0] += Double(overlap) / 1_000_000
                    }
                }
            }
            let usedSec = totals.values.reduce(0.0, +)
            let capacity = max(usedSec, spanSec, 1.0)

            let sorted = totals.map { key, sec -> HomeTimelinePcCategoryBar in
                let info = key.isEmpty ? nil : catInfoById[key]
                let rawColor = info?.color ?? "#9CA3AF"
                let softColor = ActivityColorTransform.softenColor(rawColor, mode: .thumbnail)
                return HomeTimelinePcCategoryBar(
                    id: key.isEmpty ? "__uncat__" : key,
                    name: info?.name ?? "未分类",
                    softColor: softColor,
                    durationSec: sec,
                    pct: (100.0 * sec) / capacity
                )
            }
            .sorted { lhs, rhs in
                if lhs.durationSec != rhs.durationSec { return lhs.durationSec > rhs.durationSec }
                return utf8LessThan(lhs.id, rhs.id)
            }

            var displayCats = Array(sorted.prefix(maxVisibleCats))
            let overflow = Array(sorted.dropFirst(maxVisibleCats))
            if !overflow.isEmpty {
                let otherSec = overflow.reduce(0.0) { $0 + $1.durationSec }
                let otherPct = overflow.reduce(0.0) { $0 + $1.pct }
                let otherSoft = overflow.first?.softColor
                    ?? ActivityColorTransform.softenColor("#9CA3AF", mode: .thumbnail)
                displayCats.append(
                    HomeTimelinePcCategoryBar(
                        id: "__other__",
                        name: "其他",
                        softColor: otherSoft,
                        durationSec: otherSec,
                        pct: otherPct
                    )
                )
            }

            let emptyPct = max(0.0, 100.0 * (1.0 - usedSec / capacity))
            rows.append(
                HomeTimelinePcHourRow(
                    hour: hour,
                    categories: displayCats,
                    usedSec: usedSec,
                    emptyPct: emptyPct
                )
            )
        }
        return rows
    }
}
