import ActivityContext
import Foundation
import LifePrismShared
import SwiftUI
import TimeBlocksContext

// MARK: - 10-Color Soft Pastel Palette for 时段记录 (Matches Windows timeBlockModel.ts & Confirmed Prototype)

struct TimeBlockSwatch: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let fillHex: String
    let accentHex: String
    let inkHex: String
    let subHex: String
    let darkTintHex: String
    let darkTintOpacity: Double
    let darkInkHex: String
    let darkSubHex: String

    static let palette: [TimeBlockSwatch] = [
        TimeBlockSwatch(id: "red", name: "樱桃粉", fillHex: "#fecaca", accentHex: "#ef4444", inkHex: "#7f1d1d", subHex: "#991b1b", darkTintHex: "#ef4444", darkTintOpacity: 0.24, darkInkHex: "#fee2e2", darkSubHex: "#fca5a5"),
        TimeBlockSwatch(id: "orange", name: "暖杏橙", fillHex: "#fed7aa", accentHex: "#f97316", inkHex: "#7c2d12", subHex: "#9a3412", darkTintHex: "#f97316", darkTintOpacity: 0.24, darkInkHex: "#ffedd5", darkSubHex: "#fdba74"),
        TimeBlockSwatch(id: "yellow", name: "浅鹅黄", fillHex: "#fef08a", accentHex: "#eab308", inkHex: "#713f12", subHex: "#854d0e", darkTintHex: "#eab308", darkTintOpacity: 0.22, darkInkHex: "#fef9c3", darkSubHex: "#fde047"),
        TimeBlockSwatch(id: "lime", name: "青柠绿", fillHex: "#d9f99d", accentHex: "#84cc16", inkHex: "#365314", subHex: "#3f6212", darkTintHex: "#84cc16", darkTintOpacity: 0.22, darkInkHex: "#ecfccb", darkSubHex: "#bef264"),
        TimeBlockSwatch(id: "green", name: "薄荷绿", fillHex: "#bbf7d0", accentHex: "#22c55e", inkHex: "#14532d", subHex: "#166534", darkTintHex: "#22c55e", darkTintOpacity: 0.22, darkInkHex: "#dcfce7", darkSubHex: "#86efac"),
        TimeBlockSwatch(id: "cyan", name: "晴空青", fillHex: "#a5f3fc", accentHex: "#06b6d4", inkHex: "#164e63", subHex: "#155e75", darkTintHex: "#06b6d4", darkTintOpacity: 0.22, darkInkHex: "#cffafe", darkSubHex: "#67e8f9"),
        TimeBlockSwatch(id: "blue", name: "淡天蓝", fillHex: "#bfdbfe", accentHex: "#3b82f6", inkHex: "#1e3a8a", subHex: "#1d4ed8", darkTintHex: "#3b82f6", darkTintOpacity: 0.24, darkInkHex: "#dbeafe", darkSubHex: "#93c5fd"),
        TimeBlockSwatch(id: "violet", name: "薰衣草", fillHex: "#c4b5fd", accentHex: "#8b5cf6", inkHex: "#4c1d95", subHex: "#5b21b6", darkTintHex: "#8b5cf6", darkTintOpacity: 0.26, darkInkHex: "#ede9fe", darkSubHex: "#c4b5fd"),
        TimeBlockSwatch(id: "fuchsia", name: "丁香紫", fillHex: "#f5d0fe", accentHex: "#d946ef", inkHex: "#701a75", subHex: "#86198f", darkTintHex: "#d946ef", darkTintOpacity: 0.24, darkInkHex: "#fae8ff", darkSubHex: "#f0abfc"),
        TimeBlockSwatch(id: "pink", name: "蔷薇粉", fillHex: "#fbcfe8", accentHex: "#ec4899", inkHex: "#831843", subHex: "#9d174d", darkTintHex: "#ec4899", darkTintOpacity: 0.24, darkInkHex: "#fce7f3", darkSubHex: "#f9a8d4"),
    ]

    static func resolve(_ hex: String) -> TimeBlockSwatch {
        let lower = hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let found = palette.first(where: { $0.fillHex == lower }) {
            return found
        }
        let validHex = isValidHexColor(lower, requireLowercase: true) ? lower : palette[0].fillHex
        return TimeBlockSwatch(
            id: "custom",
            name: validHex,
            fillHex: validHex,
            accentHex: "#475569",
            inkHex: "#1e293b",
            subHex: "#334155",
            darkTintHex: validHex,
            darkTintOpacity: 0.24,
            darkInkHex: "#f1f5f9",
            darkSubHex: "#cbd5e1"
        )
    }

    func cardFill(isDark: Bool) -> Color {
        isDark ? Color(lpHex: darkTintHex).opacity(darkTintOpacity) : Color(lpHex: fillHex).opacity(0.62)
    }

    func washFill(isDark: Bool) -> Color {
        isDark ? Color(lpHex: darkTintHex).opacity(0.14) : Color(lpHex: fillHex).opacity(0.24)
    }

    func inkColor(isDark: Bool) -> Color {
        Color(lpHex: isDark ? darkInkHex : inkHex)
    }

    func subColor(isDark: Bool) -> Color {
        Color(lpHex: isDark ? darkSubHex : subHex)
    }

    var accentColor: Color {
        Color(lpHex: accentHex)
    }
}

