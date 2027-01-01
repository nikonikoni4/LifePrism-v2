import LifePrismShared
import SwiftUI
import TimeBlocksContext

enum TimeBlockEditorMode: Identifiable, Sendable {
    case create(dateString: String, startMinutes: Int, endMinutes: Int, endSecond: Int = 0)
    case edit(dateString: String, block: TimeBlock)

    var id: String {
        switch self {
        case .create(let d, let s, let e, let sec): return "create-\(d)-\(s)-\(e)-\(sec)"
        case .edit(_, let b): return "edit-\(b.id)-\(b.syncSeq)"
        }
    }

    var dateString: String {
        switch self {
        case .create(let d, _, _, _): return d
        case .edit(let d, _): return d
        }
    }
}

/// Simplified 3-field Time Block editor sheet:
/// - 内容 (1..200) with familiar `keyboard.chevron.compact.down` dismiss button (matching Diary & Mood)
/// - 时间 (sleek unified `HH:MM → HH:MM` bar with inline collapsible Chinese wheel picker + quick duration chips)
/// - 颜色 (10 compact soft pastel swatches)
struct TimeBlockEditorSheet: View {
    private enum ActiveTimeField {
        case start
        case end
    }

    @ObservedObject var store: AppStore
    let mode: TimeBlockEditorMode
    private let showsDates: Bool
    let onSaved: (String) -> Void
    let onDismiss: () -> Void

    @State private var content: String
    @State private var startDate: Date
    @State private var endDate: Date
    @State private var startSecond: Int
    @State private var endSecond: Int
    @State private var endIsMidnight24: Bool
    @State private var selectedColorHex: String
    @State private var activeTimeField: ActiveTimeField?
    @State private var errorMessage: String?
    @State private var confirmingDelete = false
    @State private var confirmClose = false
    @State private var initial: Draft?

    private struct Endpoint: Equatable {
        let day: String
        let seconds: Int

        func timestamp(initial: Endpoint?, original: String?) -> String? {
            // A time picker cannot round-trip fractional seconds or a repeated local hour.
            if self == initial, let original { return original }
            return daySecondsToUtcIso(dateString: day, secondsOfDay: seconds)
        }
    }

    private struct Draft: Equatable {
        let content: String
        let start: Endpoint
        let end: Endpoint
        let color: String
    }
    private var draft: Draft {
        Draft(
            content: content,
            start: Endpoint(day: DateFormatters.localDateString(from: startDate), seconds: startTotalSeconds),
            end: Endpoint(day: DateFormatters.localDateString(from: endDate), seconds: endTotalSeconds),
            color: selectedColorHex
        )
    }
    private var hasChanges: Bool { initial.map { $0 != draft } ?? false }
    @State private var isSubmitting = false
    @FocusState private var isContentFocused: Bool

    private var palette: LifePrismPalette { store.palette }
    private var isDark: Bool { palette.phase.isDark }

    private var isEdit: Bool {
        if case .edit = mode { return true }
        return false
    }

    private var editingBlock: TimeBlock? {
        if case .edit(_, let block) = mode { return block }
        return nil
    }

    init(
        store: AppStore,
        mode: TimeBlockEditorMode,
        onSaved: @escaping (String) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.mode = mode
        self.onSaved = onSaved
        self.onDismiss = onDismiss

        switch mode {
        case .create(let day, let sMin, let eMin, let eSec):
            showsDates = false
            let clampedStart = max(0, min(1439, sMin))
            let clampedEnd = max(0, min(1440, eMin))
            let isMidnight = clampedEnd >= 1440
            _content = State(initialValue: "")
            _startDate = State(initialValue: TimeFormatting.localDateForDayMinutes(dateString: day, minutes: clampedStart))
            _endDate = State(initialValue: TimeFormatting.localDateForDayMinutes(dateString: day, minutes: min(1439, clampedEnd)))
            _startSecond = State(initialValue: 0)
            _endSecond = State(initialValue: isMidnight ? 0 : max(0, min(59, eSec)))
            _endIsMidnight24 = State(initialValue: isMidnight)
            _selectedColorHex = State(initialValue: TimeBlockSwatch.palette[0].fillHex)

        case .edit(let day, let block):
            // The card is clipped to one day. The editor works on the whole saved interval.
            let start = DateFormatters.utcMicrosToLocalDate(block.startedAt)
                ?? TimeFormatting.localDateForDayMinutes(dateString: day, minutes: 9 * 60)
            let end = DateFormatters.utcMicrosToLocalDate(block.endedAt)
                ?? TimeFormatting.localDateForDayMinutes(dateString: day, minutes: 10 * 60)
            let startDay = DateFormatters.localDateString(from: start)
            let endOfDay = try? localDayUtcBounds(dateString: startDay).endUtc
            let isEnd24 = block.endedAt == endOfDay
            showsDates = !isEnd24 && startDay != DateFormatters.localDateString(from: end)
            _content = State(initialValue: block.content)
            _startDate = State(initialValue: start)
            _endDate = State(initialValue: isEnd24
                ? TimeFormatting.localDateForDayMinutes(dateString: startDay, minutes: 1439) : end)
            _startSecond = State(initialValue: TimeFormatting.secondsComponent(from: start))
            _endSecond = State(initialValue: isEnd24 ? 0 : TimeFormatting.secondsComponent(from: end))
            _endIsMidnight24 = State(initialValue: isEnd24)
            _selectedColorHex = State(initialValue: block.color.lowercased())
        }
    }

