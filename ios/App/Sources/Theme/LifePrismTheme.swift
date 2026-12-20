import Foundation
import LifePrismShared
import SwiftUI

// MARK: - Day Phase & Appearance Mode (Matches Windows dayPhase.ts & V3 Prototype)

enum DayPhase: String, CaseIterable, Identifiable, Sendable {
    case dawn
    case day
    case dusk
    case night

    var id: String { rawValue }

    var label: String {
        switch self {
        case .dawn: return "清晨"
        case .day: return "白天"
        case .dusk: return "傍晚"
        case .night: return "夜晚"
        }
    }

    var systemIcon: String {
        switch self {
        case .dawn: return "sunrise"
        case .day: return "sun.max"
        case .dusk: return "sunset"
        case .night: return "moon"
        }
    }

    var isDark: Bool {
        self == .night
    }

    static func current(for date: Date = Date()) -> DayPhase {
        let hour = Calendar.current.component(.hour, from: date)
        if hour < 5 || hour >= 19 { return .night }
        if hour < 8 { return .dawn }
        if hour < 17 { return .day }
        return .dusk
    }
}

enum ThemePhasePreference: String, CaseIterable, Identifiable, Sendable {
    case auto
    case dawn
    case day
    case dusk
    case night

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "自动跟随时间"
        case .dawn: return "清晨"
        case .day: return "白天"
        case .dusk: return "傍晚"
        case .night: return "夜晚"
        }
    }

    func resolvedPhase(for date: Date = Date()) -> DayPhase {
        switch self {
        case .auto: return DayPhase.current(for: date)
        case .dawn: return .dawn
        case .day: return .day
        case .dusk: return .dusk
        case .night: return .night
        }
    }
}

// MARK: - V3 Color Tokens

struct LifePrismPalette: Sendable {
    let phase: DayPhase
    let ink: Color
    let text: Color
    let mute: Color
    let line: Color
    let base: Color
    let card: Color
    let brand: Color
    let soft: Color
    let onBrand: Color
    let nav: Color
    let paper: Color
    let peach: Color
    let blueTint: Color
    let mint: Color
    let brown: Color
    let danger: Color
    let success: Color
    let warning: Color
    let cardShadow: Color

    // Editorial warm-paper tokens for Diary (adapted from Windows tokens.css `.lp-theme-editorial`)
    let diaryCanvas: Color
    let diarySurface: Color
    let diarySurfaceMuted: Color
    let diaryInk: Color
    let diaryMute: Color
    let diaryAccent: Color
    let diaryBorder: Color

    var colorScheme: ColorScheme {
        phase.isDark ? .dark : .light
    }

