import LifePrismShared
import SwiftUI
import TimeBlocksContext

enum TimeBlockEditorMode: Identifiable, Sendable {
    case create(dateString: String, startMinutes: Int, endMinutes: Int)
    case edit(dateString: String, block: TimeBlock)

    var id: String {
        switch self {
        case .create(let d, let s, let e): return "create-\(d)-\(s)-\(e)"
        case .edit(_, let b): return "edit-\(b.id)-\(b.syncSeq)"
        }
    }

    var dateString: String {
        switch self {
        case .create(let d, _, _): return d
        case .edit(let d, _): return d
        }
    }
}

/// Simplified 3-field Time Block editor sheet: 内容 (1..200) + 时间 (start/end + quick duration chips) + 颜色 (10 soft pastels).
struct TimeBlockEditorSheet: View {
    @ObservedObject var store: AppStore
    let mode: TimeBlockEditorMode
    let onSaved: (String) -> Void
    let onDismiss: () -> Void

    @State private var content: String
    @State private var startDate: Date
    @State private var endDate: Date
    @State private var endIsMidnight24: Bool
    @State private var selectedColorHex: String
    @State private var errorMessage: String?
    @State private var confirmingDelete = false
    @State private var isSubmitting = false

    private var palette: LifePrismPalette { store.palette }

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
        case .create(let day, let sMin, let eMin):
            let clampedStart = max(0, min(1425, sMin))
            let clampedEnd = max(clampedStart + 15, min(1440, eMin))
            _content = State(initialValue: "")
            _startDate = State(initialValue: TimeFormatting.localDateForDayMinutes(dateString: day, minutes: clampedStart))
            _endDate = State(initialValue: TimeFormatting.localDateForDayMinutes(dateString: day, minutes: min(1439, clampedEnd)))
            _endIsMidnight24 = State(initialValue: clampedEnd >= 1440)
            _selectedColorHex = State(initialValue: TimeBlockSwatch.palette[0].fillHex)

        case .edit(let day, let block):
            let bounds = try? localDayUtcBounds(dateString: day)
            let dayStartUs = bounds.flatMap { try? parseUtcMicros($0.startUtc) }
            let dayEndUs = bounds.flatMap { try? parseUtcMicros($0.endUtc) }
            let sUs = try? parseUtcMicros(block.startedAt)
            let eUs = try? parseUtcMicros(block.endedAt)

            let startMinutes: Int = {
                if let s = sUs, let ds = dayStartUs, s <= ds { return 0 }
                if let d = DateFormatters.utcMicrosToLocalDate(block.startedAt) {
                    return TimeFormatting.minutesOfDay(from: d)
                }
                return 9 * 60
            }()
            let isEnd24: Bool = {
                if let e = eUs, let de = dayEndUs, e >= de { return true }
                return false
            }()
            let endMinutes: Int = {
                if isEnd24 { return 1439 }
                if let d = DateFormatters.utcMicrosToLocalDate(block.endedAt) {
                    return TimeFormatting.minutesOfDay(from: d)
                }
                return 10 * 60
            }()

            _content = State(initialValue: block.content)
            _startDate = State(initialValue: TimeFormatting.localDateForDayMinutes(dateString: day, minutes: startMinutes))
            _endDate = State(initialValue: TimeFormatting.localDateForDayMinutes(dateString: day, minutes: endMinutes))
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

    private var durationLabel: String {
        let diff = endMinutes - startMinutes
        if diff > 0 {
            return TimeFormatting.durationChinese(Double(diff * 60))
        }
        return "时间无效"
    }

    private var selectedSwatch: TimeBlockSwatch {
        TimeBlockSwatch.resolve(selectedColorHex)
    }

