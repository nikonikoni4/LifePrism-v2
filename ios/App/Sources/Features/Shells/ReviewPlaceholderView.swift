import LifePrismShared
import ReportContext
import SwiftUI

enum ReviewPeriod: String, CaseIterable, Identifiable {
    case day
    case week
    case month

    var id: String { rawValue }

    var label: String {
        switch self {
        case .day: return "日"
        case .week: return "周"
        case .month: return "月"
        }
    }
}

struct ReviewPlaceholderView: View {
    @ObservedObject var store: AppStore
    @State private var period: ReviewPeriod = .day
    @State private var anchorDate: String = todayLocalDateString()
    @State private var dailyReport: DailyOverviewReport?

    private var palette: LifePrismPalette { store.palette }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("\(period.label)回顾")
                        .font(.system(size: 29, weight: .bold))
                        .foregroundColor(palette.ink)
                    Spacer()
                    Button("今天") {
                        anchorDate = todayLocalDateString()
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(palette.brand)
                }
                .padding(.top, 12)
                .padding(.horizontal, 4)

                Picker("周期", selection: $period) {
                    ForEach(ReviewPeriod.allCases) { p in
                        Text(p.label).tag(p)
                    }
                }
                .pickerStyle(.segmented)

                // Date stepper
                HStack {
                    Button {
                        shiftAnchor(-1)
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(palette.brand)
                            .frame(width: 38, height: 38)
                            .background(Circle().fill(palette.soft))
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Text(rangeTitle)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(palette.ink)

                    Spacer()

                    Button {
                        shiftAnchor(1)
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(palette.brand)
                            .frame(width: 38, height: 38)
                            .background(Circle().fill(palette.soft))
                    }
                    .buttonStyle(.plain)
                }

                if period == .day {
                    dayDrilldownList
                } else {
                    calendarDrilldownBox
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 28)
        }
        .background(palette.base.ignoresSafeArea())
        .navigationBarHidden(true)
        .task(id: "\(anchorDate)-\(store.dataVersion)") {
            await loadDailyOverview()
        }
    }

    private var rangeTitle: String {
        switch period {
        case .day:
            return DateFormatters.chineseFullDate(anchorDate)
        case .week:
            let start = weekStart(for: anchorDate)
            let end = DateFormatters.shiftDateString(start, byDays: 6)
            return "\(DateFormatters.chineseShortDate(start)) – \(DateFormatters.chineseShortDate(end))"
        case .month:
            return DateFormatters.chineseYearMonth(anchorDate)
        }
    }

    private var dayDrilldownList: some View {
        VStack(spacing: 0) {
            drillRow(
                icon: "book.closed",
                title: "当日日记",
                subtitle: dailyReport.map { $0.hasDiary ? "已写 \($0.diaryWordCount) 字" : "未记录" } ?? "查看或补写当日日记"
            ) {
                store.push(.diary(date: anchorDate, startInEdit: false), in: .review)
            }
            Divider().padding(.leading, 54)
            drillRow(
                icon: "face.smiling",
                title: "当天心情",
                subtitle: dailyReport.map { rep in
                    rep.moodEntryCount > 0
                        ? "共 \(rep.moodEntryCount) 次 · 均分 \(Int((rep.averageMoodScore ?? 0).rounded()))"
                        : "未记录"
                } ?? "查看当天心情记录"
            ) {
                store.push(.mood(mode: .record, initialDay: anchorDate), in: .review)
            }
            Divider().padding(.leading, 54)
            drillRow(
                icon: "square.stack.3d.up",
                title: "自定义记录",
                subtitle: dailyReport.map { "当日 \($0.customRecordCount) 条（UI 留白）" } ?? "UI 待补齐"
            ) {
                store.push(.recordsPlaceholder(typeId: nil, title: "当日自定义记录"), in: .review)
            }
            Divider().padding(.leading, 54)
            drillRow(
                icon: "desktopcomputer",
                title: "电脑活动时间线",
                subtitle: dailyReport.map {
                    $0.computerActivitySeconds > 0
                        ? DateFormatters.formatDuration(seconds: $0.computerActivitySeconds)
                        : "暂无同步记录（只读）"
                } ?? "只读"
            ) {
                store.push(.activityTimelinePlaceholder(date: anchorDate), in: .review)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(palette.card)
                .shadow(color: palette.cardShadow, radius: 8, x: 0, y: 2)
        )
    }

    private var calendarDrilldownBox: some View {
        let cells = period == .week ? weekCells(for: anchorDate) : monthCells(for: anchorDate)
        let today = todayLocalDateString()
        let cols = Array(repeating: GridItem(.flexible(), spacing: 6), count: 7)

        return VStack(alignment: .leading, spacing: 10) {
            LazyVGrid(columns: cols, spacing: 8) {
                ForEach(["一", "二", "三", "四", "五", "六", "日"], id: \.self) { label in
                    Text(label)
                        .font(.caption.weight(.medium))
                        .foregroundColor(palette.mute)
                }

                ForEach(cells, id: \.id) { cell in
                    if let key = cell.dateKey, let dayNum = cell.dayNumber {
                        let isSelected = key == anchorDate
                        let isToday = key == today
                        Button {
                            anchorDate = key
                            period = .day
                        } label: {
                            Text("\(dayNum)")
                                .font(.system(size: 14, weight: isSelected || isToday ? .bold : .regular))
                                .foregroundColor(isSelected ? palette.onBrand : (isToday ? palette.brand : palette.text))
                                .frame(maxWidth: .infinity)
                                .frame(height: 42)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(isSelected ? palette.brand : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                    } else {
                        Color.clear.frame(height: 42)
                    }
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(palette.card)
                    .shadow(color: palette.cardShadow, radius: 8, x: 0, y: 2)
            )

            Text("点按任意日期下钻至「日回顾」，周期汇总图表界面将在后续阶段补齐。")
                .font(.caption)
                .foregroundColor(palette.mute)
                .padding(.horizontal, 4)
        }
    }

    private func drillRow(icon: String, title: String, subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(palette.soft)
                        .frame(width: 34, height: 34)
                    Image(systemName: icon)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(palette.brand)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(palette.ink)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(palette.mute)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(palette.mute.opacity(0.65))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func shiftAnchor(_ delta: Int) {
        switch period {
        case .day:
            anchorDate = DateFormatters.shiftDateString(anchorDate, byDays: delta)
        case .week:
            anchorDate = DateFormatters.shiftDateString(anchorDate, byDays: delta * 7)
        case .month:
            anchorDate = DateFormatters.shiftMonth(anchorDate, byMonths: delta)
        }
    }

    private func loadDailyOverview() async {
        let target = anchorDate
        dailyReport = try? await store.runOnStorage { c in
            try c.report.dailyOverview(dateString: target)
        }
    }

    private struct DayCell {
        let id: String
        let dateKey: String?
        let dayNumber: Int?
    }

    private func weekStart(for key: String) -> String {
        let d = DateFormatters.dateFromLocalString(key) ?? Date()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        let weekday = cal.component(.weekday, from: d) // 1=Sun, 2=Mon...
        let offset = -((weekday + 5) % 7)
        return DateFormatters.shiftDateString(key, byDays: offset)
    }

    private func weekCells(for key: String) -> [DayCell] {
        let start = weekStart(for: key)
        return (0..<7).map { i in
            let k = DateFormatters.shiftDateString(start, byDays: i)
            return DayCell(id: k, dateKey: k, dayNumber: Int(k.suffix(2)) ?? 1)
        }
    }

    private func monthCells(for key: String) -> [DayCell] {
        let anchor = DateFormatters.dateFromLocalString(key) ?? Date()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        let comps = cal.dateComponents([.year, .month], from: anchor)
        guard let y = comps.year, let m = comps.month,
              let first = cal.date(from: DateComponents(year: y, month: m, day: 1, hour: 12)),
              let range = cal.range(of: .day, in: .month, for: first)
        else { return [] }
        let pad = (cal.component(.weekday, from: first) + 5) % 7
        var out: [DayCell] = (0..<pad).map { DayCell(id: "p-\($0)", dateKey: nil, dayNumber: nil) }
        for d in range {
            let k = String(format: "%04d-%02d-%02d", y, m, d)
            out.append(DayCell(id: k, dateKey: k, dayNumber: d))
        }
        return out
    }
}
