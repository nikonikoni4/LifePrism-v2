import RecordsContext
import SwiftUI

struct RecordEditorFields: View {
    let layout: RecordInputLayout
    let palette: LifePrismPalette
    @Binding var values: [String: String]
    @Binding var expanded: Bool
    let focus: FocusState<String?>.Binding
    let focusBody: () -> Void
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        VStack(spacing: 0) {
            rows(layout.primary)
            if !layout.additional.isEmpty {
                HStack {
                    Text("已填 \(layout.filledCount(values)) / \(layout.fields.count)")
                        .font(.caption).foregroundColor(palette.diaryMute)
                    Spacer()
                    Button {
                        dismissKeyboard()
                        expanded.toggle()
                    } label: {
                        HStack(spacing: 5) {
                            Text(expanded ? "收起字段" : "展开全部字段")
                            Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption)
                        }.font(.subheadline).frame(minHeight: 44).contentShape(Rectangle())
                    }.foregroundColor(palette.diaryAccent)
                }
                if expanded {
                    Divider().padding(.bottom, 12)
                    rows(layout.additional)
                }
            }
            Divider().padding(.top, expanded || layout.additional.isEmpty ? 10 : 0)
        }
    }

    private func rows(_ groups: [[RecordField]]) -> some View {
        let lines = size.isAccessibilitySize ? groups.flatMap { $0.map { [$0] } } : groups
        return ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
            if index > 0 { Divider().padding(.vertical, 12) }
            HStack(alignment: .top, spacing: 10) {
                ForEach(line) { field in
                    if field.id != line.first?.id { Divider() }
                    input(field, multiline: line.count == 1 && field.kind == .text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(width: line.count == 2 && field.kind != .text &&
                               line.contains(where: { $0.kind == .text }) ? 106 : nil)
                        .id(field.id)
                }
            }.fixedSize(horizontal: false, vertical: true)
        }
    }

    private func input(_ field: RecordField, multiline: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(field.displayName + (field.active ? "" : "（已停用）"))
                .font(.footnote).foregroundColor(palette.diaryMute)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if field.active {
                    TextField(field.kind == .text ? "选填" : "—",
                              text: Binding(get: { values[field.id] ?? "" }, set: { values[field.id] = $0 }),
                              axis: multiline ? .vertical : .horizontal)
                        .textFieldStyle(.plain)
                        .keyboardType(field.kind == .text ? .default : .numbersAndPunctuation)
                        .focused(focus, equals: field.id)
                        .submitLabel(multiline ? .return : .next)
                        .onSubmit { if !multiline { advance(after: field) } }
                        .accessibilityLabel(field.displayName)
                } else {
                    Text(values[field.id] ?? "—").textSelection(.enabled)
                }
                if !field.unit.isEmpty {
                    Text(field.unit).font(.footnote).foregroundColor(palette.diaryMute).layoutPriority(1)
                }
            }
            .font(.system(field.kind == .text ? .body : .title2, design: .serif))
            .frame(minHeight: 34, alignment: .leading)
        }
        .foregroundColor(palette.diaryInk)
        .contentShape(Rectangle())
        .onTapGesture { if field.active { focus.wrappedValue = field.id } }
    }

    private func advance(after field: RecordField) {
        let visible = layout.primary + (expanded ? layout.additional : [])
        let following = visible.joined().drop(while: { $0.id != field.id }).dropFirst()
        if let next = following.first(where: { $0.active }) {
            focus.wrappedValue = next.id
        } else {
            focusBody()
        }
    }
}