    private let swatchColumns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 5)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // 1. 内容
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            Text("内容")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(palette.ink)
                            Spacer()
                            Text("\(content.unicodeScalars.count)/200")
                                .font(.system(size: 12))
                                .foregroundColor(content.unicodeScalars.count > 200 ? palette.danger : palette.mute)
                                .monospacedDigit()
                        }

                        ZStack(alignment: .topLeading) {
                            if content.isEmpty {
                                Text("输入这段时间在做什么…")
                                    .font(.system(size: 15))
                                    .foregroundColor(palette.mute.opacity(0.65))
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 12)
                                    .allowsHitTesting(false)
                            }
                            TextEditor(text: $content)
                                .font(.system(size: 15))
                                .foregroundColor(palette.ink)
                                .frame(minHeight: 74, maxHeight: 110)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .scrollContentBackground(.hidden)
                                .onChange(of: content) { newValue in
                                    errorMessage = nil
                                    if newValue.unicodeScalars.count > 200 {
                                        content = String(newValue.unicodeScalars.prefix(200))
                                    }
                                }
                        }
                        .background(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .fill(palette.card)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                                        .stroke(palette.line, lineWidth: 1)
                                )
                        )
                    }

                    // 2. 时间
                    VStack(alignment: .leading, spacing: 9) {
                        HStack {
                            Text("时间（\(mode.dateString)）")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(palette.ink)
                            Spacer()
                            Text(durationLabel)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(endMinutes > startMinutes ? palette.brand : palette.danger)
                                .monospacedDigit()
                        }

                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("开始")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(palette.mute)
                                DatePicker(
                                    "",
                                    selection: $startDate,
                                    displayedComponents: .hourAndMinute
                                )
                                .labelsHidden()
                                .onChange(of: startDate) { _ in
                                    errorMessage = nil
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .padding(.horizontal, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(palette.card)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .stroke(palette.line, lineWidth: 1)
                                    )
                            )

                            Image(systemName: "arrow.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(palette.mute)

                            VStack(alignment: .leading, spacing: 3) {
                                Text("结束")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(palette.mute)
                                if endIsMidnight24 {
                                    Button {
                                        endIsMidnight24 = false
                                    } label: {
                                        Text("24:00")
                                            .font(.system(size: 16, weight: .semibold))
                                            .monospacedDigit()
                                            .foregroundColor(palette.ink)
                                            .frame(height: 34)
                                    }
                                    .buttonStyle(.plain)
                                } else {
                                    DatePicker(
                                        "",
                                        selection: $endDate,
                                        displayedComponents: .hourAndMinute
                                    )
                                    .labelsHidden()
                                    .onChange(of: endDate) { _ in
                                        errorMessage = nil
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .padding(.horizontal, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(palette.card)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .stroke(palette.line, lineWidth: 1)
                                    )
                            )
                        }

                        HStack(spacing: 8) {
                            quickDurationButton(title: "+30分", minutes: 30)
                            quickDurationButton(title: "+1小时", minutes: 60)
                            quickDurationButton(title: "+2小时", minutes: 120)
                        }
                    }

                    // 3. 颜色
                    VStack(alignment: .leading, spacing: 9) {
                        HStack {
                            Text("颜色")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(palette.ink)
                            Spacer()
                            Text(selectedSwatch.name)
                                .font(.system(size: 12.5))
                                .foregroundColor(palette.mute)
                        }

                        LazyVGrid(columns: swatchColumns, spacing: 10) {
                            ForEach(TimeBlockSwatch.palette) { swatch in
                                let isSelected = swatch.fillHex == selectedColorHex.lowercased()
                                Button {
                                    selectedColorHex = swatch.fillHex
                                } label: {
                                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                                        .fill(Color(lpHex: swatch.fillHex))
                                        .frame(height: 38)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                                .stroke(
                                                    isSelected ? palette.ink : Color.black.opacity(0.08),
                                                    lineWidth: isSelected ? 2.5 : 1
                                                )
                                        )
                                        .overlay(
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 13, weight: .bold))
                                                .foregroundColor(Color(lpHex: swatch.inkHex))
                                                .opacity(isSelected ? 1 : 0)
                                        )
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("颜色 \(swatch.name)")
                            }
                        }
                    }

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

                    // Action Footer
                    HStack(spacing: 10) {
                        if isEdit {
                            Button {
                                if confirmingDelete {
                                    Task { await performDelete() }
                                } else {
                                    confirmingDelete = true
                                }
                            } label: {
                                Label(confirmingDelete ? "确认删除" : "删除", systemImage: "trash")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(palette.danger)
                                    .padding(.horizontal, 14)
                                    .frame(height: 44)
                                    .background(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(palette.danger.opacity(confirmingDelete ? 0.2 : 0.1))
                                    )
                            }
                            .buttonStyle(.plain)
                            .disabled(isSubmitting)
                        }

                        Spacer()

                        Button("取消", action: onDismiss)
                            .font(.system(size: 14.5, weight: .medium))
                            .foregroundColor(palette.mute)
                            .padding(.horizontal, 14)
                            .frame(height: 44)
                            .disabled(isSubmitting)

                        Button {
                            Task { await performSave() }
                        } label: {
                            Group {
                                if isSubmitting {
                                    ProgressView()
                                        .tint(palette.onBrand)
                                } else {
                                    Text("保存")
                                        .font(.system(size: 15, weight: .semibold))
                                }
                            }
                            .foregroundColor(palette.onBrand)
                            .frame(minWidth: 84)
                            .frame(height: 44)
                            .padding(.horizontal, 16)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(palette.brand)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(isSubmitting)
                    }
                    .padding(.top, 4)
                }
                .padding(18)
            }
            .background(palette.base.ignoresSafeArea())
            .navigationTitle(isEdit ? "编辑时段记录" : "新建时段记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", action: onDismiss)
                        .disabled(isSubmitting)
                }
            }
        }
    }

    private func quickDurationButton(title: String, minutes: Int) -> some View {
        Button {
            let nextEnd = min(1440, startMinutes + minutes)
            if nextEnd >= 1440 {
                endIsMidnight24 = true
            } else {
                endIsMidnight24 = false
                endDate = TimeFormatting.localDateForDayMinutes(dateString: mode.dateString, minutes: nextEnd)
            }
            errorMessage = nil
        } label: {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(palette.ink)
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(palette.card)
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .stroke(palette.line, lineWidth: 1)
                        )
                )
        }
        .buttonStyle(.plain)
    }

    private func performSave() async {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "请填写时段记录内容"
            return
        }
        let sMin = startMinutes
        let eMin = endMinutes
        guard eMin > sMin else {
            errorMessage = "结束时间必须晚于开始时间"
            return
        }
        guard let startIso = TimeFormatting.dayMinutesToUtcIso(dateString: mode.dateString, minutes: sMin),
              let endIso = TimeFormatting.dayMinutesToUtcIso(dateString: mode.dateString, minutes: eMin)
        else {
            errorMessage = "无法解析时间范围"
            return
        }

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
