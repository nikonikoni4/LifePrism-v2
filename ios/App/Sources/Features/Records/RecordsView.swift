import LifePrismBootstrap
import LifePrismShared
import RecordsContext
import SwiftUI

private enum RecordTab: String, CaseIterable {
    case feed = "手记", table = "表格", chart = "图表"
    var icon: String {
        switch self {
        case .feed: return "rectangle.split.2x1"
        case .table: return "tablecells"
        case .chart: return "chart.xyaxis.line"
        }
    }
}

private enum RecordScope: Equatable {
    case all, manual, external, type(String)

    func contains(_ row: RecordRow) -> Bool {
        switch self {
        case .all: return true
        case .manual: return row.record.sourceKind == .manual
        case .external: return row.record.sourceKind == .external
        case .type(let id): return row.record.sourceKind == .manual && row.record.typeId == id
        }
    }
}

private enum RecordSheet: Identifiable {
    case types, createType, newType, calendar
    var id: Self { self }
}

private struct RecordSession: Identifiable {
    let id = UUID()
    let workspace: RecordWorkspace
    let type: CustomRecordType?
    let row: RecordRow?
}

struct RecordsView: View {
    @ObservedObject var store: AppStore
    @State private var scope: RecordScope
    @State private var interval: RecordInterval
    @State private var tab = RecordTab.feed
    @State private var ascending = false
    @State private var query = ""
    @State private var searching = false
    @State private var pendingCreation: Bool
    @State private var sheet: RecordSheet?
    @State private var editor: RecordSession?
    @State private var pendingNewTypeEditor: CustomRecordType?
    @State private var workspace: RecordWorkspace?
    @State private var failed = false
    @State private var retry = 0
    @State private var loadedWeeks = 1
    @State private var loadingEarlier = false
    @FocusState private var focus: Bool
    @Environment(\.dismiss) private var dismiss

    init(
        store: AppStore, external: Bool, day: String?,
        initialTypeId: String? = nil, initialQuery: String = "", createOnOpen: Bool = false
    ) {
        self.store = store
        if let typeId = initialTypeId, !external {
            _scope = State(initialValue: .type(typeId))
        } else {
            _scope = State(initialValue: external ? .external : .all)
        }
        _query = State(initialValue: initialQuery)
        _searching = State(initialValue: !initialQuery.isEmpty)
        _pendingCreation = State(initialValue: createOnOpen && !external)
        _interval = State(initialValue: RecordInterval(day: day))
    }

    private var palette: LifePrismPalette { store.palette }
    private var accent: Color { palette.phase.isDark ? palette.diaryAccent : Color(lpHex: "#a03f30") }
    private var manual: [CustomRecordType] { workspace?.types.filter { $0.sourceKind == .manual } ?? [] }
    private var selected: CustomRecordType? { manual.first { scope == .type($0.id) } }
    private var title: String {
        switch scope {
        case .all: return "全部记录"
        case .external: return "外部导入"
        case .manual: return "手动记录"
        case .type: return selected?.name ?? "手动记录"
        }
    }
    private var canCreate: Bool {
        scope != .external && selected?.archived != true
    }

    private var initialType: CustomRecordType? {
        guard canCreate else { return nil }
        return selected ?? manual.first { !$0.archived }
    }

    private var windowStartDay: String {
        guard interval.start == nil else { return interval.start! }
        return DateFormatters.shiftDateString(todayLocalDateString(), byDays: -(loadedWeeks * 7 - 1))
    }

    private var windowEndDay: String { interval.end ?? todayLocalDateString() }

    private var canLoadEarlier: Bool {
        interval.start == nil && workspace?.hasEarlier == true
    }

