import DiaryContext
import LifePrismShared
import SwiftUI

struct DiaryCalendarSheet: View {
    let selectedDate: String
    let diaries: [DiaryEntry]
    let streakDays: Int
    let palette: LifePrismPalette
    let onSelectDate: (String) -> Void
    let onDeleteEntry: (DiaryEntry) -> Void
    let onClose: () -> Void

    @State private var activeTab: Int = 0
    @State private var displayedMonthKey: String
    @State private var searchQuery: String = ""

    init(
        selectedDate: String,
        diaries: [DiaryEntry],
        streakDays: Int,
        palette: LifePrismPalette,
        onSelectDate: @escaping (String) -> Void,
        onDeleteEntry: @escaping (DiaryEntry) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.selectedDate = selectedDate
        self.diaries = diaries
        self.streakDays = streakDays
        self.palette = palette
        self.onSelectDate = onSelectDate
        self.onDeleteEntry = onDeleteEntry
        self.onClose = onClose
        self._displayedMonthKey = State(initialValue: selectedDate)
    }

    private var byDate: [String: DiaryEntry] {
        Dictionary(uniqueKeysWithValues: diaries.map { ($0.date, $0) })
    }

    private var filteredArchive: [DiaryEntry] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return diaries }
        return diaries.filter { entry in
            entry.date.lowercased().contains(q) || entry.contentMd.lowercased().contains(q)
        }
    }

    private var totalWords: Int64 {
        diaries.reduce(0) { $0 + $1.wordCount }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("视图", selection: $activeTab) {
                    Text("月度热力图").tag(0)
                    Text("全部日记 (\(diaries.count))").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if activeTab == 0 {
                    calendarHeatmapContent
                } else {
                    archiveListContent
                }
            }
            .background(palette.diaryCanvas.ignoresSafeArea())
            .navigationTitle("日记日历与索引")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", action: onClose)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("今天") {
                        onSelectDate(todayLocalDateString())
                    }
                }
            }
        }
    }

    private var calendarHeatmapContent: some View {
        let today = todayLocalDateString()
        let monthDays = buildMonthCells(anchorKey: displayedMonthKey)
        let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 7)

        return ScrollView {
            VStack(spacing: 16) {
                // Summary bar
                HStack(spacing: 12) {
                    statPill(title: "累计篇数", value: "\(diaries.count) 篇")
                    statPill(title: "当前连续", value: "\(streakDays) 天")
                    statPill(title: "累计字数", value: "\(totalWords)")
                }

                // Month switcher
                HStack {
                    Button {
                        displayedMonthKey = DateFormatters.shiftMonth(displayedMonthKey, byMonths: -1)
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(palette.diaryAccent)
                            .frame(width: 38, height: 38)
                            .background(Circle().fill(palette.diarySurfaceMuted))
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Text(DateFormatters.chineseYearMonth(displayedMonthKey))
                        .font(.system(size: 17, weight: .semibold, design: .serif))
                        .foregroundColor(palette.diaryInk)

                    Spacer()

                    Button {
                        displayedMonthKey = DateFormatters.shiftMonth(displayedMonthKey, byMonths: 1)
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(palette.diaryAccent)
                            .frame(width: 38, height: 38)
                            .background(Circle().fill(palette.diarySurfaceMuted))
                    }
                    .buttonStyle(.plain)
                }

                // Weekday headers
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(["一", "二", "三", "四", "五", "六", "日"], id: \.self) { label in
                        Text(label)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(palette.diaryMute)
                    }

                    ForEach(monthDays) { cell in
                        if let dateKey = cell.dateKey, let dayNum = cell.dayNumber {
                            let words = byDate[dateKey]?.wordCount ?? 0
                            let isSelected = dateKey == selectedDate
                            let isToday = dateKey == today
                            Button {
                                onSelectDate(dateKey)
                            } label: {
                                VStack(spacing: 2) {
                                    Text("\(dayNum)")
                                        .font(.system(size: 14, weight: isSelected || isToday ? .bold : .regular))
                                        .foregroundColor(
                                            isSelected
                                                ? palette.diarySurface
                                                : (isToday ? palette.diaryAccent : palette.diaryInk)
                                        )
                                        .monospacedDigit()
                                    if words > 0 {
                                        Circle()
                                            .fill(isSelected ? palette.diarySurface : palette.diaryAccent)
                                            .frame(width: 4.5, height: 4.5)
                                    } else {
                                        Color.clear.frame(width: 4.5, height: 4.5)
                                    }
                                }
                                .frame(maxWidth: .infinity)
                                .frame(height: 44)
                                .background(
                                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                                        .fill(cellBackground(words: words, isSelected: isSelected))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                                .stroke(isToday && !isSelected ? palette.diaryAccent : Color.clear, lineWidth: 1.2)
                                        )
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(dateKey > today)
                        } else {
                            Color.clear.frame(height: 44)
                        }
                    }
                }
                .padding(14)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(palette.diarySurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .stroke(palette.diaryBorder, lineWidth: 0.8)
                        )
                )

                // Legend
                HStack(spacing: 8) {
                    Text("字数热力")
                        .font(.caption2)
                        .foregroundColor(palette.diaryMute)
                    ForEach([0, 80, 260, 600], id: \.self) { level in
                        RoundedRectangle(cornerRadius: 3)
                            .fill(cellBackground(words: Int64(level), isSelected: false))
                            .overlay(
                                RoundedRectangle(cornerRadius: 3)
                                    .stroke(palette.diaryBorder, lineWidth: 0.5)
                            )
                            .frame(width: 14, height: 14)
                    }
                    Text("多")
                        .font(.caption2)
                        .foregroundColor(palette.diaryMute)
                }
            }
            .padding(16)
        }
    }

    private var archiveListContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(palette.diaryMute)
                TextField("搜索日期或正文关键词…", text: $searchQuery)
                    .font(.system(size: 15))
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(palette.diaryMute)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(palette.diarySurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(palette.diaryBorder, lineWidth: 0.8)
                    )
            )
            .padding(.horizontal, 16)
            .padding(.bottom, 10)

            List {
                if filteredArchive.isEmpty {
                    Text(diaries.isEmpty ? "还没有本地日记记录。" : "未找到匹配的日记。")
                        .font(.subheadline)
                        .foregroundColor(palette.diaryMute)
                        .listRowBackground(palette.diarySurface)
                } else {
                    ForEach(filteredArchive) { entry in
                        let preview = DateFormatters.diaryPreview(from: entry.contentMd)
                        Button {
                            onSelectDate(entry.date)
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(entry.date)
                                        .font(.system(size: 15, weight: .semibold, design: .serif))
                                        .foregroundColor(palette.diaryInk)
                                    Spacer()
                                    Text("\(entry.wordCount) 字")
                                        .font(.caption)
                                        .foregroundColor(palette.diaryMute)
                                        .monospacedDigit()
                                }
                                Text(preview.title.isEmpty ? "(空正文)" : preview.title)
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundColor(palette.diaryInk.opacity(0.9))
                                    .lineLimit(1)
                                if !preview.excerpt.isEmpty {
                                    Text(preview.excerpt)
                                        .font(.caption)
                                        .foregroundColor(palette.diaryMute)
                                        .lineLimit(2)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .listRowBackground(palette.diarySurface)
                    }
                    .onDelete { offsets in
                        for idx in offsets {
                            onDeleteEntry(filteredArchive[idx])
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
        }
    }

    private func statPill(title: String, value: String) -> some View {
        VStack(spacing: 3) {
            Text(value)
                .font(.system(size: 16, weight: .semibold, design: .serif))
                .foregroundColor(palette.diaryInk)
                .monospacedDigit()
            Text(title)
                .font(.caption2)
                .foregroundColor(palette.diaryMute)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.diarySurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(palette.diaryBorder, lineWidth: 0.7)
                )
        )
    }

    private func cellBackground(words: Int64, isSelected: Bool) -> Color {
        if isSelected { return palette.diaryAccent }
        if words <= 0 { return Color.clear }
        if words < 120 { return palette.diaryAccent.opacity(0.14) }
        if words < 360 { return palette.diaryAccent.opacity(0.28) }
        return palette.diaryAccent.opacity(0.45)
    }

    private struct CalendarCell: Identifiable {
        let id: String
        let dateKey: String?
        let dayNumber: Int?
    }

    private func buildMonthCells(anchorKey: String) -> [CalendarCell] {
        let anchor = DateFormatters.dateFromLocalString(anchorKey) ?? Date()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        let comps = cal.dateComponents([.year, .month], from: anchor)
        guard let year = comps.year,
              let month = comps.month,
              let firstDay = cal.date(from: DateComponents(year: year, month: month, day: 1, hour: 12)),
              let range = cal.range(of: .day, in: .month, for: firstDay)
        else { return [] }

        // Monday = 0 ... Sunday = 6
        let weekday = cal.component(.weekday, from: firstDay) // 1 = Sun, 2 = Mon ...
        let leadingPad = (weekday + 5) % 7

        var cells: [CalendarCell] = []
        for i in 0..<leadingPad {
            cells.append(CalendarCell(id: "pad-\(i)", dateKey: nil, dayNumber: nil))
        }
        for day in range {
            let key = String(format: "%04d-%02d-%02d", year, month, day)
            cells.append(CalendarCell(id: key, dateKey: key, dayNumber: day))
        }
        return cells
    }
}
