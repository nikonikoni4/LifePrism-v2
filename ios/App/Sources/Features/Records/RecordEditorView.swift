import AVFoundation
import LifePrismBootstrap
import LifePrismShared
import MediaContext
import PhotosUI
import RecordsContext
import SwiftUI
import UniformTypeIdentifiers
import ValuesContext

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
    @State private var values: [String: String]
    @State private var snapshot: String
    @State private var files: [RecordAttachment]
    @State private var discard = false
    @State private var deleting = false
    @State private var busy = false
    @State private var errorText = ""
    @State private var picked: [PhotosPickerItem] = []
    @State private var camera = false
    @State private var video = false
    @State private var recording = false
    private let initialDate: Date

    init(store: AppStore, workspace: RecordWorkspace, type: CustomRecordType?, row: RecordRow?,
         finish: @escaping (CustomRecord?) -> Void) {
        self.store = store
        self.workspace = workspace
        self.row = row
        self.finish = finish
        initialDate = row?.date ?? Date()
        _type = State(initialValue: type)
        _date = State(initialValue: initialDate)
        _content = State(initialValue: row?.record.contentMd ?? "")
        _values = State(initialValue: row?.record.fields.mapValues(\.displayText) ?? [:])
        _snapshot = State(initialValue: row?.record.valueSnapshot ?? "")
        _files = State(initialValue: row?.media.map(RecordAttachment.init) ?? [])
    }

    private var locked: Bool { row?.item.canEdit == false }
    private var dirty: Bool {
        date != initialDate || content != (row?.record.contentMd ?? "") ||
        snapshot != (row?.record.valueSnapshot ?? "") ||
        values != (row?.record.fields.mapValues(\.displayText) ?? [:]) ||
        files.map(\.id) != (row?.media.map(\.id) ?? [])
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !errorText.isEmpty {
                    Text(errorText).font(.footnote).foregroundColor(store.palette.danger)
                        .padding(10).frame(maxWidth: .infinity).background(store.palette.soft)
                }
                if busy { ProgressView().padding(6) }
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if locked { Text(lockReason).font(.footnote).foregroundColor(.secondary) }
                        inputs
                        bodyField
                        attachments
                        if !locked { tools }
                        snapshotField
                        if row?.item.canDelete == true {
                            Button(role: .destructive) { deleting = true } label: {
                                Label("删除记录", systemImage: "trash").frame(maxWidth: .infinity, minHeight: 44)
                            }.disabled(recording)
                        }
                    }.padding(16)
                }
                .scrollDismissesKeyboard(.interactively)
                .disabled(busy)
            }
            .background(store.palette.diaryCanvas.ignoresSafeArea())
            .navigationTitle(locked ? "记录详情" : row == nil ? "新建记录" : "编辑记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(locked ? "返回" : "取消") {
                        if dirty || recording { discard = true } else { dismiss() }
                    }.disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if !locked {
                        Button("保存") { commit(delete: false) }.disabled(busy || recording)
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("收起键盘") { dismissKeyboard() }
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
            .sheet(isPresented: $camera) {
                CameraImagePickerSheet(onCapture: { image in
                    camera = false
                    addCameraPhoto(image)
                }, onCancel: { camera = false })
            }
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
                importSelection(items)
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

    private var lockReason: String {
        if row?.record.sourceKind == .external { return "这条记录来自外部导入，仅供查看。" }
        return row?.item.isDeletedTypeFallback == true ? "类型已删除，可查看或删除这条记录。" : "类型已归档，可查看或删除这条记录。"
    }

    @ViewBuilder private var inputs: some View {
        HStack {
            Text("记录类型")
            Spacer()
            if row != nil { RecordBadge(type: type) }
            else {
                Picker("记录类型", selection: Binding(get: { type?.id ?? "" }, set: { next in
                    if next != type?.id {
                        type = workspace.types.first { $0.id == next }
                        values.removeAll()
                    }
                })) {
                    ForEach(workspace.types.filter { $0.sourceKind == .manual && !$0.archived }) {
                        Text($0.name).tag($0.id)
                    }
                }.labelsHidden()
            }
        }.frame(minHeight: 40)
        Divider()
        if locked {
            LabeledContent("发生时间", value: date.formatted(date: .numeric, time: .shortened))
        } else {
            DatePicker("发生时间", selection: $date, displayedComponents: [.date, .hourAndMinute])
                .datePickerStyle(.compact)
        }
        if let type {
            ForEach(type.fields.filter { $0.active || values[$0.id] != nil }) { field in
                Divider()
                HStack {
                    Text(field.displayName + (field.active ? "" : "（已停用）")).layoutPriority(1)
                    Spacer(minLength: 8)
                    if locked || !field.active {
                        Text(values[field.id] ?? "—").textSelection(.enabled)
                    } else {
                        TextField("选填", text: Binding(get: { values[field.id] ?? "" },
                                                       set: { values[field.id] = $0 }), axis: .vertical)
                            .keyboardType(field.kind == .text ? .default : .numbersAndPunctuation)
                            .multilineTextAlignment(.trailing).accessibilityLabel(field.displayName)
                    }
                    if !field.unit.isEmpty { Text(field.unit).foregroundColor(.secondary) }
                }.frame(minHeight: 38)
            }
        }
        if locked, let raw = row?.record.fields {
            let keys = Set(type?.fields.map(\.id) ?? [])
            ForEach(raw.keys.filter { !keys.contains($0) }.sorted(), id: \.self) { key in
                LabeledContent(key, value: raw[key]?.displayText ?? "—")
            }
        }
    }

    @ViewBuilder private var bodyField: some View {
        if locked {
            if !content.isEmpty { Text(content).textSelection(.enabled).lineSpacing(5) }
        } else {
            TextField("写点什么…", text: $content, axis: .vertical)
                .lineLimit(5...24).lineSpacing(5).padding(12)
                .background(store.palette.diarySurface, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel("正文")
        }
    }

    @ViewBuilder private var snapshotField: some View {
        if locked {
            if !snapshot.isEmpty { Label(snapshot, systemImage: "leaf") }
        } else {
            let options = Array(Set(workspace.snapshots + (snapshot.isEmpty ? [] : [snapshot]))).sorted()
            VStack(alignment: .leading) {
                Text("价值 / 承诺快照").font(.subheadline)
                Picker("价值 / 承诺快照", selection: $snapshot) {
                    Text("不关联").tag("")
                    ForEach(options, id: \.self) { value in Text(value).tag(value) }
                }.pickerStyle(.menu).labelsHidden()
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var attachments: some View {
        ForEach(Array(files.enumerated()), id: \.element.id) { index, file in
            VStack(spacing: 2) {
                RecordMediaView(store: store, file: file)
                if !locked {
                    HStack {
                        Text("附件 \(index + 1)").font(.caption).foregroundColor(.secondary)
                        Spacer()
                        Button { files.swapAt(index, index - 1) } label: {
                            Image(systemName: "arrow.up").frame(width: 44, height: 44)
                        }.disabled(index == 0).accessibilityLabel("附件前移")
                        Button { files.swapAt(index, index + 1) } label: {
                            Image(systemName: "arrow.down").frame(width: 44, height: 44)
                        }.disabled(index + 1 == files.count).accessibilityLabel("附件后移")
                        Button { files.removeAll { $0.id == file.id } } label: {
                            Image(systemName: "xmark").frame(width: 44, height: 44)
                        }.accessibilityLabel("移除附件")
                    }
                }
            }
        }
    }

    private var tools: some View {
        HStack {
            PhotosPicker(selection: $picked, maxSelectionCount: 9, selectionBehavior: .ordered,
                         matching: .any(of: [.images, .videos])) {
                tool("相册", "photo.on.rectangle")
            }.disabled(recording)
            Button { dismissKeyboard(); camera = true } label: { tool("拍照", "camera") }.disabled(recording)
            Button { film() } label: { tool("视频", "video") }.disabled(recording)
            Button { toggleRecording() } label: {
                tool(recording ? "停止" : "录音", recording ? "stop.circle.fill" : "mic")
            }.foregroundColor(recording ? .red : .primary)
        }
        .foregroundColor(.primary).padding(.vertical, 8)
        .background(store.palette.diarySurface, in: RoundedRectangle(cornerRadius: 14))
    }

    private func tool(_ name: String, _ image: String) -> some View {
        VStack(spacing: 5) {
            Image(systemName: image).font(.title3)
            Text(name).font(.caption)
        }.frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
    }

    private func importSelection(_ items: [PhotosPickerItem]) {
        dismissKeyboard()
        busy = true
        errorText = ""
        Task { @MainActor in
            defer { busy = false }
            for item in items {
                do {
                    if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                        guard let movie = try await item.loadTransferable(type: RecordMovie.self) else {
                            throw SyncCoreError.storage(detail: "无法读取视频")
                        }
                        files.append(RecordAttachment(movie.file, kind: .video))
                    } else {
                        files.append(try await RecordAttachment.photo(.library(item)))
                    }
                } catch { errorText = "部分附件导入失败，请重新选择。" }
            }
        }
    }

    private func addCameraPhoto(_ image: UIImage) {
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do { files.append(try await RecordAttachment.photo(.camera(image))) }
            catch { errorText = "暂时无法添加照片，请重试。" }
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