    static func forPhase(_ phase: DayPhase) -> LifePrismPalette {
        switch phase {
        case .day:
            return LifePrismPalette(
                phase: .day,
                ink: Color(lpHex: "#1e374c"),
                text: Color(lpHex: "#233342"),
                mute: Color(lpHex: "#627385"),
                line: Color(lpHex: "#e2e8ec"),
                base: Color(lpHex: "#f4f5f3"),
                card: Color(lpHex: "#ffffff"),
                brand: Color(lpHex: "#325a7d"),
                soft: Color(lpHex: "#eaf1f7"),
                onBrand: Color(lpHex: "#ffffff"),
                nav: Color(lpHex: "#fcfdfd").opacity(0.97),
                paper: Color(lpHex: "#fffaf1"),
                peach: Color(lpHex: "#fff5ed"),
                blueTint: Color(lpHex: "#eef6f8"),
                mint: Color(lpHex: "#eff8f2"),
                brown: Color(lpHex: "#986e3b"),
                danger: Color(lpHex: "#b44843"),
                success: Color(lpHex: "#2d6a4f"),
                warning: Color(lpHex: "#9a6700"),
                cardShadow: Color(lpHex: "#17334b").opacity(0.06),
                diaryCanvas: Color(lpHex: "#f5f2ea"),
                diarySurface: Color(lpHex: "#faf8f3"),
                diarySurfaceMuted: Color(lpHex: "#f0ece2"),
                diaryInk: Color(lpHex: "#2e2923"),
                diaryMute: Color(lpHex: "#665d53"),
                diaryAccent: Color(lpHex: "#8a6734"),
                diaryBorder: Color(lpHex: "#e2dac9")
            )
        case .dawn:
            return LifePrismPalette(
                phase: .dawn,
                ink: Color(lpHex: "#394765"),
                text: Color(lpHex: "#233342"),
                mute: Color(lpHex: "#627385"),
                line: Color(lpHex: "#e2e6ee"),
                base: Color(lpHex: "#f6f4f7"),
                card: Color(lpHex: "#fffdfc"),
                brand: Color(lpHex: "#525f89"),
                soft: Color(lpHex: "#eeedf5"),
                onBrand: Color(lpHex: "#ffffff"),
                nav: Color(lpHex: "#fcfbfd").opacity(0.97),
                paper: Color(lpHex: "#fffaf1"),
                peach: Color(lpHex: "#fff5ed"),
                blueTint: Color(lpHex: "#eef4f9"),
                mint: Color(lpHex: "#eff8f2"),
                brown: Color(lpHex: "#986e3b"),
                danger: Color(lpHex: "#b44843"),
                success: Color(lpHex: "#2d6a4f"),
                warning: Color(lpHex: "#9a6700"),
                cardShadow: Color(lpHex: "#272d4b").opacity(0.06),
                diaryCanvas: Color(lpHex: "#f5f2ea"),
                diarySurface: Color(lpHex: "#faf8f3"),
                diarySurfaceMuted: Color(lpHex: "#f0ece2"),
                diaryInk: Color(lpHex: "#2e2923"),
                diaryMute: Color(lpHex: "#665d53"),
                diaryAccent: Color(lpHex: "#8a6734"),
                diaryBorder: Color(lpHex: "#e2dac9")
            )
        case .dusk:
            return LifePrismPalette(
                phase: .dusk,
                ink: Color(lpHex: "#503649"),
                text: Color(lpHex: "#312630"),
                mute: Color(lpHex: "#776470"),
                line: Color(lpHex: "#e9ded8"),
                base: Color(lpHex: "#f8f2ee"),
                card: Color(lpHex: "#fffdf9"),
                brand: Color(lpHex: "#814d50"),
                soft: Color(lpHex: "#f6e8e2"),
                onBrand: Color(lpHex: "#ffffff"),
                nav: Color(lpHex: "#fdfaf7").opacity(0.97),
                paper: Color(lpHex: "#fffaf1"),
                peach: Color(lpHex: "#fff3ea"),
                blueTint: Color(lpHex: "#f2f4f7"),
                mint: Color(lpHex: "#eff7f1"),
                brown: Color(lpHex: "#986e3b"),
                danger: Color(lpHex: "#b44843"),
                success: Color(lpHex: "#2d6a4f"),
                warning: Color(lpHex: "#9a6700"),
                cardShadow: Color(lpHex: "#4b262a").opacity(0.07),
                diaryCanvas: Color(lpHex: "#f5f2ea"),
                diarySurface: Color(lpHex: "#faf8f3"),
                diarySurfaceMuted: Color(lpHex: "#f0ece2"),
                diaryInk: Color(lpHex: "#2e2923"),
                diaryMute: Color(lpHex: "#665d53"),
                diaryAccent: Color(lpHex: "#8a6734"),
                diaryBorder: Color(lpHex: "#e2dac9")
            )
        case .night:
            return LifePrismPalette(
                phase: .night,
                ink: Color(lpHex: "#eef3fa"),
                text: Color(lpHex: "#e8edef"),
                mute: Color(lpHex: "#adbdca"),
                line: Color(lpHex: "#394654"),
                base: Color(lpHex: "#171e26"),
                card: Color(lpHex: "#232c36"),
                brand: Color(lpHex: "#abcded"),
                soft: Color(lpHex: "#323f4c"),
                onBrand: Color(lpHex: "#172837"),
                nav: Color(lpHex: "#202933").opacity(0.98),
                paper: Color(lpHex: "#322f2b"),
                peach: Color(lpHex: "#382f2e"),
                blueTint: Color(lpHex: "#24343b"),
                mint: Color(lpHex: "#25332e"),
                brown: Color(lpHex: "#dfbb90"),
                danger: Color(lpHex: "#ff9e93"),
                success: Color(lpHex: "#6ee7b7"),
                warning: Color(lpHex: "#fbbf24"),
                cardShadow: Color.black.opacity(0.28),
                diaryCanvas: Color(lpHex: "#1c1a17"),
                diarySurface: Color(lpHex: "#26231e"),
                diarySurfaceMuted: Color(lpHex: "#302c25"),
                diaryInk: Color(lpHex: "#f0eadf"),
                diaryMute: Color(lpHex: "#aba091"),
                diaryAccent: Color(lpHex: "#d6b078"),
                diaryBorder: Color(lpHex: "#3c362d")
            )
        }
    }
}

