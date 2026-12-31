import HabitsContext
import SwiftUI

struct HabitStyle {
    let p: LifePrismPalette
    var dark: Bool { p.phase == .night }
    var accent: Color { Color(lpHex: dark ? "#99CDB4" : "#3E6757") }
    var button: Color { Color(lpHex: dark ? "#A8D5BA" : "#2D3933") }
    var leaf: Color { Color(lpHex: dark ? "#26302A" : "#E4ECE4") }
    var fire: Color { Color(lpHex: dark ? "#FFB478" : "#BA571F") }

    static let symbols = ["leaf.fill", "book.fill", "drop.fill", "figure.mind.and.body",
                          "figure.flexibility", "figure.walk", "sun.max.fill"]
    func color(_ symbol: String) -> Color {
        let colors = dark
            ? ["#91CBA3", "#A7BFFA", "#91CBEE", "#C8ADF3", "#F3BA85", "#82D0BF", "#F7C05E"]
            : ["#537847", "#496DA5", "#297C9E", "#795D9D", "#A76537", "#307D70", "#99650D"]
        return Color(lpHex: colors[Self.symbols.firstIndex(of: symbol) ?? 0])
    }
    func icon(_ symbol: String, size: CGFloat = 37) -> some View {
        Image(systemName: symbol).font(.system(size: size * 0.48, weight: .medium))
            .foregroundColor(color(symbol)).frame(width: size, height: size)
            .background(color(symbol).opacity(dark ? 0.22 : 0.11), in: RoundedRectangle(cornerRadius: size * 0.30))
    }
    func section(_ title: String) -> some View {
        Text(title).font(.system(size: 14, weight: .medium)).foregroundColor(p.diaryMute)
    }
    func primary(_ label: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).font(.headline).foregroundColor(enabled ? p.diaryCanvas : p.diaryMute)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(enabled ? button : p.diaryBorder, in: RoundedRectangle(cornerRadius: 14))
        }.disabled(!enabled)
    }
    func progress(_ h: HabitItem) -> some View {
        let total = CGFloat(max(1, h.total))
        return GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(p.diaryBorder).frame(height: 5)
                Capsule().fill(accent).frame(width: proxy.size.width * min(1, CGFloat(h.hits.count) / total), height: 5)
                Capsule().fill(p.diaryInk).frame(width: 2, height: 10)
                    .offset(x: max(0, proxy.size.width - 2) * CGFloat(h.goal) / total)
            }
        }.frame(height: 10).accessibilityHidden(true)
    }
    func level(_ h: HabitItem) -> some View {
        Text("Lv.\(h.level)").font(.system(size: 11, weight: .semibold))
            .foregroundColor(accent).padding(.horizontal, 6).padding(.vertical, 3)
            .background(leaf, in: RoundedRectangle(cornerRadius: 6)).fixedSize()
    }
}

struct HabitDayHeading: View {
    @Environment(\.dynamicTypeSize) private var textSize
    let style: HabitStyle
    let day: String
    let hits: Int
    let count: Int
    var body: some View {
        VStack(spacing: 10) {
            let layout = textSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 5))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 9))
            layout {
                Text("今天").font(.system(.title2, design: .serif, weight: .semibold))
                Text(day)
                    .font(.subheadline).foregroundColor(style.p.diaryMute)
                Spacer(minLength: 0)
                if count > 0 {
                    Text(hits == count ? "全部完成" : "已完成 \(hits) / \(count)")
                        .font(.subheadline.weight(.medium).monospacedDigit()).foregroundColor(style.accent)
                }
            }
            if count > 0 {
                GeometryReader { proxy in
                    let gap = min(5, proxy.size.width / CGFloat(count) * 0.2)
                    HStack(spacing: gap) {
                        ForEach(0..<count, id: \.self) { i in
                            Capsule().fill(i < hits ? style.accent : style.p.diaryBorder)
                        }
                    }
                }.frame(height: 5).accessibilityHidden(true)
            } else {
                Text("今日没有安排").font(.subheadline).foregroundColor(style.p.diaryMute)
            }
        }.padding(.top, 12).padding(.bottom, 5)
    }
}

