import ActivityContext
import SwiftUI

// MARK: - 3-Layer Sunburst Tree Model (Mirrors Windows overviewData.ts & colors.ts)

enum SunburstNodeLevel: String, Sendable, Equatable {
    case category
    case subcategory
    case app
    case otherApps
    case idle

    var badgeText: String {
        switch self {
        case .category: return "主分类"
        case .subcategory: return "子分类"
        case .app: return "应用"
        case .otherApps: return "应用聚合"
        case .idle: return "空闲"
        }
    }

    var drillButtonLabel: String {
        switch self {
        case .category: return "下钻查看此分类"
        case .subcategory: return "下钻查看此子项"
        default: return "下钻查看"
        }
    }
}

struct SunburstExtraApp: Identifiable, Sendable {
    let id: String
    let name: String
    let seconds: Double
}

struct SunburstNode: Identifiable, Sendable {
    let id: String
    let name: String
    let level: SunburstNodeLevel
    let colorHex: String
    let seconds: Double
    let entries: [DayActivityEvent]
    let path: [String]
    let extraApps: [SunburstExtraApp]
    let children: [SunburstNode]

    var isLeaf: Bool { children.isEmpty }
    var isIdle: Bool { level == .idle }
}

struct SunburstNodeHit: Sendable {
    let node: SunburstNode
    let ancestorIds: [String]
}

struct SunburstTreeResult: Sendable {
    let groups: [SunburstNode]
    let activeSeconds: Double
}

enum SunburstTreeBuilder {
    static let uncategorizedColorHex = "#9CA3AF"
    static let idleColorHex = "#E5E7EB"

    /// Builds up to 3 levels matching Desktop `desktop/renderer/features/activity/overviewData.ts`:
    /// Category -> Subcategory (skipped when category has no subcategory records) -> Top 5 apps + "其他应用".
    static func build(
        events: [DayActivityEvent],
        lookup: TimeCategoryLookup,
        totalWindowSeconds: Double = 0,
        includeIdle: Bool = false
    ) -> SunburstTreeResult {
        func splitEntries(
            _ items: [DayActivityEvent],
            by keyFn: (DayActivityEvent) -> String
        ) -> [(key: String, entries: [DayActivityEvent], seconds: Double)] {
            var buckets: [String: [DayActivityEvent]] = [:]
            for row in items {
                buckets[keyFn(row), default: []].append(row)
            }
            return buckets.map { key, rows in
                (key: key, entries: rows, seconds: rows.reduce(0.0) { $0 + $1.durationSec })
            }
            .sorted {
                if $0.seconds != $1.seconds { return $0.seconds > $1.seconds }
                return $0.key < $1.key
            }
        }

        func buildAppChildren(
            entries: [DayActivityEvent],
            baseColor: String,
            parentId: String,
            parentPath: [String]
        ) -> [SunburstNode] {
            let parts = splitEntries(entries) { $0.app }
            let topLimit = min(5, parts.count)
            var nodes: [SunburstNode] = parts.prefix(5).enumerated().map { idx, part in
                let displayName = part.key
                let shade = ActivityColorTransform.variant(
                    base: baseColor,
                    index: idx,
                    count: max(1, topLimit),
                    isApp: true
                )
                return SunburstNode(
                    id: "\(parentId)-app:\(idx)",
                    name: displayName,
                    level: .app,
                    colorHex: shade,
                    seconds: part.seconds,
                    entries: part.entries,
                    path: parentPath + [displayName],
                    extraApps: [],
                    children: []
                )
            }

            let rest = parts.dropFirst(5)
            if !rest.isEmpty {
                let extraSec = rest.reduce(0.0) { $0 + $1.seconds }
                let extraEntries = rest.flatMap { $0.entries }
                let extraApps = rest.map { part in
                    SunburstExtraApp(
                        id: "\(parentId)-other-\(part.key)",
                        name: part.key,
                        seconds: part.seconds
                    )
                }
                nodes.append(
                    SunburstNode(
                        id: "\(parentId)-other",
                        name: "其他应用",
                        level: .otherApps,
                        colorHex: uncategorizedColorHex,
                        seconds: extraSec,
                        entries: extraEntries,
                        path: parentPath + ["其他应用"],
                        extraApps: extraApps,
                        children: []
                    )
                )
            }
            return nodes
        }

        let catParts = splitEntries(events) { $0.categoryId ?? "" }
        var groups: [SunburstNode] = catParts.map { part in
            let info = part.key.isEmpty ? nil : lookup.info(for: part.key)
            let fallbackName = part.entries.first?.categoryName ?? "未分类"
            let catName = part.key.isEmpty ? "未分类" : (info?.name ?? fallbackName)
            let catId = part.key.isEmpty ? "cat:__uncat__" : "cat:\(part.key)"
            let catColor = part.key.isEmpty ? uncategorizedColorHex : (info?.color ?? uncategorizedColorHex)

            let hasSubcategory = part.entries.contains { row in
                guard let subId = row.subcategoryId else { return false }
                return !subId.isEmpty
            }

            let children: [SunburstNode]
            if hasSubcategory {
                let subParts = splitEntries(part.entries) { $0.subcategoryId ?? "" }
                children = subParts.map { sub in
                    let sInfo = sub.key.isEmpty ? nil : lookup.info(for: sub.key)
                    let subFallback = sub.entries.first?.subcategoryName ?? "其他子项"
                    let subName = sub.key.isEmpty ? "其他子项" : (sInfo?.name ?? subFallback)
                    let subId = sub.key.isEmpty ? "\(catId)-sub:__other__" : "\(catId)-sub:\(sub.key)"
                    let subColor = sub.key.isEmpty ? uncategorizedColorHex : (sInfo?.color ?? uncategorizedColorHex)
                    let subPath = [catName, subName]
                    return SunburstNode(
                        id: subId,
                        name: subName,
                        level: .subcategory,
                        colorHex: subColor,
                        seconds: sub.seconds,
                        entries: sub.entries,
                        path: subPath,
                        extraApps: [],
                        children: buildAppChildren(
                            entries: sub.entries,
                            baseColor: subColor,
                            parentId: subId,
                            parentPath: subPath
                        )
                    )
                }
            } else {
                children = buildAppChildren(
                    entries: part.entries,
                    baseColor: catColor,
                    parentId: catId,
                    parentPath: [catName]
                )
            }

            return SunburstNode(
                id: catId,
                name: catName,
                level: .category,
                colorHex: catColor,
                seconds: part.seconds,
                entries: part.entries,
                path: [catName],
                extraApps: [],
                children: children
            )
        }

        let activeSeconds = groups.reduce(0.0) { $0 + $1.seconds }
        if includeIdle {
            let idleSeconds = totalWindowSeconds - activeSeconds
            if idleSeconds > 0 {
                groups.append(
                    SunburstNode(
                        id: "idle",
                        name: "空闲",
                        level: .idle,
                        colorHex: idleColorHex,
                        seconds: idleSeconds,
                        entries: [],
                        path: ["空闲"],
                        extraApps: [],
                        children: []
                    )
                )
            }
        }
        return SunburstTreeResult(groups: groups, activeSeconds: activeSeconds)
    }