// MARK: - Mood 7-Point Scale (Exact match with Windows desktop moodColor.ts)

struct MoodScoreStyle: Sendable {
    let accentHex: String
    let bgHex: String
    let accent: Color
    let bg: Color
    let label: String
    let isDarkAccent: Bool
}

struct MoodAtmosphereStyle: Sendable {
    let bgTop: Color
    let bgBottom: Color
    let glow: Color
    let accent: Color
    let primaryInk: Color
    let secondaryInk: Color
    let isDarkBackground: Bool
    let label: String
}

enum MoodColorScale {
    struct Point {
        let p: Double
        let label: String
        let colorHex: String
        let bgHex: String
    }

    static let points: [Point] = [
        Point(p: 0, label: "非常不愉快", colorHex: "#4b49ac", bgHex: "#ebebff"),
        Point(p: 17, label: "不愉快", colorHex: "#3f51b5", bgHex: "#e8eaf6"),
        Point(p: 33, label: "有点不愉快", colorHex: "#63b3ed", bgHex: "#ebf8ff"),
        Point(p: 50, label: "不悲不喜", colorHex: "#94a3b8", bgHex: "#f1f5f9"),
        Point(p: 67, label: "有点愉快", colorHex: "#4ade80", bgHex: "#f0fdf4"),
        Point(p: 83, label: "愉快", colorHex: "#facc15", bgHex: "#fefce8"),
        Point(p: 100, label: "非常愉快", colorHex: "#f97316", bgHex: "#fff7ed"),
    ]

    private static let ambientPoints: [(p: Double, topHex: String, bottomHex: String, glowHex: String)] = [
        (0, "#3b3e58", "#52525b", "#6366f1"),
        (20, "#6d74b8", "#8b90cf", "#818cf8"),
        (38, "#8fa6e8", "#c2d2f8", "#60a5fa"),
        (50, "#b8c5d4", "#dbe4ee", "#94a3b8"),
        (72, "#a7f3d0", "#ecfdf5", "#34d399"),
        (100, "#fdba74", "#ffedd5", "#fb923c"),
    ]

    static let lexiconColorSwatches: [String] = [
        "#fed7aa", "#d1fae5", "#cbd5e1", "#fb7185",
        "#6366f1", "#a5b4fc", "#52525b", "#fde047",
        "#93c5fd", "#fecaca", "#d9f99d", "#99f6e4",
        "#bae6fd", "#c7d2fe", "#e9d5ff", "#fbcfe8",
    ]

    static func clamp(_ score: Int64) -> Int64 {
        min(100, max(0, score))
    }

    static func label(for score: Int64) -> String {
        let clamped = Double(clamp(score))
        var nearest = points[0]
        var bestDist = abs(clamped - nearest.p)
        for pt in points {
            let d = abs(clamped - pt.p)
            if d < bestDist {
                bestDist = d
                nearest = pt
            }
        }
        return nearest.label
    }

    static func style(for score: Int64) -> MoodScoreStyle {
        let clamped = Double(clamp(score))
        var lower = points[0]
        var upper = points[points.count - 1]
        for i in 0..<(points.count - 1) {
            if clamped >= points[i].p && clamped <= points[i + 1].p {
                lower = points[i]
                upper = points[i + 1]
                break
            }
        }
        let span = upper.p - lower.p
        let factor = span == 0 ? 0 : (clamped - lower.p) / span
        let colorHex = interpolateHex(lower.colorHex, upper.colorHex, factor: factor)
        let bgHex = interpolateHex(lower.bgHex, upper.bgHex, factor: factor)
        return MoodScoreStyle(
            accentHex: colorHex,
            bgHex: bgHex,
            accent: Color(lpHex: colorHex),
            bg: Color(lpHex: bgHex),
            label: label(for: score),
            isDarkAccent: isHexDark(colorHex)
        )
    }

