import LifePrismBootstrap
import RecordsContext
import SwiftUI

struct RecordLine: View {
    let values: [Double]
    let selected: Int
    let color: Color

    var body: some View {
        Canvas { context, size in
            guard let low = values.min(), let high = values.max() else { return }
            let span = high - low
            var path = Path()
            for (index, value) in values.enumerated() {
                let x = values.count == 1 ? 0.5 : CGFloat(index) / CGFloat(values.count - 1)
                let ratio = span > 0 && span.isFinite ? (high - value) / span : 0.5
                let point = CGPoint(x: 6 + (size.width - 12) * x, y: 6 + (size.height - 12) * CGFloat(ratio))
                if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
                if index == selected || values.count <= 48 {
                    let r: CGFloat = index == selected ? 5 : 2.5
                    context.fill(Path(ellipseIn: CGRect(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2)),
                                 with: .color(color))
                }
            }
            context.stroke(path, with: .color(color), lineWidth: 1.8)
        }
    }
}

struct RecordTrends: View {
    let rows: [RecordRow]
    let types: [CustomRecordType]
    @State private var typeID = ""
    @State private var key = ""
    @State private var mode = RecordAggregation.points

    var body: some View {
        let choices = types.filter { $0.fields.contains { $0.kind != .text } }
        ScrollView {
            if let type = choices.first(where: { $0.id == typeID }) ?? choices.first {
                let fields = type.fields.filter { $0.kind != .text }
                if let field = fields.first(where: { $0.id == key }) ?? fields.first {
                    VStack(spacing: 18) {
                        HStack(spacing: 4) {
                            Picker("统计类型", selection: Binding(get: { type.id }, set: { typeID = $0; key = "" })) {
                                ForEach(choices) { Text($0.name).tag($0.id) }
                            }
                            Picker("统计字段", selection: Binding(get: { field.id }, set: { key = $0 })) {
                                ForEach(fields) { Text($0.displayName + " " + $0.unit).tag($0.id) }
                            }
                            Picker("聚合方式", selection: $mode) {
                                ForEach(RecordAggregation.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                            }
                        }
                        .pickerStyle(.menu).font(.subheadline).lineLimit(1).minimumScaleFactor(0.7)
                        let points = series(type, field)
                        if points.isEmpty {
                            Text("当前筛选范围内没有这个字段的数值。").foregroundColor(.secondary).padding(.vertical, 44)
                        } else {
                            TrendPlot(points: points, unit: field.unit, color: Color(lpHex: type.color), showTime: mode == .points)
                                .id(type.id + "/" + field.id + "/" + mode.rawValue)
                        }
                    }
                    .padding(12).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                    .padding(.vertical, 16)
                }
            } else {
                Label("此类型没有数值字段，可切换类型或在 Windows 上配置。", systemImage: "chart.xyaxis.line")
                    .foregroundColor(.secondary).padding(.top, 64)
            }
        }
    }

    private func series(_ type: CustomRecordType, _ field: RecordField) -> [RecordPoint] {
        let samples: [RecordPoint] = rows.compactMap { row in
            guard row.record.typeId == type.id, let value = row.record.fields[field.id]?.numericValue else { return nil }
            return RecordPoint(date: row.date, value: value)
        }
        return RecordPoint.series(samples, mode: mode)
    }
}

private struct TrendPlot: View {
    let points: [RecordPoint]
    let unit: String
    let color: Color
    let showTime: Bool
    @State private var index: Int?

    private func format(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...4)))
    }

    var body: some View {
        let values = points.map(\.value)
        let low = values.min() ?? 0
        let high = values.max() ?? 0
        let selected = min(index ?? (points.count - 1), points.count - 1)
        let point = points[selected]
        VStack(spacing: 14) {
            HStack {
                Text(point.date.formatted(date: .numeric, time: showTime ? .shortened : .omitted))
                Spacer()
                Text(format(point.value) + " " + unit).font(.title3).foregroundColor(color)
            }
            HStack(spacing: 6) {
                VStack(alignment: .trailing) {
                    if high != low { Text(format(high)) }
                    Spacer()
                    Text(format(high / 2 + low / 2))
                    Spacer()
                    if high != low { Text(format(low)) }
                }.frame(maxWidth: 66, alignment: .trailing)
                GeometryReader { proxy in
                    ZStack {
                        VStack(spacing: 0) {
                            ForEach(0..<5, id: \.self) { n in
                                Divider()
                                if n < 4 { Spacer() }
                            }
                        }.padding(.vertical, 6)
                        RecordLine(values: values, selected: selected, color: color)
                    }
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                        let x = (drag.location.x - 6) / max(1, proxy.size.width - 12)
                        index = Int((max(0, min(1, x)) * CGFloat(points.count - 1)).rounded())
                    })
                }
            }.frame(height: 196).lineLimit(1).minimumScaleFactor(0.65)
            HStack {
                Text(points[0].date.formatted(date: .numeric, time: .omitted))
                Spacer()
                if points.count > 1 { Text(points[points.count - 1].date.formatted(date: .numeric, time: .omitted)) }
            }
            Divider()
            Text("\(points.count) 个数据点 · 最低 \(format(low)) \(unit) · 最高 \(format(high)) \(unit)")
        }.font(.caption).foregroundColor(.secondary)
    }
}