    static func findNode(
        in nodes: [SunburstNode],
        targetId: String,
        ancestors: [String] = []
    ) -> SunburstNodeHit? {
        for node in nodes {
            let nextAncestors = ancestors + [node.id]
            if node.id == targetId {
                return SunburstNodeHit(node: node, ancestorIds: nextAncestors)
            }
            if !node.children.isEmpty,
               let hit = findNode(in: node.children, targetId: targetId, ancestors: nextAncestors)
            {
                return hit
            }
        }
        return nil
    }

    static func maxDepth(of nodes: [SunburstNode]) -> Int {
        guard !nodes.isEmpty else { return 0 }
        var best = 0
        for node in nodes {
            best = max(best, maxDepth(of: node.children))
        }
        return 1 + best
    }
}

// MARK: - Sunburst Geometry & Color Helpers

private struct SunburstArcLayout: Identifiable {
    let id: String
    let node: SunburstNode
    let rInner: CGFloat
    let rOuter: CGFloat
    let startAngle: Double
    let endAngle: Double

    var span: Double { endAngle - startAngle }
    var midAngle: Double { (startAngle + endAngle) / 2.0 }
}

private enum SunburstMath {
    static let startOriginAngle = -Double.pi / 2.0
    static let minLabelAngleRad = 10.0 * Double.pi / 180.0

