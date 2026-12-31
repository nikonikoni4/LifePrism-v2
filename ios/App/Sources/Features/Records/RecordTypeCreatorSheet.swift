import LifePrismBootstrap
import LifePrismShared
import RecordsContext
import SwiftUI

private struct DraftRecordField: Identifiable, Equatable {
    let id = UUID()
    var displayName: String = ""
    var kind: RecordFieldKind = .text
    var unit: String = ""
    var highlight: Bool = false
}

private struct RecordIconChoice: Identifiable {
    let key: String
    let label: String
    var id: String { key }
}

private struct RecordColorChoice: Identifiable {
    let hex: String
    let label: String
    var id: String { hex }
}

private let recordIconChoices: [RecordIconChoice] = [
    RecordIconChoice(key: "NotebookPen", label: "随笔"),
    RecordIconChoice(key: "BookOpen", label: "阅读"),
    RecordIconChoice(key: "Footprints", label: "运动"),
    RecordIconChoice(key: "Coffee", label: "咖啡"),
    RecordIconChoice(key: "Scale", label: "数值"),
    RecordIconChoice(key: "Heart", label: "喜爱"),
    RecordIconChoice(key: "Wallet", label: "消费"),
    RecordIconChoice(key: "Camera", label: "摄影"),
    RecordIconChoice(key: "Leaf", label: "自然"),
]

private let recordColorChoices: [RecordColorChoice] = [
    RecordColorChoice(hex: "#437765", label: "松绿"),
    RecordColorChoice(hex: "#39776a", label: "青黛"),
    RecordColorChoice(hex: "#a16b44", label: "琥珀"),
    RecordColorChoice(hex: "#547aa2", label: "雾蓝"),
    RecordColorChoice(hex: "#8562a0", label: "丁香"),
    RecordColorChoice(hex: "#ae5c48", label: "陶土"),
    RecordColorChoice(hex: "#56637d", label: "岩蓝"),
    RecordColorChoice(hex: "#77815b", label: "苔绿"),
]

private let recordFieldKindChoices: [(RecordFieldKind, String)] = [
    (.text, "文本"),
    (.integer, "整数"),
    (.float, "浮点数"),
]

struct RecordTypeCreatorView: View {
    @ObservedObject var store: AppStore
    let existingTypes: [CustomRecordType]
    let accent: Color
    let onClose: () -> Void
    let onCreated: (CustomRecordType, Bool) -> Void

    @State private var name = ""
    @State private var description = ""
    @State private var iconKey = "NotebookPen"
    @State private var colorHex = "#437765"
    @State private var fields: [DraftRecordField] = []
    @State private var errorText = ""
    @State private var busy = false
    @State private var confirmClose = false
    @State private var returnToPicker = false
    @Environment(\.dismiss) private var dismiss
    var nested = false

    private var hasChanges: Bool {
        !name.isEmpty || !description.isEmpty || iconKey != "NotebookPen" || colorHex != "#437765" || !fields.isEmpty
    }

    private func requestClose(back: Bool = false) {
        guard !busy else { return }
        if hasChanges {
            returnToPicker = back
            confirmClose = true
        } else if back {
            dismiss()
        } else {
            onClose()
        }
    }

