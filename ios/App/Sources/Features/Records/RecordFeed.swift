import LifePrismBootstrap
import LifePrismShared
import MediaContext
import RecordsContext
import SwiftUI

extension CustomRecordType {
    static func recordSymbol(for icon: String) -> String {
        switch icon {
        case "BookOpen": return "book"
        case "Footprints": return "figure.walk"
        case "Coffee": return "cup.and.saucer"
        case "Scale": return "scalemass"
        case "Heart": return "heart"
        case "Wallet": return "wallet.pass"
        case "Camera": return "camera"
        case "Leaf": return "leaf"
        default: return "square.and.pencil"
        }
    }

    var recordSymbol: String {
        Self.recordSymbol(for: icon)
    }
}

struct RecordBadge: View {
    let type: CustomRecordType?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: type?.recordSymbol ?? "square.and.pencil")
                .foregroundColor(type.map { Color(lpHex: $0.color) } ?? .secondary)
                .accessibilityHidden(true)
            Text(type?.name ?? "已删除类型")
                .fontWeight(.semibold)
                .lineLimit(2)
                .foregroundColor(type == nil ? .secondary : .primary)
        }
    }
}

struct RecordFeed: View {
    @ObservedObject var store: AppStore
    let rows: [RecordRow]
    let open: (RecordRow) -> Void

    private var history: [String: [Double]] {
        var recent: [String: [Double]] = [:]
        var result: [String: [Double]] = [:]
        let reversed = (rows.first?.date ?? .distantPast) > (rows.last?.date ?? .distantFuture)
        for row in reversed ? Array(rows.reversed()) : rows {
            guard let type = row.type, type.fields.count == 1, let field = type.fields.first,
                  let n = row.record.fields[field.id]?.numericValue else { continue }
            let values = Array((recent[type.id] ?? []).suffix(6)) + [n]
            recent[type.id] = values
            if row.record.contentMd.isEmpty && row.media.isEmpty && values.count > 1 { result[row.id] = values }
        }
        return result
    }

    var body: some View {
        let grouped = Dictionary(grouping: rows, by: \.day)
        let ascending = (rows.first?.day ?? "") < (rows.last?.day ?? "")
        let days = grouped.keys.sorted { ascending ? $0 < $1 : $0 > $1 }
        let trends = history
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(days, id: \.self) { day in
                    heading(day)
                    ForEach(grouped[day] ?? []) { row in
                        RecordCard(store: store, row: row, trend: trends[row.id] ?? []) { open(row) }
                    }
                }
            }.padding(.bottom, 24)
        }.scrollDismissesKeyboard(.interactively)
    }

    private func heading(_ day: String) -> some View {
        let today = todayLocalDateString()
        let special = day == today ? "今天" : day == DateFormatters.shiftDateString(today, byDays: -1) ? "昨天" : ""
        let date = day.prefix(4) == today.prefix(4) ? DateFormatters.chineseShortDate(day) : DateFormatters.chineseFullDate(day)
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(special.isEmpty ? date : special).font(.title3.bold())
            if !special.isEmpty { Text(date).font(.caption).foregroundColor(.secondary) }
            Text(DateFormatters.chineseHeroDate(day).weekday).font(.caption).foregroundColor(.secondary)
        }.padding(.top, 16)
    }
}

private struct RecordCard: View {
    @ObservedObject var store: AppStore
    let row: RecordRow
    let trend: [Double]
    let open: () -> Void

    private var fields: [RecordField] {
        let present = (row.type?.fields ?? []).filter { row.record.fields[$0.id] != nil }
        return present.filter(\.highlight) + present.filter { !$0.highlight }
    }