    static func computeLayout(
        rootNodes: [SunburstNode],
        side: CGFloat,
        compact: Bool = false
    ) -> (arcs: [SunburstArcLayout], depth: Int, rStart: CGFloat, ringWidth: CGFloat) {
        let depth = max(1, SunburstTreeBuilder.maxDepth(of: rootNodes))
        let rStart = side * (compact ? 0.21 : 0.145)
        let rEnd = side * (compact ? 0.49 : 0.472)
        let ringWidth = max(1, (rEnd - rStart) / CGFloat(depth))
        var arcs: [SunburstArcLayout] = []

        func walk(_ nodes: [SunburstNode], level: Int, aStart: Double, aEnd: Double) {
            let sum = nodes.reduce(0.0) { $0 + $1.seconds }
            guard sum > 0 else { return }
            var cur = aStart
            let rIn = rStart + CGFloat(level) * ringWidth
            let rOut = rIn + ringWidth

            for node in nodes {
                let span = (node.seconds / sum) * (aEnd - aStart)
                let next = cur + span
                if span > 0.008 {
                    arcs.append(
                        SunburstArcLayout(
                            id: node.id,
                            node: node,
                            rInner: rIn,
                            rOuter: rOut,
                            startAngle: cur,
                            endAngle: next
                        )
                    )
                    if !node.children.isEmpty {
                        walk(node.children, level: level + 1, aStart: cur, aEnd: next)
                    }
                }
                cur = next
            }
        }

        walk(rootNodes, level: 0, aStart: startOriginAngle, aEnd: startOriginAngle + Double.pi * 2.0)
        return (arcs, depth, rStart, ringWidth)
    }

    static func polar(center: CGPoint, radius: CGFloat, angle: Double) -> CGPoint {
        CGPoint(
            x: center.x + radius * CGFloat(cos(angle)),
            y: center.y + radius * CGFloat(sin(angle))
        )
    }

    /// Draws an annular sector with safe rounded corners matching ECharts `borderRadius: 4`.
    static func sectorPath(
        center: CGPoint,
        rInner: CGFloat,
        rOuter: CGFloat,
        startAngle: Double,
        endAngle: Double,
        maxCornerRadius: CGFloat = 4.0
    ) -> Path {
        let span = endAngle - startAngle
        var path = Path()

        // Full 360-degree ring: draw two semicircles cleanly without radial cut seams.
        if span >= Double.pi * 1.999 {
            let mid = startAngle + Double.pi
            path.move(to: polar(center: center, radius: rOuter, angle: startAngle))
            path.addArc(center: center, radius: rOuter, startAngle: .radians(startAngle), endAngle: .radians(mid), clockwise: false)
            path.addArc(center: center, radius: rOuter, startAngle: .radians(mid), endAngle: .radians(startAngle), clockwise: false)
            path.closeSubpath()

            path.move(to: polar(center: center, radius: rInner, angle: startAngle))
            path.addArc(center: center, radius: rInner, startAngle: .radians(startAngle), endAngle: .radians(mid), clockwise: true)
            path.addArc(center: center, radius: rInner, startAngle: .radians(mid), endAngle: .radians(startAngle), clockwise: true)
            path.closeSubpath()
            return path
        }

        let ringWidth = max(0, rOuter - rInner)
        let cr = min(
            maxCornerRadius,
            ringWidth * 0.18,
            CGFloat(span) * rInner * 0.22
        )

        if cr < 0.8 || rInner <= 0.5 {
            path.addArc(center: center, radius: rOuter, startAngle: .radians(startAngle), endAngle: .radians(endAngle), clockwise: false)
            path.addArc(center: center, radius: rInner, startAngle: .radians(endAngle), endAngle: .radians(startAngle), clockwise: true)
            path.closeSubpath()
            return path
        }

        let dtOut = Double(cr / rOuter)
        let dtIn = Double(cr / rInner)
        let pOutStart = polar(center: center, radius: rOuter, angle: startAngle)
        let pOutEnd = polar(center: center, radius: rOuter, angle: endAngle)
        let pInEnd = polar(center: center, radius: rInner, angle: endAngle)
        let pInStart = polar(center: center, radius: rInner, angle: startAngle)

        path.move(to: polar(center: center, radius: rOuter, angle: startAngle + dtOut))
        path.addArc(
            center: center,
            radius: rOuter,
            startAngle: .radians(startAngle + dtOut),
            endAngle: .radians(endAngle - dtOut),
            clockwise: false
        )
        path.addQuadCurve(
            to: polar(center: center, radius: rOuter - cr, angle: endAngle),
            control: pOutEnd
        )
        path.addLine(to: polar(center: center, radius: rInner + cr, angle: endAngle))
        path.addQuadCurve(
            to: polar(center: center, radius: rInner, angle: endAngle - dtIn),
            control: pInEnd
        )
        path.addArc(
            center: center,
            radius: rInner,
            startAngle: .radians(endAngle - dtIn),
            endAngle: .radians(startAngle + dtIn),
            clockwise: true
        )
        path.addQuadCurve(
            to: polar(center: center, radius: rInner + cr, angle: startAngle),
            control: pInStart
        )
        path.addLine(to: polar(center: center, radius: rOuter - cr, angle: startAngle))
        path.addQuadCurve(
            to: polar(center: center, radius: rOuter, angle: startAngle + dtOut),
            control: pOutStart
        )
        path.closeSubpath()
        return path
    }

