import AVFoundation
import LifePrismBootstrap
import LifePrismShared
import MediaContext
import PhotosUI
import RecordsContext
import SwiftUI
import UniformTypeIdentifiers

struct RecordEditorView: View {
    @ObservedObject var store: AppStore
    let workspace: RecordWorkspace
    let row: RecordRow?
    let finish: (CustomRecord?) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var type: CustomRecordType?
    @State private var date: Date
    @State private var content: String
    @State private var input: RecordInputValues
    private var values: [String: String] { input.current }
    @State private var snapshot: String
    @State private var files: [RecordAttachment]
    @State private var discard = false
    @State private var deleting = false
    @State private var busy = false
    @State private var errorText = ""
    @State private var picked: [PhotosPickerItem] = []
    @State private var chooseVideo = false
    @State private var video = false
    @State private var recording = false
    @State private var initialDate: Date
    @State private var invalidField: String?
    @State private var expanded = false
    @State private var typing = false
    @State private var format = false
    @State private var panel: RecordEditorPanel?
    @State private var pendingAction: RecordEditorAction?
    @State private var recordingStart = Date()
    @StateObject private var editor = DiaryEditorController()
    @FocusState private var focusedField: String?

    init(store: AppStore, workspace: RecordWorkspace, type: CustomRecordType?, row: RecordRow?,
         finish: @escaping (CustomRecord?) -> Void) {
        self.store = store
        self.workspace = workspace
        self.row = row
        self.finish = finish
        let initialDate = row?.date ?? Date()
        _initialDate = State(initialValue: initialDate)
        _type = State(initialValue: type)
        _date = State(initialValue: initialDate)
        _content = State(initialValue: row?.record.contentMd ?? "")
        _input = State(initialValue: RecordInputValues(row?.record.fields.mapValues(\.displayText) ?? [:]))
        _snapshot = State(initialValue: row?.record.valueSnapshot ?? "")
        _files = State(initialValue: row?.media.map(RecordAttachment.init) ?? [])
    }

    private var locked: Bool { row?.item.canEdit == false }
    private var dirty: Bool {
        input.hasOtherInput ||
        date != initialDate || content != (row?.record.contentMd ?? "") ||
        snapshot != (row?.record.valueSnapshot ?? "") ||
        values != (row?.record.fields.mapValues(\.displayText) ?? [:]) ||
        files.map(\.id) != (row?.media.map(\.id) ?? [])
    }

    private var layout: RecordInputLayout {
        RecordInputLayout(fields: type?.fields ?? [], values: values)
    }

