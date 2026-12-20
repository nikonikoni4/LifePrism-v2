import LifePrismShared
import PhotosUI
import SwiftUI

struct MoodComposer: View {
    @ObservedObject var store: AppStore
    @ObservedObject var vm: MoodViewModel
    let close: () -> Void
    let save: () -> Void

    @State private var writing: Bool
    @State private var creatingWord = false
    @State private var creatingFactor = false
    @State private var newTag = ""
    @State private var selected: [PhotosPickerItem] = []
    @State private var importing = false
    @State private var showingCamera = false
    @FocusState private var typing: Bool

    private let paper = Color(lpHex: "f8f6f0")
    private let ink = Color(lpHex: "302b25")
    private let mute = Color(lpHex: "736b60")
    private var busy: Bool { importing || vm.isAttachingPhoto || vm.isSaving }

    init(store: AppStore, vm: MoodViewModel, close: @escaping () -> Void, save: @escaping () -> Void) {
        self.store = store
        self.vm = vm
        self.close = close
        self.save = save
        self._writing = State(initialValue: vm.editingEntry != nil || !vm.note.isEmpty || !vm.draftAttachments.isEmpty)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(writing ? (vm.editingEntry == nil ? "记录此刻" : "编辑心情") : "此刻的感受")
                    .font(.system(size: 21, weight: .semibold, design: .serif))
                Spacer()
                Button {
                    if writing { changeStep(false) } else { close() }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 23))
                        .foregroundColor(mute)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(writing ? "返回标签" : "关闭")
            }
            .padding(.top, 15)
            if let error = vm.errorBanner {
                Text(error).foregroundColor(.red).font(.footnote).padding(.vertical, 4)
            }
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    scoreSummary
                    if writing { noteBody } else { tagsBody }
                }
                .padding(.bottom, 8)
            }
            .id(writing)
            .scrollDismissesKeyboard(.interactively)

            HStack(spacing: 10) {
                Button {
                    if writing { changeStep(false) } else { save() }
                } label: {
                    Text(writing ? "修改标签" : (vm.editingEntry == nil ? "直接保存" : "更新记录"))
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 13))
                }
                Button {
                    if writing { typing = false; save() } else { changeStep(true) }
                } label: {
                    HStack {
                        if vm.isSaving {
                            ProgressView().tint(paper)
                        } else if writing {
                            Text(vm.editingEntry == nil ? "保存" : "更新记录")
                        } else {
                            Text("下一步")
                            Image(systemName: "arrow.right")
                        }
                    }
                    .foregroundColor(paper)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(ink, in: RoundedRectangle(cornerRadius: 13))
                }
            }
            .font(.system(size: 15, weight: .medium))
            .padding(.vertical, 12)
        }
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .buttonStyle(.plain)
        .padding(.horizontal, 20)
        .foregroundColor(ink)
        .background(paper.ignoresSafeArea())
        .presentationDragIndicator(.visible)
        .presentationDetents([.fraction(0.82), .large])
        .sheet(isPresented: $showingCamera) {
            CameraImagePickerSheet(onCapture: { data in
                showingCamera = false
                Task { await vm.attachDraftPhoto(rawData: data, store: store) }
            }, onCancel: { showingCamera = false })
        }
        .onChange(of: selected) { picked in
            guard !picked.isEmpty else { return }
            selected = []
            importing = true
            Task {
                defer { importing = false }
                var data: [Data] = []
                for item in picked {
                    if let bytes = try? await item.loadTransferable(type: Data.self) { data.append(bytes) }
                }
                await vm.attachDraftPhotos(rawDataList: data, store: store)
                if data.count < picked.count { vm.errorBanner = "部分照片未能读取，请重新选择。" }
            }
        }
        .alert("添加心情词", isPresented: $creatingWord) {
            TextField("输入心情词", text: $newTag)
            Button("取消", role: .cancel) {}
            Button("添加并选中") {
                let word = newTag
                Task { await vm.quickAddWord(name: word, store: store) }
            }
        }
        .alert("添加影响因素", isPresented: $creatingFactor) {
            TextField("输入影响因素", text: $newTag)
            Button("取消", role: .cancel) {}
            Button("添加并选中") {
                let factor = newTag
                Task { await vm.quickAddFactor(name: factor, store: store) }
            }
        }
    }

    private var scoreSummary: some View {
        HStack(spacing: 8) {
            Circle().fill(MoodColorScale.style(for: vm.clampedScoreInt).accent).frame(width: 7, height: 7)
            Text("\(vm.clampedScoreInt) · \(MoodScene.descriptor(vm.clampedScoreInt).label)")
                .font(.system(size: 16, weight: .medium, design: .serif))
            Spacer()
            if writing {
                Button("修改分数", action: close).frame(minHeight: 40)
                    .accessibilityHint("保留备注与已选标签")
            } else {
                Text("可多选，也可跳过")
            }
        }
        .font(.footnote)
        .foregroundColor(mute)
        .padding(.top, 5)
    }

    private var tagsBody: some View {
        VStack(alignment: .leading, spacing: 17) {
            chips("心情词", items: vm.words.map(\.name), selection: vm.selectedWords,
                  toggle: vm.toggleWord, add: { newTag = ""; creatingWord = true })
            chips("影响因素", items: vm.factors.map(\.name), selection: vm.selectedFactors,
                  toggle: vm.toggleFactor, add: { newTag = ""; creatingFactor = true })
            Button(action: close) {
                Label("修改分数", systemImage: "chevron.left")
                    .font(.footnote).foregroundColor(mute).frame(minHeight: 40)
            }
        }
    }

    private func chips(
        _ title: String, items: [String], selection: [String],
        toggle: @escaping (String) -> Void, add: @escaping () -> Void
    ) -> some View {
        // A word removed from the lexicon can still belong to an old entry.
        let existing = selection.filter { name in !items.contains { utf8Equal($0, name) } }
        return VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.system(size: 14, weight: .semibold))
            ChipFlowLayout(spacing: 7) {
                ForEach(items + existing, id: \.self) { name in
                    let chosen = selection.contains { utf8Equal($0, name) }
                    Button { toggle(name) } label: {
                        Text(name).lineLimit(2).multilineTextAlignment(.center)
                            .padding(.horizontal, 14).frame(minHeight: 40)
                            .foregroundColor(chosen ? paper : ink)
                            .background(chosen ? ink : ink.opacity(0.055), in: Capsule())
                            .overlay(Capsule().stroke(ink.opacity(0.10)))
                    }
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                }
                Button(action: add) {
                    Label("添加", systemImage: "plus").foregroundColor(mute)
                        .padding(.horizontal, 12).frame(minHeight: 40)
                        .overlay(Capsule().stroke(mute.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
                }
                .accessibilityLabel("添加\(title)")
            }
            .font(.system(size: 14))
        }
    }

    private var noteBody: some View {
        let tags = vm.selectedWords + vm.selectedFactors
        return VStack(alignment: .leading, spacing: 12) {
            Button { changeStep(false) } label: {
                Text(tags.isEmpty ? "添加心情词或影响因素" : tags.joined(separator: " · "))
                    .font(.footnote).foregroundColor(Color(lpHex: "8a6734"))
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !vm.draftAttachments.isEmpty {
                JournalPhotoCollageView(
                    attachments: vm.draftAttachments, thumbnails: vm.draftThumbnails,
                    localPresentShas: vm.draftLocalPresentShas, surfaceColor: ink.opacity(0.05),
                    muteColor: mute, allowDelete: true, compact: true,
                    onDelete: { att in Task { await vm.deleteDraftMedia(id: att.id, store: store) } }
                )
            }
            ZStack(alignment: .topLeading) {
                if vm.note.isEmpty {
                    Text("记下此刻的感受或片段…")
                        .foregroundColor(mute).padding(.top, 8).padding(.leading, 5)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $vm.note).focused($typing)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 116)
                    .accessibilityLabel("心情备注")
            }
            .font(.system(size: 16))
            .padding(10)
            .background(ink.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
            DatePicker("发生时间", selection: Binding(
                get: { vm.occurredAtDate },
                set: { vm.occurredAtDate = $0; vm.occurredAtTouched = true }
            ), displayedComponents: [.date, .hourAndMinute])
            .environment(\.locale, Locale(identifier: "zh_CN"))
            .font(.footnote)
            .foregroundColor(mute)
            .tint(ink)
            HStack {
                Spacer()
                HStack(spacing: 0) {
                    PhotosPicker(selection: $selected, maxSelectionCount: 9, matching: .images) {
                        Label("相册", systemImage: "photo.on.rectangle.angled")
                            .padding(.horizontal, 16).frame(height: 44)
                    }
                    Divider().frame(height: 18)
                    Button {
                        typing = false
                        showingCamera = true
                    } label: {
                        Label("拍照", systemImage: "camera").padding(.horizontal, 16).frame(height: 44)
                    }
                }
                .font(.system(size: 14, weight: .medium))
                .background(.white.opacity(0.8), in: Capsule())
                .overlay(Capsule().stroke(ink.opacity(0.12)))
                if typing {
                    Button { typing = false } label: {
                        Image(systemName: "keyboard.chevron.compact.down").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("收起键盘")
                }
                Spacer()
            }
            if importing || vm.isAttachingPhoto { ProgressView().frame(maxWidth: .infinity) }
        }
    }

    private func changeStep(_ write: Bool) {
        typing = false
        writing = write
    }
}