    static func truncatedLabel(_ name: String) -> String {
        if name.count > 5 {
            return String(name.prefix(5)) + "…"
        }
        return name
    }

    static func contrastTextColor(forHex hex: String) -> Color {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else {
            return Color(lpHex: "#1e293b")
        }
        let r = Double((value >> 16) & 0xFF)
        let g = Double((value >> 8) & 0xFF)
        let b = Double(value & 0xFF)
        let yiq = (r * 299.0 + g * 587.0 + b * 114.0) / 1000.0
        return yiq >= 152.0 ? Color(lpHex: "#1e293b") : .white
    }

    static func centerDurationParts(_ seconds: Double) -> (number: String, unit: String) {
        if seconds < 60 {
            return ("\(Int(seconds.rounded()))", "秒")
        }
        if seconds < 3600 {
            return ("\(Int(floor(seconds / 60.0)))", "分钟")
        }
        let hrs = (seconds / 3600.0 * 10.0).rounded() / 10.0
        let num = hrs.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(hrs))" : String(format: "%.1f", hrs)
        return (num, "小时")
    }
}

// MARK: - Interactive Native Canvas Multi-Layer Sunburst View

struct ActivitySunburstView: View {
    let rootNodes: [SunburstNode]
    let totalSeconds: Double
    let selectedId: String?
    let isDrilled: Bool
    let palette: LifePrismPalette
    var compact: Bool = false
    let onTapNode: (SunburstNode) -> Void
    let onCenterTap: () -> Void

    private var selectedAncestors: Set<String> {
        guard let sid = selectedId,
              let hit = SunburstTreeBuilder.findNode(in: rootNodes, targetId: sid)
        else { return [] }
        return Set(hit.ancestorIds)
    }

