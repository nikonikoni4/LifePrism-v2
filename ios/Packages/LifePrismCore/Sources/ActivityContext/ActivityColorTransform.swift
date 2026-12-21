import Foundation

public enum ActivitySoftenMode: Sendable, Equatable {
    case detail
    case thumbnail
}

public struct ResolvedActivitySubcategory: Sendable, Equatable, Identifiable {
    public let id: String
    public let parentId: String
    public let name: String
    public let storedColor: String
    public let color: String

    public init(id: String, parentId: String, name: String, storedColor: String, color: String) {
        self.id = id
        self.parentId = parentId
        self.name = name
        self.storedColor = storedColor
        self.color = color
    }
}

public struct ResolvedActivityCategory: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let storedColor: String
    public let color: String
    public let subcategories: [ResolvedActivitySubcategory]

    public init(
        id: String,
        name: String,
        storedColor: String,
        color: String,
        subcategories: [ResolvedActivitySubcategory]
    ) {
        self.id = id
        self.name = name
        self.storedColor = storedColor
        self.color = color
        self.subcategories = subcategories
    }
}

/// Exact Swift port of Windows `desktop/renderer/features/activity/colors.ts` & `Blocks.tsx` brightness adjustment.
public enum ActivityColorTransform {
    private static let originalDefaults: [String: (seed: String, display: String)] = [
        "cat-work": ("#5B8FF9", "#3B82F6"),
        "cat-study": ("#5AD8A6", "#06B6D4"),
        "cat-entertainment": ("#F6BD16", "#22C55E"),
        "cat-other": ("#E8684A", "#EC4899"),
    ]

    private static let tailwind500To300: [String: String] = [
        "#EF4444": "#FCA5A5",
        "#F97316": "#FDBA74",
        "#EAB308": "#FCD34D",
        "#22C55E": "#86EFAC",
        "#14B8A6": "#5EEAD4",
        "#06B6D4": "#67E8F9",
        "#3B82F6": "#93C5FD",
        "#6366F1": "#A5B4FC",
        "#A855F7": "#C4B5FD",
        "#EC4899": "#F9A8D4",
    ]

    public static func categoryColor(id: String, storedColor: String) -> String {
        if let seed = originalDefaults[id], storedColor == seed.seed {
            return seed.display
        }
        return storedColor
    }

    /// Same HSL lightness steps as Windows `colors.ts` `variant()`.
    public static func variant(base: String, index: Int, count: Int, isApp: Bool = false) -> String {
        let lo = isApp ? 0.65 : 0.4
        let hi = isApp ? 0.88 : 0.65
        let lightness: Double = count <= 1
            ? (isApp ? 0.75 : 0.55)
            : hi - ((hi - lo) * Double(index)) / Double(count - 1)
        let saturation: Double = count <= 1
            ? 1.0
            : 1.0 - (0.15 * Double(count - 1 - index)) / Double(count)
        return adjustHsl(base, useFloor: true) { _, s in
            (lightness, s * saturation)
        }
    }

    public static func childColor(
        parentId: String,
        parentStoredColor: String,
        childId: String,
        childStoredColor: String,
        index: Int,
        count: Int
    ) -> String {
        let seed = originalDefaults[parentId]
        let suffix = parentId.hasPrefix("cat-") ? String(parentId.dropFirst(4)) : ""
        let inherited = (childStoredColor == parentStoredColor)
            || (!suffix.isEmpty && childId == "subcat-\(suffix)-other" && childStoredColor == seed?.seed)
        if inherited {
            let parentDisplay = categoryColor(id: parentId, storedColor: parentStoredColor)
            return variant(base: parentDisplay, index: index, count: count, isApp: false)
        }
        return childStoredColor
    }

