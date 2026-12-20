import LifePrismShared
import MediaContext
import MoodContext
import PhotosUI
import SwiftUI
import UIKit

struct MoodView: View {
    @ObservedObject var store: AppStore
    @StateObject private var vm: MoodViewModel
    @FocusState private var isNoteFocused: Bool

    @State private var presentStep: Int = 1
    @State private var showingLexiconSheet = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showingCameraPicker = false
    @State private var newWordText = ""
    @State private var newFactorText = ""
    @State private var showingAddWordField = false
    @State private var showingAddFactorField = false

    private var palette: LifePrismPalette { store.palette }

    init(store: AppStore, initialMode: MoodScreenMode, initialDay: String?) {
        self.store = store
        self._vm = StateObject(wrappedValue: MoodViewModel(initialMode: initialMode, initialDay: initialDay))
    }

    var body: some View {
        VStack(spacing: 0) {
            modeHeaderBar

            if let err = vm.errorBanner {
                Text(err)
                    .font(.caption)
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color(lpHex: "#b44843"))
            }

            if vm.mode == .present {
                presentStepBar
                presentSensoryBody
            } else {
                MoodRecordView(store: store, vm: vm)
            }
        }
        .background(palette.base.ignoresSafeArea())
        .toolbarBackground(palette.base, for: .navigationBar)
        .navigationTitle("心情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    showingLexiconSheet = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .foregroundColor(palette.brand)
                }
                .accessibilityLabel("管理心情词与影响因素词库")
            }
        }
        .task(id: "\(store.dataVersion)-\(store.blobRefreshToken)") {
            await vm.load(store: store)
        }
        .onChange(of: vm.mode) { _ in
            isNoteFocused = false
            dismissKeyboard()
        }
        .onChange(of: presentStep) { _ in
            isNoteFocused = false
            dismissKeyboard()
        }
        .onDisappear {
            isNoteFocused = false
            dismissKeyboard()
        }
        .onChange(of: selectedPhotoItems) { newItems in
            guard !newItems.isEmpty else { return }
            let picked = newItems
            selectedPhotoItems = []
            Task { @MainActor in
                var payloads: [Data] = []
                for item in picked {
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        payloads.append(data)
                    }
                }
                if !payloads.isEmpty {
                    await vm.attachDraftPhotos(rawDataList: payloads, store: store)
                }
            }
        }
        .sheet(isPresented: $showingCameraPicker) {
            CameraImagePickerSheet(
                onCapture: { data in
                    showingCameraPicker = false
                    Task { await vm.attachDraftPhoto(rawData: data, store: store) }
                },
                onCancel: {
                    showingCameraPicker = false
                }
            )
        }
        .sheet(isPresented: $showingLexiconSheet) {
            MoodLexiconSheet(
                words: vm.words,
                factors: vm.factors,
                palette: palette,
                onCreateWord: { name, color, score in
                    Task { await vm.createWord(name: name, colorHex: color, suggestedScore: score, store: store) }
                },
                onUpdateWord: { id, name, color, score in
                    Task { await vm.updateWord(id: id, name: name, colorHex: color, suggestedScore: score, store: store) }
                },
                onDeleteWord: { id in
                    Task { await vm.deleteWord(id: id, store: store) }
                },
                onCreateFactor: { name in
                    Task { await vm.createFactor(name: name, store: store) }
                },
                onUpdateFactor: { id, name in
                    Task { await vm.updateFactor(id: id, name: name, store: store) }
                },
                onDeleteFactor: { id in
                    Task { await vm.deleteFactor(id: id, store: store) }
                },
                onClose: {
                    showingLexiconSheet = false
                }
            )
        }
    }

    private var modeHeaderBar: some View {
        HStack(spacing: 10) {
            Picker("模式", selection: $vm.mode) {
                Text("心境").tag(MoodScreenMode.present)
                Text("记录 (\(vm.entries.count))").tag(MoodScreenMode.record)
            }
            .pickerStyle(.segmented)

            if vm.editingEntry != nil && vm.mode == .present {
                Button("取消编辑") {
                    isNoteFocused = false
                    dismissKeyboard()
                    presentStep = 1
                    vm.cancelEditing(store: store)
                }
                .font(.caption.weight(.semibold))
                .foregroundColor(palette.danger)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(palette.base)
    }

    private var presentStepBar: some View {
        let steps: [(Int, String)] = [(1, "感受此刻"), (2, "情绪标签"), (3, "记录与图片")]
        return HStack(spacing: 8) {
            ForEach(steps, id: \.0) { num, title in
                let isActive = presentStep == num
                let isDone = presentStep > num
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        presentStep = num
                    }
                } label: {
                    HStack(spacing: 5) {
                        ZStack {
                            Circle()
                                .fill(isActive ? palette.brand : (isDone ? palette.brand.opacity(0.22) : palette.soft))
                                .frame(width: 20, height: 20)
                            if isDone {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundColor(palette.brand)
                            } else {
                                Text("\(num)")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(isActive ? palette.onBrand : palette.mute)
                                    .monospacedDigit()
                            }
                        }
                        Text(title)
                            .font(.system(size: 12.5, weight: isActive ? .semibold : .regular))
                            .foregroundColor(isActive ? palette.ink : palette.mute)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(isActive ? palette.card : Color.clear)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    // MARK: - 3-Step Present View (Mirrors Windows MoodPage Present Flow)

    @ViewBuilder
    private var presentSensoryBody: some View {
        switch presentStep {
        case 1:
            step1ScoreBody
        case 2:
            step2TagsBody
        default:
            step3NoteAndMediaBody
        }
    }

    // MARK: Step 1 — Sensory Atmosphere Score Slider

    private var step1ScoreBody: some View {
        let atm = MoodColorScale.atmosphere(for: vm.clampedScoreInt)

        return ScrollView(showsIndicators: false) {
            VStack(spacing: 20) {
                VStack(spacing: 26) {
                    if vm.editingEntry != nil {
                        Text("正在编辑历史心情记录")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(atm.primaryInk)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(Color.white.opacity(0.2)))
                    }

                    VStack(spacing: 8) {
                        Text("\(vm.clampedScoreInt)")
                            .font(.system(size: 72, weight: .regular, design: .serif))
                            .monospacedDigit()
                            .foregroundColor(atm.primaryInk)

                        Text(atm.label)
                            .font(.system(size: 22, weight: .medium, design: .serif))
                            .foregroundColor(atm.primaryInk)

                        Text("拖动下方滑块感受此刻情绪")
                            .font(.system(size: 13))
                            .foregroundColor(atm.secondaryInk)
                    }
                    .padding(.top, 16)

                    VStack(spacing: 10) {
                        Slider(value: $vm.score, in: 0...100, step: 1)
                            .tint(atm.isDarkBackground ? .white : atm.accent)

                        HStack {
                            Text("非常不愉快")
                            Spacer()
                            Text("不悲不喜")
                            Spacer()
                            Text("非常愉快")
                        }
                        .font(.system(size: 11.5))
                        .foregroundColor(atm.secondaryInk)
                    }
                    .padding(.top, 8)
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 32)
                .frame(maxWidth: .infinity)
                .background(
                    ZStack {
                        LinearGradient(
                            colors: [atm.bgTop, atm.bgBottom],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        Circle()
                            .fill(atm.glow.opacity(0.45))
                            .frame(width: 240, height: 240)
                            .blur(radius: 44)
                            .offset(x: 75, y: -50)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                    .shadow(color: palette.cardShadow, radius: 14, x: 0, y: 5)
                )

                VStack(spacing: 10) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            presentStep = 2
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text("继续选择心情词")
                                .font(.system(size: 16, weight: .semibold))
                            Image(systemName: "arrow.right")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .foregroundColor(palette.onBrand)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(
                            RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .fill(palette.brand)
                        )
                    }
                    .buttonStyle(.plain)

                    if vm.editingEntry == nil {
                        Button {
                            Task {
                                await vm.saveEntry(quickOnly: true, store: store)
                                presentStep = 1
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 12.5))
                                Text("仅记分快速保存")
                                    .font(.system(size: 14.5, weight: .medium))
                            }
                            .foregroundColor(palette.brand)
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(palette.soft)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(vm.isSaving)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 26)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    // MARK: Step 2 — Mood Words & Influence Factors

    private var step2TagsBody: some View {
        let style = MoodColorScale.style(for: vm.clampedScoreInt)

        return ScrollView(showsIndicators: false) {
            VStack(spacing: 16) {
                // Compact current score summary pill
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { presentStep = 1 }
                } label: {
                    HStack(spacing: 8) {
                        Circle().fill(style.accent).frame(width: 9, height: 9)
                        Text("\(vm.clampedScoreInt) 分 · \(style.label)")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(palette.ink)
                            .monospacedDigit()
                        Spacer()
                        Text("调整分值")
                            .font(.caption)
                            .foregroundColor(palette.brand)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(palette.card)
                    )
                }
                .buttonStyle(.plain)

                // Mood Words Card
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("此刻心情词")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(palette.ink)
                        if !vm.selectedWords.isEmpty {
                            Text("已选 \(vm.selectedWords.count)")
                                .font(.caption)
                                .foregroundColor(palette.brand)
                        }
                        Spacer()
                        Button {
                            showingAddWordField.toggle()
                        } label: {
                            Label("自定义", systemImage: "plus")
                                .font(.caption.weight(.medium))
                                .foregroundColor(palette.brand)
                        }
                        .buttonStyle(.plain)
                    }

                    if showingAddWordField {
                        HStack(spacing: 8) {
                            TextField("输入新心情词…", text: $newWordText)
                                .textFieldStyle(.roundedBorder)
                                .font(.subheadline)
                            Button("添加") {
                                let name = newWordText
                                newWordText = ""
                                showingAddWordField = false
                                Task { await vm.quickAddWord(name: name, store: store) }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(palette.brand)
                            .controlSize(.small)
                        }
                    }

                    ChipFlowLayout(spacing: 8) {
                        ForEach(vm.words) { word in
                            let selected = vm.selectedWords.contains { utf8Equal($0, word.name) }
                            let chipColor = Color(lpHex: word.color)
                            Button {
                                vm.toggleWord(word.name)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: MoodColorScale.sfSymbol(for: word.icon))
                                        .font(.system(size: 11.5))
                                        .foregroundColor(selected ? .white : chipColor)
                                    Text(word.name)
                                        .font(.system(size: 13.5, weight: selected ? .semibold : .regular))
                                        .foregroundColor(selected ? .white : palette.ink)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(selected ? palette.brand : palette.soft.opacity(0.85))
                                        .overlay(
                                            Capsule(style: .continuous)
                                                .stroke(selected ? palette.brand : chipColor.opacity(0.45), lineWidth: 1)
                                        )
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(16)
                .background(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(palette.card)
                        .shadow(color: palette.cardShadow, radius: 8, x: 0, y: 2)
                )

                // Mood Factors Card
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("影响因素")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(palette.ink)
                        if !vm.selectedFactors.isEmpty {
                            Text("已选 \(vm.selectedFactors.count)")
                                .font(.caption)
                                .foregroundColor(palette.brand)
                        }
                        Spacer()
                        Button {
                            showingAddFactorField.toggle()
                        } label: {
                            Label("自定义", systemImage: "plus")
                                .font(.caption.weight(.medium))
                                .foregroundColor(palette.brand)
                        }
                        .buttonStyle(.plain)
                    }

                    if showingAddFactorField {
                        HStack(spacing: 8) {
                            TextField("输入新影响因素…", text: $newFactorText)
                                .textFieldStyle(.roundedBorder)
                                .font(.subheadline)
                            Button("添加") {
                                let name = newFactorText
                                newFactorText = ""
                                showingAddFactorField = false
                                Task { await vm.quickAddFactor(name: name, store: store) }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(palette.brand)
                            .controlSize(.small)
                        }
                    }

                    ChipFlowLayout(spacing: 8) {
                        ForEach(vm.factors) { factor in
                            let selected = vm.selectedFactors.contains { utf8Equal($0, factor.name) }
                            Button {
                                vm.toggleFactor(factor.name)
                            } label: {
                                Text(factor.name)
                                    .font(.system(size: 13.5, weight: selected ? .semibold : .regular))
                                    .foregroundColor(selected ? palette.onBrand : palette.text)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(
                                        Capsule(style: .continuous)
                                            .fill(selected ? palette.brand : palette.soft)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(16)
                .background(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(palette.card)
                        .shadow(color: palette.cardShadow, radius: 8, x: 0, y: 2)
                )

                // Step 2 Navigation Bar
                HStack(spacing: 10) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { presentStep = 1 }
                    } label: {
                        Text("上一步")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(palette.ink)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(palette.card)
                            )
                    }
                    .buttonStyle(.plain)

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { presentStep = 3 }
                    } label: {
                        HStack(spacing: 5) {
                            Text("下一步")
                                .font(.system(size: 15.5, weight: .semibold))
                            Image(systemName: "arrow.right")
                                .font(.system(size: 13.5, weight: .semibold))
                        }
                        .foregroundColor(palette.onBrand)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(palette.brand)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 26)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    // MARK: Step 3 — Note, Photos (Apple Journal Collage) & Timestamp

    private var step3NoteAndMediaBody: some View {
        let style = MoodColorScale.style(for: vm.clampedScoreInt)

        return ScrollView(showsIndicators: false) {
            VStack(spacing: 16) {
                // Compact summary pill of Step 1 & Step 2
                HStack(spacing: 8) {
                    Circle().fill(style.accent).frame(width: 9, height: 9)
                    Text("\(vm.clampedScoreInt) 分")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(palette.ink)
                        .monospacedDigit()
                    if !vm.selectedWords.isEmpty {
                        Text("·")
                            .foregroundColor(palette.mute)
                        Text(vm.selectedWords.prefix(3).joined(separator: " · "))
                            .font(.system(size: 13.5))
                            .foregroundColor(palette.text)
                            .lineLimit(1)
                    } else {
                        Text("· \(style.label)")
                            .font(.system(size: 13.5))
                            .foregroundColor(palette.mute)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(palette.card)
                )

                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("记录与图片")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(palette.ink)
                        if !vm.draftAttachments.isEmpty {
                            Text("已选 \(vm.draftAttachments.count) 张")
                                .font(.caption)
                                .foregroundColor(palette.brand)
                        }
                        Spacer()
                        if isNoteFocused {
                            Button("收起键盘") {
                                isNoteFocused = false
                                dismissKeyboard()
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundColor(palette.brand)
                        }
                    }

                    if !vm.draftAttachments.isEmpty {
                        JournalPhotoCollageView(
                            attachments: vm.draftAttachments,
                            thumbnails: vm.draftThumbnails,
                            localPresentShas: vm.draftLocalPresentShas,
                            surfaceColor: palette.soft,
                            muteColor: palette.mute,
                            allowDelete: true,
                            compact: true,
                            onDelete: { att in
                                Task { await vm.deleteDraftMedia(id: att.id, store: store) }
                            }
                        )
                    }

                    ZStack(alignment: .topLeading) {
                        if vm.note.isEmpty {
                            Text("写下触发这种情绪的小事或感受（可选）…")
                                .font(.system(size: 14.5))
                                .foregroundColor(palette.mute.opacity(0.75))
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $vm.note)
                            .focused($isNoteFocused)
                            .font(.system(size: 14.5))
                            .foregroundColor(palette.text)
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 100)
                    }
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(palette.base)
                    )

                    HStack(spacing: 10) {
                        let attachingPhoto = vm.isAttachingPhoto
                        let brandColor = palette.brand
                        let softColor = palette.soft
                        PhotosPicker(
                            selection: $selectedPhotoItems,
                            maxSelectionCount: 9,
                            matching: .images
                        ) {
                            HStack(spacing: 6) {
                                if attachingPhoto {
                                    ProgressView().scaleEffect(0.75)
                                } else {
                                    Image(systemName: "photo.on.rectangle.angled")
                                        .font(.system(size: 15, weight: .medium))
                                }
                                Text("从相册添加")
                                    .font(.system(size: 13.5, weight: .medium))
                            }
                            .foregroundColor(brandColor)
                            .frame(maxWidth: .infinity)
                            .frame(height: 40)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(softColor)
                            )
                        }
                        .disabled(attachingPhoto)

                        Button {
                            isNoteFocused = false
                            dismissKeyboard()
                            showingCameraPicker = true
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "camera")
                                    .font(.system(size: 15, weight: .medium))
                                Text("拍照记录")
                                    .font(.system(size: 13.5, weight: .medium))
                            }
                            .foregroundColor(palette.brand)
                            .frame(maxWidth: .infinity)
                            .frame(height: 40)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(palette.soft)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(vm.isAttachingPhoto)
                    }

                    DatePicker(
                        "记录时间",
                        selection: Binding(
                            get: { vm.occurredAtDate },
                            set: { newDate in
                                vm.occurredAtDate = newDate
                                vm.occurredAtTouched = true
                            }
                        ),
                        displayedComponents: [.date, .hourAndMinute]
                    )
                    .font(.system(size: 14))
                    .foregroundColor(palette.text)
                }
                .padding(16)
                .background(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(palette.card)
                        .shadow(color: palette.cardShadow, radius: 8, x: 0, y: 2)
                )

                // Step 3 Navigation & Save Bar
                HStack(spacing: 10) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { presentStep = 2 }
                    } label: {
                        Text("上一步")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(palette.ink)
                            .frame(width: 104, height: 48)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(palette.card)
                            )
                    }
                    .buttonStyle(.plain)

                    Button {
                        isNoteFocused = false
                        dismissKeyboard()
                        Task {
                            await vm.saveEntry(quickOnly: false, store: store)
                            if vm.errorBanner == nil {
                                presentStep = 1
                            }
                        }
                    } label: {
                        HStack {
                            Spacer()
                            if vm.isSaving {
                                ProgressView().tint(palette.onBrand)
                            } else {
                                Text(vm.editingEntry == nil ? "保存此刻心情" : "更新心情记录")
                                    .font(.system(size: 16, weight: .semibold))
                            }
                            Spacer()
                        }
                        .foregroundColor(palette.onBrand)
                        .frame(height: 48)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(palette.brand)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.isSaving)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 26)
        }
        .scrollDismissesKeyboard(.interactively)
    }
}

// MARK: - iOS 16 Native Flow Layout for Wrap Chips

struct ChipFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX + size.width > maxWidth && currentX > 0 {
                currentY += rowHeight + spacing
                currentX = 0
                rowHeight = 0
            }
            maxRowWidth = max(maxRowWidth, currentX + size.width)
            currentX += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxRowWidth, height: currentY + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX + size.width > bounds.maxX && currentX > bounds.minX {
                currentY += rowHeight + spacing
                currentX = bounds.minX
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                proposal: ProposedViewSize(width: size.width, height: size.height)
            )
            currentX += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
