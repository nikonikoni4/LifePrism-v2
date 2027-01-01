import LifePrismShared
import SwiftUI

struct BrowseView: View {
    @ObservedObject var store: AppStore
    @State private var searchQuery = ""

    private var palette: LifePrismPalette { store.palette }

    private struct PortalItem: Identifiable {
        let id: String
        let title: String
        let systemImage: String
        let accent: Color
        let badge: String?
        let destination: AppDestination
    }

    private struct PortalSection: Identifiable {
        let id: String
        let title: String
        let items: [PortalItem]
    }

    private var sections: [PortalSection] {
        let today = todayLocalDateString()
        let all: [PortalSection] = [
            PortalSection(id: "mindspace", title: "心灵空间", items: [
                PortalItem(id: "diary", title: "日记", systemImage: "book.closed", accent: Color(lpHex: "#b5844a"), badge: nil, destination: .diary(date: today, startInEdit: false)),
                PortalItem(id: "mood", title: "心情", systemImage: "face.smiling", accent: Color(lpHex: "#d37c55"), badge: nil, destination: .mood(mode: .present, initialDay: nil)),
                PortalItem(id: "values", title: "个人价值场", systemImage: "safari", accent: Color(lpHex: "#538574"), badge: nil, destination: .valuesPlaceholder),
                PortalItem(id: "commitments", title: "承诺清单", systemImage: "checklist", accent: Color(lpHex: "#538574"), badge: nil, destination: .commitmentsPlaceholder),
                PortalItem(id: "habits", title: "习惯", systemImage: "checkmark.circle", accent: Color(lpHex: "#378574"), badge: nil, destination: .habits),
            ]),
            PortalSection(id: "records", title: "自定义记录", items: [
                PortalItem(id: "records-all", title: "全部记录", systemImage: "square.stack.3d.up", accent: Color(lpHex: "#517c9a"), badge: nil, destination: .records()),
                PortalItem(id: "records-ext", title: "外部导入", systemImage: "tray.and.arrow.down", accent: Color(lpHex: "#7d74ad"), badge: "只读", destination: .records(external: true)),
            ]),
            PortalSection(id: "time", title: "时间", items: [
                PortalItem(id: "time-timeline", title: "时间线", systemImage: "clock", accent: Color(lpHex: "#538574"), badge: nil, destination: .timeTimeline(date: today)),
                PortalItem(id: "time-overview", title: "概览", systemImage: "chart.pie", accent: Color(lpHex: "#517c9a"), badge: nil, destination: .timeOverview(date: today)),
            ]),
            PortalSection(id: "chat", title: "聊天", items: [
                PortalItem(id: "chat-sessions", title: "会话列表", systemImage: "bubble.left.and.bubble.right", accent: Color(lpHex: "#517c9a"), badge: nil, destination: .chatSessionsPlaceholder),
            ]),
        ]

        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return all }
        return all.compactMap { sec in
            if sec.title.lowercased().contains(q) { return sec }
            let filtered = sec.items.filter { $0.title.lowercased().contains(q) }
            return filtered.isEmpty ? nil : PortalSection(id: sec.id, title: sec.title, items: filtered)
        }
    }

    @Environment(\.dynamicTypeSize) private var textSize
    private var gridColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 10), count: textSize.isAccessibilitySize ? 1 : 2)
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                Text("浏览")
                    .font(.system(size: 29, weight: .bold))
                    .foregroundColor(palette.ink)
                    .padding(.top, 12)
                    .padding(.horizontal, 4)

                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(palette.mute)
                    TextField("搜索模块", text: $searchQuery)
                        .font(.body)
                        .submitLabel(.search)
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(palette.mute)
                                .frame(width: 44, height: 44)
                                .accessibilityLabel("清除搜索")
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 46)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(palette.mute.opacity(0.11))
                )

                if sections.isEmpty {
                    VStack(spacing: 8) {
                        Text("没有匹配的模块").foregroundColor(palette.mute)
                        Button("去记录里搜索") {
                            dismissKeyboard()
                            store.push(.records(query: searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)), in: .browse)
                        }
                        .frame(minHeight: 44)
                    }
                    .frame(maxWidth: .infinity).padding(.top, 20)
                } else {
                    ForEach(sections) { section in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(section.title)
                                .font(.headline)
                                .foregroundColor(palette.ink)
                                .padding(.horizontal, 2)

                            LazyVGrid(columns: gridColumns, spacing: 10) {
                                ForEach(section.items) { item in
                                    portalCard(item)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 28)
        }
        .background(palette.base.ignoresSafeArea())
    }

    private func portalCard(_ item: PortalItem) -> some View {
        Button {
            store.push(item.destination, in: .browse)
        } label: {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Image(systemName: item.systemImage)
                        .font(.system(size: 20, weight: .medium))
                        .foregroundColor(palette.phase.isDark ? item.accent.opacity(0.95) : item.accent)
                    Spacer()
                    if let badge = item.badge {
                        Text(badge)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(palette.phase.isDark ? palette.ink : item.accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(Capsule().fill(item.accent.opacity(0.14)))
                    }
                }

                Text(item.title)
                    .font(.headline)
                    .foregroundColor(palette.ink)
                    .lineLimit(2)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 88, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [palette.card, item.accent.opacity(palette.phase.isDark ? 0.16 : 0.11)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .shadow(color: palette.cardShadow, radius: 7, x: 0, y: 2)
            )
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("browse.\(item.id)")
    }
}