// MARK: - Windows-Exact Category Color Lookup & Glass Block Gradients

struct ResolvedCategoryInfo: Sendable {
    let id: String
    let name: String
    let color: String
    let parentId: String?
    let parentName: String?
}

struct TimeCategoryLookup: Sendable {
    let tree: [ResolvedActivityCategory]
    private let byId: [String: ResolvedCategoryInfo]

    init(categories: [ActivityCategory]) {
        let resolved = ActivityColorTransform.buildCategoryTree(categories)
        self.tree = resolved
        var map: [String: ResolvedCategoryInfo] = [:]
        for cat in resolved {
            map[cat.id] = ResolvedCategoryInfo(
                id: cat.id,
                name: cat.name,
                color: cat.color,
                parentId: nil,
                parentName: nil
            )
            for sub in cat.subcategories {
                map[sub.id] = ResolvedCategoryInfo(
                    id: sub.id,
                    name: sub.name,
                    color: sub.color,
                    parentId: cat.id,
                    parentName: cat.name
                )
            }
        }
        self.byId = map
    }

    func info(for id: String?) -> ResolvedCategoryInfo? {
        guard let id = id else { return nil }
        return byId[id]
    }

    // A single foreground for timeline and Home. The daytime fills are deliberately pastel.
    static func thumbText(isDark: Bool) -> Color {
        Color(lpHex: isDark ? "#F8FAFC" : "#17233A")
    }

