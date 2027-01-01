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
    @State private var confirmClose = false

    private var hasChanges: Bool {
        items != initialConfig.items || wideModules != Set(initialConfig.wideModules)
    }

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
                    if items.isEmpty {
                        Text("从下方添加组件，完成后会显示在首页。")
                            .font(.subheadline)
                            .foregroundColor(palette.mute)
                    } else {
                        ForEach(items) { item in
                            editRow(item)
                        }
                        .onMove { offsets, destination in
                            items.move(fromOffsets: offsets, toOffset: destination)
                        }
                    }
                } header: {
                    Text("已在首页（\(items.count)）")
                } footer: {
                    if !items.isEmpty {
                        Text("拖动排序，轻点组件可调整或移除。相邻的半宽组件会并排显示。")
                    }
                }

                Section {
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
                                Text("按记录类型添加，可重复选择")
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
                } header: {
                    Text("添加组件")
                } footer: {
                    Text("布局仅保存在本机。")
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("编辑首页")
            .interactiveDismissDisabled(hasChanges)
            .confirmDiscard($confirmClose, discard: onCancel)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        if hasChanges { confirmClose = true } else { onCancel() }
                    }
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
                .presentationDetents([.large])
            }
        }
    }

    @ViewBuilder
    private func editRow(_ item: HomeWidgetItem) -> some View {
        switch item {
        case .module(let module):
            widgetMenu(
                item, title: module.displayTitle,
                icon: module.systemImage, color: palette.brand,
                isWide: module.supportsHalfWidth ? wideModules.contains(module) : nil
            )
        case .record(_, let config, let isWide):
            let type = typesById[config.typeId]
            let archived = type?.archived == true ? "已归档 · " : ""
            widgetMenu(
                item, title: type?.name ?? "自定义记录",
                icon: type?.recordSymbol ?? "bookmark",
                color: type.map { Color(lpHex: $0.color) } ?? palette.brand,
                isWide: isWide,
                detail: "\(archived)\(config.mode.displayTitle) · 近 \(config.days) 天"
            )
        }
    }

    private func widgetMenu(
        _ item: HomeWidgetItem, title: String, icon: String, color: Color,
        isWide: Bool?, detail: String? = nil
    ) -> some View {
        Menu {
            if case .record(let id, let config, _) = item {
                Button {
                    configSession = RecordWidgetConfigSession(editingWidgetId: id, initialConfig: config)
                } label: {
                    Label("配置记录组件", systemImage: "slider.horizontal.3")
                }
            }
            if let isWide {
                Button {
                    switch item {
                    case .module(let module):
                        if isWide { wideModules.remove(module) } else { wideModules.insert(module) }
                    case .record(let id, let config, _):
                        guard let index = items.firstIndex(of: item) else { return }
                        items[index] = .record(id: id, config: config, isWide: !isWide)
                    }
                } label: {
                    Label(isWide ? "设为半宽" : "设为整行", systemImage: isWide ? "rectangle.split.2x1" : "rectangle")
                }
            }
            if items.first != item {
                Button { move(item, delta: -1) } label: { Label("上移", systemImage: "arrow.up") }
            }
            if items.last != item {
                Button { move(item, delta: 1) } label: { Label("下移", systemImage: "arrow.down") }
            }
            Button(role: .destructive) {
                items.removeAll { $0.id == item.id }
            } label: {
                Label("从首页移除", systemImage: "minus.circle")
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .foregroundColor(color)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.body.weight(.medium)).foregroundColor(palette.ink)
                    if let detail {
                        Text(detail).font(.caption).foregroundColor(palette.mute)
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 2)
                if let isWide {
                    Text(isWide ? "整行" : "半宽")
                        .font(.caption.weight(.medium))
                        .foregroundColor(palette.mute)
                        .fixedSize()
                }
                Image(systemName: "ellipsis")
                    .foregroundColor(palette.brand)
                    .frame(width: 30)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("调整\(title)")
        .accessibilityValue([detail, isWide.map { $0 ? "整行" : "半宽" }].compactMap { $0 }.joined(separator: "，"))
        .accessibilityIdentifier("home.layout.\(item.id)")
    }

    private func move(_ item: HomeWidgetItem, delta: Int) {
        guard let index = items.firstIndex(of: item), items.indices.contains(index + delta) else { return }
        items.swapAt(index, index + delta)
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
    @State private var original: HomeRecordWidgetConfig?
    @State private var confirmClose = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var draft: HomeRecordWidgetConfig {
        HomeRecordWidgetConfig(
            typeId: selectedTypeId,
            mode: mode,
            trendFieldKey: mode == .trend ? trendFieldKey : nil,
            highlightFieldKeys: activeHighlights,
            days: days
        )
    }

    private var hasChanges: Bool { original.map { $0 != draft } ?? false }

    private var optionsLayout: AnyLayout {
        typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
    }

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
                Section {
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
                        optionsLayout {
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
                                        .frame(minHeight: 44)
                                        .background(
                                            Capsule(style: .continuous)
                                                .fill(mode == m ? palette.brand : palette.soft)
                                        )
                                }
                                .buttonStyle(.plain)
                                .disabled(disabled)
                                .accessibilityAddTraits(mode == m ? .isSelected : [])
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
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(checked ? .isSelected : [])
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
                        optionsLayout {
                            ForEach(HomeRecordWidgetConfig.allowedDays, id: \.self) { range in
                                Button {
                                    days = range
                                } label: {
                                    Text("近 \(range) 天")
                                        .font(.subheadline.weight(days == range ? .semibold : .regular))
                                        .foregroundColor(days == range ? palette.onBrand : palette.text)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                        .frame(minHeight: 44)
                                        .background(
                                            Capsule(style: .continuous)
                                                .fill(days == range ? palette.brand : palette.soft)
                                        )
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(days == range ? .isSelected : [])
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .navigationTitle(initialConfig == nil ? "添加记录组件" : "配置记录组件")
            .onAppear {
                guard original == nil else { return }
                if initialConfig == nil, availableTypes.count == 1, let type = availableTypes.first {
                    chooseType(type.id)
                }
                original = draft
            }
            .interactiveDismissDisabled(hasChanges)
            .confirmDiscard($confirmClose, discard: onCancel)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        if hasChanges { confirmClose = true } else { onCancel() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用") {
                        guard isValid else { return }
                        onApply(draft)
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

    @Environment(\.dynamicTypeSize) private var typeSize

    private var gridColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 10), count: typeSize.isAccessibilitySize ? 2 : 3)
    }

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
                                        .font(.subheadline.weight(.medium))
                                            .multilineTextAlignment(.center)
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
            .navigationTitle(selectedModule?.title ?? "快速操作")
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
                actionRow(icon: "pencil.line", title: "写今日日记") {
                    onDismiss()
                    store.push(.diary(date: today, startInEdit: true), in: .home)
                }
                Divider().padding(.leading, 56)
                actionRow(icon: "book.closed", title: "阅读日记") {
                    onDismiss()
                    store.push(.diary(date: today, startInEdit: false), in: .home)
                }
            case .mood:
                actionRow(icon: "face.smiling", title: "记一次心情") {
                    onDismiss()
                    store.push(.mood(mode: .present, initialDay: nil), in: .home)
                }
                Divider().padding(.leading, 56)
                actionRow(icon: "clock.arrow.circlepath", title: "查看心情历史") {
                    onDismiss()
                    store.push(.mood(mode: .record, initialDay: nil), in: .home)
                }
            case .records:
                actionRow(icon: "square.and.pencil", title: "新建记录") {
                    onDismiss()
                    store.push(.records(createOnOpen: true), in: .home)
                }
                Divider().padding(.leading, 56)
                actionRow(icon: "square.stack.3d.up", title: "查看全部记录") {
                    onDismiss()
                    store.push(.records(), in: .home)
                }
            case .commitments:
                actionRow(icon: "checklist", title: "打开承诺清单", subtitle: "数据已同步 · 移动端 UI 待补齐") {
                    onDismiss()
                    store.push(.commitmentsPlaceholder, in: .home)
                }
            case .chat:
                actionRow(icon: "square.and.pencil", title: "新建会话") {
                    onDismiss()
                    Task {
                        await store.createChatSession()
                        store.selectTab(.chat)
                    }
                }
                Divider().padding(.leading, 56)
                actionRow(icon: "bubble.left.and.bubble.right", title: "会话记录") {
                    onDismiss()
                    store.push(.chatSessionsPlaceholder, in: .chat)
                }
            case .activity:
                actionRow(icon: "clock", title: "时间线", subtitle: "记录时段并查看全天活动分布") {
                    onDismiss()
                    store.push(.timeTimeline(date: today), in: .home)
                }
                Divider().padding(.leading, 56)
                actionRow(icon: "chart.pie", title: "活动概览", subtitle: "分类占比与近 30 天趋势") {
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
        subtitle: String? = nil,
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
                        .font(.body.weight(.medium))
                        .foregroundColor(palette.ink)
                    if let subtitle {
                        Text(subtitle)
                            .font(.footnote)
                            .foregroundColor(palette.mute)
                    }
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
