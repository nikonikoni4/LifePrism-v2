import ActivityContext
import LifePrismShared
import SwiftUI

/// Native iOS「概览」view mirroring Desktop `Dashboard.tsx` & confirmed `overview.html` prototype:
/// - Card 1: 活动摘要 + graphical date picker + category filter + scrollable 30-day trend bars
/// - Card 2: 时间概览 interactive 2-ring Sunburst drilldown + 12-slot 2-hour stacked bar chart
/// - Card 3 & 4: Top 5 常用应用 & Top 5 常用窗口 with tap-to-expand long window titles
struct TimeOverviewView: View {
    @ObservedObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var selectedDate: String
    @State private var dayEvents: [DayActivityEvent] = []
    @State private var categoryLookup = TimeCategoryLookup(categories: [])
    @State private var trendTotals: [String: [String: Double]] = [:]
    @State private var hasAnyActivity = false
    @State private var isLoading = false
    @State private var loadError: String?

    // Filters & Drilldown
    @State private var selectedFilterId: String = ""
    @State private var focusGroupId: String?
    @State private var selectedBarIndex: Int?
    @State private var expandedRankKeys: Set<String> = []
    @State private var showingDatePicker = false

    private var palette: LifePrismPalette { store.palette }
    private var isDark: Bool { palette.phase.isDark }
    private var today: String { todayLocalDateString() }

    init(store: AppStore, initialDate: String?) {
        self.store = store
        let resolved = initialDate.flatMap { (try? validateLocalDate($0)) } ?? todayLocalDateString()
        _selectedDate = State(initialValue: resolved)
    }

    private struct FilterOption: Identifiable, Hashable {
        let id: String
        let name: String
        let colorHex: String?
    }

    private var filterOptions: [FilterOption] {
        var opts: [FilterOption] = [FilterOption(id: "", name: "全部分类", colorHex: nil)]
        for cat in categoryLookup.tree {
            opts.append(FilterOption(id: cat.id, name: cat.name, colorHex: cat.color))
            for sub in cat.subcategories {
                opts.append(FilterOption(id: sub.id, name: "\(cat.name) / \(sub.name)", colorHex: sub.color))
            }
        }
        return opts
    }

    private var activeFilter: FilterOption? {
        guard !selectedFilterId.isEmpty else { return nil }
        return filterOptions.first { $0.id == selectedFilterId }
    }

    private var historyDates: [String] {
        (-15...14).map { offset in
            DateFormatters.shiftDateString(selectedDate, byDays: offset)
        }
    }

    // MARK: - Overview Aggregation Models

    private struct OverviewSubGroup: Identifiable {
        let id: String
        let rawId: String
        let name: String
        let colorHex: String
        let seconds: Double
        let entries: [DayActivityEvent]
    }

    private struct OverviewGroup: Identifiable {
        let id: String
        let rawId: String
        let name: String
        let colorHex: String
        let seconds: Double
        let entries: [DayActivityEvent]
        let children: [OverviewSubGroup]
    }

    private struct RankEntry: Identifiable {
        let id: String
        let name: String
        let seconds: Double
        let percent: Double
    }

    private struct OverviewModel {
        let activeTotal: Double
        let filteredSeconds: Double
        let groups: [OverviewGroup]
        let topApps: [RankEntry]
        let topTitles: [RankEntry]
    }