    static func thumbGlassGradient(softHex: String, isDark: Bool) -> LinearGradient {
        if isDark {
            let top = ActivityColorTransform.adjustBrightness(softHex, delta: -132)
            let bottom = ActivityColorTransform.adjustBrightness(softHex, delta: -148)
            return LinearGradient(
                colors: [Color(lpHex: top).opacity(0.84), Color(lpHex: bottom).opacity(0.9)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        let darker = ActivityColorTransform.adjustBrightness(softHex, delta: -20)
        return LinearGradient(
            colors: [Color(lpHex: softHex).opacity(0.86), Color(lpHex: darker).opacity(0.92)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

// MARK: - Clipped Day Activity Event & Thumbnail Model

struct DayActivityEvent: Identifiable, Equatable, Sendable {
    let id: String
    let app: String
    let title: String
    let startedAt: String
    let endedAt: String
    /// Start offset in minutes within the selected local day `[0, 1440]`.
    let startMin: Double
    /// End offset in minutes within the selected local day `[0, 1440]`.
    let endMin: Double
    let durationSec: Double
    let categoryId: String?
    let categoryName: String
    let subcategoryId: String?
    let subcategoryName: String?

    var shortAppName: String {
        if app.lowercased().hasSuffix(".exe") {
            return String(app.dropLast(4))
        }
        return app
    }

    static func fromSegments(
        _ segments: [ActivityTimelineSegment],
        dateString: String,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> [DayActivityEvent] {
        guard let bounds = try? localDayUtcBounds(dateString: dateString, timeZone: timeZone),
              let dayStartUs = try? parseUtcMicros(bounds.startUtc),
              let dayEndUs = try? parseUtcMicros(bounds.endUtc)
        else { return [] }
        let spanUs = Double(max(1, dayEndUs - dayStartUs))

        return segments.compactMap { seg in
            guard let sUs = try? parseUtcMicros(seg.startedAt),
                  let eUs = try? parseUtcMicros(seg.endedAt)
            else { return nil }
            let cs = max(dayStartUs, sUs)
            let ce = min(dayEndUs, eUs)
            guard ce > cs else { return nil }
            let startMin = (Double(cs - dayStartUs) / spanUs) * 1440.0
            let endMin = (Double(ce - dayStartUs) / spanUs) * 1440.0
            return DayActivityEvent(
                id: seg.id,
                app: seg.app,
                title: seg.title,
                startedAt: seg.startedAt,
                endedAt: seg.endedAt,
                startMin: startMin,
                endMin: endMin,
                durationSec: Double(ce - cs) / 1_000_000.0,
                categoryId: seg.categoryId,
                categoryName: seg.categoryName,
                subcategoryId: seg.subcategoryId,
                subcategoryName: seg.subcategoryName
            )
        }
    }
}

enum TimelineCategoryLevel: String, CaseIterable, Sendable {
    case main
    case sub

    var label: String {
        switch self {
        case .main: return "主分类"
        case .sub: return "子分类"
        }
    }

    var shortLabel: String {
        switch self {
        case .main: return "主"
        case .sub: return "子"
        }
    }
}

struct ThumbCategorySlice: Identifiable, Sendable {
    let id: String
    let name: String
    let rawColor: String
    let softColor: String
    let durationSec: Double
    let pct: Double
}

struct ThumbSlotBlock: Identifiable, Sendable {
    let startHour: Int
    let endHour: Int
    let usedSec: Double
    let idleSec: Double
    let emptyPct: Double
    let categories: [ThumbCategorySlice]

    var id: String { "\(startHour)-\(endHour)" }
}

enum TimeTimelineMath {
    static func overlapMinutes(_ s1: Double, _ e1: Double, _ s2: Double, _ e2: Double) -> Double {
        max(0, min(e1, e2) - max(s1, s2))
    }

    static func scaleIntervals(for hourHeight: CGFloat) -> (major: Double, minor: Double) {
        if hourHeight >= 120 { return (0.5, 0.25) }
        if hourHeight >= 64 { return (1.0, 0.5) }
        return (2.0, 1.0)
    }

    static func categoryKey(for event: DayActivityEvent, level: TimelineCategoryLevel) -> String {
        if level == .sub, let child = event.subcategoryId { return child }
        return event.categoryId ?? "__uncat__"
    }

    static func computeThumbBlocks(
        events: [DayActivityEvent],
        lookup: TimeCategoryLookup,
        granularity: Int,
        level: TimelineCategoryLevel
    ) -> [ThumbSlotBlock] {
        let step = max(1, min(6, granularity))
        let count = max(1, 24 / step)
        var out: [ThumbSlotBlock] = []
        out.reserveCapacity(count)

        for idx in 0..<count {
            let startHour = idx * step
            let endHour = min(24, startHour + step)
            let sMin = Double(startHour * 60)
            let eMin = Double(endHour * 60)

            var totals: [String: Double] = [:]
            for ev in events {
                let mins = overlapMinutes(ev.startMin, ev.endMin, sMin, eMin)
                guard mins > 0 else { continue }
                let key = categoryKey(for: ev, level: level)
                totals[key, default: 0] += mins * 60.0
            }

            let used = totals.values.reduce(0, +)
            let spanSec = (eMin - sMin) * 60.0
            let capacity = max(used, spanSec, 1.0)

            let cats = totals.map { key, sec -> ThumbCategorySlice in
                let info = lookup.info(for: key)
                let rawColor = info?.color ?? "#9CA3AF"
                let softColor = ActivityColorTransform.softenColor(rawColor, mode: .thumbnail)
                return ThumbCategorySlice(
                    id: key,
                    name: info?.name ?? "未分类",
                    rawColor: rawColor,
                    softColor: softColor,
                    durationSec: sec,
                    pct: (100.0 * sec) / capacity
                )
            }
            .sorted {
                if $0.durationSec != $1.durationSec { return $0.durationSec > $1.durationSec }
                return $0.id < $1.id
            }

            out.append(
                ThumbSlotBlock(
                    startHour: startHour,
                    endHour: endHour,
                    usedSec: used,
                    idleSec: max(0, spanSec - used),
                    emptyPct: max(0, 100.0 * (1.0 - used / capacity)),
                    categories: cats
                )
            )
        }
        return out
    }
}

// MARK: - Formatting & Date Conversion Helpers

enum TimeFormatting {
    static func zoomPercent(_ height: CGFloat) -> Int {
        Int((height / 72 * 100).rounded())
    }

    static func durationChinese(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        let h = s / 3600
        let m = (s % 3600) / 60
        if h > 0 {
            return m > 0 ? "\(h)小时\(m)分" : "\(h)小时"
        }
        if m > 0 {
            return "\(m)分钟"
        }
        return "\(s)秒"
    }

    static func durationCompact(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        let h = s / 3600
        let m = (s % 3600) / 60
        if h > 0 {
            return m > 0 ? "\(h)h\(m)m" : "\(h)h"
        }
        return m > 0 ? "\(m)m" : "\(s)s"
    }

    static func clockHHMM(minutes: Double) -> String {
        let clamped = max(0, min(24 * 60, Int(minutes.rounded())))
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    // Layout scales each day to 24 hours. Labels use local wall time, just like the editor.
    static func blockClock(fromUtcIso iso: String, clippedHour: Double) -> String {
        guard clippedHour > 0, clippedHour < 24, let date = DateFormatters.utcMicrosToLocalDate(iso) else {
            return clockHHMM(minutes: clippedHour * 60)
        }
        return clockHHMM(minutes: Double(minutesOfDay(from: date)))
    }

    static func clockHHMMSS(fromUtcIso iso: String) -> String {
        guard let date = DateFormatters.utcMicrosToLocalDate(iso) else { return "" }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        let c = cal.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "%02d:%02d:%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    static func shortMonthDay(_ dateStr: String) -> String {
        let info = DateFormatters.chineseHeroDate(dateStr)
        return "\(info.month)月\(info.day)日"
    }

    static func monthDayWeekday(_ dateStr: String) -> String {
        let info = DateFormatters.chineseHeroDate(dateStr)
        let shortWd = info.weekday.replacingOccurrences(of: "星期", with: "周")
        return "\(info.month)月\(info.day)日 \(shortWd)"
    }

    static func mmDD(_ dateStr: String) -> String {
        dateStr.count >= 10 ? String(dateStr.dropFirst(5)) : dateStr
    }

    /// Converts local civil day + minutes offset (`0...1440`) into canonical 27-char UTC ISO string.
    static func dayMinutesToUtcIso(
        dateString: String,
        minutes: Int,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> String? {
        let clamped = max(0, min(1440, minutes))
        return daySecondsToUtcIso(dateString: dateString, secondsOfDay: clamped * 60, timeZone: timeZone)
    }

    static func localDateForDayMinutes(
        dateString: String,
        minutes: Int,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> Date {
        if let iso = dayMinutesToUtcIso(dateString: dateString, minutes: min(1439, max(0, minutes)), timeZone: timeZone),
           let d = DateFormatters.utcMicrosToLocalDate(iso)
        {
            return d
        }
        return Date()
    }

    static func minutesOfDay(from date: Date, timeZone: TimeZone = .autoupdatingCurrent) -> Int {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.hour, .minute], from: date)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }

    static func secondsComponent(from date: Date, timeZone: TimeZone = .autoupdatingCurrent) -> Int {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        return cal.dateComponents([.second], from: date).second ?? 0
    }
}

// MARK: - Ambient Frosted Glass Prism Canvas Background & Hatched Idle Pattern

struct TimeAmbientCanvasBackground: View {
    let isDark: Bool

    var body: some View {
        ZStack {
            Color(lpHex: isDark ? "#141b23" : "#f5f7fa")

            RadialGradient(
                colors: [
                    Color(lpHex: isDark ? "#3872c2" : "#badcff").opacity(isDark ? 0.18 : 0.34),
                    .clear,
                ],
                center: UnitPoint(x: 0.18, y: 0.14),
                startRadius: 10,
                endRadius: 280
            )

            RadialGradient(
                colors: [
                    Color(lpHex: isDark ? "#7c5cc6" : "#ddd6fe").opacity(isDark ? 0.15 : 0.28),
                    .clear,
                ],
                center: UnitPoint(x: 0.88, y: 0.48),
                startRadius: 10,
                endRadius: 280
            )

            RadialGradient(
                colors: [
                    Color(lpHex: isDark ? "#229678" : "#bbf7d0").opacity(isDark ? 0.12 : 0.24),
                    .clear,
                ],
                center: UnitPoint(x: 0.30, y: 0.85),
                startRadius: 10,
                endRadius: 260
            )
        }
        .ignoresSafeArea()
    }
}

struct DiagonalHatchView: View {
    let isDark: Bool

    var body: some View {
        Canvas { context, size in
            let bgColor = isDark
                ? Color(lpHex: "#26313e").opacity(0.42)
                : Color(lpHex: "#f1f5f9").opacity(0.55)
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(bgColor))

            let stripeColor = isDark
                ? Color(lpHex: "#344252").opacity(0.48)
                : Color(lpHex: "#e2e8f0").opacity(0.62)
            let step: CGFloat = 10
            var path = Path()
            var x: CGFloat = -size.height
            while x < size.width + size.height {
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                x += step
            }
            context.stroke(path, with: .color(stripeColor), lineWidth: 3.5)
        }
    }
}