    var body: some View {
        let visual = row.media.filter { $0.mediaKind == .image || $0.mediaKind == .video }
        let metrics = visual.isEmpty && fields.contains { $0.highlight && $0.kind != .text }
        VStack(alignment: .leading, spacing: 12) {
            Button(action: open) {
                HStack {
                    RecordBadge(type: row.type)
                    if row.record.sourceKind == .external {
                        Text("只读").font(.caption)
                    }
                    if row.item.isDeletedTypeFallback || row.type?.archived == true {
                        Text(row.item.isDeletedTypeFallback ? "类型已删除" : "已归档").font(.caption2)
                    }
                    Spacer()
                    Text(DateFormatters.localClockString(fromUtcIso: row.record.occurredAt)).font(.caption)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                        .frame(width: 20).accessibilityHidden(true)
                }.foregroundColor(.secondary).frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain)
            ForEach(visual) { item in
                RecordMediaView(store: store, attachment: item)
            }
            VStack(alignment: .leading, spacing: 10) {
                if metrics { attributes(large: true) }
                if !row.record.contentMd.isEmpty {
                    if metrics { Divider() }
                    Text(String(row.record.contentMd.prefix(500))).lineSpacing(5).lineLimit(5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !metrics { attributes(large: false) }
                if let type = row.type, trend.count > 1 {
                    smallChart(color: Color(lpHex: type.color))
                }
                if !row.record.valueSnapshot.isEmpty {
                    Label(row.record.valueSnapshot, systemImage: "leaf")
                        .font(.footnote).foregroundColor(store.palette.success)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()).onTapGesture(perform: open)
            ForEach(row.media.filter { $0.mediaKind != .image && $0.mediaKind != .video }) { item in
                RecordMediaView(store: store, attachment: item)
            }
        }
        .font(.system(size: 15))
        .padding(.horizontal, 15).padding(.top, 2).padding(.bottom, 16)
        .background(store.palette.diarySurface, in: RoundedRectangle(cornerRadius: 17))
        .overlay(RoundedRectangle(cornerRadius: 17).stroke(store.palette.diaryBorder, lineWidth: 1))
    }

    private func attributes(large: Bool) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: large ? 105 : 88), spacing: 8, alignment: .leading)],
                  alignment: .leading, spacing: 10) {
            ForEach(fields) { field in
                VStack(alignment: .leading, spacing: 3) {
                    Text(field.displayName + (field.active ? "" : "（已停用）"))
                        .font(.caption).foregroundColor(.secondary)
                    Text((row.record.fields[field.id]?.displayText ?? "") + (field.unit.isEmpty ? "" : " " + field.unit))
                        .font(large && field.highlight ? .system(size: 23, design: .serif) : .subheadline)
                        .fontWeight(field.highlight ? .medium : .regular).lineLimit(3)
                }
            }
        }
    }

    private func smallChart(color: Color) -> some View {
        let delta = trend[trend.count - 1] - trend[trend.count - 2]
        let change = delta == 0 ? "与上次持平" : (delta > 0 ? "较上次增加 " : "较上次下降 ") + abs(delta).formatted(.number.precision(.fractionLength(0...4)))
        return VStack(alignment: .leading) {
            Text("最近 \(trend.count) 次 · " + change).font(.caption).foregroundColor(.secondary)
            RecordLine(values: trend, selected: trend.count - 1, color: color).frame(height: 54)
        }
    }
}

struct RecordTable: View {
    let rows: [RecordRow]
    let type: CustomRecordType?
    let open: (RecordRow) -> Void
    @State private var leading: CGFloat = 0

    private var fields: [RecordField]? {
        type?.fields.filter { field in field.active || rows.contains { $0.record.fields[field.id] != nil } }
    }

    var body: some View {
        let columns = fields
        return ScrollView([.horizontal, .vertical]) {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    ForEach(rows) { row in
                        Button { open(row) } label: {
                            line(row, columns: columns)
                        }.buttonStyle(.plain)
                    }
                } header: { line(nil, columns: columns) }
            }
            .background(GeometryReader { geometry in
                Color.clear.preference(key: RecordTableOffset.self, value: geometry.frame(in: .named("recordTable")).minX)
            })
        }
        .coordinateSpace(name: "recordTable")
        .onPreferenceChange(RecordTableOffset.self) { leading = max(0, -$0) }
        .background(Color(uiColor: .systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .padding(.vertical, 12)
    }

    private func line(_ row: RecordRow?, columns: [RecordField]?) -> some View {
        let background = Color(uiColor: row == nil ? .secondarySystemBackground : .systemBackground)
        return HStack(spacing: 0) {
            Group {
                if let row {
                    VStack(spacing: 2) {
                        Text(row.day.prefix(4) == todayLocalDateString().prefix(4) ? String(row.day.suffix(5)) : row.day)
                        Text(DateFormatters.localClockString(fromUtcIso: row.record.occurredAt)).foregroundColor(.secondary)
                    }.font(.caption.monospacedDigit())
                } else { Text("发生时间") }
            }.frame(width: 84, height: row == nil ? 48 : 70).background(background)
                .overlay(alignment: .trailing) { Divider() }.offset(x: leading).zIndex(1)
            Group {
                if let row { RecordBadge(type: row.type) } else { Text("类型") }
            }.frame(width: 110, alignment: .leading).padding(.leading, 10)
            if let columns {
                ForEach(columns) { field in
                    Text(row.map { $0.record.fields[field.id]?.displayText ?? "—" } ?? (field.displayName + " " + field.unit))
                        .frame(width: 112, alignment: .leading).padding(.horizontal, 6)
                }
            } else {
                Text(row.map(summary) ?? "字段").frame(width: 194, alignment: .leading).padding(.horizontal, 6)
            }
            Text(row.map(excerpt) ?? "正文 / 转写").frame(width: 218, alignment: .leading).padding(.horizontal, 8)
        }
        .font(.subheadline).lineLimit(2).background(background)
        .overlay(alignment: .bottom) { Divider() }.contentShape(Rectangle())
    }

    private func summary(_ row: RecordRow) -> String {
        let values = (row.type?.fields ?? []).compactMap { field in
            row.record.fields[field.id].map { field.displayName + " " + $0.displayText + field.unit }
        }
        return values.isEmpty ? "—" : values.joined(separator: " · ")
    }

    private func excerpt(_ row: RecordRow) -> String {
        if !row.record.contentMd.isEmpty { return String(row.record.contentMd.prefix(160)) }
        return row.media.compactMap(\.transcriptText).first ?? "—"
    }
}

private struct RecordTableOffset: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
