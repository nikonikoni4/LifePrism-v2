import ActivityContext
import SwiftUI

// MARK: - 1. Timeline View Options Sheet

struct TimeViewOptionsSheet: View {
    let palette: LifePrismPalette
    let hasPcData: Bool
    @Binding var showPcLayer: Bool
    @Binding var isThumbnailMode: Bool
    @Binding var hourGranularity: Int
    @Binding var categoryLevel: TimelineCategoryLevel
    @Binding var maxCategories: Int
    @Binding var minDurationMin: Int
    @Binding var hourHeight: CGFloat
    let onDismiss: () -> Void

    private let zoomPresets: [(height: CGFloat, label: String)] = [
        (44, "60%"),
        (72, "100%"),
        (104, "145%"),
        (140, "195%"),
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if hasPcData {
                        optionGroup(title: "电脑活动层") {
                            pillRow {
                                optionPill("显示", selected: showPcLayer) { showPcLayer = true }
                                optionPill("隐藏", selected: !showPcLayer) { showPcLayer = false }
                            }
                        }

                        if showPcLayer && isThumbnailMode {
                            optionGroup(title: "时间粒度") {
                                pillRow {
                                    ForEach([1, 2, 3, 4, 6], id: \.self) { g in
                                        optionPill("\(g)小时", selected: hourGranularity == g) {
                                            hourGranularity = g
                                        }
                                    }
                                }
                            }

                            optionGroup(title: "分类层级") {
                                pillRow {
                                    ForEach(TimelineCategoryLevel.allCases, id: \.self) { lv in
                                        optionPill(lv.label, selected: categoryLevel == lv) {
                                            categoryLevel = lv
                                        }
                                    }
                                }
                            }

                            optionGroup(title: "显示前几项") {
                                pillRow {
                                    ForEach([1, 2, 3, 4, 5], id: \.self) { n in
                                        optionPill("前 \(n) 项", selected: maxCategories == n) {
                                            maxCategories = n
                                        }
                                    }
                                }
                            }
                        }

                        if showPcLayer && !isThumbnailMode {
                            optionGroup(title: "时长过滤") {
                                pillRow {
                                    ForEach([0, 1, 3, 5, 10], id: \.self) { mins in
                                        optionPill(mins == 0 ? "全部" : "≥ \(mins) 分钟", selected: minDurationMin == mins) {
                                            minDurationMin = mins
                                        }
                                    }
                                }
                            }
                        }
                    }

                    let zoomPct = Int(((hourHeight / 72.0) * 100.0).rounded())
                    optionGroup(title: "纵轴缩放（\(zoomPct)%）") {
                        pillRow {
                            ForEach(zoomPresets, id: \.label) { preset in
                                optionPill(preset.label, selected: abs(hourHeight - preset.height) < 1) {
                                    hourHeight = preset.height
                                }
                            }
                        }
                    }
                }
                .padding(18)
            }
            .background(palette.base.ignoresSafeArea())
            .navigationTitle("视图设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成", action: onDismiss)
                }
            }
        }
    }

    private func optionGroup<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(palette.ink)
            content()
        }
    }

    private func pillRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                content()
            }
        }
    }

    private func optionPill(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 13, weight: selected ? .semibold : .medium))
                .foregroundColor(selected ? palette.onBrand : palette.ink)
                .padding(.horizontal, 13)
                .frame(height: 34)
                .background(
                    Capsule(style: .continuous)
                        .fill(selected ? palette.brand : palette.card)
                        .overlay(
                            Capsule(style: .continuous)
                                .stroke(selected ? Color.clear : palette.line, lineWidth: 1)
                        )
                )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 2. Thumbnail Slot Breakdown Sheet (Explicitly NO Sunburst Chart)

struct TimeThumbnailSlotSheet: View {
    let slot: ThumbSlotBlock
    let events: [DayActivityEvent]
    let lookup: TimeCategoryLookup
    let palette: LifePrismPalette
    let onSelectEvent: (DayActivityEvent) -> Void
    let onDismiss: () -> Void

    @State private var filterCategoryId: String?

    private var slotStartMin: Double { Double(slot.startHour * 60) }
    private var slotEndMin: Double { Double(slot.endHour * 60) }
    private var totalSpanSec: Double { max(1.0, (slotEndMin - slotStartMin) * 60.0) }

    private var slotEvents: [DayActivityEvent] {
        events.filter {
            TimeTimelineMath.overlapMinutes($0.startMin, $0.endMin, slotStartMin, slotEndMin) > 0
        }
    }