    private var startMinutes: Int {
        TimeFormatting.minutesOfDay(from: startDate)
    }

    private var endMinutes: Int {
        endIsMidnight24 ? 1440 : TimeFormatting.minutesOfDay(from: endDate)
    }

    private var startTotalSeconds: Int {
        startMinutes * 60 + startSecond
    }

    private var endTotalSeconds: Int {
        endIsMidnight24 ? 86_400 : (endMinutes * 60 + endSecond)
    }

    private var timeRange: (start: String, end: String, duration: Double)? {
        let current = draft
        guard let start = current.start.timestamp(initial: initial?.start, original: editingBlock?.startedAt),
              let end = current.end.timestamp(initial: initial?.end, original: editingBlock?.endedAt),
              let startUs = try? parseUtcMicros(start),
              let endUs = try? parseUtcMicros(end), endUs > startUs
        else { return nil }
        return (start, end, Double(endUs - startUs) / 1_000_000)
    }

    private var selectedSwatch: TimeBlockSwatch {
        TimeBlockSwatch.resolve(selectedColorHex)
    }

    private let swatchColumns = Array(repeating: GridItem(.flexible(), spacing: 9), count: 5)

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    contentSection
                    timeSection
                    colorSection

                    if let err = errorMessage {
                        Text(err)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(palette.danger)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(palette.danger.opacity(0.12))
                            )
                    }

                    if isEdit {
                        Button("删除时段记录", role: .destructive) {
                            isContentFocused = false
                            confirmingDelete = true
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .disabled(isSubmitting)
                        .alert("删除这条时段记录？", isPresented: $confirmingDelete) {
                            Button("取消", role: .cancel) {}
                            Button("确认删除", role: .destructive) { Task { await performDelete() } }
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 22)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(palette.base.ignoresSafeArea())
            .navigationTitle(isEdit ? "编辑时段记录" : "新建时段记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        isContentFocused = false
                        if hasChanges { confirmClose = true } else { onDismiss() }
                    }
                    .disabled(isSubmitting)
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        isContentFocused = false
                        Task { await performSave() }
                    } label: {
                        if isSubmitting {
                            ProgressView()
                        } else {
                            Text("保存")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(isSubmitting)
                }

            }
        }
        .onAppear { if initial == nil { initial = draft } }
        .interactiveDismissDisabled(hasChanges || isSubmitting)
        .confirmDiscard($confirmClose, discard: onDismiss)
    }

    // MARK: - 1. 内容

    private var contentSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text("内容")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(palette.ink)
                Spacer()
                Text("\(content.unicodeScalars.count)/200")
                    .font(.system(size: 12))
                    .foregroundColor(content.unicodeScalars.count > 200 ? palette.danger : palette.mute)
                    .monospacedDigit()
                if isContentFocused {
                    Button {
                        isContentFocused = false
                    } label: {
                        Image(systemName: "keyboard.chevron.compact.down")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(palette.brand)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Capsule(style: .continuous).fill(palette.soft))
                    }
                    .buttonStyle(.plain)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    .accessibilityLabel("收起键盘")
                }
            }

            ZStack(alignment: .topLeading) {
                if content.isEmpty {
                    Text("输入这段时间在做什么…")
                        .font(.system(size: 15))
                        .foregroundColor(palette.mute.opacity(0.65))
                        .padding(.horizontal, 13)
                        .padding(.vertical, 11)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $content)
                    .accessibilityLabel("时段内容")
                    .focused($isContentFocused)
                    .font(.system(size: 15))
                    .foregroundColor(palette.ink)
                    .frame(minHeight: 68, maxHeight: 96)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .scrollContentBackground(.hidden)
                    .onChange(of: content) { newValue in
                        errorMessage = nil
                        if newValue.unicodeScalars.count > 200 {
                            content = String(newValue.unicodeScalars.prefix(200))
                        }
                    }
                    .onChange(of: isContentFocused) { focused in
                        if focused {
                            activeTimeField = nil
                        }
                    }
            }
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(palette.card)
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .stroke(isContentFocused ? palette.brand.opacity(0.6) : palette.line, lineWidth: isContentFocused ? 1.2 : 1)
                    )
            )
        }
    }

    // MARK: - 2. 时间 (Unified Sleek Bar + Collapsible Wheel Picker)

    private var timeSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(showsDates ? "时间" : "时间（\(mode.dateString)）")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(palette.ink)
                Spacer()
                Text(timeRange.map { TimeFormatting.durationChinese($0.duration) } ?? "结束时间应晚于开始")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(timeRange != nil ? palette.brand : palette.danger)
                    .monospacedDigit()
            }

            // Unified single-surface time range bar
            HStack(spacing: 0) {
                timeSlotButton(
                    caption: showsDates ? "开始 · \(draft.start.day)" : "开始",
                    clockText: TimeFormatting.clockHHMM(minutes: Double(startMinutes)),
                    isActive: activeTimeField == .start
                ) {
                    isContentFocused = false
                    withAnimation(.easeInOut(duration: 0.2)) {
                        activeTimeField = (activeTimeField == .start) ? nil : .start
                    }
                }

                Image(systemName: "arrow.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(palette.mute.opacity(0.7))
                    .padding(.horizontal, 6)

                timeSlotButton(
                    caption: showsDates ? "结束 · \(draft.end.day)" : "结束",
                    clockText: TimeFormatting.clockHHMM(minutes: Double(endMinutes)),
                    isActive: activeTimeField == .end
                ) {
                    isContentFocused = false
                    withAnimation(.easeInOut(duration: 0.2)) {
                        activeTimeField = (activeTimeField == .end) ? nil : .end
                    }
                }
            }
            .padding(5)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(palette.card)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(palette.line, lineWidth: 1)
                    )
            )

            // Inline wheel picker (no ugly nested compact gray pill!)
            if let field = activeTimeField {
                VStack(spacing: 4) {
                    HStack {
                        Text(field == .start ? "调整开始时间" : "调整结束时间")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(palette.mute)
                        Spacer()
                        if field == .end {
                            Button {
                                endIsMidnight24.toggle()
                                endSecond = 0
                                errorMessage = nil
                            } label: {
                                Text("24:00")
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundColor(endIsMidnight24 ? palette.onBrand : palette.brand)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(
                                        Capsule(style: .continuous)
                                            .fill(endIsMidnight24 ? palette.brand : palette.soft)
                                    )
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(endIsMidnight24 ? .isSelected : [])
                        }
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                activeTimeField = nil
                            }
                        } label: {
                            Text("完成")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(palette.brand)
                                .padding(.horizontal, 8)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 10)

                    if showsDates {
                        DatePicker(
                            field == .start ? "开始日期" : "结束日期",
                            selection: field == .start ? $startDate : $endDate,
                            displayedComponents: .date
                        )
                        .datePickerStyle(.compact)
                        .environment(\.locale, Locale(identifier: "zh_CN"))
                        .padding(.horizontal, 12)
                    }

                    if field == .start {
                        DatePicker(
                            "开始时间",
                            selection: $startDate,
                            displayedComponents: .hourAndMinute
                        )
                        .datePickerStyle(.wheel)
                        .labelsHidden()
                        .environment(\.locale, Locale(identifier: "zh_CN"))
                        .frame(height: 148)
                        .clipped()
                        .onChange(of: startDate) { _ in
                            startSecond = 0
                            errorMessage = nil
                        }
                    } else {
                        DatePicker(
                            "结束时间",
                            selection: Binding(
                                get: { endDate },
                                set: { newVal in
                                    endIsMidnight24 = false
                                    endSecond = 0
                                    endDate = newVal
                                    errorMessage = nil
                                }
                            ),
                            displayedComponents: .hourAndMinute
                        )
                        .datePickerStyle(.wheel)
                        .labelsHidden()
                        .environment(\.locale, Locale(identifier: "zh_CN"))
                        .frame(height: 148)
                        .clipped()
                        .opacity(endIsMidnight24 ? 0.45 : 1)
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(palette.card)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(palette.brand.opacity(0.28), lineWidth: 1)
                        )
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            HStack(spacing: 8) {
                quickDurationButton(title: "+30分", minutes: 30)
                quickDurationButton(title: "+1小时", minutes: 60)
                quickDurationButton(title: "+2小时", minutes: 120)
            }
        }
    }

    private func timeSlotButton(
        caption: String,
        clockText: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Text(caption)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(isActive ? palette.brand : palette.mute)
                Text(clockText)
                    .font(.system(size: 21, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(isActive ? palette.brand : palette.ink)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isActive ? palette.soft : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func quickDurationButton(title: String, minutes: Int) -> some View {
        Button {
            isContentFocused = false
            let startDay = draft.start.day
            let nextEnd = startMinutes + minutes
            let intoNextDay = showsDates && nextEnd > 1440
            let day = intoNextDay ? DateFormatters.shiftDateString(startDay, byDays: 1) : startDay
            endSecond = 0
            endIsMidnight24 = !intoNextDay && nextEnd >= 1440
            endDate = TimeFormatting.localDateForDayMinutes(
                dateString: day, minutes: intoNextDay ? nextEnd - 1440 : min(1439, nextEnd)
            )
            errorMessage = nil
        } label: {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(palette.ink)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 44)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(palette.card)
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .stroke(palette.line, lineWidth: 0.9)
                        )
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 3. 颜色

    private var colorSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("颜色")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(palette.ink)
                Spacer()
                Text(selectedSwatch.name)
                    .font(.system(size: 12.5))
                    .foregroundColor(palette.mute)
            }

            LazyVGrid(columns: swatchColumns, spacing: 2) {
                ForEach(TimeBlockSwatch.palette) { swatch in
                    let isSelected = swatch.fillHex == selectedColorHex.lowercased()
                    Button {
                        isContentFocused = false
                        selectedColorHex = swatch.fillHex
                    } label: {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(lpHex: swatch.fillHex))
                            .frame(height: 34)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(
                                        isSelected ? palette.ink : Color.black.opacity(isDark ? 0.16 : 0.08),
                                        lineWidth: isSelected ? 2.2 : 0.8
                                    )
                            )
                            .overlay {
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 12.5, weight: .bold))
                                        .foregroundColor(Color(lpHex: swatch.inkHex))
                                        .accessibilityHidden(true)
                                }
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("颜色 \(swatch.name)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
    }

    // MARK: - Persistence

    private func performSave() async {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "请填写时段记录内容"
            return
        }
        guard let range = timeRange else {
            errorMessage = "结束时间必须晚于开始时间"
            return
        }
        let startIso = range.start
        let endIso = range.end
        let colorHex = selectedColorHex.lowercased()
        isSubmitting = true
        defer { isSubmitting = false }

        do {
            if let existing = editingBlock {
                let expected = existing.syncSeq >= 1
                    ? try ExpectedVersion.active(instanceId: store.instanceId, syncSeq: existing.syncSeq)
                    : nil
                try await store.runOnStorageVoid { c in
                    _ = try c.timeBlocks.updateBlock(
                        id: existing.id,
                        content: trimmed,
                        startedAt: startIso,
                        endedAt: endIso,
                        color: colorHex,
                        expected: expected
                    )
                }
                await store.notifyLocalMutation()
                onSaved("已保存时段记录")
            } else {
                try await store.runOnStorageVoid { c in
                    _ = try c.timeBlocks.createBlock(
                        content: trimmed,
                        startedAt: startIso,
                        endedAt: endIso,
                        color: colorHex
                    )
                }
                await store.notifyLocalMutation()
                onSaved("已添加时段记录")
            }
        } catch let SyncCoreError.staleVersion(_) {
            errorMessage = "该记录已在同步中更新，请关闭后重新打开编辑。"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func performDelete() async {
        guard let existing = editingBlock else { return }
        isSubmitting = true
        defer { isSubmitting = false }

        do {
            let expected = existing.syncSeq >= 1
                ? try ExpectedVersion.active(instanceId: store.instanceId, syncSeq: existing.syncSeq)
                : nil
            try await store.runOnStorageVoid { c in
                _ = try c.timeBlocks.deleteBlock(id: existing.id, expected: expected)
            }
            await store.notifyLocalMutation()
            onSaved("已删除时段记录")
        } catch let SyncCoreError.staleVersion(_) {
            errorMessage = "该记录已在同步中更新，请关闭后重试。"
            confirmingDelete = false
        } catch {
            errorMessage = error.localizedDescription
            confirmingDelete = false
        }
    }
}