    public static func buildCategoryTree(_ categories: [ActivityCategory]) -> [ResolvedActivityCategory] {
        let active = categories.filter { !$0.isDeleted }
        let parents = active.filter { $0.parentId == nil }
        var childrenByParent: [String: [ActivityCategory]] = [:]
        for item in active {
            if let pid = item.parentId {
                childrenByParent[pid, default: []].append(item)
            }
        }
        return parents.map { parent in
            let parentDisplay = categoryColor(id: parent.id, storedColor: parent.color)
            let subs = childrenByParent[parent.id] ?? []
            let resolvedSubs = subs.enumerated().map { idx, child in
                let subDisplay = childColor(
                    parentId: parent.id,
                    parentStoredColor: parent.color,
                    childId: child.id,
                    childStoredColor: child.color,
                    index: idx,
                    count: subs.count
                )
                return ResolvedActivitySubcategory(
                    id: child.id,
                    parentId: parent.id,
                    name: child.name,
                    storedColor: child.color,
                    color: subDisplay
                )
            }
            return ResolvedActivityCategory(
                id: parent.id,
                name: parent.name,
                storedColor: parent.color,
                color: parentDisplay,
                subcategories: resolvedSubs
            )
        }
    }

    public static func softenColor(_ hex: String, mode: ActivitySoftenMode = .detail) -> String {
        let normalized = hex.uppercased()
        if let mapped = tailwind500To300[normalized] {
            return mapped
        }
        return adjustHsl(hex, useFloor: mode == .thumbnail) { l, s in
            (min(0.78, 0.7 + l * 0.1), min(0.55, max(0.25, s * 0.6)))
        }
    }

    public static func adjustBrightness(_ hex: String, delta: Int) -> String {
        guard let (r, g, b) = parseHexBytes(hex) else { return hex }
        let nr = max(0, min(255, r + delta))
        let ng = max(0, min(255, g + delta))
        let nb = max(0, min(255, b + delta))
        return String(format: "#%02x%02x%02x", nr, ng, nb)
    }

    private static func parseHexBytes(_ hex: String) -> (Int, Int, Int)? {
        let cleaned = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else { return nil }
        return (Int((value >> 16) & 0xFF), Int((value >> 8) & 0xFF), Int(value & 0xFF))
    }

    private static func adjustHsl(
        _ hex: String,
        useFloor: Bool,
        adjust: (Double, Double) -> (Double, Double)
    ) -> String {
        guard let (ri, gi, bi) = parseHexBytes(hex) else { return hex }
        let r = Double(ri) / 255.0
        let g = Double(gi) / 255.0
        let b = Double(bi) / 255.0

        let maxVal = max(r, max(g, b))
        let minVal = min(r, min(g, b))
        var h = 0.0
        var s = 0.0
        let l = (maxVal + minVal) / 2.0

        if maxVal != minVal {
            let d = maxVal - minVal
            s = l > 0.5 ? d / (2.0 - maxVal - minVal) : d / (maxVal + minVal)
            let rc = (maxVal - r) / d
            let gc = (maxVal - g) / d
            let bc = (maxVal - b) / d
            if maxVal == r {
                h = (bc - gc) / 6.0
            } else if maxVal == g {
                h = (2.0 + rc - bc) / 6.0
            } else {
                h = (4.0 + gc - rc) / 6.0
            }
            if h < 0.0 { h += 1.0 }
        }

        let (newL, newS) = adjust(l, s)
        func hue2rgb(_ p: Double, _ q: Double, _ tIn: Double) -> Double {
            var t = tIn
            if t < 0.0 { t += 1.0 }
            if t >= 1.0 { t -= 1.0 }
            if t < 1.0 / 6.0 { return p + (q - p) * t * 6.0 }
            if t < 1.0 / 2.0 { return q }
            if t < 2.0 / 3.0 { return p + (q - p) * (2.0 / 3.0 - t) * 6.0 }
            return p
        }

        let q = newL <= 0.5 ? newL * (1.0 + newS) : newL + newS - newL * newS
        let p = 2.0 * newL - q
        let rNew = hue2rgb(p, q, h + 1.0 / 3.0)
        let gNew = hue2rgb(p, q, h)
        let bNew = hue2rgb(p, q, h - 1.0 / 3.0)

        func toByte(_ v: Double) -> Int {
            let scaled = v * 255.0
            let raw = useFloor ? Int(floor(scaled)) : Int(floor(scaled + 0.5))
            return max(0, min(255, raw))
        }
        return String(format: "#%02x%02x%02x", toByte(rNew), toByte(gNew), toByte(bNew))
    }
}