    private struct CatBreakdown: Identifiable {
        let id: String
        let name: String
        let rawColor: String
        let softColor: String
        let sec: Double
        let pct: Double
    }

    private var breakdown: [CatBreakdown] {
        var totals: [String: Double] = [:]
        for ev in slotEvents {
            let sec = TimeTimelineMath.overlapMinutes(ev.startMin, ev.endMin, slotStartMin, slotEndMin) * 60.0
            let key = ev.categoryId ?? "__uncat__"
            totals[key, default: 0] += sec
        }
        return totals.map { key, sec in
            let info = key == "__uncat__" ? nil : lookup.info(for: key)
            let raw = info?.color ?? "#9CA3AF"
            return CatBreakdown(
                id: key,
                name: info?.name ?? "未分类",
                rawColor: raw,
                softColor: ActivityColorTransform.softenColor(raw, mode: .thumbnail),
                sec: sec,
                pct: min(100.0, (sec / totalSpanSec) * 100.0)
            )
        }
        .sorted { $0.sec > $1.sec }
    }

    private var activeSec: Double {
        breakdown.reduce(0) { $0 + $1.sec }
    }

    private var idleSec: Double {
        max(0, totalSpanSec - activeSec)
    }

    private var visibleEvents: [DayActivityEvent] {
        guard let filter = filterCategoryId else { return slotEvents }
        return slotEvents.filter { ($0.categoryId ?? "__uncat__") == filter }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Active / Idle Summary
                    HStack {
                        HStack(spacing: 4) {
                            Text("活跃")
                                .foregroundColor(palette.mute)
                            Text(TimeFormatting.durationChinese(activeSec))
                                .fontWeight(.semibold)
                                .foregroundColor(palette.ink)
                                .monospacedDigit()
                        }
                        Spacer()
                        Text("空闲 \(TimeFormatting.durationChinese(idleSec))")
                            .foregroundColor(palette.mute)
                            .monospacedDigit()
                    }
                    .font(.system(size: 13.5))

                    // Horizontal Proportion Bar
                    GeometryReader { geo in
                        HStack(spacing: 1) {
                            ForEach(breakdown) { item in
                                Rectangle()
                                    .fill(Color(lpHex: item.softColor))
                                    .frame(width: max(2, geo.size.width * CGFloat(item.sec / totalSpanSec)))
                            }
                            if idleSec > 0 {
                                Color.clear
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.line.opacity(0.45))
                        .clipShape(Capsule(style: .continuous))
                    }
                    .frame(height: 10)

                    // Category Filter Pills
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            filterPill(
                                label: "全部 (\(slotEvents.count))",
                                dotHex: nil,
                                selected: filterCategoryId == nil
                            ) {
                                filterCategoryId = nil
                            }
                            ForEach(breakdown) { item in
                                filterPill(
                                    label: "\(item.name) \(TimeFormatting.durationCompact(item.sec))",
                                    dotHex: item.rawColor,
                                    selected: filterCategoryId == item.id
                                ) {
                                    filterCategoryId = (filterCategoryId == item.id) ? nil : item.id
                                }
                            }
                        }
                    }

