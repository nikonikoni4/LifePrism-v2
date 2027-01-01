import SwiftUI
import HabitsContext

enum HabitPanel: Identifiable {
    case create, manage, methods, history, detail(String)
    var id: String { String(describing: self) }
}

struct HabitsView: View {
    @ObservedObject var store: AppStore
    @StateObject private var model: HabitViewModel
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    init(store: AppStore) {
        self.store = store
        _model = StateObject(wrappedValue: HabitViewModel(store: store))
    }
    @Environment(\.dismiss) private var dismiss
    @State private var panel: HabitPanel?
    @State private var expanded = false
    @State private var extra = false
    @State private var last: String?
    private var p: LifePrismPalette { store.palette }
    private var style: HabitStyle { HabitStyle(p: p) }
    private var accent: Color { style.accent }
    private var checked: [HabitItem] { model.planned.filter(\.done) }

    var body: some View {
        VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.left").frame(width: 44, height: 44).contentShape(Rectangle())
                    }.accessibilityLabel("返回")
                    Text("习惯").font(.title2.bold())
                    Spacer()
                    more
                    if !model.cards.isEmpty {
                        Button { panel = .create } label: {
                            Image(systemName: "plus").font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(p.diaryCanvas).frame(width: 33, height: 33)
                                .background(accent, in: Circle()).frame(width: 46, height: 46)
                                .contentShape(Rectangle())
                        }.accessibilityLabel("新建习惯")
                    }
                }.padding(.horizontal, 9).padding(.vertical, 2)
                Divider().overlay(p.diaryBorder)

            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    if let error = model.failure {
                        Button(error + " · 刷新") { Task { await model.load() } }
                            .foregroundColor(p.danger).padding()
                    }
                    if model.board == nil {
                        if model.failure == nil { ProgressView().frame(maxWidth: .infinity) }
                    } else if model.cards.isEmpty {
                        VStack(spacing: 18) {
                            Image(systemName: "leaf").font(.largeTitle).foregroundColor(accent)
                            Text("从一个小习惯开始").font(.headline)
                            style.primary("新建习惯") { panel = .create }.frame(maxWidth: 220)
                        }.frame(maxWidth: .infinity).padding(.top, textSize.isAccessibilitySize ? 44 : 108)
                    } else {
                        ForEach(model.pending) { h in
                            Button { panel = .detail(h.id) } label: {
                                Label(h.name + (h.canBackfill ? " · 补签或同级重开" : " · 同级重开"), systemImage: "flag")
                                    .font(.subheadline).foregroundColor(p.diaryAccent).frame(minHeight: 44)
                            }
                        }
                        HabitDayHeading(style: style, day: model.board?.label(0) ?? "", hits: checked.count, count: model.planned.count)
                        ForEach(model.chains) { chain in
                            HabitCue(style: style, model: model, chain: chain) { panel = .methods }
                        }
                        ForEach(model.planned.filter { !$0.done }) { card in tile(card) }
                        if !checked.isEmpty {
                            DisclosureGroup(isExpanded: $expanded) {
                                ForEach(checked) { card in tile(card).padding(.top, 10) }
                            } label: {
                                Text("已完成 · \(checked.count)").font(.headline).frame(minHeight: 44)
                            }
                        }
                        let others = model.active.filter { !$0.due(0) }
                        if !others.isEmpty {
                            DisclosureGroup(isExpanded: $extra) {
                                ForEach(others) { card in tile(card).padding(.top, 10) }
                            } label: {
                                Text("今日未安排 · \(others.count)").font(.headline).frame(minHeight: 44)
                            }
                        }
                        if model.cards.allSatisfy(\.paused) { Button("管理已暂停的习惯") { panel = .manage } }
                        heatmap
                    }
                }.padding(.horizontal, 16).padding(.bottom, 90)
            }
        }
        .foregroundColor(p.diaryInk)
        .background(p.diaryCanvas.ignoresSafeArea())
        .overlay(alignment: .bottom) {
            if let last, let h = model.cards.first(where: { $0.id == last && $0.done }) {
                HStack(spacing: 12) {
                    Text("已打卡 · \(h.name)").lineLimit(2)
                    Spacer(minLength: 0)
                    Button {
                        model.toggle(last)
                        self.last = nil
                    } label: {
                        Text("撤销").bold().frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }.layoutPriority(1)
                }
                .padding(.horizontal)
                .padding(.vertical, 4)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                .padding()
                .task(id: last) {
                    let seconds = voiceOver || textSize.isAccessibilitySize ? 15 : 7
                    try? await Task.sleep(for: .seconds(seconds))
                    if !Task.isCancelled { self.last = nil }
                }
            }
        }
        .tint(accent)
        .customBackNavigation(panel == nil ? .pop : .blocked)
        .disabled(model.busy)
        .task(id: store.dataVersion) { if panel == nil { await model.load() } }
        .onChange(of: phase) { new in
            if new == .active && panel == nil { Task { await model.load() } }
        }
        .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { _ in
            if phase == .active && panel == nil { Task { await model.load() } }
        }
        .sheet(item: $panel, onDismiss: { Task { await model.load() } }) { item in
            HabitPaperSheet(model: model, style: style, item: item)
        }
    }

    private var more: some View {
        Menu {
            Button { panel = .manage } label: { Label("习惯管理", systemImage: "slider.horizontal.3") }
            Button { panel = .methods } label: { Label("方法与链条", systemImage: "link") }
        } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle()) }
        .accessibilityLabel("更多")
    }

    private func tile(_ h: HabitItem) -> some View {
        HabitPaperTile(style: style, h: h, show: { panel = .detail(h.id) }) {
            model.toggle(h.id) { last = h.done ? nil : h.id }
        }
    }

    private var heatmap: some View {
        Button { panel = .history } label: {
            VStack(spacing: 12) {
                HStack {
                    Text("近 12 周打卡").font(.headline)
                    Spacer()
                    Image(systemName: "arrow.up.right").foregroundColor(p.diaryMute)
                }
                HStack(spacing: 5) {
                    ForEach(0..<12, id: \.self) { w in
                        VStack(spacing: 5) {
                            ForEach(0..<7, id: \.self) { day in
                                let offset = w * 7 + day - 83
                                let n = model.board?.heat[offset] ?? 0
                                RoundedRectangle(cornerRadius: 3).fill(accent.opacity(n == 0 ? 0.09 : min(1,Double(n)*0.20+0.15))).frame(height: 12)
                            }
                        }
                    }
                }.accessibilityHidden(true)
            }.padding(.vertical, 10)
        }.buttonStyle(.plain)
    }
}
