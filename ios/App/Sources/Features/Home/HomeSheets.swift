import LifePrismBootstrap
import LifePrismShared
import SwiftUI

// MARK: - Home Edit Layout Sheet (`编辑首页`)

struct HomeEditLayoutSheet: View {
    let initialConfig: HomeLayoutConfig
    let palette: LifePrismPalette
    let onSave: (HomeLayoutConfig) -> Void
    let onCancel: () -> Void

    @State private var enabled: [HomeModuleKind]
    @State private var wideSet: Set<HomeModuleKind>

    init(
        initialConfig: HomeLayoutConfig,
        palette: LifePrismPalette,
        onSave: @escaping (HomeLayoutConfig) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.initialConfig = initialConfig
        self.palette = palette
        self.onSave = onSave
        self.onCancel = onCancel
        self._enabled = State(initialValue: initialConfig.enabledModules)
        self._wideSet = State(initialValue: Set(initialConfig.wideModules))
    }

    private var availableToAdd: [HomeModuleKind] {
        HomeModuleKind.allCases.filter { !enabled.contains($0) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("相邻两个半宽组件会自动并排显示，单个半宽组件自动占满一行。首页布局仅保存在本机。")
                        .font(.caption)
                        .foregroundColor(palette.mute)
                }

                Section("已在首页 (\(enabled.count))") {
                    if enabled.isEmpty {
                        Text("已移除全部组件，可从下方重新添加。")
                            .font(.subheadline)
                            .foregroundColor(palette.mute)
                    } else {
                        ForEach(Array(enabled.enumerated()), id: \.element.id) { index, module in
                            HStack(spacing: 10) {
                                Image(systemName: module.systemImage)
                                    .foregroundColor(palette.brand)
                                    .frame(width: 22)
                                Text(module.displayTitle)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundColor(palette.ink)

                                Spacer()

                                if module.supportsHalfWidth {
                                    let isWide = wideSet.contains(module)
                                    Button {
                                        if isWide {
                                            wideSet.remove(module)
                                        } else {
                                            wideSet.insert(module)
                                        }
                                    } label: {
                                        Text(isWide ? "整行" : "半宽")
                                            .font(.caption.weight(.medium))
                                            .foregroundColor(palette.brand)
                                            .padding(.horizontal, 9)
                                            .padding(.vertical, 4)
                                            .background(
                                                Capsule(style: .continuous)
                                                    .fill(palette.soft)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }

                                Button {
                                    move(index, delta: -1)
                                } label: {
                                    Image(systemName: "arrow.up")
                                        .font(.system(size: 13, weight: .semibold))
                                        .frame(width: 28, height: 28)
                                }
                                .buttonStyle(.plain)
                                .foregroundColor(index == 0 ? palette.line : palette.brand)
                                .disabled(index == 0)

                                Button {
                                    move(index, delta: 1)
                                } label: {
                                    Image(systemName: "arrow.down")
                                        .font(.system(size: 13, weight: .semibold))
                                        .frame(width: 28, height: 28)
                                }
                                .buttonStyle(.plain)
                                .foregroundColor(index == enabled.count - 1 ? palette.line : palette.brand)
                                .disabled(index == enabled.count - 1)

                                Button {
                                    enabled.remove(at: index)
                                } label: {
                                    Image(systemName: "minus.circle.fill")
                                        .font(.system(size: 18))
                                        .foregroundColor(palette.danger)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                if !availableToAdd.isEmpty {
                    Section("添加组件") {
                        ForEach(availableToAdd) { module in
                            Button {
                                enabled.append(module)
                                if module == .syncConnection {
                                    wideSet.insert(module)
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: module.systemImage)
                                        .foregroundColor(palette.brand)
                                        .frame(width: 22)
                                    Text(module.displayTitle)
                                        .foregroundColor(palette.text)
                                    Spacer()
                                    Image(systemName: "plus.circle.fill")
                                        .foregroundColor(palette.brand)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("编辑首页")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        let updated = HomeLayoutConfig(
                            enabledModules: enabled,
                            lastBrowseModuleId: initialConfig.lastBrowseModuleId,
                            wideModules: Array(wideSet)
                        )
                        onSave(updated)
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }

    private func move(_ index: Int, delta: Int) {
        let target = index + delta
        guard target >= 0, target < enabled.count else { return }
        let item = enabled.remove(at: index)
        enabled.insert(item, at: target)
    }
}

// MARK: - Home Quick-Add Sheet (`＋` 2-step selector matching V3)

enum QuickAddModule: String, CaseIterable, Identifiable {
    case diary
    case mood
    case records
    case commitments
    case chat
    case activity

    var id: String { rawValue }

    var title: String {
        switch self {
        case .diary: return "日记"
        case .mood: return "心情"
        case .records: return "自定义记录"
        case .commitments: return "承诺"
        case .chat: return "聊天"
        case .activity: return "时间"
        }
    }

    var systemImage: String {
        switch self {
        case .diary: return "book.closed"
        case .mood: return "face.smiling"
        case .records: return "square.stack.3d.up"
        case .commitments: return "checklist"
        case .chat: return "bubble.left"
        case .activity: return "clock"
        }
    }
}

struct HomeQuickAddSheet: View {
    @ObservedObject var store: AppStore
    let onDismiss: () -> Void

    @State private var selectedModule: QuickAddModule?

    private var palette: LifePrismPalette { store.palette }

    private let gridColumns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                if let module = selectedModule {
                    moduleActionsView(for: module)
                        .padding(16)
                } else {
                    LazyVGrid(columns: gridColumns, spacing: 10) {
                        ForEach(QuickAddModule.allCases) { module in
                            Button {
                                selectedModule = module
                            } label: {
                                VStack(spacing: 10) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                                            .fill(palette.soft)
                                            .frame(width: 42, height: 42)
                                        Image(systemName: module.systemImage)
                                            .font(.system(size: 19, weight: .medium))
                                            .foregroundColor(palette.brand)
                                    }
                                    Text(module.title)
                                        .font(.system(size: 13.5, weight: .medium))
                                        .foregroundColor(palette.ink)
                                }
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: 102)
                                .background(
                                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        .fill(palette.card)
                                        .shadow(color: palette.cardShadow, radius: 6, x: 0, y: 2)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(16)
                }
            }
            .background(palette.base.ignoresSafeArea())
            .navigationTitle(selectedModule?.title ?? "选择模块")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if selectedModule != nil {
                        Button("返回") {
                            selectedModule = nil
                        }
                    } else {
                        Button("关闭", action: onDismiss)
                    }
                }
                if selectedModule != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("关闭", action: onDismiss)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func moduleActionsView(for module: QuickAddModule) -> some View {
        let today = todayLocalDateString()
        VStack(spacing: 0) {
            switch module {
            case .diary:
                actionRow(icon: "pencil.line", title: "续写今日日记", subtitle: "直接进入今日编辑模式") {
                    onDismiss()
                    store.push(.diary(date: today, startInEdit: true), in: .home)
                }
                Divider().padding(.leading, 56)
                actionRow(icon: "book.closed", title: "打开日记", subtitle: "阅读与回顾历史日记") {
                    onDismiss()
                    store.push(.diary(date: today, startInEdit: false), in: .home)
                }
            case .mood:
                actionRow(icon: "face.smiling", title: "记一次心情", subtitle: "打开心境滑块记录此刻状态") {
                    onDismiss()
                    store.push(.mood(mode: .present, initialDay: nil), in: .home)
                }
                Divider().padding(.leading, 56)
                actionRow(icon: "clock.arrow.circlepath", title: "查看心情历史", subtitle: "时间线、标签筛选与检索") {
                    onDismiss()
                    store.push(.mood(mode: .record, initialDay: nil), in: .home)
                }
            case .records:
                actionRow(icon: "square.stack.3d.up", title: "查看自定义记录", subtitle: "查看手记、表格与趋势") {
                    onDismiss()
                    store.push(.records(), in: .home)
                }
            case .commitments:
                actionRow(icon: "checklist", title: "打开承诺清单", subtitle: "数据已同步 · 移动端 UI 待补齐") {
                    onDismiss()
                    store.push(.commitmentsPlaceholder, in: .home)
                }
            case .chat:
                actionRow(icon: "square.and.pencil", title: "新建会话", subtitle: "创建本地可同步对话并切至聊天页") {
                    onDismiss()
                    Task {
                        await store.createChatSession()
                        store.selectTab(.chat)
                    }
                }
                Divider().padding(.leading, 56)
                actionRow(icon: "bubble.left.and.bubble.right", title: "查看会话列表", subtitle: "管理全部历史会话") {
                    onDismiss()
                    store.push(.chatSessionsPlaceholder, in: .chat)
                }
            case .activity:
                actionRow(icon: "clock", title: "时间线", subtitle: "记录时段并查看全天活动分布") {
                    onDismiss()
                    store.push(.timeTimeline(date: today), in: .home)
                }
                Divider().padding(.leading, 56)
                actionRow(icon: "chart.pie", title: "概览", subtitle: "查看活动分类占比与近 30 天趋势") {
                    onDismiss()
                    store.push(.timeOverview(date: today), in: .home)
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(palette.card)
                .shadow(color: palette.cardShadow, radius: 8, x: 0, y: 2)
        )
    }

    private func actionRow(
        icon: String,
        title: String,
        subtitle: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(palette.soft)
                        .frame(width: 34, height: 34)
                    Image(systemName: icon)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(palette.brand)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(palette.ink)
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundColor(palette.mute)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(palette.mute.opacity(0.65))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
