import LifePrismBootstrap
import LifePrismShared
import RecordsContext
import SwiftUI

// MARK: - Config Sheet Session Identity

private struct RecordWidgetConfigSession: Identifiable {
    let id = UUID()
    let editingWidgetId: String?
    let initialConfig: HomeRecordWidgetConfig?
}

// MARK: - Home Edit Layout Sheet (`编辑首页`)

struct HomeEditLayoutSheet: View {
    let initialConfig: HomeLayoutConfig
    let manualTypes: [CustomRecordType]
    let palette: LifePrismPalette
    let onSave: (HomeLayoutConfig) -> Void
    let onCancel: () -> Void

    @State private var items: [HomeWidgetItem]
    @State private var wideModules: Set<HomeModuleKind>
    @State private var configSession: RecordWidgetConfigSession?

    init(
        initialConfig: HomeLayoutConfig,
        manualTypes: [CustomRecordType],
        palette: LifePrismPalette,
        onSave: @escaping (HomeLayoutConfig) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.initialConfig = initialConfig
        self.manualTypes = manualTypes
        self.palette = palette
        self.onSave = onSave
        self.onCancel = onCancel
        self._items = State(initialValue: initialConfig.items)
        self._wideModules = State(initialValue: Set(initialConfig.wideModules))
    }

    private var typesById: [String: CustomRecordType] {
        Dictionary(uniqueKeysWithValues: manualTypes.map { ($0.id, $0) })
    }

    private var availableFixedModules: [HomeModuleKind] {
        let present = Set(items.compactMap { item -> HomeModuleKind? in
            if case .module(let m) = item { return m }
            return nil
        })
        // Legacy `.customRecords` aggregate card is replaced by repeatable typed cards in the library.
        return HomeModuleKind.allCases.filter { $0 != .customRecords && !present.contains($0) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("相邻两个半宽组件会自动并排显示，单个半宽组件自动占满一行。首页布局仅保存在本机。")
                        .font(.caption)
                        .foregroundColor(palette.mute)
                }

                Section("已在首页 (\(items.count))") {
                    if items.isEmpty {
                        Text("已移除全部组件，可从下方重新添加。")
                            .font(.subheadline)
                            .foregroundColor(palette.mute)
                    } else {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            editRow(item: item, index: index)
                        }
                    }
                }

                Section("添加组件") {
                    Button {
                        configSession = RecordWidgetConfigSession(
                            editingWidgetId: nil,
                            initialConfig: nil
                        )
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "bookmark")
                                .foregroundColor(palette.brand)
                                .frame(width: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("自定义记录")
                                    .foregroundColor(palette.text)
                                Text("绑定记录类型，可重复添加")
                                    .font(.caption)
                                    .foregroundColor(palette.mute)
                            }
                            Spacer()
                            Image(systemName: "plus.circle.fill")
                                .foregroundColor(palette.brand)
                        }
                    }

                    ForEach(availableFixedModules) { module in
                        Button {
                            items.append(.module(module))
                            if module == .syncConnection {
                                wideModules.insert(module)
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
            .navigationTitle("编辑首页")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        let updated = HomeLayoutConfig(
                            items: items,
                            lastBrowseModuleId: initialConfig.lastBrowseModuleId,
                            wideModules: Array(wideModules)
                        )
                        onSave(updated)
                    }
                    .fontWeight(.semibold)
                }
            }
            .sheet(item: $configSession) { session in
                HomeRecordWidgetConfigSheet(
                    manualTypes: manualTypes,
                    initialConfig: session.initialConfig,
                    palette: palette,
                    onApply: { newConfig in
                        if let editingId = session.editingWidgetId {
                            items = items.map { item in
                                if case .record(let id, _, let isWide) = item, id == editingId {
                                    return .record(id: id, config: newConfig, isWide: isWide)
                                }
                                return item
                            }
                        } else {
                            let newId = UUIDv7Generator.shared.next()
                            items.append(.record(id: newId, config: newConfig, isWide: false))
                        }
                        configSession = nil
                    },
                    onCancel: {
                        configSession = nil
                    }
                )
                .presentationDetents([.medium, .large])
            }
        }
    }

    @ViewBuilder
    private func editRow(item: HomeWidgetItem, index: Int) -> some View {
        switch item {
        case .module(let module):
            HStack(spacing: 10) {
                Image(systemName: module.systemImage)
                    .foregroundColor(palette.brand)
                    .frame(width: 22)
                Text(module.displayTitle)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(palette.ink)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if module.supportsHalfWidth {
                    let isWide = wideModules.contains(module)
                    Button {
                        if isWide { wideModules.remove(module) } else { wideModules.insert(module) }
                    } label: {
                        pillLabel(isWide ? "整行" : "半宽")
                    }
                    .buttonStyle(.plain)
                }

                reorderAndDeleteControls(index: index)
            }
            .padding(.vertical, 2)

        case .record(let widgetId, let config, let isWide):
            let type = typesById[config.typeId]
            let title = type?.name ?? "自定义记录"
            let iconName = type?.recordSymbol ?? "bookmark"
            let iconColor = type.map { Color(lpHex: $0.color) } ?? palette.brand

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: iconName)
                        .foregroundColor(iconColor)
                        .frame(width: 22)
                    Text(title)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(palette.ink)
                        .lineLimit(1)
                    if type?.archived == true {
                        Text("已归档")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(palette.mute)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(palette.mute.opacity(0.14))
                            )
                    }
                    Spacer(minLength: 4)
                    reorderAndDeleteControls(index: index)
                }

                HStack(spacing: 8) {
                    Text("\(config.mode.displayTitle) · 近 \(config.days) 天")
                        .font(.caption)
                        .foregroundColor(palette.mute)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button {
                        configSession = RecordWidgetConfigSession(
                            editingWidgetId: widgetId,
                            initialConfig: config
                        )
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 11, weight: .semibold))
                            Text("配置")
                        }
                        .font(.caption.weight(.medium))
                        .foregroundColor(palette.brand)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Capsule(style: .continuous).fill(palette.soft))
                    }
                    .buttonStyle(.plain)

                    Button {
                        items[index] = .record(id: widgetId, config: config, isWide: !isWide)
                    } label: {
                        pillLabel(isWide ? "整行" : "半宽")
                    }
                    .buttonStyle(.plain)
                }
                .padding(.leading, 32)
            }
            .padding(.vertical, 3)
        }
    }

    private func pillLabel(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundColor(palette.brand)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule(style: .continuous).fill(palette.soft))
    }

    @ViewBuilder
    private func reorderAndDeleteControls(index: Int) -> some View {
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
        .foregroundColor(index == items.count - 1 ? palette.line : palette.brand)
        .disabled(index == items.count - 1)

        Button {
            items.remove(at: index)
        } label: {
            Image(systemName: "minus.circle.fill")
                .font(.system(size: 18))
                .foregroundColor(palette.danger)
        }
        .buttonStyle(.plain)
    }

    private func move(_ index: Int, delta: Int) {
        let target = index + delta
        guard target >= 0, target < items.count else { return }
        let item = items.remove(at: index)
        items.insert(item, at: target)
    }
}