    private var model: OverviewModel {
        let activeTotal = dayEvents.reduce(0.0) { $0 + $1.durationSec }
        let filteredSec = dayEvents
            .filter { ev in
                guard let f = activeFilter else { return true }
                return ev.categoryId == f.id || ev.subcategoryId == f.id
            }
            .reduce(0.0) { $0 + $1.durationSec }

        var catBuckets: [String: (name: String, color: String, sec: Double, entries: [DayActivityEvent], subs: [String: (name: String, color: String, sec: Double, entries: [DayActivityEvent])])] = [:]
        var appTotals: [String: Double] = [:]
        var titleTotals: [String: Double] = [:]

        for ev in dayEvents {
            appTotals[ev.app, default: 0] += ev.durationSec
            if !ev.title.isEmpty {
                titleTotals[ev.title, default: 0] += ev.durationSec
            }

            let cid = ev.categoryId ?? "__uncat__"
            let cInfo = ev.categoryId.flatMap { categoryLookup.info(for: $0) }
            let cName = cInfo?.name ?? ev.categoryName
            let cColor = cInfo?.color ?? "#94A3B8"

            var bucket = catBuckets[cid] ?? (name: cName, color: cColor, sec: 0, entries: [], subs: [:])
            bucket.sec += ev.durationSec
            bucket.entries.append(ev)

            let sid = ev.subcategoryId ?? "__sub_other__"
            let sInfo = ev.subcategoryId.flatMap { categoryLookup.info(for: $0) }
            let sName = sInfo?.name ?? ev.subcategoryName ?? "其他"
            let sColor = sInfo?.color ?? cColor
            var subBucket = bucket.subs[sid] ?? (name: sName, color: sColor, sec: 0, entries: [])
            subBucket.sec += ev.durationSec
            subBucket.entries.append(ev)
            bucket.subs[sid] = subBucket

            catBuckets[cid] = bucket
        }

        let groups = catBuckets.map { cid, b in
            OverviewGroup(
                id: "cat:\(cid)",
                rawId: cid,
                name: b.name,
                colorHex: b.color,
                seconds: b.sec,
                entries: b.entries,
                children: b.subs.map { sid, sb in
                    OverviewSubGroup(
                        id: "cat:\(cid)-sub:\(sid)",
                        rawId: sid,
                        name: sb.name,
                        colorHex: sb.color,
                        seconds: sb.sec,
                        entries: sb.entries
                    )
                }.sorted { $0.seconds > $1.seconds }
            )
        }.sorted { $0.seconds > $1.seconds }

        func rank(_ map: [String: Double]) -> [RankEntry] {
            map.map { name, sec in
                let pct = activeTotal > 0 ? ((sec / activeTotal) * 1000.0).rounded() / 10.0 : 0.0
                return RankEntry(id: name, name: name, seconds: sec, percent: pct)
            }
            .sorted { $0.seconds > $1.seconds }
            .prefix(5)
            .map { $0 }
        }

        return OverviewModel(
            activeTotal: activeTotal,
            filteredSeconds: filteredSec,
            groups: groups,
            topApps: rank(appTotals),
            topTitles: rank(titleTotals)
        )
    }

    private struct OverviewSeriesItem: Identifiable {
        let id: String
        let name: String
        let colorHex: String
        let seconds: Double
        let entries: [DayActivityEvent]
    }

    private struct FocusedChartNode {
        let id: String
        let name: String
        let colorHex: String
        let seconds: Double
        let entries: [DayActivityEvent]
        let ringItems: [OverviewSeriesItem]
    }

    private func resolveFocusedNode(in groups: [OverviewGroup]) -> FocusedChartNode? {
        guard let fid = focusGroupId else { return nil }
        for g in groups {
            if g.id == fid {
                let items: [OverviewSeriesItem] = g.children.isEmpty
                    ? [OverviewSeriesItem(id: g.id, name: g.name, colorHex: g.colorHex, seconds: g.seconds, entries: g.entries)]
                    : g.children.map { OverviewSeriesItem(id: $0.id, name: $0.name, colorHex: $0.colorHex, seconds: $0.seconds, entries: $0.entries) }
                return FocusedChartNode(
                    id: g.id,
                    name: g.name,
                    colorHex: g.colorHex,
                    seconds: g.seconds,
                    entries: g.entries,
                    ringItems: items
                )
            }
            if let sub = g.children.first(where: { $0.id == fid }) {
                return FocusedChartNode(
                    id: sub.id,
                    name: sub.name,
                    colorHex: sub.colorHex,
                    seconds: sub.seconds,
                    entries: sub.entries,
                    ringItems: [OverviewSeriesItem(id: sub.id, name: sub.name, colorHex: sub.colorHex, seconds: sub.seconds, entries: sub.entries)]
                )
            }
        }
        return nil
    }

