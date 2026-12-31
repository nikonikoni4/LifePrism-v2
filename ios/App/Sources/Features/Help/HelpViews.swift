import SwiftUI

/// Attach once at the visible shell, not to each retained tab or navigation destination.
struct HelpWelcome: ViewModifier {
    let eligible: Bool
    let palette: LifePrismPalette
    @Environment(\.scenePhase) private var scenePhase
    @State private var checked = false
    @State private var presented = false

    func body(content: Content) -> some View {
        content
            .task(id: scenePhase) {
                guard scenePhase == .active, !checked else { return }
                checked = true
                guard eligible else { return }
                presented = HelpPrompt().claim(HelpCatalog.bundled.topics(for: .intro))
            }
            .sheet(isPresented: $presented) {
                HelpViewer(slot: .intro, topics: HelpCatalog.bundled.topics(for: .intro), palette: palette)
            }
    }
}

/// Empty slots render nothing, including on pages kept alive in inactive tab stacks.
struct HelpButton: View {
    let slot: HelpSlot
    let palette: LifePrismPalette
    @State private var presented = false

    var body: some View {
        let topics = HelpCatalog.bundled.topics(for: slot)
        if !topics.isEmpty {
            Button { presented = true } label: {
                if slot == .intro {
                    HStack(spacing: 12) {
                        Image(systemName: "book")
                            .frame(width: 34, height: 34)
                            .foregroundStyle(palette.brand)
                            .background(palette.soft, in: RoundedRectangle(cornerRadius: 10))
                        Text(slot.title).font(.body.weight(.medium)).foregroundStyle(palette.ink)
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote).foregroundStyle(palette.mute)
                    }
                    .padding(14)
                    .background(palette.card, in: RoundedRectangle(cornerRadius: 18))
                    .contentShape(Rectangle())
                } else {
                    Image(systemName: "questionmark.circle")
                        .font(.title3)
                        .foregroundStyle(palette.brand)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(slot.title)
            .accessibilityIdentifier("help.open." + slot.key)
            .sheet(isPresented: $presented) {
                HelpViewer(slot: slot, topics: topics, palette: palette)
            }
        }
    }
}

private struct HelpViewer: View {
    let slot: HelpSlot
    let topics: [HelpTopic]
    let palette: LifePrismPalette
    @Environment(\.dismiss) private var dismiss
    @State private var showIndex = false
    @State private var selection = 0
    @State private var muted = HelpPrompt().muted
    private let prompt = HelpPrompt()

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if showIndex {
                    directory
                } else {
                    TabView(selection: $selection) {
                        ForEach(Array(topics.enumerated()), id: \.element.id) { index, topic in
                            card(topic, active: index == selection).tag(index)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                    if topics.count > 1 { paging }
                    if slot == .intro { preference }
                }
            }
            .background(palette.base.ignoresSafeArea())
            .navigationTitle(showIndex ? "功能目录" : slot.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if topics.count > 1 {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button {
                            showIndex.toggle()
                        } label: {
                            Label(showIndex ? "返回" : "目录", systemImage: showIndex ? "chevron.left" : "list.bullet")
                        }
                        .accessibilityIdentifier("help.index")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("help.close")
                }
            }
        }
        .tint(palette.brand)
        .presentationDragIndicator(.visible)
    }

    private var directory: some View {
        List {
            ForEach(Array(topics.enumerated()), id: \.element.id) { index, topic in
                Button {
                    selection = index
                    showIndex = false
                } label: {
                    HStack(spacing: 14) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(topic.category).font(.caption).foregroundStyle(palette.mute)
                            Text(topic.title).font(.headline).foregroundStyle(palette.ink)
                        }
                        Spacer()
                        if selection == index { Image(systemName: "checkmark") }
                    }
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("help.topic." + topic.id)
                .listRowBackground(palette.card)
            }
        }
        .scrollContentBackground(.hidden)
    }

    private func card(_ topic: HelpTopic, active: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let media = topic.media {
                    HelpMediaView(media: media, active: active)
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                }
                Text(topic.category)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.brand)
                Text(topic.title)
                    .font(.title.bold())
                    .foregroundStyle(palette.ink)
                    .accessibilityAddTraits(.isHeader)
                if !topic.text.isEmpty {
                    Text(topic.text)
                        .font(.body)
                        .lineSpacing(5)
                        .foregroundStyle(palette.text)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            .background(palette.card, in: RoundedRectangle(cornerRadius: 22))
            .padding(.horizontal, 16)
            .padding(.top, 22)
            .padding(.bottom, 8)
        }
        .accessibilityHidden(!active)
    }

    private var paging: some View {
        HStack(spacing: 14) {
            Button { selection -= 1 } label: {
                Image(systemName: "chevron.left").frame(width: 44, height: 44)
            }
            .disabled(selection == 0)
            .accessibilityLabel("上一项")
            Text("\(selection + 1) / \(topics.count)").monospacedDigit().foregroundStyle(palette.mute)
            Button { selection += 1 } label: {
                Image(systemName: "chevron.right").frame(width: 44, height: 44)
            }
            .disabled(selection == topics.count - 1)
            .accessibilityLabel("下一项")
        }
        .font(.subheadline.weight(.medium))
        .padding(.vertical, 6)
    }

    private var preference: some View {
        Button {
            muted.toggle()
            prompt.muted = muted
        } label: {
            Label("不再自动提示", systemImage: muted ? "checkmark.square.fill" : "square")
                .font(.subheadline)
                .frame(minHeight: 44)
        }
        .accessibilityIdentifier("help.muted")
        .accessibilityValue(muted ? "已勾选" : "未勾选")
        .padding(.bottom, 12)
    }
}