    private var palette: LifePrismPalette { store.palette }
    private var selectedColor: Color { Color(lpHex: colorHex) }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedDescription: String { description.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var highlightCount: Int { fields.filter(\.highlight).count }

    private var previewSubtitle: String {
        if !trimmedDescription.isEmpty { return trimmedDescription }
        if fields.isEmpty { return "纯手记类型 · 支持文字、照片、视频与录音" }
        let suffix = highlightCount > 0 ? " · 重点 \(highlightCount) 个" : ""
        return "含 \(fields.count) 个初始字段\(suffix)"
    }

    var body: some View {
        ScrollViewReader { scroll in
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Color.clear.frame(height: 0).id("creator-top")
                        previewCard
                        if !errorText.isEmpty {
                            Text(errorText)
                                .font(.footnote)
                                .foregroundColor(palette.danger)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                                .background(palette.soft, in: RoundedRectangle(cornerRadius: 10))
                        }
                        nameSection
                        iconSection
                        colorSection
                        descriptionSection
                        fieldsSection
                        boundaryNotice
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 22)
                }
                .scrollDismissesKeyboard(.interactively)
                .disabled(busy)

                Divider()
                HStack(spacing: 10) {
                    Button {
                        submit(startWriting: false, scroll: scroll)
                    } label: {
                        Text("仅创建")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(palette.diaryInk)
                            .frame(minHeight: 44)
                            .padding(.horizontal, 18)
                            .background(palette.soft, in: RoundedRectangle(cornerRadius: 12))
                    }
                    .disabled(busy)

                    Button {
                        submit(startWriting: true, scroll: scroll)
                    } label: {
                        HStack(spacing: 6) {
                            if busy { ProgressView().tint(.white).controlSize(.small) }
                            Text("创建并写一条").font(.subheadline.weight(.semibold))
                        }
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(accent, in: RoundedRectangle(cornerRadius: 12))
                    }
                    .disabled(busy)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(palette.diaryCanvas)
            }
        }
        .background(palette.diaryCanvas.ignoresSafeArea())
        .interactiveDismissDisabled(hasChanges || busy)
        .customBackNavigation(busy ? .blocked : hasChanges ? .handle { requestClose(back: nested) } : .pop)
        .confirmDiscard($confirmClose) {
            if returnToPicker { dismiss() } else { onClose() }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack(spacing: 4) {
                if nested {
                    Button { requestClose(back: true) } label: {
                        Image(systemName: "chevron.left").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("返回")
                } else {
                    Color.clear.frame(width: 44, height: 44)
                }
                Text("新建记录类型")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity)
                Button { requestClose() } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }
                .accessibilityLabel("关闭")
            }
            .disabled(busy)
            .foregroundStyle(palette.diaryInk)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(palette.diaryCanvas)
        }
    }

    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: CustomRecordType.recordSymbol(for: iconKey))
                    .font(.system(size: 17, weight: .semibold))
                Text(trimmedName.isEmpty ? "新记录类型" : trimmedName)
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundColor(selectedColor)
            Text(previewSubtitle)
                .font(.caption)
                .foregroundColor(palette.diaryMute)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(selectedColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 15))
        .overlay(
            RoundedRectangle(cornerRadius: 15)
                .stroke(selectedColor.opacity(0.25), lineWidth: 1)
        )
    }

    private static func truncateScalars(_ value: String, maxCount: Int) -> String {
        guard value.unicodeScalars.count > maxCount else { return value }
        return String(String.UnicodeScalarView(value.unicodeScalars.prefix(maxCount)))
    }

    private var nameSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("类型名称").font(.footnote.weight(.medium)).foregroundColor(palette.diaryMute)
                Spacer()
                Text("\(trimmedName.unicodeScalars.count)/60")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(palette.diaryMute)
            }
            TextField("例如：咖啡探店、观影票根、读书", text: $name)
                .accessibilityLabel("类型名称")
                .accessibilityIdentifier("recordType.name")
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(palette.diarySurface, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(palette.diaryBorder, lineWidth: 1))
                .onChange(of: name) { value in
                    let clamped = Self.truncateScalars(value, maxCount: 60)
                    if clamped != value { name = clamped }
                    if !errorText.isEmpty { errorText = "" }
                }
        }
    }

    private var iconSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("图标").font(.footnote.weight(.medium)).foregroundColor(palette.diaryMute)
                Spacer()
                Text("双端一致").font(.caption).foregroundColor(palette.diaryMute)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 5), spacing: 8) {
                ForEach(recordIconChoices) { item in
                    let active = item.key == iconKey
                    Button {
                        iconKey = item.key
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: CustomRecordType.recordSymbol(for: item.key))
                                .font(.system(size: 18))
                            Text(item.label).font(.caption2)
                        }
                        .frame(maxWidth: .infinity, minHeight: 54)
                        .foregroundColor(active ? selectedColor : palette.diaryInk)
                        .background(
                            active ? selectedColor.opacity(0.12) : palette.diarySurface,
                            in: RoundedRectangle(cornerRadius: 12)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(active ? selectedColor : palette.diaryBorder, lineWidth: active ? 1.5 : 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("图标：\(item.label)")
                }
            }
        }
    }

    private var colorSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("强调色").font(.footnote.weight(.medium)).foregroundColor(palette.diaryMute)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 38), spacing: 8)], spacing: 8) {
                ForEach(recordColorChoices) { item in
                    let active = item.hex == colorHex
                    Button {
                        colorHex = item.hex
                    } label: {
                        ZStack {
                            Circle()
                                .fill(Color(lpHex: item.hex))
                                .frame(width: 30, height: 30)
                                .overlay(
                                    Circle()
                                        .stroke(active ? palette.diaryInk : Color.black.opacity(0.1), lineWidth: active ? 2 : 1)
                                        .padding(active ? -3 : 0)
                                )
                            if active {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundColor(.white)
                            }
                        }
                        .frame(width: 40, height: 40)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("颜色：\(item.label)")
                }
            }
        }
    }

    private var descriptionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("简短说明").font(.footnote.weight(.medium)).foregroundColor(palette.diaryMute)
                Spacer()
                Text("可选").font(.caption).foregroundColor(palette.diaryMute)
            }
            TextField("说明这个类型用来记录什么（可选）", text: $description, axis: .vertical)
                .lineLimit(2...4)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(palette.diarySurface, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(palette.diaryBorder, lineWidth: 1))
                .onChange(of: description) { value in
                    let clamped = Self.truncateScalars(value, maxCount: 500)
                    if clamped != value { description = clamped }
                    if !errorText.isEmpty { errorText = "" }
                }
        }
    }

    private var fieldsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("自定义字段").font(.footnote.weight(.medium)).foregroundColor(palette.diaryMute)
                    Text(fields.isEmpty ? "可选，可留空" : "\(fields.count) 个 · 重点 \(highlightCount)/2")
                        .font(.caption)
                        .foregroundColor(palette.diaryMute)
                }
                Spacer()
                Button {
                    errorText = ""
                    fields.append(DraftRecordField())
                } label: {
                    Label("添加字段", systemImage: "plus")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(accent)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 36)
                        .background(palette.soft, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            if fields.isEmpty {
                Text("不添加字段时为纯手记类型；也可以现在配置初始字段（文本、整数、浮点数）。")
                    .font(.caption)
                    .foregroundColor(palette.diaryMute)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(palette.diarySurface.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(palette.diaryBorder, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    )
            } else {
                VStack(spacing: 10) {
                    ForEach(Array(fields.enumerated()), id: \.element.id) { index, _ in
                        fieldCard(at: index)
                    }
                }
            }
        }
    }

    private func fieldCard(at index: Int) -> some View {
        let field = fields[index]
        let isText = field.kind == .text
        return VStack(spacing: 0) {
            // Row 1: index + bounded field name input stopping before '重点' + star + remove
            HStack(spacing: 8) {
                Text("\(index + 1)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundColor(palette.diaryMute)
                    .frame(width: 20, height: 20)
                    .background(palette.diarySurfaceMuted, in: Circle())

                TextField(
                    "字段名（如评分、时长）",
                    text: Binding(
                        get: { index < fields.count ? fields[index].displayName : "" },
                        set: { newValue in
                            guard index < fields.count else { return }
                            fields[index].displayName = Self.truncateScalars(newValue, maxCount: 60)
                            if !errorText.isEmpty { errorText = "" }
                        }
                    )
                )
                .font(.subheadline)
                .padding(.horizontal, 10)
                .frame(height: 34)
                .frame(maxWidth: .infinity)
                .background(palette.diarySurfaceMuted, in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(palette.diaryBorder, lineWidth: 1))

                Button {
                    toggleHighlight(at: index)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: field.highlight ? "star.fill" : "star")
                            .font(.system(size: 11))
                        Text("重点").font(.caption.weight(field.highlight ? .semibold : .regular))
                    }
                    .foregroundColor(field.highlight ? accent : palette.diaryMute)
                    .padding(.horizontal, 9)
                    .frame(height: 30)
                    .background(
                        field.highlight ? accent.opacity(0.14) : palette.diarySurfaceMuted,
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("字段 \(index + 1) 设为重点")

                Button {
                    guard index < fields.count else { return }
                    errorText = ""
                    fields.remove(at: index)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(palette.diaryMute)
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("移除字段 \(index + 1)")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Divider()

            // Row 2: fixed-position type selector + fixed-position unit box (disabled on text) + optional reorder
            HStack(spacing: 8) {
                HStack(spacing: 2) {
                    ForEach(recordFieldKindChoices, id: \.0) { kind, label in
                        let selected = field.kind == kind
                        Button {
                            guard index < fields.count else { return }
                            fields[index].kind = kind
                            if kind == .text { fields[index].unit = "" }
                            if !errorText.isEmpty { errorText = "" }
                        } label: {
                            Text(label)
                                .font(.caption.weight(selected ? .semibold : .regular))
                                .foregroundColor(selected ? palette.diaryInk : palette.diaryMute)
                                .frame(maxWidth: .infinity, minHeight: 28)
                                .background(
                                    selected ? palette.diarySurface : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 7)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(palette.diaryBorder.opacity(0.55), in: RoundedRectangle(cornerRadius: 9))
                .frame(maxWidth: .infinity)

                HStack(spacing: 4) {
                    Text("单位")
                        .font(.caption2)
                        .foregroundColor(palette.diaryMute)
                    TextField(
                        isText ? "—" : "选填",
                        text: Binding(
                            get: { (index < fields.count && !isText) ? fields[index].unit : "" },
                            set: { newValue in
                                guard index < fields.count, !isText else { return }
                                fields[index].unit = Self.truncateScalars(newValue, maxCount: 20)
                                if !errorText.isEmpty { errorText = "" }
                            }
                        )
                    )
                    .font(.caption)
                    .disabled(isText)
                }
                .padding(.horizontal, 8)
                .frame(width: 88, height: 32)
                .background(
                    isText ? palette.diarySurfaceMuted : palette.diarySurface,
                    in: RoundedRectangle(cornerRadius: 9)
                )
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(palette.diaryBorder, lineWidth: 1))
                .opacity(isText ? 0.58 : 1.0)

                if fields.count > 1 {
                    HStack(spacing: 0) {
                        Button {
                            moveField(from: index, delta: -1)
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 12))
                                .frame(width: 28, height: 30)
                        }
                        .buttonStyle(.plain)
                        .disabled(index == 0)
                        .foregroundColor(index == 0 ? palette.diaryBorder : palette.diaryMute)
                        .accessibilityLabel("字段 \(index + 1) 上移")

                        Divider().frame(height: 18)

                        Button {
                            moveField(from: index, delta: 1)
                        } label: {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 12))
                                .frame(width: 28, height: 30)
                        }
                        .buttonStyle(.plain)
                        .disabled(index == fields.count - 1)
                        .foregroundColor(index == fields.count - 1 ? palette.diaryBorder : palette.diaryMute)
                        .accessibilityLabel("字段 \(index + 1) 下移")
                    }
                    .background(palette.diarySurface, in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(palette.diaryBorder, lineWidth: 1))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(palette.diarySurfaceMuted.opacity(0.65))
        }
        .background(palette.diarySurface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(palette.diaryBorder, lineWidth: 1))
    }

    private var boundaryNotice: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "lock")
                .font(.caption)
                .foregroundColor(palette.diaryMute)
                .padding(.top, 2)
            Text("创建后，请在 Windows 上修改字段或归档类型。")
                .font(.caption)
                .foregroundColor(palette.diaryMute)
                .lineSpacing(3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(palette.diarySurfaceMuted, in: RoundedRectangle(cornerRadius: 12))
    }

    private func toggleHighlight(at index: Int) {
        guard index < fields.count else { return }
        if !fields[index].highlight && highlightCount >= 2 {
            errorText = "最多只能选择 2 个重点字段。"
            return
        }
        errorText = ""
        fields[index].highlight.toggle()
    }

    private func moveField(from index: Int, delta: Int) {
        let target = index + delta
        guard index >= 0, index < fields.count, target >= 0, target < fields.count else { return }
        errorText = ""
        let item = fields.remove(at: index)
        fields.insert(item, at: target)
    }

    private func submit(startWriting: Bool, scroll: ScrollViewProxy) {
        dismissKeyboard()
        let cleanedName = trimmedName
        guard !cleanedName.isEmpty else {
            fail("请填写类型名称。", scroll: scroll)
            return
        }
        if existingTypes.contains(where: {
            $0.sourceKind == .manual && $0.name.trimmingCharacters(in: .whitespacesAndNewlines) == cleanedName
        }) {
            fail("已有同名记录类型，请换一个名称。", scroll: scroll)
            return
        }
        var seenFieldNames = Set<String>()
        var specs: [NewRecordFieldSpec] = []
        for (idx, field) in fields.enumerated() {
            let fn = field.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fn.isEmpty else {
                fail("请填写第 \(idx + 1) 个字段的名称，或移除空字段。", scroll: scroll)
                return
            }
            guard !seenFieldNames.contains(fn) else {
                fail("字段名称「\(fn)」重复，请修改。", scroll: scroll)
                return
            }
            seenFieldNames.insert(fn)
            specs.append(
                NewRecordFieldSpec(
                    displayName: fn,
                    kind: field.kind,
                    unit: field.kind == .text ? "" : field.unit.trimmingCharacters(in: .whitespacesAndNewlines),
                    highlight: field.highlight
                )
            )
        }

        busy = true
        errorText = ""
        let finalName = cleanedName
        let finalDesc = trimmedDescription
        let finalIcon = iconKey
        let finalColor = colorHex
        let finalSpecs = specs
        Task { @MainActor in
            defer { busy = false }
            do {
                let created = try await store.runOnStorage { container in
                    try container.records.createManualType(
                        name: finalName,
                        description: finalDesc,
                        icon: finalIcon,
                        color: finalColor,
                        fields: finalSpecs
                    )
                }
                await store.notifyLocalMutation(blobsChanged: false)
                onCreated(created, startWriting)
            } catch {
                fail((error as? SyncCoreError)?.detail ?? "创建失败，请重试。", scroll: scroll)
            }
        }
    }

    private func fail(_ message: String, scroll: ScrollViewProxy) {
        errorText = message
        withAnimation { scroll.scrollTo("creator-top", anchor: .top) }
    }
}