    private var palette: LifePrismPalette { store.palette }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                VStack(spacing: 0) {
                    if !errorText.isEmpty {
                        Text(errorText).font(.footnote).foregroundColor(palette.danger)
                            .padding(10).frame(maxWidth: .infinity).background(palette.soft)
                    }
                    if busy { ProgressView().padding(6) }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            if locked { details } else { composer }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 24)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .disabled(busy || recording)
                    if !locked { dock }
                }
                .background(palette.diaryCanvas.ignoresSafeArea())
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(palette.diaryCanvas, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(locked ? "返回" : "取消") {
                            endInput()
                            if dirty || recording { discard = true } else { dismiss() }
                        }.disabled(busy)
                    }
                    ToolbarItem(placement: .principal) { title }
                if !locked && row?.item.canDelete == true {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Menu {
                            Button(role: .destructive) {
                                endInput()
                                deleting = true
                            } label: { Label("删除记录", systemImage: "trash") }
                        } label: { Image(systemName: "ellipsis.circle") }
                        .accessibilityLabel("记录操作")
                        .disabled(busy || recording)
                    }
                }
                    ToolbarItem(placement: .confirmationAction) {
                        if !locked {
                            Button("保存") { save(scroll) }.fontWeight(.semibold)
                                .disabled(busy || recording || type == nil)
                        }
                    }
                }
                .onChange(of: focusedField) { id in
                    if id != nil { format = false }
                }
                .onChange(of: values) { _ in
                    if invalidField != nil {
                        invalidField = nil
                        errorText = ""
                    }
                }
                .onChange(of: files.count) { [previous = files.count] total in
                    if total > previous {
                        scroll.scrollTo(ScrollTarget.attachments, anchor: .top)
                    }
                }
                .onChange(of: typing) { active in
                    if !active { format = false }
                }
            }
            .alert("放弃未保存的修改？", isPresented: $discard) {
                Button("放弃修改", role: .destructive) {
                    if recording { cancelRecording() }
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            }
            .alert("删除这条记录及其附件？", isPresented: $deleting) {
                Button("确定删除", role: .destructive) { commit(delete: true) }
                Button("取消", role: .cancel) {}
            }
            .sheet(item: $panel, onDismiss: performPendingAction) { item in
                RecordEditorSheets(panel: item, store: store, workspace: workspace,
                                   selectedType: type,
                                   date: $date, snapshot: $snapshot, files: $files,
                                   selectType: changeType, perform: { pendingAction = $0 })
            }
            .photosPicker(isPresented: $chooseVideo, selection: $picked, maxSelectionCount: 9,
                          selectionBehavior: .ordered, matching: .videos)
            .fullScreenCover(isPresented: $video) {
                RecordVideoCamera { result in
                    video = false
                    guard let result else { return }
                    do { files.append(RecordAttachment(try result.get(), kind: .video)) }
                    catch { errorText = "无法导入拍摄的视频，请重试。" }
                }.ignoresSafeArea()
            }
            .onChange(of: picked) { items in
                guard !items.isEmpty else { return }
                picked = []
                importVideos(items)
            }
            .onChange(of: phase) { value in
                if value == .background && recording {
                    cancelRecording()
                    errorText = "进入后台后已取消本次录音。"
                }
            }
        }
        .interactiveDismissDisabled()
    }

    @ViewBuilder private var title: some View {
        if locked { Text("记录详情").font(.headline) }
        else if row != nil { RecordBadge(type: type) }
        else { RecordBadge(type: type).frame(minHeight: 44) }
    }

    private enum ScrollTarget: Hashable { case attachments }

    @ViewBuilder private var composer: some View {
        let photos = files.filter { $0.kind == .image }
        if !files.isEmpty {
            VStack(spacing: 10) {
                if !photos.isEmpty { RecordDraftPhotos(store: store, images: photos, remove: remove) }
                ForEach(files.filter { $0.kind != .image }) { file in
                    HStack {
                        RecordMediaView(store: store, file: file)
                        Button { remove(file.id) } label: {
                            Image(systemName: "xmark.circle").frame(width: 44, height: 44)
                        }.accessibilityLabel("移除附件")
                    }
                }
            }.id(ScrollTarget.attachments)
        }
        if !layout.fields.isEmpty {
            RecordEditorFields(layout: layout, palette: palette, values: $input.current, expanded: $expanded,
                               focus: $focusedField, focusBody: { editor.editor?.becomeFirstResponder() })
                .id(type?.id)
        }
        if !snapshot.isEmpty {
            Button { open(.snapshot) } label: {
                HStack {
                    Image(systemName: "leaf")
                    Text(snapshot).multilineTextAlignment(.leading)
                    Image(systemName: "chevron.down").font(.caption)
                }.font(.subheadline).frame(minHeight: 44)
            }
        }
        ZStack(alignment: .topLeading) {
            if content.isEmpty {
                Text("写下此刻的想法…")
                    .font(.system(size: 17, design: .serif))
                    .foregroundColor(palette.diaryMute.opacity(0.65))
                    .padding(.top, 8).padding(.leading, 5).allowsHitTesting(false)
            }
            DiaryMarkdownEditor(controller: editor, text: content, ink: palette.diaryInk,
                                editable: !busy && !recording, focused: $typing,
                                onEdit: { content = $0 }, accessibilityTitle: "记录正文")
                .frame(minHeight: 280)
        }
    }

    @ViewBuilder private var dock: some View {
        if recording {
            RecordAudioControls(start: recordingStart, cancel: cancelRecording, stop: toggleRecording)
                .disabled(busy)
        } else {
            RecordEditorToolbar(editor: editor, palette: palette, date: date, busy: busy,
                                typing: typing || focusedField != nil, format: $format,
                                dismissInput: endInput, add: addPhotos, open: open)
        }
    }

    private var lockReason: String {
        if row?.record.sourceKind == .external { return "这条记录来自外部导入，仅供查看。" }
        return row?.item.isDeletedTypeFallback == true ? "类型已删除，可查看或删除这条记录。" : "类型已归档，可查看或删除这条记录。"
    }

    @ViewBuilder private var details: some View {
        Text(lockReason).font(.footnote).foregroundColor(.secondary)
        LabeledContent("记录类型") { RecordBadge(type: type) }
        LabeledContent("发生时间", value: date.formatted(date: .numeric, time: .shortened))
        ForEach(layout.fields) { field in
            Divider()
            LabeledContent(field.displayName + (field.active ? "" : "（已停用）")) {
                Text(values[field.id] ?? "—").textSelection(.enabled)
                if !field.unit.isEmpty { Text(field.unit) }
            }
        }
        let keys = Set(layout.fields.map(\.id))
        ForEach(values.keys.filter { !keys.contains($0) }.sorted(), id: \.self) { key in
            LabeledContent(key, value: values[key] ?? "—")
        }
        if !content.isEmpty { Text(content).textSelection(.enabled).lineSpacing(5) }
        ForEach(files) { file in RecordMediaView(store: store, file: file) }
        if !snapshot.isEmpty { Label(snapshot, systemImage: "leaf") }
        if row?.item.canDelete == true {
            Button(role: .destructive) { deleting = true } label: {
                Label("删除记录", systemImage: "trash").frame(maxWidth: .infinity, minHeight: 44)
            }
        }
    }

    private func endInput() {
        dismissKeyboard()
        focusedField = nil
        format = false
    }

    private func open(_ item: RecordEditorPanel) {
        endInput()
        panel = item
    }

    private func changeType(_ next: CustomRecordType) {
        guard row == nil, let previous = type, next.id != previous.id else { return }
        input.switchType(from: previous.id, to: next.id)
        invalidField = nil
        type = next
        expanded = false
        errorText = ""
    }

    private func performPendingAction() {
        guard let action = pendingAction else { return }
        pendingAction = nil
        switch action {
        case .pickVideo: chooseVideo = true
        case .film: film()
        case .record: toggleRecording()
        }
    }

    private func save(_ scroll: ScrollViewProxy) {
        endInput()
        let form = layout
        for field in form.fields where field.active {
            let raw = values[field.id] ?? ""
            if row?.record.fields[field.id]?.displayText == raw { continue }
            do { _ = try field.parseInput(raw) }
            catch {
                errorText = (error as? SyncCoreError)?.detail ?? "请检查「\(field.displayName)」。"
                invalidField = field.id
                if form.isAdditional(field) { expanded = true }
                Task { @MainActor in
                    await Task.yield()
                    focusedField = field.id
                    scroll.scrollTo(field.id, anchor: .center)
                }
                return
            }
        }
        commit(delete: false)
    }

    private func remove(_ id: String) {
        files.removeAll { $0.id == id }
    }

    @MainActor private func addPhotos(_ sources: [JournalPhotoSource]) async {
        busy = true
        errorText = ""
        defer { busy = false }
        for source in sources {
            do { files.append(try await RecordAttachment.photo(source)) }
            catch { errorText = "部分照片导入失败，请重新选择。" }
        }
    }

    private func importVideos(_ items: [PhotosPickerItem]) {
        busy = true
        errorText = ""
        Task { @MainActor in
            defer { busy = false }
            for item in items {
                do {
                    guard let movie = try await item.loadTransferable(type: RecordMovie.self) else {
                        throw SyncCoreError.storage(detail: "无法读取视频")
                    }
                    files.append(RecordAttachment(movie.file, kind: .video))
                } catch { errorText = "部分视频导入失败，请重新选择。" }
            }
        }
    }

    private func film() {
        dismissKeyboard()
        guard UIImagePickerController.isSourceTypeAvailable(.camera),
              UIImagePickerController.availableMediaTypes(for: .camera)?.contains(UTType.movie.identifier) == true else {
            errorText = "无法拍摄视频，请从相册选择。"
            return
        }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            guard await AVCaptureDevice.requestAccess(for: .video),
                  await AVCaptureDevice.requestAccess(for: .audio) else {
                errorText = "请在系统设置中允许相机和麦克风访问。"
                return
            }
            video = true
        }
    }

    private func cancelRecording() {
        recording = false
        Task { await store.voiceRecorder?.cancelRecording() }
    }

    private func toggleRecording() {
        guard let recorder = store.voiceRecorder else { errorText = "录音服务暂不可用。"; return }
        dismissKeyboard()
        busy = true
        errorText = ""
        Task { @MainActor in
            defer { busy = false }
            do {
                if recording {
                    recording = false
                    guard let result = try await recorder.stopRecording() else {
                        errorText = "未能录制音频，请重试。"
                        return
                    }
                    defer { try? FileManager.default.removeItem(at: result.fileURL) }
                    let file = try RecordTempFile.copy(result.fileURL, ext: "m4a")
                    files.append(RecordAttachment(file, kind: .audio))
                } else {
                    try await recorder.startRecording { _ in }
                    if phase == .background { await recorder.cancelRecording(); return }
                    recordingStart = Date()
                    recording = true
                }
            } catch {
                await recorder.cancelRecording()
                recording = false
                errorText = "录音失败，请检查麦克风权限后重试。"
            }
        }
    }

    private func commit(delete: Bool) {
        dismissKeyboard()
        busy = true
        errorText = ""
        let original = row, instance = workspace.instanceId
        Task { @MainActor in
            defer { busy = false }
            do {
                let saved: CustomRecord?
                if delete, let original {
                    try await store.runOnStorageVoid { try $0.deleteRecord(original, instanceId: instance) }
                    saved = nil
                } else {
                    guard let type, !locked else { return }
                    var draft = RecordDraft(instanceId: instance, type: type, original: original)
                    draft.date = date
                    draft.content = content
                    draft.values = values
                    draft.snapshot = snapshot
                    draft.attachments = files.map(\.edit)
                    let request = draft
                    saved = try await store.runOnStorage { try $0.saveRecord(request) }
                }
                await store.notifyLocalMutation(blobsChanged: files.map(\.id) != (original?.media.map(\.id) ?? []))
                finish(saved)
            } catch SyncCoreError.staleVersion(_) {
                errorText = "记录已在其他地方更新。请复制需要保留的内容，再重新打开记录。"
            } catch {
                errorText = (error as? SyncCoreError)?.detail ?? "操作失败，内容已保留，请重试。"
            }
        }
    }
}
