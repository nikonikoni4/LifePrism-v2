import LifePrismShared
import SwiftUI

/// Graphical month calendar picker with record indicator dots, month switching, future-date clamping, and jump-to-today.
struct TimeDatePickerSheet: View {
    @ObservedObject var store: AppStore
    @Binding var selectedDate: String
    let onDismiss: () -> Void

    @State private var displayedYear: Int
    @State private var displayedMonth: Int
    @State private var activeDates: Set<String> = []

    private var palette: LifePrismPalette { store.palette }
    private var today: String { todayLocalDateString() }

    init(store: AppStore, selectedDate: Binding<String>, onDismiss: @escaping () -> Void) {
        self.store = store
        self._selectedDate = selectedDate
        self.onDismiss = onDismiss
        let info = DateFormatters.chineseHeroDate(selectedDate.wrappedValue)
        _displayedYear = State(initialValue: info.year)
        _displayedMonth = State(initialValue: info.month)
    }

    private var canAdvanceMonth: Bool {
        let t = DateFormatters.chineseHeroDate(today)
        return displayedYear < t.year || (displayedYear == t.year && displayedMonth < t.month)
    }

    private struct DayCell: Identifiable {
        let id: String
        let day: Int?
        let dateKey: String?
    }

    private var cells: [DayCell] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        guard let firstOfMonth = cal.date(from: DateComponents(year: displayedYear, month: displayedMonth, day: 1, hour: 12)),
              let range = cal.range(of: .day, in: .month, for: firstOfMonth)
        else { return [] }
        let weekday = cal.component(.weekday, from: firstOfMonth) // 1=Sun, 2=Mon..7=Sat
        let leadingEmpty = (weekday + 5) % 7 // Mon=0 .. Sun=6
        var out: [DayCell] = []
        for i in 0..<leadingEmpty {
            out.append(DayCell(id: "empty-\(i)", day: nil, dateKey: nil))
        }
        for d in range {
            let key = String(format: "%04d-%02d-%02d", displayedYear, displayedMonth, d)
            out.append(DayCell(id: key, day: d, dateKey: key))
        }
        return out
    }

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 7)

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                HStack {
                    Button {
                        shiftMonth(-1)
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(palette.brand)
                            .frame(width: 40, height: 40)
                            .background(Circle().fill(palette.soft))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("上个月")

                    Spacer()

                    Text("\(String(displayedYear))年 \(displayedMonth)月")
                        .font(.system(size: 16.5, weight: .bold))
                        .foregroundColor(palette.ink)
                        .monospacedDigit()

                    Spacer()

                    Button {
                        shiftMonth(1)
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(canAdvanceMonth ? palette.brand : palette.mute.opacity(0.35))
                            .frame(width: 40, height: 40)
                            .background(Circle().fill(palette.soft.opacity(canAdvanceMonth ? 1 : 0.45)))
                    }
                    .buttonStyle(.plain)
                    .disabled(!canAdvanceMonth)
                    .accessibilityLabel("下个月")
                }
                .padding(.horizontal, 4)

                LazyVGrid(columns: columns, spacing: 6) {
                    ForEach(["一", "二", "三", "四", "五", "六", "日"], id: \.self) { label in
                        Text(label)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(palette.mute)
                            .frame(height: 22)
                    }

                    ForEach(cells) { cell in
                        if let day = cell.day, let key = cell.dateKey {
                            dayButton(day: day, dateKey: key)
                        } else {
                            Color.clear.frame(height: 42)
                        }
                    }
                }

                Spacer(minLength: 4)

                HStack(spacing: 12) {
                    Button {
                        selectedDate = today
                        onDismiss()
                    } label: {
                        Text("今天")
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundColor(palette.brand)
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(palette.soft)
                            )
                    }
                    .buttonStyle(.plain)

                    Button(action: onDismiss) {
                        Text("完成")
                            .font(.system(size: 14.5, weight: .semibold))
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
            .padding(18)
            .background(palette.base.ignoresSafeArea())
            .navigationTitle("选择日期")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", action: onDismiss)
                }
            }
        }
        .task(id: "\(displayedYear)-\(displayedMonth)-\(store.dataVersion)") {
            await loadActiveDates()
        }
    }

    private func dayButton(day: Int, dateKey: String) -> some View {
        let isFuture = dateKey > today
        let isSelected = dateKey == selectedDate
        let isToday = dateKey == today
        let hasData = activeDates.contains(dateKey)

        return Button {
            selectedDate = dateKey
            onDismiss()
        } label: {
            VStack(spacing: 3) {
                Text("\(day)")
                    .font(.system(size: 14.5, weight: (isSelected || isToday) ? .bold : .medium))
                    .monospacedDigit()
                    .foregroundColor(
                        isSelected ? palette.onBrand
                            : isToday ? palette.brand
                            : palette.ink
                    )

                Circle()
                    .fill(isSelected ? palette.onBrand.opacity(0.92) : palette.brand.opacity(0.75))
                    .frame(width: 4.5, height: 4.5)
                    .opacity(hasData ? 1 : 0)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 42)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(isSelected ? palette.brand : Color.clear)
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(isToday && !isSelected ? palette.brand : Color.clear, lineWidth: 1.5)
                    )
            )
            .opacity(isFuture ? 0.28 : 1.0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isFuture)
        .accessibilityLabel(dateKey)
    }

    private func shiftMonth(_ delta: Int) {
        var nextMonth = displayedMonth + delta
        var nextYear = displayedYear
        while nextMonth > 12 {
            nextMonth -= 12
            nextYear += 1
        }
        while nextMonth < 1 {
            nextMonth += 12
            nextYear -= 1
        }
        displayedYear = nextYear
        displayedMonth = nextMonth
    }

    private func loadActiveDates() async {
        let y = displayedYear
        let m = displayedMonth
        if let merged: Set<String> = try? await store.runOnStorage({ c in
            let tbDates = try c.timeBlocks.listActiveDateKeys(year: y, month: m)
            let actDates = try c.activity.listActiveDateKeys(year: y, month: m)
            return tbDates.union(actDates)
        }) {
            activeDates = merged
        }
    }
}