                    // Category Duration Bars
                    if !breakdown.isEmpty {
                        VStack(spacing: 8) {
                            ForEach(breakdown) { item in
                                HStack(spacing: 10) {
                                    Text(item.name)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundColor(palette.ink)
                                        .lineLimit(1)
                                        .frame(width: 72, alignment: .leading)

                                    GeometryReader { barGeo in
                                        ZStack(alignment: .leading) {
                                            Capsule()
                                                .fill(palette.line.opacity(0.45))
                                            Capsule()
                                                .fill(Color(lpHex: item.softColor))
                                                .frame(width: max(4, barGeo.size.width * CGFloat(item.pct / 100.0)))
                                        }
                                    }
                                    .frame(height: 7)

                                    Text(TimeFormatting.durationCompact(item.sec))
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundColor(palette.mute)
                                        .frame(width: 52, alignment: .trailing)
                                }
                            }
                        }
                        .padding(12)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(palette.card)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .stroke(palette.line.opacity(0.7), lineWidth: 0.7)
                                )
                        )
                    }

                    // Event List
                    if visibleEvents.isEmpty {
                        Text("该时段暂无记录")
                            .font(.subheadline)
                            .foregroundColor(palette.mute)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 18)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(visibleEvents.enumerated()), id: \.element.id) { idx, ev in
                                let ovSec = TimeTimelineMath.overlapMinutes(ev.startMin, ev.endMin, slotStartMin, slotEndMin) * 60.0
                                Button {
                                    onSelectEvent(ev)
                                } label: {
                                    HStack(spacing: 10) {
                                        Text(TimeFormatting.clockHHMM(minutes: ev.startMin))
                                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                                            .foregroundColor(palette.mute)
                                            .frame(width: 42, alignment: .leading)

                                        Text(ev.title.isEmpty ? ev.shortAppName : "\(ev.shortAppName) · \(ev.title)")
                                            .font(.system(size: 13.5))
                                            .foregroundColor(palette.ink)
                                            .lineLimit(1)
                                            .frame(maxWidth: .infinity, alignment: .leading)

                                        Text(TimeFormatting.durationCompact(ovSec))
                                            .font(.system(size: 12, design: .monospaced))
                                            .foregroundColor(palette.mute)

                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundColor(palette.mute.opacity(0.5))
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 11)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if idx < visibleEvents.count - 1 {
                                    Divider().padding(.leading, 12)
                                }
                            }
                        }
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(palette.card)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .stroke(palette.line.opacity(0.7), lineWidth: 0.7)
                                )
                        )
                    }
                }
                .padding(16)
            }
            .background(palette.base.ignoresSafeArea())
            .navigationTitle(String(format: "%02d:00 – %02d:00", slot.startHour, slot.endHour))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭", action: onDismiss)
                }
            }
        }
    }

    private func filterPill(label: String, dotHex: String?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let hex = dotHex {
                    Circle()
                        .fill(Color(lpHex: hex))
                        .frame(width: 8, height: 8)
                }
                Text(label)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
            }
            .foregroundColor(selected ? palette.onBrand : palette.ink)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(
                Capsule(style: .continuous)
                    .fill(selected ? palette.brand : palette.card)
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(selected ? Color.clear : palette.line, lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 3. Read-Only Event Detail Modal (Clean Info Only, Zero Edit/Delete Controls)

struct TimeEventDetailSheet: View {
    let event: DayActivityEvent
    let lookup: TimeCategoryLookup
    let palette: LifePrismPalette
    let onDismiss: () -> Void

    private var catInfo: ResolvedCategoryInfo? {
        lookup.info(for: event.categoryId)
    }

    private var subInfo: ResolvedCategoryInfo? {
        lookup.info(for: event.subcategoryId)
    }

    private var categoryDisplayName: String {
        let main = catInfo?.name ?? event.categoryName
        if let sub = subInfo?.name ?? event.subcategoryName, !sub.isEmpty {
            return "\(main) / \(sub)"
        }
        return main
    }

    private var categoryColorHex: String {
        catInfo?.color ?? "#94A3B8"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(event.title.isEmpty ? event.app : event.title)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(palette.card)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .stroke(palette.line.opacity(0.8), lineWidth: 0.8)
                                )
                        )

                    VStack(spacing: 0) {
                        detailRow(label: "应用") {
                            Text(event.app)
                                .font(.system(size: 14.5, weight: .medium))
                                .foregroundColor(palette.ink)
                                .multilineTextAlignment(.trailing)
                        }
                        Divider().padding(.leading, 14)
                        detailRow(label: "时间") {
                            Text("\(TimeFormatting.clockHHMMSS(fromUtcIso: event.startedAt)) → \(TimeFormatting.clockHHMMSS(fromUtcIso: event.endedAt))")
                                .font(.system(size: 13.5, weight: .medium, design: .monospaced))
                                .foregroundColor(palette.ink)
                        }
                        Divider().padding(.leading, 14)
                        detailRow(label: "时长") {
                            Text(TimeFormatting.durationChinese(event.durationSec))
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundColor(palette.ink)
                                .monospacedDigit()
                        }
                        Divider().padding(.leading, 14)
                        detailRow(label: "分类") {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(Color(lpHex: categoryColorHex))
                                    .frame(width: 8, height: 8)
                                Text(categoryDisplayName)
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundColor(Color(lpHex: categoryColorHex))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(Color(lpHex: categoryColorHex).opacity(0.14))
                            )
                        }
                    }
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(palette.card)
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(palette.line.opacity(0.8), lineWidth: 0.8)
                            )
                    )
                }
                .padding(18)
            }
            .background(palette.base.ignoresSafeArea())
            .navigationTitle("活动详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭", action: onDismiss)
                }
            }
        }
    }

    private func detailRow<Content: View>(label: String, @ViewBuilder value: () -> Content) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(label)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundColor(palette.mute)
            Spacer(minLength: 8)
            value()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}
