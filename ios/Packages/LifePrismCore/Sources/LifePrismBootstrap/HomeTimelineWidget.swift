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
    public let subtitle: String
    public let nowLabel: String

    public var hourCount: Int { max(1, endHour - startHour) }
    public var nowHourFloat: Double { nowMinutesOfDay / 60.0 }

    public init(
        startHour: Int,
        endHour: Int,
        nowMinutesOfDay: Double,
        subtitle: String,
        nowLabel: String
    ) {
        self.startHour = startHour
        self.endHour = endHour
        self.nowMinutesOfDay = nowMinutesOfDay
        self.subtitle = subtitle
        self.nowLabel = nowLabel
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
            nowLabel: nowLabel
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
        guard let bounds = try? localDayUtcBounds(dateString: dateString, timeZone: timeZone),
              let dayStartUs = try? parseUtcMicros(bounds.startUtc),
              let dayEndUs = try? parseUtcMicros(bounds.endUtc)
        else { return [] }
        let winStart = Double(window.startHour)
        let winEnd = min(Double(window.endHour), window.nowHourFloat)
        guard winEnd > winStart else { return [] }

        struct Candidate {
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
            let dayStartClamped = max(dayStartUs, sUs)
            let dayEndClamped = min(dayEndUs, eUs)
            guard dayEndClamped > dayStartClamped else { continue }

            let startHour = localClockHour(
                microseconds: dayStartClamped,
                dayStartUs: dayStartUs,
                dayEndUs: dayEndUs,
                timeZone: timeZone
            )
            let endHour = localClockHour(
                microseconds: dayEndClamped,
                dayStartUs: dayStartUs,
                dayEndUs: dayEndUs,
                timeZone: timeZone
            )
            let visStart = max(winStart, startHour)
            let visEnd = min(winEnd, endHour)
            guard visEnd > visStart else { continue }

            candidates.append(
                Candidate(
                    block: block,
                    visStart: visStart,
                    visEnd: visEnd,
                    clippedTop: startHour < winStart - 1e-6,
                    clippedBottom: endHour > winEnd + 1e-6
                )
            )
        }

        candidates.sort { lhs, rhs in
            if lhs.visStart != rhs.visStart { return lhs.visStart < rhs.visStart }
            if lhs.visEnd != rhs.visEnd { return lhs.visEnd > rhs.visEnd }
            return utf8LessThan(lhs.block.id, rhs.block.id)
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
                        id: entry.item.block.id,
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

    /// Uses local civil-clock coordinates for the labels while epoch timestamps
    /// above continue to decide clipping and same-day visibility.
    private static func localClockHour(
        microseconds: Int64,
        dayStartUs: Int64,
        dayEndUs: Int64,
        timeZone: TimeZone
    ) -> Double {
        if microseconds <= dayStartUs { return 0 }
        if microseconds >= dayEndUs { return 24 }
        let date = Date(timeIntervalSince1970: Double(microseconds) / 1_000_000.0)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let parts = cal.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        return Double(parts.hour ?? 0)
            + Double(parts.minute ?? 0) / 60.0
            + Double(parts.second ?? 0) / 3600.0
            + Double(parts.nanosecond ?? 0) / 3_600_000_000_000.0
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
        guard let bounds = try? localDayUtcBounds(dateString: dateString, timeZone: timeZone),
              let dayStartUs = try? parseUtcMicros(bounds.startUtc),
              let dayEndUs = try? parseUtcMicros(bounds.endUtc)
        else { return [] }
        let spanUs = Double(max(1, dayEndUs - dayStartUs))
        let maxNowMin = min(Double(window.endHour * 60), window.nowMinutesOfDay)

        let resolvedTree = ActivityColorTransform.buildCategoryTree(categories)
        var catInfoById: [String: (name: String, color: String)] = [:]
        for parent in resolvedTree {
            catInfoById[parent.id] = (parent.name, parent.color)
            for sub in parent.subcategories {
                catInfoById[sub.id] = (sub.name, sub.color)
            }
        }

        struct ClippedSegment {
            let startMin: Double
            let endMin: Double
            let categoryId: String
        }

        var clipped: [ClippedSegment] = []
        clipped.reserveCapacity(segments.count)
        let winStartMin = Double(window.startHour * 60)
        if maxNowMin > winStartMin {
            for seg in segments {
                guard let sUs = try? parseUtcMicros(seg.startedAt),
                      let eUs = try? parseUtcMicros(seg.endedAt)
                else { continue }
                let cs = max(dayStartUs, sUs)
                let ce = min(dayEndUs, eUs)
                guard ce > cs else { continue }
                let startMin = (Double(cs - dayStartUs) / spanUs) * 1440.0
                let endMin = (Double(ce - dayStartUs) / spanUs) * 1440.0
                let visStart = max(winStartMin, startMin)
                let visEnd = min(maxNowMin, endMin)
                guard visEnd > visStart else { continue }
                clipped.append(
                    ClippedSegment(
                        startMin: visStart,
                        endMin: visEnd,
                        categoryId: seg.categoryId ?? ""
                    )
                )
            }
        }

        let maxVisibleCats = max(1, maxCategoriesPerHour)
        var rows: [HomeTimelinePcHourRow] = []
        rows.reserveCapacity(window.hourCount)

        for hour in window.startHour..<window.endHour {
            let sMin = Double(hour * 60)
            let eMin = Double((hour + 1) * 60)
            var totals: [String: Double] = [:]
            for seg in clipped {
                let overlapMin = max(0.0, min(seg.endMin, eMin) - max(seg.startMin, sMin))
                guard overlapMin > 0 else { continue }
                totals[seg.categoryId, default: 0.0] += overlapMin * 60.0
            }

            let usedSec = totals.values.reduce(0.0, +)
            let capacity = max(usedSec, 3600.0)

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