// MARK: - Custom Record Widget Config Sheet (Windows RecordSettings Parity)

struct HomeRecordWidgetConfigSheet: View {
    let manualTypes: [CustomRecordType]
    let initialConfig: HomeRecordWidgetConfig?
    let palette: LifePrismPalette
    let onApply: (HomeRecordWidgetConfig) -> Void
    let onCancel: () -> Void

    @State private var selectedTypeId: String
    @State private var mode: HomeRecordWidgetMode
    @State private var trendFieldKey: String
    @State private var highlightKeys: [String]
    @State private var days: Int

    init(
        manualTypes: [CustomRecordType],
        initialConfig: HomeRecordWidgetConfig?,
        palette: LifePrismPalette,
        onApply: @escaping (HomeRecordWidgetConfig) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.manualTypes = manualTypes
        self.initialConfig = initialConfig
        self.palette = palette
        self.onApply = onApply
        self.onCancel = onCancel
        self._selectedTypeId = State(initialValue: initialConfig?.typeId ?? "")
        self._mode = State(initialValue: initialConfig?.mode ?? .recent)
        self._trendFieldKey = State(initialValue: initialConfig?.trendFieldKey ?? "")
        self._highlightKeys = State(initialValue: initialConfig?.highlightFieldKeys ?? [])
        self._days = State(initialValue: initialConfig?.days ?? 30)
    }

    private var availableTypes: [CustomRecordType] {
        manualTypes.filter { !$0.archived && !$0.isDeleted }
    }

    private var selectedType: CustomRecordType? {
        availableTypes.first(where: { $0.id == selectedTypeId })
    }

    private var activeFields: [RecordField] {
        selectedType?.fields.filter(\.active) ?? []
    }

    private var numericFields: [RecordField] {
        activeFields.filter { $0.kind != .text }
    }

    private var activeHighlights: [String] {
        let activeKeySet = Set(activeFields.map(\.fieldKey))
        return highlightKeys.filter { activeKeySet.contains($0) }
    }