    // MARK: - Body

    var body: some View {
        VStack(spacing: 0) {
            topHeader

            if let err = loadError {
                ScrollView {
                    errorCard(err)
                        .padding(18)
                }
            } else if !isLoading && !hasAnyActivity && dayEvents.isEmpty {
                ScrollView {
                    emptyNoSyncState
                        .padding(18)
                }
            } else {
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 14) {
                        summaryCard
                        distributionCard
                        rankingCard(
                            title: "常用应用",
                            icon: "app.dashed",
                            accentHex: "#5b8ff9",
                            items: model.topApps,
                            prefix: "app"
                        )
                        rankingCard(
                            title: "常用窗口",
                            icon: "macwindow",
                            accentHex: "#fa8c16",
                            items: model.topTitles,
                            prefix: "title"
                        )
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                    .padding(.bottom, 28)
                }
                .refreshable {
                    await loadOverviewData()
                }
            }
        }
        .background(palette.base.ignoresSafeArea())
        .navigationBarHidden(true)
        .interactivePopGesture(enabled: true)
        .task(id: "\(selectedDate)-\(store.dataVersion)") {
            await loadOverviewData()
        }
        .onChange(of: selectedDate) { _ in
            focusGroupId = nil
            selectedBarIndex = nil
            expandedRankKeys.removeAll()
        }
        .sheet(isPresented: $showingDatePicker) {
            TimeDatePickerSheet(
                store: store,
                selectedDate: $selectedDate,
                onDismiss: { showingDatePicker = false }
            )
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
        }
    }

    // MARK: - Header

    private var topHeader: some View {
        ZStack {
            Text("概览")
                .font(.system(size: 16.5, weight: .semibold))
                .foregroundColor(palette.ink)

            HStack {
                Button {
                    dismiss()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 15.5, weight: .semibold))
                        Text("返回")
                            .font(.system(size: 15, weight: .medium))
                    }
                    .foregroundColor(palette.brand)
                    .frame(minWidth: 44, minHeight: 40, alignment: .leading)
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    Task { await loadOverviewData() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(palette.brand)
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("刷新概览")
            }
        }
        .frame(height: 48)
        .padding(.horizontal, 10)
        .background(
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(palette.line.opacity(0.75))
                        .frame(height: 0.6)
                }
                .ignoresSafeArea(edges: .top)
        )
    }

    // MARK: - Empty & Error States

    private var emptyNoSyncState: some View {
        VStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 30))
                .foregroundColor(palette.brand)
                .padding(14)
                .background(Circle().fill(palette.soft))

            Text("暂无活动统计")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(palette.ink)

            Text("同步电脑活动后，将在这里展示每日活跃时长与应用分布。")
                .font(.system(size: 13.5))
                .foregroundColor(palette.mute)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)

            Button {
                store.push(.timeTimeline(date: selectedDate))
            } label: {
                Text("前往时间线")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundColor(palette.onBrand)
                    .padding(.horizontal, 20)
                    .frame(height: 42)
                    .background(Capsule(style: .continuous).fill(palette.brand))
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
        }
        .padding(26)
        .frame(maxWidth: .infinity)
        .background(cardBackground)
    }

    private func errorCard(_ msg: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28))
                .foregroundColor(palette.danger)
            Text("加载失败")
                .font(.headline)
                .foregroundColor(palette.ink)
            Text(msg)
                .font(.subheadline)
                .foregroundColor(palette.mute)
                .multilineTextAlignment(.center)
            Button {
                Task { await loadOverviewData() }
            } label: {
                Text("重试")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(palette.onBrand)
                    .padding(.horizontal, 20)
                    .frame(height: 40)
                    .background(Capsule(style: .continuous).fill(palette.brand))
            }
            .buttonStyle(.plain)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(cardBackground)
    }

    // MARK: - Card 1: Activity Summary & 30-Day Trend

    private var summaryCard: some View {
        let ov = model
        let days = historyDates
        let key = activeFilter?.id ?? "total"
        let maxSec = max(
            3600.0 * 6.0,
            days.map { d in
                d == selectedDate ? ov.filteredSeconds : (trendTotals[d]?[key] ?? 0.0)
            }.max() ?? 0.0
        )

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("活动摘要")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(palette.ink)
                    Text("\(TimeFormatting.monthDayWeekday(selectedDate)) · \(selectedDate)")
                        .font(.system(size: 12.5))
                        .foregroundColor(palette.mute)
                }
                Spacer()
                if selectedDate != today {
                    Button {
                        selectedDate = today
                    } label: {
                        Text("回今天")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(palette.brand)
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(Capsule(style: .continuous).fill(palette.soft))
                    }
                    .buttonStyle(.plain)
                }
            }

            // Duration Metric
            HStack(spacing: 8) {
                Image(systemName: "clock")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(palette.brand)
                Text(activeFilter.map { "\($0.name)时长" } ?? "总活跃时长")
                    .font(.system(size: 13.5))
                    .foregroundColor(palette.mute)
                Spacer()
                Text(TimeFormatting.durationChinese(ov.filteredSeconds))
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(palette.ink)
                    .monospacedDigit()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(palette.soft.opacity(isDark ? 0.55 : 0.7))
            )

            // Date Stepper + Category Filter
            HStack(spacing: 8) {
                HStack(spacing: 0) {
                    Button {
                        selectedDate = DateFormatters.shiftDateString(selectedDate, byDays: -1)
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(palette.mute)
                            .frame(width: 28, height: 32)
                    }
                    .buttonStyle(.plain)

                    Button {
                        showingDatePicker = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "calendar")
                                .font(.system(size: 11.5))
                                .foregroundColor(palette.brand)
                            Text(TimeFormatting.mmDD(selectedDate))
                                .font(.system(size: 12.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundColor(palette.ink)
                        }
                        .padding(.horizontal, 6)
                        .frame(height: 32)
                    }
                    .buttonStyle(.plain)

                    Button {
                        let next = DateFormatters.shiftDateString(selectedDate, byDays: 1)
                        if next <= today { selectedDate = next }
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(selectedDate >= today ? palette.mute.opacity(0.32) : palette.mute)
                            .frame(width: 28, height: 32)
                    }
                    .buttonStyle(.plain)
                    .disabled(selectedDate >= today)
                }
                .padding(.horizontal, 2)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(palette.base)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(palette.line, lineWidth: 0.8)
                        )
                )

                Menu {
                    ForEach(filterOptions) { opt in
                        Button {
                            selectedFilterId = opt.id
                        } label: {
                            HStack {
                                Text(opt.name)
                                if opt.id == selectedFilterId {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if let hex = activeFilter?.colorHex {
                            Circle()
                                .fill(Color(lpHex: hex))
                                .frame(width: 8, height: 8)
                        }
                        Text(activeFilter?.name ?? "全部分类")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(palette.ink)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(palette.mute)
                    }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(palette.base)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(palette.line, lineWidth: 0.8)
                            )
                    )
                }
            }

            // 30-Day Scrollable Bar Strip
            VStack(spacing: 4) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .bottom, spacing: 4) {
                            ForEach(days, id: \.self) { day in
                                let isFuture = day > today
                                let isSelected = day == selectedDate
                                let isToday = day == today
                                let val = isSelected ? ov.filteredSeconds : (trendTotals[day]?[key] ?? 0.0)
                                let pct = isFuture ? 0.34 : max(0.08, min(1.0, val / maxSec))
                                let barColor: Color = {
                                    if isFuture { return .clear }
                                    if isSelected {
                                        return activeFilter?.colorHex.map { Color(lpHex: $0) } ?? Color(lpHex: "#fa8c16")
                                    }
                                    if let hex = activeFilter?.colorHex {
                                        return Color(lpHex: hex).opacity(0.45)
                                    }
                                    return palette.line
                                }()

                                Button {
                                    selectedDate = day
                                } label: {
                                    VStack(spacing: 3) {
                                        if isToday {
                                            Text("今天")
                                                .font(.system(size: 9, weight: .bold))
                                                .foregroundColor(.white)
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 1.5)
                                                .background(
                                                    Capsule(style: .continuous)
                                                        .fill(Color(lpHex: "#fa8c16"))
                                                )
                                                .fixedSize()
                                        } else {
                                            Color.clear.frame(height: 15)
                                        }

                                        ZStack(alignment: .bottom) {
                                            Color.clear.frame(width: 11, height: 64)
                                            RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                                                .fill(barColor)
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                                                        .stroke(
                                                            isFuture ? palette.line : Color.clear,
                                                            style: StrokeStyle(lineWidth: 1, dash: [2.5, 2.5])
                                                        )
                                                )
                                                .frame(width: 11, height: max(5, 64 * CGFloat(pct)))
                                        }
                                    }
                                    .frame(width: 14)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(isFuture)
                                .id(day)
                            }
                        }
                        .padding(.horizontal, 4)
                        .padding(.top, 2)
                    }
                    .onAppear {
                        proxy.scrollTo(selectedDate, anchor: .center)
                    }
                    .onChange(of: selectedDate) { newDay in
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(newDay, anchor: .center)
                        }
                    }
                }

                HStack {
                    Text(days.first ?? "")
                    Spacer()
                    Text(days.last ?? "")
                }
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundColor(palette.mute)
            }
        }
        .padding(16)
        .background(cardBackground)
    }

    // MARK: - Card 2: Sunburst Drilldown + 12-Slot 2-Hour Stacked Bar Chart

    private var distributionCard: some View {
        let ov = model
        return Group {
            if dayEvents.isEmpty {
                Text("当天暂无活动记录")
                    .font(.subheadline)
                    .foregroundColor(palette.mute)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                    .background(cardBackground)
            } else {
                let focused = resolveFocusedNode(in: ov.groups)
                let legendItems: [OverviewSeriesItem] = focused?.ringItems
                    ?? ov.groups.map { OverviewSeriesItem(id: $0.id, name: $0.name, colorHex: $0.colorHex, seconds: $0.seconds, entries: $0.entries) }

                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(focused?.name ?? "时间概览")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundColor(palette.ink)
                            Text(focused.map { "「\($0.name)」的时间分布" } ?? "活动分类与全天时间分布")
                                .font(.system(size: 12.5))
                                .foregroundColor(palette.mute)
                        }
                        Spacer()
                        if focused != nil {
                            Button {
                                focusGroupId = nil
                                selectedBarIndex = nil
                            } label: {
                                Label("返回", systemImage: "arrow.uturn.backward")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(palette.brand)
                                    .padding(.horizontal, 10)
                                    .frame(height: 28)
                                    .background(Capsule(style: .continuous).fill(palette.soft))
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    // Legend Pills
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 7) {
                            ForEach(legendItems) { item in
                                let isSelected = focusGroupId == item.id
                                Button {
                                    focusGroupId = (focusGroupId == item.id) ? nil : item.id
                                    selectedBarIndex = nil
                                } label: {
                                    HStack(spacing: 5) {
                                        Circle()
                                            .fill(Color(lpHex: item.colorHex))
                                            .frame(width: 8, height: 8)
                                        Text(item.name)
                                            .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                                            .foregroundColor(isSelected ? palette.onBrand : palette.ink)
                                    }
                                    .padding(.horizontal, 10)
                                    .frame(height: 28)
                                    .background(
                                        Capsule(style: .continuous)
                                            .fill(isSelected ? palette.brand : palette.base)
                                            .overlay(
                                                Capsule(style: .continuous)
                                                    .stroke(isSelected ? Color.clear : palette.line, lineWidth: 0.8)
                                            )
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    // Interactive 2-Ring Sunburst
                    VStack(spacing: 6) {
                        sunburstView(groups: ov.groups, focused: focused)
                            .frame(width: 214, height: 214)

                        if focused == nil {
                            Text("点击扇区查看明细")
                                .font(.system(size: 11.5))
                                .foregroundColor(palette.mute)
                        }
                    }
                    .frame(maxWidth: .infinity)

                    // 12-Slot 2-Hour Stacked Bar Chart
                    twoHourStackedChart(groups: ov.groups, focused: focused)
                }
                .padding(16)
                .background(cardBackground)
            }
        }
    }

    private struct SunburstArcHit {
        let id: String
        let rInner: CGFloat
        let rOuter: CGFloat
        let startAngle: Double
        let endAngle: Double
        let colorHex: String
        let opacity: Double
    }

    private func buildSunburstArcs(groups: [OverviewGroup], focused: FocusedChartNode?) -> [SunburstArcHit] {
        let rInner1: CGFloat = 42
        let rOuter1: CGFloat = 72
        let rInner2: CGFloat = 75
        let rOuter2: CGFloat = 98

        let totalVal = max(1.0, focused?.seconds ?? groups.reduce(0.0) { $0 + $1.seconds })
        var arcs: [SunburstArcHit] = []
        var angle = -Double.pi / 2.0

        if let f = focused {
            for item in f.ringItems {
                let span = (item.seconds / totalVal) * Double.pi * 2.0
                guard span >= 0.015 else { continue }
                let endA = angle + max(0.01, min(Double.pi * 1.999, span - 0.02))
                arcs.append(SunburstArcHit(
                    id: item.id,
                    rInner: rInner1,
                    rOuter: rOuter1,
                    startAngle: angle,
                    endAngle: endA,
                    colorHex: item.colorHex,
                    opacity: 0.92
                ))
                angle += span
            }
        } else {
            for g in groups {
                let span = (g.seconds / totalVal) * Double.pi * 2.0
                guard span >= 0.015 else { continue }
                let endA = angle + max(0.01, min(Double.pi * 1.999, span - 0.02))
                arcs.append(SunburstArcHit(
                    id: g.id,
                    rInner: rInner1,
                    rOuter: rOuter1,
                    startAngle: angle,
                    endAngle: endA,
                    colorHex: g.colorHex,
                    opacity: 0.92
                ))

                var subAngle = angle
                for sub in g.children {
                    let sSpan = (sub.seconds / totalVal) * Double.pi * 2.0
                    guard sSpan >= 0.015 else { continue }
                    let sEnd = subAngle + max(0.01, min(Double.pi * 1.999, sSpan - 0.015))
                    arcs.append(SunburstArcHit(
                        id: sub.id,
                        rInner: rInner2,
                        rOuter: rOuter2,
                        startAngle: subAngle,
                        endAngle: sEnd,
                        colorHex: sub.colorHex,
                        opacity: 0.78
                    ))
                    subAngle += sSpan
                }
                angle += span
            }
        }
        return arcs
    }

    private func sunburstView(groups: [OverviewGroup], focused: FocusedChartNode?) -> some View {
        let arcs = buildSunburstArcs(groups: groups, focused: focused)
        let activeTotal = focused?.seconds ?? groups.reduce(0.0) { $0 + $1.seconds }
        let numText: String = {
            if activeTotal < 60 { return "\(Int(activeTotal.rounded()))" }
            if activeTotal < 3600 { return "\(Int(floor(activeTotal / 60.0)))" }
            let hrs = (activeTotal / 3600.0 * 10.0).rounded() / 10.0
            return hrs.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(hrs))" : String(format: "%.1f", hrs)
        }()
        let unitText = activeTotal < 60 ? "秒" : (activeTotal < 3600 ? "分钟" : "小时")

        return ZStack {
            Canvas { context, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                for arc in arcs {
                    var path = Path()
                    path.addArc(
                        center: center,
                        radius: arc.rOuter,
                        startAngle: .radians(arc.startAngle),
                        endAngle: .radians(arc.endAngle),
                        clockwise: false
                    )
                    path.addArc(
                        center: center,
                        radius: arc.rInner,
                        startAngle: .radians(arc.endAngle),
                        endAngle: .radians(arc.startAngle),
                        clockwise: true
                    )
                    path.closeSubpath()
                    context.fill(path, with: .color(Color(lpHex: arc.colorHex).opacity(arc.opacity)))
                }
            }
            .contentShape(Circle())
            .onTapGesture(coordinateSpace: .local) { pt in
                let dx = pt.x - 107.0
                let dy = pt.y - 107.0
                let r = sqrt(dx * dx + dy * dy)
                if r < 40 {
                    if focusGroupId != nil {
                        focusGroupId = nil
                        selectedBarIndex = nil
                    }
                    return
                }
                var theta = atan2(Double(dy), Double(dx))
                if theta < -Double.pi / 2.0 { theta += Double.pi * 2.0 }
                for arc in arcs {
                    if r >= arc.rInner && r <= arc.rOuter && theta >= arc.startAngle && theta <= arc.endAngle {
                        focusGroupId = (focusGroupId == arc.id) ? nil : arc.id
                        selectedBarIndex = nil
                        break
                    }
                }
            }

            VStack(spacing: 1) {
                Text(numText)
                    .font(.system(size: 21, weight: .bold, design: .monospaced))
                    .foregroundColor(palette.ink)
                Text(unitText)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(palette.mute)
            }
            .allowsHitTesting(false)
        }
    }

    private func twoHourStackedChart(groups: [OverviewGroup], focused: FocusedChartNode?) -> some View {
        let activeSeries: [OverviewSeriesItem] = focused?.ringItems
            ?? groups.map { OverviewSeriesItem(id: $0.id, name: $0.name, colorHex: $0.colorHex, seconds: $0.seconds, entries: $0.entries) }

        struct SlotSeg: Identifiable {
            let id: String
            let colorHex: String
            let mins: Double
        }

        struct SlotBar: Identifiable {
            let id: Int
            let label: String
            let rangeLabel: String
            let totalMins: Double
            let segs: [SlotSeg]
        }

        var maxMins = 60.0
        var slots: [SlotBar] = []
        for idx in 0..<12 {
            let sM = Double(idx * 120)
            let eM = Double((idx + 1) * 120)
            var total = 0.0
            var segs: [SlotSeg] = []
            for series in activeSeries {
                let mins = series.entries.reduce(0.0) {
                    $0 + TimeTimelineMath.overlapMinutes($1.startMin, $1.endMin, sM, eM)
                }
                if mins > 0 {
                    total += mins
                    segs.append(SlotSeg(id: series.id, colorHex: series.colorHex, mins: mins))
                }
            }
            if total > maxMins { maxMins = total }
            slots.append(
                SlotBar(
                    id: idx,
                    label: "\(idx * 2)时",
                    rangeLabel: "\(idx * 2):00-\(idx * 2 + 2):00",
                    totalMins: total,
                    segs: segs
                )
            )
        }

        let picked = selectedBarIndex.flatMap { idx in (0..<slots.count).contains(idx) ? slots[idx] : nil }

        return VStack(spacing: 8) {
            if let p = picked {
                HStack {
                    Text(p.rangeLabel)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(palette.mute)
                    Spacer()
                    Text(p.totalMins > 0 ? TimeFormatting.durationChinese(p.totalMins * 60.0) : "无活跃")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(palette.ink)
                        .monospacedDigit()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(palette.soft)
                )
            }

            HStack(alignment: .bottom, spacing: 4) {
                ForEach(slots) { slot in
                    let isSel = selectedBarIndex == slot.id
                    Button {
                        selectedBarIndex = (selectedBarIndex == slot.id) ? nil : slot.id
                    } label: {
                        VStack(spacing: 4) {
                            ZStack(alignment: .bottom) {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(isSel ? palette.soft : Color.clear)
                                    .frame(height: 92)

                                VStack(spacing: 1) {
                                    ForEach(Array(slot.segs.reversed().enumerated()), id: \.offset) { _, seg in
                                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                            .fill(Color(lpHex: seg.colorHex))
                                            .frame(height: max(2.5, 88.0 * CGFloat(seg.mins / maxMins)))
                                    }
                                }
                                .padding(.horizontal, 2)
                                .padding(.bottom, 2)
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 92)

                            Text(slot.id % 2 == 0 ? slot.label : "")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundColor(palette.mute)
                                .frame(height: 13)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 4)
        }
    }

    // MARK: - Card 3 & 4: Top Apps & Top Window Titles

    private func rankingCard(
        title: String,
        icon: String,
        accentHex: String,
        items: [RankEntry],
        prefix: String
    ) -> some View {
        let accent = Color(lpHex: accentHex)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(accent)
                    .frame(width: 28, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(accent.opacity(0.14))
                    )
                Text(title)
                    .font(.system(size: 15.5, weight: .bold))
                    .foregroundColor(palette.ink)
            }

            if items.isEmpty {
                Text("暂无数据")
                    .font(.subheadline)
                    .foregroundColor(palette.mute)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            } else {
                VStack(spacing: 12) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                        let key = "\(prefix)-\(idx)"
                        let expanded = expandedRankKeys.contains(key)
                        let initial = item.name.first.map { String($0) } ?? "?"

                        Button {
                            if expanded {
                                expandedRankKeys.remove(key)
                            } else {
                                expandedRankKeys.insert(key)
                            }
                        } label: {
                            VStack(spacing: 6) {
                                HStack(alignment: .top, spacing: 10) {
                                    Text(initial)
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundColor(accent)
                                        .frame(width: 30, height: 30)
                                        .background(
                                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                .fill(accent.opacity(0.12))
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                        .stroke(accent.opacity(0.26), lineWidth: 0.8)
                                                )
                                        )

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.name)
                                            .font(.system(size: 13.5, weight: .semibold))
                                            .foregroundColor(palette.ink)
                                            .lineLimit(expanded ? nil : 1)
                                            .multilineTextAlignment(.leading)
                                        Text(String(format: "占比 %.1f%%", item.percent))
                                            .font(.system(size: 11.5))
                                            .foregroundColor(palette.mute)
                                            .monospacedDigit()
                                    }

                                    Spacer(minLength: 6)

                                    Text(TimeFormatting.durationChinese(item.seconds))
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundColor(palette.ink)
                                        .monospacedDigit()
                                }

                                GeometryReader { barGeo in
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(palette.line.opacity(0.45))
                                        Capsule()
                                            .fill(accent)
                                            .frame(width: max(4, barGeo.size.width * CGFloat(min(100, item.percent) / 100.0)))
                                    }
                                }
                                .frame(height: 5)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(16)
        .background(cardBackground)
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(palette.card)
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(palette.line.opacity(isDark ? 0.5 : 0.75), lineWidth: 0.7)
            )
            .shadow(color: palette.cardShadow, radius: 8, x: 0, y: 2)
    }

    // MARK: - Data Loading

    private struct OverviewPayload: Sendable {
        let events: [DayActivityEvent]
        let lookup: TimeCategoryLookup
        let trend: [String: [String: Double]]
        let hasAny: Bool
    }

    private func loadOverviewData() async {
        let day = selectedDate
        let days = historyDates
        let firstDay = days.first ?? day
        let lastDay = min(today, days.last ?? day)

        isLoading = true
        loadError = nil
        do {
            let payload: OverviewPayload = try await store.runOnStorage { c in
                let hasAny = try c.activity.hasAnyActivity()
                let bounds = try localDayUtcBounds(dateString: day)
                let segs = try c.activity.listTimeline(startUtc: bounds.startUtc, endUtc: bounds.endUtc)
                let cats = try c.activity.listCategories()
                let trend: [String: [String: Double]] = firstDay <= lastDay
                    ? try c.activity.dailyTrendTotals(startDate: firstDay, endDate: lastDay)
                    : [:]
                return OverviewPayload(
                    events: DayActivityEvent.fromSegments(segs, dateString: day),
                    lookup: TimeCategoryLookup(categories: cats),
                    trend: trend,
                    hasAny: hasAny
                )
            }
            guard selectedDate == day else { return }
            self.dayEvents = payload.events
            self.categoryLookup = payload.lookup
            self.trendTotals = payload.trend
            self.hasAnyActivity = payload.hasAny
            self.isLoading = false
        } catch {
            guard selectedDate == day else { return }
            self.loadError = error.localizedDescription
            self.isLoading = false
        }
    }
}
