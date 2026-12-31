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
    @State private var query = ""

    private var palette: LifePrismPalette { store.palette }

    var body: some View {
        List {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let results = store.chatSessions.filter {
                term.isEmpty || $0.name.localizedCaseInsensitiveContains(term) ||
                    ($0.lastQuestionPreview ?? "").localizedCaseInsensitiveContains(term)
            }
            Section("会话（\(results.count)）") {
                if store.chatSessions.isEmpty {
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
                                    Text(session.lastQuestionPreview ?? "暂无消息").lineLimit(1)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                if session.id == store.activeChatSessionID {
                                    Image(systemName: "checkmark")
                                        .foregroundColor(palette.brand)
                                }
                            }
                        }
                    }
                }
            }
        }
        .searchable(text: $query, prompt: "搜索会话名称或最近的问题")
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
