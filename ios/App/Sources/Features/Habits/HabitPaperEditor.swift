import HabitsContext
import SwiftUI

struct HabitPaperEditor: View {
    @ObservedObject var model: HabitViewModel
    let style: HabitStyle
    @State var draft: HabitItem
    var nested = false
    @State private var confirm = false
    @State private var initial: HabitItem?

    private var hasChanges: Bool {
        guard let initial else { return false }
        return draft.name != initial.name || draft.icon != initial.icon ||
            draft.minimum != initial.minimum || draft.frequency != initial.frequency ||
            draft.custom != initial.custom || draft.level != initial.level || draft.paused != initial.paused
    }
    @Environment(\.dismiss) private var dismiss

    private var original: HabitItem? { model.cards.first { $0.id == draft.id } }
    private var restart: Bool {
        guard let original else { return false }
        return draft.level != original.level || draft.days != original.days
    }
    private var valid: Bool {
        !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && draft.total > 0 && draft.name.unicodeScalars.count <= 80 && draft.minimum.unicodeScalars.count <= 200
    }

    var body: some View {
        HabitPaperFrame(style: style, title: original == nil ? "新建习惯" : "编辑习惯", nested: nested, hasChanges: hasChanges) {
            ScrollView {
                VStack(alignment: .leading, spacing: 21) {
                    VStack(alignment: .leading, spacing: 9) {
                        style.section("习惯名称")
                        HStack(spacing: 9) {
                            style.icon(draft.symbol, size: 35)
                            TextField("例如，晚饭后散步", text: $draft.name).submitLabel(.done)
                                .accessibilityIdentifier("habit.name")
                        }.habitInput(style)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 40), spacing: 4)], spacing: 6) {
                            ForEach(HabitStyle.symbols, id: \.self) { symbol in
                                let selected = draft.symbol == symbol
                                Button { draft.symbol = symbol } label: {
                                    style.icon(symbol, size: 36)
                                        .overlay(RoundedRectangle(cornerRadius: 11).stroke(selected ? style.accent : Color.clear, lineWidth: 1.6))
                                        .frame(minWidth: 42, minHeight: 44)
                                }.accessibilityLabel(iconName(symbol))
                                    .accessibilityAddTraits(selected ? .isSelected : [])
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        style.section("频率")
                        HStack(spacing: 6) {
                            ForEach(["每天", "工作日", "周末", "自定义"], id: \.self) { title in
                                option(title, selected: draft.frequency == title) { draft.frequency = title }
                            }
                        }
                        if draft.frequency == "自定义" {
                            HStack(spacing: 2) {
                                ForEach(1...7, id: \.self) { day in
                                    option(HabitItem.weekdays[day - 1], selected: draft.custom.contains(day)) {
                                        if !draft.custom.insert(day).inserted { draft.custom.remove(day) }
                                    }
                                }
                            }
                        }
                    }
                    levelChoices
                    VStack(alignment: .leading, spacing: 10) {
                        style.section("最小行动 · 可选")
                        TextField("例如，先读一段", text: $draft.minimum, axis: .vertical)
                            .lineLimit(1...3).habitInput(style)
                    }
                    if draft.name.unicodeScalars.count > 80 || draft.minimum.unicodeScalars.count > 200 {
                        Text("名称最多 80 字，最小行动最多 200 字").foregroundColor(style.p.danger)
                    }
                    if original != nil {
                        Toggle("暂停习惯", isOn: $draft.paused).font(.body)
                    }
                }.padding(18)
            }.scrollDismissesKeyboard(.interactively)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    style.primary(original == nil ? "创建习惯" : "保存修改", enabled: valid) {
                        if restart { confirm = true } else { save() }
                    }.padding(.horizontal, 18).padding(.vertical, 10).background(style.p.diaryCanvas)
                }
        }
        .onAppear { if initial == nil { initial = draft } }
        .alert("重新开始本轮挑战？", isPresented: $confirm) {
            Button("重新开始") { save() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("原进度 \(original?.hits.count ?? 0) / \(original?.total ?? 0)。新一轮共 \(draft.total) 次，\(draft.goal) 次达标。今天的打卡会保留。")
        }
    }

    private var levelChoices: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                style.section(original == nil ? "起始等级" : "挑战等级")
                Spacer()
                Text("Lv.\(draft.level) · \(HabitItem.levels[draft.level])")
                    .font(.subheadline.weight(.medium)).foregroundColor(style.accent)
            }
            HStack(spacing: 6) {
                ForEach(0..<5, id: \.self) { i in
                    option("Lv.\(i)", selected: i == draft.level) { draft.level = i }
                }
            }
            HStack(spacing: 6) {
                Image(systemName: "flag")
                if draft.total > 0 {
                    Text("\(draft.weeks) 周 · \(draft.total) 次")
                    Spacer(minLength: 3)
                    Text("\(draft.goal) 次达标").fontWeight(.semibold)
                } else { Text("请至少选择一天") }
            }.font(.subheadline.monospacedDigit()).foregroundColor(draft.total > 0 ? style.accent : style.p.danger)
                .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                .background(style.leaf, in: RoundedRectangle(cornerRadius: 11))
        }
    }

    private func option(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).font(.system(size: 14, weight: selected ? .semibold : .regular))
                .foregroundColor(selected ? style.p.diaryCanvas : style.p.diaryInk)
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(selected ? style.accent : style.p.diarySurfaceMuted, in: Capsule())
                .overlay(Capsule().stroke(selected ? Color.clear : style.p.diaryBorder, lineWidth: 0.7))
                .frame(minHeight: 44).contentShape(Rectangle())
        }.accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func iconName(_ symbol: String) -> String {
        let names = ["生长", "阅读", "饮水", "冥想", "拉伸", "步行", "阳光"]
        return names[HabitStyle.symbols.firstIndex(of: symbol) ?? 0]
    }
    private func save() {
        model.perform(.save(draft, confirmed: restart)) { dismiss() }
    }
}

extension View {
    func habitInput(_ style: HabitStyle) -> some View {
        self.padding(.horizontal, 12).padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .background(style.p.diarySurface, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(style.p.diaryBorder, lineWidth: 0.8))
    }
}
