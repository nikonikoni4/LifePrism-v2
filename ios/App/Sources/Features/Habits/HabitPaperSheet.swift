import HabitsContext
import SwiftUI

struct HabitPaperSheet: View {
    @ObservedObject var model: HabitViewModel
    let style: HabitStyle
    let item: HabitPanel

    var body: some View {
        NavigationStack {
            switch item {
            case .create: HabitPaperEditor(model: model, style: style, draft: HabitItem())
            case .manage: HabitPaperManager(model: model, style: style)
            case .methods: HabitPaperMethods(model: model, style: style)
            case .history: history
            case .detail(let id): detail(id)
            }
        }
        .tint(style.accent)
        .preferredColorScheme(style.p.colorScheme)
        .presentationDragIndicator(.visible)
        .disabled(model.busy)
        .safeAreaInset(edge: .top) {
            if let message = model.failure {
                Text(message).font(.subheadline).foregroundColor(style.p.danger)
                    .padding().frame(maxWidth: .infinity).background(style.p.diaryCanvas)
            }
        }
    }

    @ViewBuilder private func detail(_ id: String) -> some View {
        if let h = model.cards.first(where: { $0.id == id }) {
            HabitPaperFrame(style: style, title: "习惯详情") {
                ScrollView {
                    VStack(alignment: .leading, spacing: 21) {
                        HStack(spacing: 11) {
                            style.icon(h.symbol, size: 43)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(h.name).font(.system(size: 21, weight: .semibold, design: .serif))
                                Text("\(h.schedule) · Lv.\(h.level) \(HabitItem.levels[h.level])")
                                    .font(.subheadline).foregroundColor(style.p.diaryMute)
                            }
                            Spacer()
                            NavigationLink {
                                HabitPaperEditor(model: model, style: style, draft: h, nested: true)
                            } label: {
                                Text("编辑").foregroundColor(style.accent).frame(minWidth: 44, minHeight: 44)
                            }
                        }
                        if !h.cue.isEmpty { Label(h.cue, systemImage: "clock").font(.subheadline) }
                        if !h.motivation.isEmpty { Text(h.motivation).font(.subheadline).foregroundColor(style.p.diaryMute) }
                        if !h.minimum.isEmpty {
                            Label(h.minimum, systemImage: "leaf").foregroundColor(style.accent).font(.subheadline)
                        }
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text("本轮挑战").font(.headline)
                                Spacer()
                                Label("连续 \(h.streak) 次", systemImage: "flame.fill")
                                    .font(.subheadline).foregroundColor(style.fire)
                            }
                            HStack(alignment: .firstTextBaseline) {
                                Text("\(h.hits.count) / \(h.total)").font(.title2.bold().monospacedDigit())
                                Spacer()
                                Text(h.hits.count >= h.goal ? "已达标" : "\(h.goal) 次达标")
                                    .foregroundColor(style.accent).font(.subheadline)
                            }
                            style.progress(h)
                        }.padding(16).background(style.p.diarySurface, in: RoundedRectangle(cornerRadius: 16))
                        if h.pending {
                            style.primary("同级重开") { model.perform(.restart(id)) }
                        }
                        recent(h)
                        if h.age >= 7 {
                            DisclosureGroup("更早的打卡") {
                                ForEach(7...h.age, id: \.self) { i in
                                    HStack {
                                        Text(day(-i))
                                        Spacer()
                                        Text(h.hits.contains(-i) ? "已打卡" : "未打卡")
                                    }.font(.subheadline).foregroundColor(style.p.diaryMute).padding(.vertical, 7)
                                }
                            }
                        }
                    }.padding(18)
                }
            }
        }
    }

    private func recent(_ h: HabitItem) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(h.paused ? "已暂停" : "本轮 · 最近 7 天").font(.headline).padding(.bottom, 6)
            ForEach(0...min(6,h.age), id: \.self) { i in
                let hit = h.hits.contains(-i)
                HStack {
                    Text(i == 0 ? "今天" : day(-i)).font(.subheadline)
                    Spacer()
                    if (i == 0 && h.active) || h.eligible(-i) {
                        Button { model.toggle(h.id, -i) } label: {
                            HStack(spacing: 5) {
                                Image(systemName: hit ? "checkmark.circle.fill" : "plus.circle")
                                Text(hit ? "已打卡 · 撤销" : (i == 0 ? "打卡" : "补签"))
                            }.font(.subheadline).frame(minHeight: 44)
                                .foregroundColor(hit ? style.p.diaryMute : style.accent)
                        }
                    } else { Text(hit ? "已打卡" : "未打卡").foregroundColor(style.p.diaryMute).frame(minHeight: 44) }
                }
                Divider().overlay(style.p.diaryBorder)
            }
        }
    }

    private func day(_ offset: Int) -> String {
        model.board?.label(offset) ?? ""
    }

    private var history: some View {
        HabitPaperFrame(style: style, title: "近四周") {
            ScrollView {
                VStack(alignment: .leading, spacing: 25) {
                    Text("计划完成率").font(.system(size: 22, weight: .semibold, design: .serif))
                    if let board = model.board {
                        ForEach(0..<4, id: \.self) { index in
                            let week = board.week(index)
                            VStack(spacing: 11) {
                                HStack {
                                    Text(board.label(week.start, weekday: false) + " – " + board.label(week.end, weekday: false))
                                    Spacer()
                                    Text(week.rate.map { "\($0)%" } ?? "无计划").foregroundColor(style.accent)
                                }.font(.subheadline.monospacedDigit())
                                ProgressView(value: Double(week.rate ?? 0), total: 100)
                            }
                        }
                    }
                }.padding(18)
            }
        }
    }
}

struct HabitPaperFrame<Content: View>: View {
    let style: HabitStyle
    let title: String
    var nested = false
    var hasChanges = false
    @State private var confirmClose = false
    @ViewBuilder let content: () -> Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if !nested { Spacer().frame(width: 44) }
                if nested { close }
                Text(title).font(.headline).frame(maxWidth: .infinity)
                if !nested { close }
                if nested { Spacer().frame(width: 44) }
            }.padding(.horizontal, 9).padding(.top, 12).padding(.bottom, 2)
            Divider().overlay(style.p.diaryBorder)
            content().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }.foregroundColor(style.p.diaryInk).buttonStyle(.plain)
            .background(style.p.diaryCanvas.ignoresSafeArea())
            .customBackNavigation(hasChanges ? .handle(requestClose) : .pop)
            .interactiveDismissDisabled(hasChanges)
            .confirmDiscard($confirmClose) { dismiss() }
    }

    private func requestClose() {
        if hasChanges { confirmClose = true } else { dismiss() }
    }

    private var close: some View {
        Button(action: requestClose) {
            Image(systemName: nested ? "chevron.left" : "xmark").frame(width: 44, height: 44)
        }.accessibilityLabel(nested ? "返回" : "关闭")
    }
}
