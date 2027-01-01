import HabitsContext
import SwiftUI

struct HabitPaperManager: View {
    @ObservedObject var model: HabitViewModel
    let style: HabitStyle
    @State private var deleting: HabitItem?
    @State private var editing: HabitItem?

    var body: some View {
        HabitPaperFrame(style: style, title: "习惯管理") {
            List {
                ForEach([false, true], id: \.self) { paused in
                    let cards = model.cards.filter { $0.paused == paused }
                    if !cards.isEmpty {
                        HStack {
                            style.section(paused ? "已暂停" : "进行中")
                            Text("\(cards.count)").font(.caption).foregroundColor(style.p.diaryMute)
                        }.padding(.top, 8).listRowSeparator(.hidden).listRowBackground(Color.clear)
                        ForEach(cards) { h in
                            HStack(spacing: 10) {
                                Button { editing = h } label: {
                                    HStack(spacing: 11) {
                                        style.icon(h.symbol)
                                        VStack(alignment: .leading, spacing: 5) {
                                            Text(h.name).font(.body.weight(.medium))
                                            Text("\(h.schedule) · Lv.\(h.level) · 本轮 \(h.hits.count)/\(h.total)")
                                                .font(.caption).foregroundColor(style.p.diaryMute)
                                        }
                                        Spacer(minLength: 0)
                                    }.contentShape(Rectangle())
                                }
                                Menu {
                                    Button("编辑") { editing = h }
                                    Button(paused ? "恢复" : "暂停") { togglePause(h) }
                                    Button("删除", role: .destructive) { deleting = h }
                                } label: {
                                    Image(systemName: "ellipsis").frame(width: 44, height: 44)
                                }.accessibilityLabel("管理" + h.name)
                            }.padding(.vertical, 3)
                                .listRowBackground(Color.clear).listRowSeparatorTint(style.p.diaryBorder)
                                .swipeActions(allowsFullSwipe: false) {
                                    Button("删除", role: .destructive) { deleting = h }.tint(.red)
                                    Button(paused ? "恢复" : "暂停") { togglePause(h) }.tint(.orange)
                                }
                        }
                    }
                }
            }.listStyle(.plain).scrollContentBackground(.hidden)
                .safeAreaInset(edge: .bottom) {
                    style.primary("新建习惯") { editing = HabitItem() }
                        .padding(.horizontal, 18).padding(.vertical, 10).background(style.p.diaryCanvas)
                }
                .navigationDestination(isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
                    if let editing {
                        HabitPaperEditor(model: model, style: style, draft: editing, nested: true)
                    }
                }
        }.alert("删除「\(deleting?.name ?? "")」？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { h in
            Button("删除", role: .destructive) { model.perform(.delete(h.id)) }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("打卡记录会一并删除，只有这一项的链条也会移除。") }
    }
    private func togglePause(_ h: HabitItem) {
        model.perform(.pause(h.id, !h.paused))
    }
}

struct HabitPaperMethods: View {
    @ObservedObject var model: HabitViewModel
    let style: HabitStyle
    @State private var removing: HabitChain?
    @State private var editing: HabitChain?