    var body: some View {
        let ancestors = selectedAncestors
        let hasSelection = !ancestors.isEmpty
        let parts = SunburstMath.centerDurationParts(totalSeconds)
        let separatorWidth: CGFloat = compact ? 1.25 : 2.0
        let selectedStrokeWidth: CGFloat = compact ? 1.8 : 2.4
        let maxCornerRadius: CGFloat = compact ? 2.5 : 4.0

        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let center = CGPoint(x: geo.size.width / 2.0, y: geo.size.height / 2.0)
            let layout = SunburstMath.computeLayout(rootNodes: rootNodes, side: side, compact: compact)

            ZStack {
                Canvas { context, _ in
                    // 1. Base sectors with uniform background-color separator strokes
                    var selectedArc: SunburstArcLayout?
                    for arc in layout.arcs {
                        let isSelected = arc.id == selectedId
                        let isActive = !hasSelection || ancestors.contains(arc.id)
                        let path = SunburstMath.sectorPath(
                            center: center,
                            rInner: arc.rInner,
                            rOuter: arc.rOuter,
                            startAngle: arc.startAngle,
                            endAngle: arc.endAngle,
                            maxCornerRadius: maxCornerRadius
                        )
                        let baseColor = Color(lpHex: arc.node.colorHex)
                        context.fill(path, with: .color(baseColor.opacity(isActive ? 1.0 : 0.28)))
                        if isSelected {
                            selectedArc = arc
                        } else {
                            context.stroke(
                                path,
                                with: .color(palette.card),
                                style: StrokeStyle(lineWidth: separatorWidth, lineJoin: .round)
                            )
                        }
                    }

                    // 2. Crisp foreground border for the currently inspected sector
                    if let sel = selectedArc {
                        let selPath = SunburstMath.sectorPath(
                            center: center,
                            rInner: sel.rInner,
                            rOuter: sel.rOuter,
                            startAngle: sel.startAngle,
                            endAngle: sel.endAngle,
                            maxCornerRadius: maxCornerRadius
                        )
                        context.stroke(
                            selPath,
                            with: .color(palette.ink),
                            style: StrokeStyle(lineWidth: selectedStrokeWidth, lineJoin: .round)
                        )
                    }

                    // 3. Radial labels (full mode only; min angle 10 deg, truncated at 5 chars + ellipsis)
                    if !compact {
                        let fontSize: CGFloat = layout.depth >= 3 ? (layout.ringWidth < 34 ? 8.8 : 9.6) : 10.5
                        for arc in layout.arcs where arc.span >= SunburstMath.minLabelAngleRad && layout.ringWidth >= 22 {
                            let isActive = !hasSelection || ancestors.contains(arc.id)
                            let rMid = (arc.rInner + arc.rOuter) / 2.0
                            let pt = SunburstMath.polar(center: center, radius: rMid, angle: arc.midAngle)
                            var deg = arc.midAngle * 180.0 / Double.pi
                            if deg > 90.0 && deg < 270.0 { deg += 180.0 }
                            if deg <= -90.0 && deg > -270.0 { deg += 180.0 }

                            let labelText = Text(SunburstMath.truncatedLabel(arc.node.name))
                                .font(.system(size: fontSize, weight: .semibold))
                                .foregroundColor(
                                    SunburstMath.contrastTextColor(forHex: arc.node.colorHex)
                                        .opacity(isActive ? 1.0 : 0.28)
                                )
                            let resolved = context.resolve(labelText)
                            context.drawLayer { layer in
                                layer.translateBy(x: pt.x, y: pt.y)
                                layer.rotate(by: .degrees(deg))
                                layer.draw(resolved, at: .zero, anchor: .center)
                            }
                        }
                    }
                }
                .contentShape(Circle())
                .onTapGesture(coordinateSpace: .local) { pt in
                    let dx = pt.x - center.x
                    let dy = pt.y - center.y
                    let r = sqrt(dx * dx + dy * dy)
                    if r < layout.rStart {
                        onCenterTap()
                        return
                    }
                    var theta = atan2(Double(dy), Double(dx))
                    if theta < SunburstMath.startOriginAngle {
                        theta += Double.pi * 2.0
                    }
                    for arc in layout.arcs {
                        if r >= arc.rInner && r <= arc.rOuter && theta >= arc.startAngle && theta <= arc.endAngle {
                            onTapNode(arc.node)
                            break
                        }
                    }
                }

                // Interactive Center Readout / Back Button
                Button(action: onCenterTap) {
                    if compact && isDrilled {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: max(12, side * 0.12), weight: .semibold))
                            .foregroundColor(palette.brand)
                            .frame(width: layout.rStart * 1.84, height: layout.rStart * 1.84)
                            .background(Circle().fill(palette.soft.opacity(0.85)))
                            .contentShape(Circle())
                    } else {
                        VStack(spacing: compact ? 0 : 1) {
                            Text(parts.number)
                                .font(.system(size: max(11, side * (compact ? 0.105 : 0.068)), weight: .bold, design: .monospaced))
                                .foregroundColor(palette.ink)
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                            Text(parts.unit)
                                .font(.system(size: compact ? 9 : 10.5, weight: .semibold))
                                .foregroundColor(palette.mute)
                            if isDrilled && !compact {
                                Text("点此返回")
                                    .font(.system(size: 9.2, weight: .semibold))
                                    .foregroundColor(palette.brand)
                                    .padding(.top, 1)
                            }
                        }
                        .frame(width: layout.rStart * 1.88, height: layout.rStart * 1.88)
                        .contentShape(Circle())
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isDrilled ? "返回上一级" : "当前总时长 \(parts.number)\(parts.unit)")
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .aspectRatio(1, contentMode: .fit)
        .animation(.easeOut(duration: 0.18), value: selectedId)
    }
}

// MARK: - Bottom Sheet for Sector Detail (Confirmed Mobile Interaction)

struct SunburstNodeDetailSheet: View {
    let node: SunburstNode
    let viewTotalSeconds: Double
    let dayTotalSeconds: Double
    let isCurrentFocus: Bool
    let palette: LifePrismPalette
    var leafActionLabel: String = "查看时段分布"
    let onDismiss: () -> Void
    let onDrill: (SunburstNode) -> Void
    let onJumpToBars: () -> Void

    private var canDrill: Bool {
        !node.isLeaf && !isCurrentFocus
    }

    private var viewPercent: Double {
        viewTotalSeconds > 0 ? (node.seconds / viewTotalSeconds) * 100.0 : 0.0
    }

    private var dayPercent: Double {
        dayTotalSeconds > 0 ? (node.seconds / dayTotalSeconds) * 100.0 : 0.0
    }