    static func atmosphere(for score: Int64) -> MoodAtmosphereStyle {
        let clamped = Double(clamp(score))
        var lower = ambientPoints[0]
        var upper = ambientPoints[ambientPoints.count - 1]
        for i in 0..<(ambientPoints.count - 1) {
            if clamped >= ambientPoints[i].p && clamped <= ambientPoints[i + 1].p {
                lower = ambientPoints[i]
                upper = ambientPoints[i + 1]
                break
            }
        }
        let span = upper.p - lower.p
        let factor = span == 0 ? 0 : (clamped - lower.p) / span
        let topHex = interpolateHex(lower.topHex, upper.topHex, factor: factor)
        let bottomHex = interpolateHex(lower.bottomHex, upper.bottomHex, factor: factor)
        let glowHex = interpolateHex(lower.glowHex, upper.glowHex, factor: factor)
        let darkBg = isHexDark(topHex)
        let scoreStyle = style(for: score)
        return MoodAtmosphereStyle(
            bgTop: Color(lpHex: topHex),
            bgBottom: Color(lpHex: bottomHex),
            glow: Color(lpHex: glowHex),
            accent: scoreStyle.accent,
            primaryInk: darkBg ? Color.white.opacity(0.95) : Color(lpHex: "#1e293b"),
            secondaryInk: darkBg ? Color.white.opacity(0.72) : Color(lpHex: "#475569"),
            isDarkBackground: darkBg,
            label: scoreStyle.label
        )
    }

    static func isHexDark(_ hex: String) -> Bool {
        let (r, g, b) = parseHexRGB(hex)
        let lum = (r * 299.0 + g * 587.0 + b * 114.0) / 1000.0
        return lum < 148.0
    }

    static func interpolateHex(_ hex1: String, _ hex2: String, factor: Double) -> String {
        let f = min(1.0, max(0.0, factor))
        let (r1, g1, b1) = parseHexRGB(hex1)
        let (r2, g2, b2) = parseHexRGB(hex2)
        let r = Int((r1 + f * (r2 - r1)).rounded())
        let g = Int((g1 + f * (g2 - g1)).rounded())
        let b = Int((b1 + f * (b2 - b1)).rounded())
        return String(format: "#%02x%02x%02x", min(255, max(0, r)), min(255, max(0, g)), min(255, max(0, b)))
    }

    static func parseHexRGB(_ hex: String) -> (Double, Double, Double) {
        let cleaned = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else {
            return (148, 163, 184)
        }
        let r = Double((value >> 16) & 0xFF)
        let g = Double((value >> 8) & 0xFF)
        let b = Double(value & 0xFF)
        return (r, g, b)
    }

    static func sfSymbol(for lucideIcon: String) -> String {
        switch lucideIcon {
        case "Sun": return "sun.max.fill"
        case "Wind": return "wind"
        case "Cloud": return "cloud.fill"
        case "Moon": return "moon.fill"
        case "Heart": return "heart.fill"
        case "Flame": return "flame.fill"
        case "ShieldAlert": return "exclamationmark.shield.fill"
        case "Sparkles": return "sparkles"
        case "Zap": return "bolt.fill"
        case "Ghost": return "theatermasks.fill"
        case "Star": return "star.fill"
        case "Coffee": return "cup.and.saucer.fill"
        case "Music": return "music.note"
        case "Book": return "book.fill"
        case "Camera": return "camera.fill"
        case "Gamepad": return "gamecontroller.fill"
        case "Smile": return "face.smiling.fill"
        case "Meh": return "minus.circle.fill"
        case "Frown": return "cloud.drizzle.fill"
        default: return "sparkles"
        }
    }
}

// MARK: - Color Hex Helper

extension Color {
    init(lpHex: String) {
        let cleaned = lpHex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)
        switch cleaned.count {
        case 6:
            let r = Double((value >> 16) & 0xFF) / 255.0
            let g = Double((value >> 8) & 0xFF) / 255.0
            let b = Double(value & 0xFF) / 255.0
            self.init(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
        case 8:
            let r = Double((value >> 24) & 0xFF) / 255.0
            let g = Double((value >> 16) & 0xFF) / 255.0
            let b = Double((value >> 8) & 0xFF) / 255.0
            let a = Double(value & 0xFF) / 255.0
            self.init(.sRGB, red: r, green: g, blue: b, opacity: a)
        default:
            self.init(.sRGB, red: 0.4, green: 0.5, blue: 0.6, opacity: 1.0)
        }
    }
}

// MARK: - Local Calendar & Formatting Helpers

enum DateFormatters {
    static func dateFromLocalString(_ dateStr: String) -> Date? {
        let parts = dateStr.split(separator: "-")
        guard parts.count == 3,
              let y = Int(parts[0]),
              let m = Int(parts[1]),
              let d = Int(parts[2])
        else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        return cal.date(from: DateComponents(year: y, month: m, day: d, hour: 12))
    }