struct HabitCue: View {
    let style: HabitStyle
    @ObservedObject var model: HabitViewModel
    let chain: HabitChain
    let open: () -> Void

    var body: some View {
        let planned = model.planned
        let steps = chain.steps.compactMap { id in planned.first { $0.id == id } }
        let next = steps.first { !$0.done }
        if !steps.isEmpty {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 6) {
                        Image(systemName: "link").font(.footnote.bold())
                        Text(chain.anchor).font(.subheadline.weight(.medium)).lineLimit(2)
                        Spacer()
                        Text(next == nil ? "已完成" : "\(steps.filter(\.done).count) / \(steps.count)")
                            .font(.caption.monospacedDigit())
                        Image(systemName: "chevron.right").font(.caption)
                    }.foregroundColor(style.accent)
                    if let next {
                        HStack(spacing: 8) {
                            Text("下一步").font(.caption.weight(.medium)).foregroundColor(style.p.diaryCanvas)
                                .padding(.horizontal, 7).padding(.vertical, 4)
                                .background(style.accent, in: RoundedRectangle(cornerRadius: 6))
                            Text(next.name).font(.headline).lineLimit(2)
                        }
                        if !next.minimum.isEmpty {
                            Text(next.minimum).font(.subheadline).foregroundColor(style.p.diaryMute).lineLimit(2)
                        }
                    }
                }.padding(.horizontal, 15).padding(.vertical, 13)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(style.leaf, in: RoundedRectangle(cornerRadius: 15))
            }.buttonStyle(.plain)
        }
    }
}

struct HabitPaperTile: View {
    @Environment(\.dynamicTypeSize) private var textSize
    let style: HabitStyle
    let h: HabitItem
    let show: () -> Void
    let check: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: show) {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 10) {
                        style.icon(h.symbol)
                        VStack(alignment: .leading, spacing: 3) {
                            let layout = textSize.isAccessibilitySize
                                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 5))
                                : AnyLayout(HStackLayout(spacing: 7))
                            layout {
                                Text(h.name).font(.headline).lineLimit(textSize.isAccessibilitySize ? nil : 2)
                                    .fixedSize(horizontal: false, vertical: true)
                                style.level(h)
                            }
                            layout {
                                Text(h.schedule).foregroundColor(style.p.diaryMute)
                                if h.streak > 0 {
                                    HStack(spacing: 3) {
                                        Image(systemName: "flame.fill")
                                        Text("连续 \(h.streak) 次")
                                    }.foregroundColor(style.fire).fixedSize()
                                }
                            }.font(.caption)
                        }
                        Spacer(minLength: 0)
                    }
                    let progressLayout = textSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                        : AnyLayout(HStackLayout())
                    progressLayout {
                        Text("本轮 \(h.hits.count) / \(h.total)")
                        Spacer()
                        Text(h.hits.count >= h.goal ? "已达标" : "\(h.goal) 次达标")
                    }.font(.caption.monospacedDigit()).foregroundColor(style.p.diaryMute)
                    style.progress(h)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            Button(action: check) {
                ZStack {
                    Circle().strokeBorder(style.accent, lineWidth: 1.7)
                    if h.done {
                        Circle().fill(style.accent)
                        Image(systemName: "checkmark").font(.headline).foregroundColor(style.p.diaryCanvas)
                    }
                }.frame(width: 33, height: 33)
                    .frame(width: 46, height: 60).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel((h.done ? "撤销打卡 " : "打卡 ") + h.name)
        }.padding(.leading, 14).padding(.trailing, 10).padding(.vertical, 12)
            .background(style.p.diarySurface, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(style.p.diaryBorder, lineWidth: 0.8))
    }
}