    private struct PreviewRow: Identifiable {
        let id: String
        let name: String
        let colorHex: String
        let seconds: Double
    }

    private var previewRows: [PreviewRow] {
        if !node.children.isEmpty {
            return node.children.prefix(4).map {
                PreviewRow(id: $0.id, name: $0.name, colorHex: $0.colorHex, seconds: $0.seconds)
            }
        }
        return node.extraApps.prefix(4).map {
            PreviewRow(id: $0.id, name: $0.name, colorHex: SunburstTreeBuilder.uncategorizedColorHex, seconds: $0.seconds)
        }
    }

    private var previewTitle: String {
        if !node.children.isEmpty {
            return "包含 \(node.children.count) 个子项"
        }
        return "合并 \(node.extraApps.count) 个较低时长应用"
    }

    private var isDark: Bool { palette.phase.isDark }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                // Header: swatch + full title + level badge + close button
                HStack(alignment: .top, spacing: 10) {
                    HStack(alignment: .center, spacing: 8) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color(lpHex: node.colorHex))
                            .frame(width: 12, height: 12)
                        Text(node.name)
                            .font(.system(size: 17, weight: .bold))
                            .foregroundColor(palette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(node.level.badgeText)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(palette.brand)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(Capsule(style: .continuous).fill(palette.soft))
                            .fixedSize()
                    }
                    Spacer(minLength: 6)
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(palette.mute)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(palette.base))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭详情")
                }

                // Breadcrumb path
                Text(node.path.joined(separator: " › "))
                    .font(.system(size: 12))
                    .foregroundColor(palette.mute)
                    .padding(.top, -6)

                // 3-column metrics
                HStack(spacing: 8) {
                    metricCell(title: "时长", value: TimeFormatting.durationChinese(node.seconds))
                    if viewTotalSeconds < dayTotalSeconds {
                        metricCell(
                            title: "占当前视图",
                            value: String(format: "%.1f%%", viewPercent)
                        )
                        metricCell(title: "占全天", value: String(format: "%.1f%%", dayPercent))
                    } else {
                        metricCell(title: "占全天", value: String(format: "%.1f%%", dayPercent))
                        metricCell(title: "记录条数", value: "\(node.entries.count) 条")
                    }
                }

                // Child / merged apps preview
                if !previewRows.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Divider().background(palette.line)
                        Text(previewTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(palette.mute)

                        ForEach(previewRows) { row in
                            let ratio = node.seconds > 0 ? max(0.04, min(1.0, row.seconds / node.seconds)) : 0.0
                            HStack(spacing: 8) {
                                Text(row.name)
                                    .font(.system(size: 12.5))
                                    .foregroundColor(palette.ink)
                                    .lineLimit(1)
                                    .frame(width: 84, alignment: .leading)

                                GeometryReader { barGeo in
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(palette.line.opacity(isDark ? 0.55 : 0.6))
                                        Capsule()
                                            .fill(Color(lpHex: row.colorHex))
                                            .frame(width: max(4, barGeo.size.width * CGFloat(ratio)))
                                    }
                                }
                                .frame(height: 6)

                                Text(TimeFormatting.durationChinese(row.seconds))
                                    .font(.system(size: 11.5))
                                    .foregroundColor(palette.mute)
                                    .monospacedDigit()
                                    .frame(width: 62, alignment: .trailing)
                            }
                        }
                    }
                }

                // Actions
                HStack(spacing: 10) {
                    Button(action: onDismiss) {
                        Text("知道了")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(palette.ink)
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(palette.base)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .stroke(palette.line, lineWidth: 0.8)
                                    )
                            )
                    }
                    .buttonStyle(.plain)

                    if canDrill {
                        Button {
                            onDrill(node)
                        } label: {
                            Text(node.level.drillButtonLabel)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(palette.onBrand)
                                .frame(maxWidth: .infinity)
                                .frame(height: 44)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(palette.brand)
                                )
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button(action: onJumpToBars) {
                            Text(leafActionLabel)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(palette.onBrand)
                                .frame(maxWidth: .infinity)
                                .frame(height: 44)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(palette.brand)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 4)
            }
            .padding(.horizontal, 18)
            .padding(.top, 20)
            .padding(.bottom, 22)
        }
        .background(palette.card.ignoresSafeArea())
    }

    private func metricCell(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10.5))
                .foregroundColor(palette.mute)
            Text(value)
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(palette.ink)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(palette.base)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(palette.line.opacity(isDark ? 0.55 : 0.75), lineWidth: 0.7)
                )
        )
    }
}