    private var matchingRows: [RecordRow] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return workspace?.rows.filter { interval.includes($0.day) && $0.matches(term) } ?? []
    }

    private var rows: [RecordRow] {
        let subset = matchingRows.filter(scope.contains)
        return ascending ? Array(subset.reversed()) : subset
    }

    var body: some View {
        let visible = rows
        VStack(spacing: 0) {
            header(count: visible.count)
            if searching { searchField }
            if workspace != nil {
                tabs
                if let a = interval.start, let b = interval.end {
                    Button { interval = RecordInterval() } label: {
                        HStack {
                            Text(a == b ? a : "\(a) 至 \(b)")
                            Image(systemName: "xmark")
                        }.font(.footnote).foregroundColor(accent).frame(minHeight: 44)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                if canLoadEarlier {
                    Button {
                        loadingEarlier = true
                        loadedWeeks += 1
                    } label: {
                        HStack(spacing: 6) {
                            if loadingEarlier { ProgressView().controlSize(.small) }
                            Text("加载更早 7 天")
                        }.frame(maxWidth: .infinity, minHeight: 40)
                    }.font(.footnote).foregroundColor(accent)
                }
            }
            if failed {
                Button("读取记录失败，点此重试") { retry += 1 }
                    .foregroundColor(accent).padding()
            }
            if let workspace {
                content(workspace, visible)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                Spacer()
                if !failed { ProgressView("正在读取记录…") }
                Spacer()
            }
        }
        .padding(.horizontal, 14)
        .background(palette.diaryCanvas.ignoresSafeArea())
        .tint(accent)
        .customBackNavigation(sheet == nil && editor == nil && pendingNewTypeEditor == nil ? .pop : .blocked)
        .task(id: "\(store.dataVersion)-\(retry)-\(loadedWeeks)-\(windowStartDay)-\(windowEndDay)") {
            do {
                let latest = try await store.runOnStorage {
                    try $0.recordWorkspace(startDay: windowStartDay, endDay: windowEndDay)
                }
                if Task.isCancelled { return }
                if case .type(let id) = scope, !latest.types.contains(where: { $0.id == id }) { scope = .manual }
                workspace = latest
                if pendingCreation {
                    pendingCreation = false
                    if canCreate && sheet == nil && editor == nil { sheet = .createType }
                }
                loadingEarlier = false
                failed = false
            } catch {
                loadingEarlier = false
                if !Task.isCancelled { failed = true }
            }
        }
        .onChange(of: interval) { _ in loadedWeeks = 1 }
        .sheet(item: $sheet, onDismiss: openPendingCreatedEditor) { page in
            Group {
                switch page {
                case .types: typePicker
                case .createType: createTypePicker
                case .newType:
                    NavigationStack {
                        RecordTypeCreatorView(
                            store: store,
                            existingTypes: workspace?.types ?? [],
                            accent: accent,
                            onClose: { sheet = nil },
                            onCreated: handleCreatedType
                        )
                    }
                    .presentationDetents([.fraction(0.9), .large])
                    .presentationDragIndicator(.visible)
                case .calendar: RecordCalendar(range: interval) { interval = $0 }
                }
            }.tint(accent)
        }
        .fullScreenCover(item: $editor) { session in
            RecordEditorView(store: store, workspace: session.workspace, type: session.type, row: session.row) { saved in
                editor = nil
                if let saved {
                    if session.row == nil { tab = .feed }
                    let day = DateFormatters.utcMicrosToLocalDateKey(saved.occurredAt) ?? ""
                    store.showToast(interval.includes(day) && query.isEmpty ? "已保存" : "已保存，可清除筛选查看")
                } else { store.showToast("已删除") }
            }.tint(accent)
        }
    }

    private func header(count: Int) -> some View {
        HStack(spacing: 0) {
            Button { dismiss() } label: { Image(systemName: "chevron.left").font(.title3).frame(width: 40, height: 44) }
                .accessibilityLabel("返回")
            Button { sheet = .types } label: {
                HStack(spacing: 5) {
                    Text(title).font(.system(size: 21, weight: .bold)).lineLimit(1).minimumScaleFactor(0.76)
                    Image(systemName: "chevron.down").font(.caption).foregroundColor(.secondary)
                }.frame(minHeight: 44)
            }.disabled(workspace == nil).accessibilityHint("切换记录类型")
            ViewThatFits(in: .horizontal) {
                Text("\(count) 条").font(.caption).foregroundColor(.secondary).fixedSize().padding(.leading, 6)
                Color.clear.frame(width: 0, height: 1)
            }.layoutPriority(-1)
            Spacer(minLength: 0)
            if workspace != nil {
                Button {
                    if searching { query = "" }
                    searching.toggle()
                    focus = searching
                } label: { Image(systemName: "magnifyingglass").frame(width: 44, height: 44) }
                    .accessibilityLabel("搜索记录")
                Button { focus = false; sheet = .calendar } label: {
                    Image(systemName: "calendar").foregroundColor(interval.start == nil ? palette.ink : accent)
                        .frame(width: 44, height: 44)
                }.accessibilityLabel("日期范围")
                if canCreate {
                    Button { sheet = .createType } label: {
                        Image(systemName: "plus").foregroundColor(palette.phase.isDark ? palette.diaryCanvas : .white)
                            .frame(width: 32, height: 32)
                            .background(accent, in: Circle()).frame(width: 44, height: 44)
                    }.accessibilityLabel("新建记录")
                .disabled(workspace == nil)
                }
            }
        }
        .font(.system(size: 19)).foregroundColor(palette.ink)
        .padding(.leading, -12).padding(.trailing, -6).frame(minHeight: 52)
    }

    private var searchField: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundColor(.secondary)
            TextField("搜索正文、文字字段或转写", text: $query).focused($focus)
                .submitLabel(.search)
            Button("取消") { searching = false; query = "" }.frame(minHeight: 44)
        }
        .font(.subheadline).padding(.horizontal, 10).background(palette.soft, in: RoundedRectangle(cornerRadius: 12))
    }

    private var tabs: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                ForEach(RecordTab.allCases, id: \.self) { item in
                    Button { tab = item } label: {
                        HStack(spacing: 4) {
                            Image(systemName: item.icon)
                            Text(item.rawValue).fontWeight(item == tab ? .semibold : .regular)
                        }
                        .frame(minHeight: 46)
                        .foregroundColor(tab == item ? accent : palette.mute)
                        .overlay(alignment: .bottom) { if tab == item { accent.frame(height: 2) } }
                    }
                }
                Spacer(minLength: 0)
                if tab != .chart {
                    Button { ascending.toggle() } label: {
                        HStack(spacing: 3) {
                            Image(systemName: ascending ? "arrow.up" : "arrow.down")
                            Text(ascending ? "最早在前" : "最新在前")
                        }.font(.caption).foregroundColor(palette.mute).frame(minHeight: 44)
                    }
                }
            }.font(.subheadline).lineLimit(1).minimumScaleFactor(0.75)
            Divider()
        }
    }

    @ViewBuilder private func content(_ model: RecordWorkspace, _ visible: [RecordRow]) -> some View {
        if tab == .chart {
            let types = selected.map { [$0] } ?? model.types.filter {
                scope == .all || $0.sourceKind == (scope == .external ? .external : .manual)
            }
            RecordTrends(rows: visible, types: types)
        } else if visible.isEmpty {
            VStack(spacing: 14) {
                Image(systemName: "pencil.and.outline").font(.largeTitle).foregroundColor(.secondary)
                if !query.isEmpty || interval.start != nil {
                    Text("没有匹配的记录")
                    Button("清除筛选") { query = ""; interval = RecordInterval(); searching = false }
                } else if scope == .external {
                    Text("暂无外部导入记录")
                } else if manual.isEmpty {
                    Text("还没有记录类型")
                    Text("可在这里创建，或从 Windows 同步。").font(.subheadline).foregroundColor(.secondary)
                    Button("新建记录类型") { sheet = .newType }
                        .buttonStyle(.borderedProminent)
                } else {
                    Text("还没有记录")
                    if initialType != nil { Button("写下第一条记录") { sheet = .createType } }
                }
            }.multilineTextAlignment(.center).padding(.top, 72).padding(.horizontal, 16)
        } else if tab == .table {
            RecordTable(rows: visible, type: selected, palette: palette) { open($0) }
        } else {
            RecordFeed(store: store, rows: visible) { open($0) }
        }
    }

    private func open(_ row: RecordRow?) {
        guard let workspace else { return }
        focus = false
        editor = RecordSession(workspace: workspace, type: row == nil ? initialType : row?.type, row: row)
    }

    private func openNew(_ type: CustomRecordType) {
        guard let workspace else { return }
        focus = false
        sheet = nil
        editor = RecordSession(workspace: workspace, type: type, row: nil)
    }

    private func handleCreatedType(_ created: CustomRecordType, startWriting: Bool) {
        if startWriting { pendingNewTypeEditor = created }
        sheet = nil
        store.showToast("已创建类型「\(created.name)」")
    }

    private func openPendingCreatedEditor() {
        guard let created = pendingNewTypeEditor else { return }
        pendingNewTypeEditor = nil
        let startDay = windowStartDay
        let endDay = windowEndDay
        Task { @MainActor in
            let refreshed = try? await store.runOnStorage {
                try $0.recordWorkspace(startDay: startDay, endDay: endDay)
            }
            if let refreshed {
                workspace = refreshed
                focus = false
                editor = RecordSession(workspace: refreshed, type: created, row: nil)
            }
        }
    }

    private var createTypePicker: some View {
        let activeManual = manual.filter { !$0.archived }
        return NavigationStack {
            VStack(spacing: 0) {
                NavigationLink {
                    RecordTypeCreatorView(
                        store: store,
                        existingTypes: workspace?.types ?? [],
                        accent: accent,
                        onClose: { sheet = nil },
                        onCreated: handleCreatedType,
                        nested: true
                    )
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "plus.circle")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundColor(accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("新建记录类型")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(accent)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .background(palette.diarySurface, in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(palette.diaryBorder, lineWidth: 1))
                }
                .accessibilityIdentifier("records.createType")
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(palette.diaryCanvas)

                Divider()

                List {
                    Section("选择已有类型（\(activeManual.count)）") {
                        if activeManual.isEmpty {
                            Text("还没有可用的手动记录类型")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        } else {
                            ForEach(activeManual) { type in
                                Button { openNew(type) } label: {
                                    HStack(spacing: 10) {
                                        RecordBadge(type: type)
                                        if !type.fields.isEmpty {
                                            Text("\(type.fields.count) 字段")
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right").font(.caption).foregroundColor(.secondary)
                                    }.frame(minHeight: 40)
                                }
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
            .navigationTitle("新建记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button { sheet = nil } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("关闭")
                }
            }
        }
        .presentationDetents([.fraction(0.85), .large]).presentationDragIndicator(.visible)
    }

    private var typePicker: some View {
        let all = matchingRows
        let counts = Dictionary(grouping: all, by: { $0.record.typeId }).mapValues(\.count)
        return NavigationStack {
            List {
                choice(.all, label: "全部记录", icon: "square.stack.3d.up", count: all.count)
                choice(.manual, label: "手动记录", icon: "pencil",
                       count: all.filter { $0.record.sourceKind == .manual }.count)
                Section("记录类型") {
                    ForEach(manual) { type in
                        choice(.type(type.id), label: type.name, icon: type.recordSymbol,
                               count: counts[type.id] ?? 0, color: Color(lpHex: type.color),
                               note: type.archived ? "已归档" : nil)
                    }
                }
                Section {
                    choice(.external, label: "外部导入", icon: "tray.and.arrow.down",
                           count: all.filter { $0.record.sourceKind == .external }.count, note: "只读")
                }
            }
            .navigationTitle("选择记录类型").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) {
                Button { sheet = nil } label: { Image(systemName: "xmark") }.accessibilityLabel("关闭")
            } }
        }
        .presentationDetents([.fraction(0.8), .large]).presentationDragIndicator(.visible)
    }

    private func choice(_ target: RecordScope, label: String, icon: String, count: Int,
                        color: Color = .primary, note: String? = nil) -> some View {
        Button { scope = target; sheet = nil } label: {
            HStack {
                Image(systemName: icon).frame(width: 24).foregroundColor(color)
                Text(label).foregroundColor(.primary)
                if let note { Text(note).font(.caption).foregroundColor(.secondary) }
                Spacer()
                if scope == target { Image(systemName: "checkmark").foregroundColor(accent) }
                Text(String(count)).font(.footnote).foregroundColor(.secondary)
            }.frame(minHeight: 44)
        }
        .accessibilityAddTraits(scope == target ? .isSelected : [])
        .listRowBackground(scope == target ? accent.opacity(0.1) : Color(uiColor: .secondarySystemGroupedBackground))
    }
}