    static func localDateString(from date: Date) -> String {
        todayLocalDateString(date: date, timeZone: .autoupdatingCurrent)
    }

    static func shiftDateString(_ dateStr: String, byDays delta: Int) -> String {
        guard let date = dateFromLocalString(dateStr) else { return dateStr }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        guard let shifted = cal.date(byAdding: .day, value: delta, to: date) else { return dateStr }
        return localDateString(from: shifted)
    }

    static func shiftMonth(_ dateStr: String, byMonths delta: Int) -> String {
        guard let date = dateFromLocalString(dateStr) else { return dateStr }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        guard let shifted = cal.date(byAdding: .month, value: delta, to: date) else { return dateStr }
        return localDateString(from: shifted)
    }

    static func chineseHeroDate(_ dateStr: String) -> (year: Int, month: Int, day: Int, weekday: String) {
        let date = dateFromLocalString(dateStr) ?? Date()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        let comps = cal.dateComponents([.year, .month, .day, .weekday], from: date)
        let weekdays = ["星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六"]
        let idx = max(1, min(7, comps.weekday ?? 1)) - 1
        return (comps.year ?? 2026, comps.month ?? 1, comps.day ?? 1, weekdays[idx])
    }

    static func chineseFullDate(_ dateStr: String) -> String {
        let info = chineseHeroDate(dateStr)
        return "\(info.year) 年 \(info.month) 月 \(info.day) 日"
    }

    static func chineseShortDate(_ dateStr: String) -> String {
        let info = chineseHeroDate(dateStr)
        return "\(info.month) 月 \(info.day) 日"
    }

    static func chineseYearMonth(_ dateStr: String) -> String {
        let info = chineseHeroDate(dateStr)
        return "\(info.year) 年 \(info.month) 月"
    }

    static func utcMicrosToLocalDate(_ iso: String) -> Date? {
        guard let us = try? parseUtcMicros(iso) else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(us) / 1_000_000.0)
    }

    static func utcMicrosToLocalDateKey(_ iso: String) -> String? {
        guard let date = utcMicrosToLocalDate(iso) else { return nil }
        return localDateString(from: date)
    }

    static func localClockString(fromUtcIso iso: String) -> String {
        guard let date = utcMicrosToLocalDate(iso) else { return "" }
        let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
    }

    static func localDateTimeString(fromUtcIso iso: String) -> String {
        guard let date = utcMicrosToLocalDate(iso) else { return iso }
        let comps = Calendar.current.dateComponents([.month, .day, .hour, .minute], from: date)
        return String(format: "%d月%d日 %02d:%02d", comps.month ?? 1, comps.day ?? 1, comps.hour ?? 0, comps.minute ?? 0)
    }

    static func dateToUtcMicrosIso(_ date: Date) -> String {
        let us = Int64((date.timeIntervalSince1970 * 1_000_000.0).rounded())
        return formatUtcMicros(us)
    }

    static func formatDuration(seconds: Double) -> String {
        let totalMinutes = max(0, Int((seconds / 60.0).rounded()))
        let hours = totalMinutes / 60
        let mins = totalMinutes % 60
        if hours > 0 {
            return "\(hours) 小时 \(mins) 分钟"
        }
        return "\(mins) 分钟"
    }

    static func formatCompactClock(seconds: Double) -> String {
        let totalMinutes = max(0, Int((seconds / 60.0).rounded()))
        let hours = totalMinutes / 60
        let mins = totalMinutes % 60
        return String(format: "%d:%02d", hours, mins)
    }

    static func diaryPreview(from markdown: String) -> (title: String, excerpt: String) {
        let lines = markdown
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let first = lines.first else {
            return ("", "")
        }
        let cleanTitle = stripMarkdownPrefix(first)
        let rest = lines.dropFirst().map(stripMarkdownPrefix).joined(separator: " ")
        return (String(cleanTitle.prefix(40)), String(rest.prefix(120)))
    }

    private static func stripMarkdownPrefix(_ line: String) -> String {
        var s = line
        while s.hasPrefix("#") || s.hasPrefix(">") || s.hasPrefix("-") || s.hasPrefix("*") || s.hasPrefix(" ") {
            s.removeFirst()
        }
        return s.replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
            .trimmingCharacters(in: .whitespaces)
    }
}