    private var isValid: Bool {
        guard selectedType != nil else { return false }
        if mode == .trend {
            return numericFields.contains(where: { $0.fieldKey == trendFieldKey })
        }
        return true
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("记录类型") {
                    if availableTypes.isEmpty {
                        Text("暂无可用记录类型，请先在自定义记录中创建或同步。")
                            .font(.subheadline)
                            .foregroundColor(palette.mute)
                    } else {
                        Picker("记录类型", selection: Binding(
                            get: { selectedType?.id ?? "" },
                            set: { chooseType($0) }
                        )) {
                            Text(selectedTypeId.isEmpty ? "选择记录类型" : "原类型已不可用，请重新选择")
                                .tag("")
                            ForEach(availableTypes) { type in
                                Label(type.name, systemImage: type.recordSymbol)
                                    .tag(type.id)
                            }
                        }
                    }
                }

                if selectedType != nil {
                    Section {
                        HStack(spacing: 8) {
                            ForEach(HomeRecordWidgetMode.allCases, id: \.self) { m in
                                let disabled = (m == .trend && numericFields.isEmpty)
                                Button {
                                    mode = m
                                    if m == .trend && !numericFields.contains(where: { $0.fieldKey == trendFieldKey }) {
                                        trendFieldKey = numericFields.first?.fieldKey ?? ""
                                    }
                                } label: {
                                    Text(m.displayTitle)
                                        .font(.subheadline.weight(mode == m ? .semibold : .regular))
                                        .foregroundColor(mode == m ? palette.onBrand : palette.text)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                        .background(
                                            Capsule(style: .continuous)
                                                .fill(mode == m ? palette.brand : palette.soft)
                                        )
                                }
                                .buttonStyle(.plain)
                                .disabled(disabled)
                                .opacity(disabled ? 0.38 : 1)
                            }
                        }
                        .padding(.vertical, 2)
                    } header: {
                        Text("展示模式")
                    } footer: {
                        let suffix = numericFields.isEmpty ? " 此类型暂无可用的数值字段。" : ""
                        Text(mode.configDescription + suffix)
                    }

                    if mode == .trend {
                        Section("趋势数值字段") {
                            Picker("数值字段", selection: $trendFieldKey) {
                                Text("选择数值字段").tag("")
                                ForEach(numericFields) { field in
                                    let suffix = field.unit.isEmpty ? "" : "（\(field.unit)）"
                                    Text("\(field.displayName)\(suffix)").tag(field.fieldKey)
                                }
                            }
                        }
                    }

                    if !activeFields.isEmpty {
                        Section {
                            ForEach(activeFields) { field in
                                let checked = activeHighlights.contains(field.fieldKey)
                                let disabled = !checked && activeHighlights.count >= 2
                                Button {
                                    if checked {
                                        highlightKeys = activeHighlights.filter { $0 != field.fieldKey }
                                    } else if activeHighlights.count < 2 {
                                        highlightKeys = activeHighlights + [field.fieldKey]
                                    }
                                } label: {
                                    HStack {
                                        Text(field.displayName)
                                            .foregroundColor(disabled ? palette.mute : palette.text)
                                        if !field.unit.isEmpty {
                                            Text(field.unit)
                                                .font(.caption)
                                                .foregroundColor(palette.mute)
                                        }
                                        Spacer()
                                        if checked {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 14, weight: .semibold))
                                                .foregroundColor(palette.brand)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                                .disabled(disabled)
                            }
                        } header: {
                            Text("重点字段 · 最多选两项")
                        } footer: {
                            if activeHighlights.count != highlightKeys.count {
                                Text("部分原重点字段已停用，应用后将自动移除。")
                            }
                        }
                    }

                    Section("时间范围") {
                        HStack(spacing: 8) {
                            ForEach(HomeRecordWidgetConfig.allowedDays, id: \.self) { range in
                                Button {
                                    days = range
                                } label: {
                                    Text("近 \(range) 天")
                                        .font(.subheadline.weight(days == range ? .semibold : .regular))
                                        .foregroundColor(days == range ? palette.onBrand : palette.text)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                        .background(
                                            Capsule(style: .continuous)
                                                .fill(days == range ? palette.brand : palette.soft)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .navigationTitle(initialConfig == nil ? "添加自定义记录组件" : "配置自定义记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用") {
                        guard isValid else { return }
                        let result = HomeRecordWidgetConfig(
                            typeId: selectedTypeId,
                            mode: mode,
                            trendFieldKey: mode == .trend ? trendFieldKey : nil,
                            highlightFieldKeys: activeHighlights,
                            days: days
                        )
                        onApply(result)
                    }
                    .fontWeight(.semibold)
                    .disabled(!isValid)
                }
            }
        }
    }

    private func chooseType(_ id: String) {
        selectedTypeId = id
        guard let next = availableTypes.first(where: { $0.id == id }) else {
            highlightKeys = []
            trendFieldKey = ""
            return
        }
        let fields = next.fields.filter(\.active)
        let defaults = fields.filter(\.highlight)
        highlightKeys = (defaults.isEmpty ? Array(fields.prefix(1)) : Array(defaults.prefix(2)))
            .map(\.fieldKey)
        let nextNumeric = fields.filter { $0.kind != .text }
        if mode == .trend {
            if nextNumeric.isEmpty {
                mode = .recent
                trendFieldKey = ""
            } else {
                trendFieldKey = nextNumeric.first?.fieldKey ?? ""
            }
        } else {
            trendFieldKey = ""
        }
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
