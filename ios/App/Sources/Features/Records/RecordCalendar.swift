import LifePrismShared
import RecordsContext
import SwiftUI

struct RecordCalendar: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: RecordInterval
    @State private var month: String
    let apply: (RecordInterval) -> Void

    init(range: RecordInterval, apply: @escaping (RecordInterval) -> Void) {
        _draft = State(initialValue: range)
        _month = State(initialValue: range.start ?? todayLocalDateString())
        self.apply = apply
    }

    private var days: [String] {
        let key = String(month.prefix(7)) + "-01"
        guard let first = DateFormatters.dateFromLocalString(key) else { return [] }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let offset = (calendar.component(.weekday, from: first) + 5) % 7
        return (0..<42).map { DateFormatters.shiftDateString(key, byDays: $0 - offset) }
    }

    private var count: Int {
        guard let start = draft.start.flatMap(DateFormatters.dateFromLocalString),
              let end = draft.end.flatMap(DateFormatters.dateFromLocalString) else { return 0 }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        return (calendar.dateComponents([.day], from: start, to: end).day ?? 0) + 1
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Spacer().frame(width: 44)
                Spacer()
                Text("日期范围").font(.headline)
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark").frame(width: 44, height: 44) }
                    .accessibilityLabel("关闭")
            }
            ScrollView {
                VStack(spacing: 6) {
                    HStack(spacing: 4) {
                        endpoint(draft.start, placeholder: "请选择开始日", pending: draft.start == nil)
                        Text("至").font(.caption).foregroundColor(.secondary)
                        endpoint(draft.end, placeholder: draft.start == nil ? "结束日" : "请选择结束日",
                                 pending: draft.start != nil && draft.end == nil)
                    }
                    .padding(5).background(Color.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
                    HStack(spacing: 0) {
                        Text(DateFormatters.chineseYearMonth(month)).font(.headline)
                        Spacer()
                        Button("今天") { month = todayLocalDateString() }.frame(minWidth: 44, minHeight: 44)
                        Button { shift(-1) } label: { Image(systemName: "chevron.left").frame(width: 44, height: 44) }
                            .accessibilityLabel("上个月")
                        Button { shift(1) } label: { Image(systemName: "chevron.right").frame(width: 44, height: 44) }
                            .accessibilityLabel("下个月")
                    }
                    grid
                }
            }
            Divider()
            HStack(spacing: 20) {
                Button("全部时间") { apply(RecordInterval()); dismiss() }.frame(minHeight: 44)
                Button { apply(draft); dismiss() } label: {
                    Text(count > 0 ? "完成 · \(count) 天" : "完成").fontWeight(.semibold)
                        .frame(maxWidth: .infinity, minHeight: 34)
                }.buttonStyle(.borderedProminent).disabled(draft.end == nil)
            }.padding(.horizontal, 6)
        }
        .padding(.horizontal, 12).padding(.top, 14).padding(.bottom, 8)
        .presentationDetents([.height(550), .large]).presentationDragIndicator(.visible)
    }

    private func endpoint(_ key: String?, placeholder: String, pending: Bool) -> some View {
        Text(key.map(DateFormatters.chineseFullDate) ?? placeholder)
            .font(.subheadline).lineLimit(1).minimumScaleFactor(0.72)
            .foregroundColor(pending ? .accentColor : .primary)
            .frame(maxWidth: .infinity, minHeight: 36)
            .background(Color(uiColor: .systemBackground), in: RoundedRectangle(cornerRadius: 8))
    }

    private func shift(_ n: Int) {
        month = DateFormatters.shiftMonth(month, byMonths: n)
    }

    private var grid: some View {
        let keys = days
        let today = todayLocalDateString()
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 1), spacing: 0), count: 7), spacing: 0) {
            ForEach(["一","二","三","四","五","六","日"], id: \.self) { name in
                Text(name).font(.caption).foregroundColor(.secondary).frame(height: 26)
            }
            ForEach(keys, id: \.self) { key in
                cell(key, today: today)
            }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { gesture in
            let delta = gesture.translation
            if abs(delta.width) > max(50, abs(delta.height) * 1.5) { shift(delta.width < 0 ? 1 : -1) }
        })
    }

    private func cell(_ key: String, today: String) -> some View {
        let endpoint = key == draft.start || key == draft.end
        let included = draft.end != nil && draft.includes(key)
        let muted = key.prefix(7) != month.prefix(7)
        let accent = Color.accentColor
        return Button {
            draft.select(key)
            month = key
        } label: {
            ZStack {
                if included {
                    HStack(spacing: 0) {
                        (key == draft.start ? Color.clear : accent.opacity(0.13))
                        (key == draft.end ? Color.clear : accent.opacity(0.13))
                    }.frame(height: 36)
                }
                Circle().fill(endpoint ? accent : .clear).frame(width: 36, height: 36)
                if key == today { Circle().stroke(accent, lineWidth: 1).frame(width: 36, height: 36) }
                Text(String(Int(key.suffix(2)) ?? 0)).font(.body.monospacedDigit())
                    .foregroundColor(endpoint ? .white : included || key == today ? accent : muted ? .secondary : .primary)
            }
            .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(DateFormatters.chineseFullDate(key))
        .accessibilityAddTraits(included || endpoint ? .isSelected : [])
    }
}