    var body: some View {
        HabitPaperFrame(style: style, title: "方法与链条") {
            ScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    Text("我的链条").font(.system(size: 22, weight: .semibold, design: .serif))
                    if model.chains.isEmpty {
                        Text("选一件每天都会做的事，接上一个想养成的习惯。")
                            .font(.subheadline).foregroundColor(style.p.diaryMute)
                    }
                    ForEach(model.chains) { chain in
                        VStack(spacing: 0) {
                            HStack {
                                Label(chain.anchor, systemImage: "link").font(.headline).foregroundColor(style.accent)
                                Spacer()
                                Button("编辑") { editing = chain }.foregroundColor(style.accent).frame(minHeight: 44)
                                Menu {
                                    Button("删除链条", role: .destructive) { removing = chain }
                                } label: { Image(systemName: "ellipsis").frame(width: 40, height: 44) }
                                    .accessibilityLabel("管理链条")
                            }
                            Divider().overlay(style.p.diaryBorder)
                            ForEach(chain.steps, id: \.self) { id in
                                if let h = model.cards.first(where: { $0.id == id }) {
                                    HStack(spacing: 10) {
                                        style.icon(h.symbol, size: 31)
                                        Text(h.name).font(.subheadline.weight(.medium))
                                        Spacer()
                                        Text(h.paused ? "已暂停" : h.pending ? "待处理" : !h.due(0) ? "今日休息" : h.done ? "已打卡" : "待完成")
                                            .foregroundColor(h.done ? style.accent : style.p.diaryMute).font(.caption)
                                    }.padding(.vertical, 7)
                                }
                            }
                        }.padding(.horizontal, 14).padding(.vertical, 7)
                            .background(style.p.diarySurface, in: RoundedRectangle(cornerRadius: 15))
                            .overlay(RoundedRectangle(cornerRadius: 15).stroke(style.p.diaryBorder))
                    }
                    style.primary("新建链条") { editing = HabitChain() }
                    style.section("养成方法").padding(.top, 10)
                    lesson("习惯堆叠", "先找一个稳定的时机。比如刷完牙，就喝一杯水。等它变得自然，再接上静坐。")
                    Divider().overlay(style.p.diaryBorder)
                    lesson("最小行动", "把起点缩小到忙碌时也能做到。想阅读十分钟，可以先翻开书读一段。")
                }.padding(18)
            }.navigationDestination(isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
                if let editing { HabitPaperChain(model: model, style: style, draft: editing) }
            }
        }.alert("删除链条？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { chain in
            Button("删除", role: .destructive) { model.perform(.removeChain(chain.id)) }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("习惯和打卡记录都会保留。") }
    }

    private func lesson(_ title: String, _ body: String) -> some View {
        DisclosureGroup {
            Text(body).font(.body).foregroundColor(style.p.diaryMute).lineSpacing(5).padding(.vertical, 10)
        } label: { Text(title).font(.headline).frame(minHeight: 36) }
    }
}

private struct HabitPaperChain: View {
    @ObservedObject var model: HabitViewModel
    let style: HabitStyle
    @State var draft: HabitChain
    @State private var initial: HabitChain?
    private var hasChanges: Bool {
        guard let initial else { return false }
        return draft.anchor != initial.anchor || draft.steps != initial.steps
    }
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HabitPaperFrame(style: style, title: "习惯链条", nested: true, hasChanges: hasChanges) {
            List {
                VStack(alignment: .leading, spacing: 9) {
                    style.section("日常锚点")
                    TextField("例如，刷完牙后", text: $draft.anchor).habitInput(style)
                    style.section("依次完成").padding(.top, 12)
                }.padding(.top, 10).listRowBackground(Color.clear).listRowSeparator(.hidden)
                ForEach(draft.steps, id: \.self) { id in
                    if let h = model.cards.first(where: { $0.id == id }) {
                        HStack(spacing: 10) {
                            style.icon(h.symbol, size: 32)
                            Text(h.name)
                            Spacer()
                            Button { draft.steps.removeAll { $0 == id } } label: {
                                Image(systemName: "minus.circle").foregroundColor(style.p.diaryMute)
                                    .frame(width: 44, height: 44)
                            }.accessibilityLabel("移除" + h.name)
                        }.listRowBackground(style.p.diarySurface).listRowSeparatorTint(style.p.diaryBorder)
                    }
                }.onMove { draft.steps.move(fromOffsets: $0, toOffset: $1) }
                let available = model.active.filter { !draft.steps.contains($0.id) }
                if !available.isEmpty {
                    style.section("添加习惯").padding(.top, 16).listRowBackground(Color.clear).listRowSeparator(.hidden)
                    ForEach(available) { h in
                        Button { draft.steps.append(h.id) } label: {
                            HStack(spacing: 10) {
                                style.icon(h.symbol, size: 32)
                                Text(h.name)
                                Spacer()
                                Image(systemName: "plus.circle").foregroundColor(style.accent)
                            }.frame(minHeight: 44).contentShape(Rectangle())
                        }.listRowBackground(Color.clear).listRowSeparatorTint(style.p.diaryBorder)
                    }
                } else if model.active.isEmpty {
                    Text("先新建或恢复一个习惯").listRowBackground(Color.clear)
                }
            }.listStyle(.plain).scrollContentBackground(.hidden).environment(\.editMode, .constant(.active))
                .safeAreaInset(edge: .bottom) {
                    style.primary("保存链条", enabled: !draft.steps.isEmpty && !draft.anchor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                        model.perform(.chain(draft)) { dismiss() }
                    }.padding(.horizontal, 18).padding(.vertical, 10).background(style.p.diaryCanvas)
                }
        }
        .onAppear { if initial == nil { initial = draft } }
    }
}
