import ChatContext
import LifePrismShared
import SwiftUI
import ValuesContext

struct ValuesPlaceholderView: View {
    @ObservedObject var store: AppStore
    @State private var badge: String?

    var body: some View {
        ModulePlaceholderView(
            title: "个人价值场",
            systemImage: "safari",
            subtitle: "核心价值、情境与连线数据层已完整接入 17 表双向同步；移动端空间交互界面将在后续阶段补齐。",
            summaryBadge: badge,
            palette: store.palette
        )
        .task(id: store.dataVersion) {
            if let snap: ValueUniverseSnapshot = try? await store.runOnStorage({ try $0.values.getUniverse(seedDefaults: true) }) {
                let scenarioCount = snap.values.reduce(0) { $0 + $1.scenarios.count }
                badge = "本机已有 \(snap.values.count) 项价值 · \(scenarioCount) 个情境"
            }
        }
    }
}

struct CommitmentsPlaceholderView: View {
    @ObservedObject var store: AppStore
    @State private var badge: String?

    var body: some View {
        ModulePlaceholderView(
            title: "承诺清单",
            systemImage: "checklist",
            subtitle: "承诺增改删与双向同步后端已就绪；移动端清单与状态流转界面将在后续阶段补齐。",
            summaryBadge: badge,
            palette: store.palette
        )
        .task(id: store.dataVersion) {
            if let list: [Commitment] = try? await store.runOnStorage({ try $0.commitments.listCommitments() }) {
                let active = list.filter { $0.status == .active }.count
                badge = "进行中 \(active) 项 · 共 \(list.count) 项承诺"
            }
        }
    }
}

struct ChatSessionsView: View {
    @ObservedObject var store: AppStore
    @ObservedObject private var composer: ChatComposer
    @State private var query = ""

    init(store: AppStore) {
        self.store = store
        self.composer = store.composer
    }

    private var palette: LifePrismPalette { store.palette }

    private struct SessionRow: Identifiable {
        let id: String
        let name: String
        let question: String?
        let draft: String?
    }

    private func draftPreview(_ id: String) -> String? {
        if let text = composer.drafts[id], !text.isEmpty { return text }
        if let photos = composer.photos[id], !photos.isEmpty { return "图片（\(photos.count)）" }
        return nil
    }

    private var rows: [SessionRow] {
        var rows = store.chatSessions.map {
            SessionRow(id: $0.id, name: $0.name, question: $0.lastQuestionPreview, draft: draftPreview($0.id))
        }
        // Before its first send, the default conversation has no journal row.
        if let draft = draftPreview(defaultChatSessionId), !rows.contains(where: { $0.id == defaultChatSessionId }) {
            rows.insert(SessionRow(id: defaultChatSessionId, name: "日常记录", question: nil, draft: draft), at: 0)
        }
        return rows
    }

    var body: some View {
        List {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let all = rows
            let results = all.filter {
                term.isEmpty || $0.name.localizedCaseInsensitiveContains(term) ||
                    ($0.question ?? "").localizedCaseInsensitiveContains(term) ||
                    ($0.draft ?? "").localizedCaseInsensitiveContains(term)
            }
            Section("会话（\(results.count)）") {
                if all.isEmpty {
                    Text("还没有会话，可在右上角新建。")
                        .font(.subheadline).foregroundColor(.secondary)
                } else if results.isEmpty {
                    Text("没有匹配的会话").foregroundColor(.secondary)
                    Button("清除搜索") { query = "" }
                } else {
                    ForEach(results) { session in
                        Button {
                            store.activeChatSessionID = session.id
                            store.popToRoot(.chat)
                            store.selectTab(.chat)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(session.name)
                                        .font(.headline)
                                        .foregroundColor(palette.ink)
                                    if let draft = session.draft {
                                        Text("草稿 · \(draft)")
                                            .font(.subheadline)
                                            .foregroundColor(palette.brand)
                                            .lineLimit(2)
                                    } else {
                                        Text(session.question ?? "暂无消息")
                                            .font(.subheadline)
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                if session.id == store.activeChatSessionID {
                                    Image(systemName: "checkmark")
                                        .foregroundColor(palette.brand)
                                }
                            }
                        }
                        .accessibilityIdentifier("chat.session.\(session.id)")
                        .accessibilityAddTraits(session.id == store.activeChatSessionID ? .isSelected : [])
                    }
                }
            }
        }
        .searchable(
            text: $query,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "搜索会话、草稿或最近的问题"
        )
        .navigationTitle("会话记录")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Task {
                        await store.createChatSession()
                        store.popToRoot(.chat)
                        store.selectTab(.chat)
                    }
                } label: {
                    Image(systemName: "square.and.pencil")
                }.accessibilityLabel("新建会话")
            }
        }
        .task(id: store.dataVersion) {
            await store.refreshNodeCounters()
        }
    }
}
