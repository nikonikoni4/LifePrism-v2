import ActivityContext
import ChatContext
import LifePrismShared
import RecordsContext
import SwiftUI
import ValuesContext

struct ValuesPlaceholderView: View {
    @ObservedObject var store: AppStore
    @State private var badge: String?

    var body: some View {
        ModulePlaceholderView(
            title: "个人价值场",
            systemImage: "safari",
            subtitle: "核心价值、情境与连线数据层已完整接入 16 表双向同步；移动端空间交互界面将在后续阶段补齐。",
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

private struct RecordCountsSummary: Sendable {
    let typeCount: Int
    let recordCount: Int
}

struct RecordsPlaceholderView: View {
    @ObservedObject var store: AppStore
    let typeId: String?
    let title: String
    @State private var badge: String?

    var body: some View {
        ModulePlaceholderView(
            title: title,
            systemImage: "square.stack.3d.up",
            subtitle: "自定义记录类型 Schema 消费、离线删类型只读回退及双向同步后端已就绪；移动端手记/表格/图表界面将在后续阶段补齐。",
            summaryBadge: badge,
            palette: store.palette
        )
        .task(id: store.dataVersion) {
            let targetType = typeId
            if let counts: RecordCountsSummary = try? await store.runOnStorage({ c in
                let types = try c.records.listTypes(includeArchived: true).count
                let sourceFilter: RecordSourceKind? = (targetType == "__external__") ? .external : nil
                let explicitType: String? = (targetType == "__external__") ? nil : targetType
                let items = try c.records.listRecords(typeId: explicitType, sourceKind: sourceFilter).count
                return RecordCountsSummary(typeCount: types, recordCount: items)
            }) {
                badge = "已同步 \(counts.typeCount) 个类型 · \(counts.recordCount) 条记录"
            }
        }
    }
}

struct ActivityPlaceholderView: View {
    @ObservedObject var store: AppStore
    let title: String
    let systemImage: String
    let date: String?
    @State private var badge: String?

    var body: some View {
        ModulePlaceholderView(
            title: title,
            systemImage: systemImage,
            subtitle: "电脑活动在移动端严格只读（仅展示 Windows 同步结果）；详细时间线与交互旭日图将在后续阶段补齐。",
            summaryBadge: badge,
            palette: store.palette
        )
        .task(id: store.dataVersion) {
            let targetDate = date ?? todayLocalDateString()
            if let summary: ActivityDailySummary = try? await store.runOnStorage({ try $0.activity.dailySummary(dateString: targetDate) }) {
                if summary.totalSeconds > 0 {
                    badge = "\(targetDate) 累计 \(DateFormatters.formatDuration(seconds: summary.totalSeconds))（\(summary.segmentCount) 段）"
                } else {
                    badge = "\(targetDate) 暂无 Windows 活动同步"
                }
            }
        }
    }
}

struct ChatSessionsPlaceholderView: View {
    @ObservedObject var store: AppStore

    private var palette: LifePrismPalette { store.palette }

    var body: some View {
        List {
            Section("本地与同步会话 (\(store.chatSessions.count))") {
                if store.chatSessions.isEmpty {
                    Text("暂无历史会话。点击右上角新建，或完成局域网同步后自动拉取 Windows 会话。")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                } else {
                    ForEach(store.chatSessions) { session in
                        Button {
                            store.activeChatSessionName = session.name
                            store.popToRoot(.chat)
                            store.selectTab(.chat)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(session.name)
                                        .font(.headline)
                                        .foregroundColor(palette.ink)
                                    Text("共 \(session.turnCount) 轮对话")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                if session.name == store.activeChatSessionName {
                                    Image(systemName: "checkmark")
                                        .foregroundColor(palette.brand)
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("会话列表")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Task { await store.createChatSession() }
                } label: {
                    Image(systemName: "square.and.pencil")
                }
            }
        }
        .task(id: store.dataVersion) {
            await store.refreshNodeCounters()
        }
    }
}
