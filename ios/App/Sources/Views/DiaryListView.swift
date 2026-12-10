import LifePrismSyncCore
import PhotosUI
import SwiftUI
import UIKit

struct DiaryListView: View {
    @ObservedObject var vm: AppViewModel
    @State private var showingNewSheet = false
    @State private var newDate: String = todayLocalDateString()
    @State private var newContent: String = ""
    @State private var newBaseSyncSeq: Int64 = 0
    @State private var newStaleConflictLatest: DiaryEntry?
    @State private var showingNewStaleAlert = false
    @State private var selectedConflict: DiaryConflictCopy?

    var body: some View {
        NavigationStack {
            List {
                if let warning = vm.keychainWarning {
                    Section {
                        Text(warning)
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                }

                if let banner = vm.lastErrorBanner {
                    Section {
                        Text(banner)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                }

                if !vm.conflicts.isEmpty {
                    Section("未处理的并发冲突副本 (\(vm.conflicts.count))") {
                        ForEach(vm.conflicts) { conflict in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(conflict.diaryDate)
                                        .font(.headline)
                                    Spacer()
                                    Text(conflict.sourceDevice)
                                        .font(.caption2.monospaced())
                                        .foregroundColor(.secondary)
                                }
                                Text(conflict.contentMd)
                                    .font(.callout)
                                    .lineLimit(4)
                                HStack(spacing: 10) {
                                    Button("查看全文 / 复制") {
                                        selectedConflict = conflict
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    Spacer()
                                    Button("标记已解决") {
                                        Task {
                                            await vm.resolveConflictAsync(id: conflict.id)
                                        }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }

                Section("日记 (\(vm.diaries.count))") {
                    if vm.diaries.isEmpty {
                        Text("暂无本地日记。点击右上角 + 新建，或先在「配对/同步」拉取 Windows 数据。")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(vm.diaries) { entry in
                            NavigationLink {
                                DiaryDetailView(
                                    vm: vm,
                                    diaryDate: entry.date,
                                    initialContent: entry.contentMd,
                                    initialSyncSeq: entry.syncSeq
                                )
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(entry.date)
                                            .font(.headline)
                                        Spacer()
                                        Text("\(entry.wordCount) 字")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    Text(entry.contentMd.isEmpty ? "(空正文)" : entry.contentMd)
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                        .lineLimit(2)
                                }
                            }
                        }
                        .onDelete { offsets in
                            let dates = offsets.map { vm.diaries[$0].date }
                            Task {
                                for date in dates {
                                    await vm.deleteDiaryAsync(date: date)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("LifePrism 日记")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        let today = todayLocalDateString()
                        newDate = today
                        if let existing = vm.diaries.first(where: { $0.date == today }) {
                            newContent = existing.contentMd
                            newBaseSyncSeq = existing.syncSeq
                        } else {
                            newContent = ""
                            newBaseSyncSeq = 0
                        }
                        vm.lastErrorBanner = nil
                        showingNewSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(item: $selectedConflict) { conflict in
                ConflictDetailSheet(
                    conflict: conflict,
                    onResolve: {
                        Task {
                            await vm.resolveConflictAsync(id: conflict.id)
                            selectedConflict = nil
                        }
                    },
                    onClose: {
                        selectedConflict = nil
                    }
                )
            }
            .sheet(isPresented: $showingNewSheet) {
                NavigationStack {
                    Form {
                        if let banner = vm.lastErrorBanner {
                            Section {
                                Text(banner)
                                    .font(.caption)
                                    .foregroundColor(.red)
                            }
                        }
                        Section("日期 (YYYY-MM-DD)") {
                            TextField("YYYY-MM-DD", text: $newDate)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        Section("正文 Markdown") {
                            TextEditor(text: $newContent)
                                .frame(minHeight: 200)
                        }
                    }
                    .navigationTitle("写日记")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showingNewSheet = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("保存") {
                                Task {
                                    let outcome = await vm.saveDiaryAsync(
                                        date: newDate,
                                        contentMd: newContent,
                                        expectedSyncSeq: newBaseSyncSeq
                                    )
                                    switch outcome {
                                    case .saved:
                                        showingNewSheet = false
                                    case .staleConflict(let latest):
                                        newStaleConflictLatest = latest
                                        showingNewStaleAlert = true
                                    case .failed:
                                        break
                                    }
                                }
                            }
                        }
                    }
                    .alert("目标日期已有较新内容", isPresented: $showingNewStaleAlert) {
                        Button("覆盖保存当前草稿", role: .destructive) {
                            Task {
                                if case .saved = await vm.saveDiaryAsync(
                                    date: newDate,
                                    contentMd: newContent,
                                    expectedSyncSeq: nil
                                ) {
                                    showingNewSheet = false
                                }
                            }
                        }
                        if let latest = newStaleConflictLatest {
                            Button("加载已有内容") {
                                newContent = latest.contentMd
                                newBaseSyncSeq = latest.syncSeq
                            }
                        }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("日期 \(newDate) 已存在未基于当前草稿的最新正文（可能由局域网同步写入或之前已记录）。为防误覆盖，请确认操作。")
                    }
                }
            }
        }
    }
}

private struct ConflictDetailSheet: View {
    let conflict: DiaryConflictCopy
    let onResolve: () -> Void
    let onClose: () -> Void

    @State private var copiedNotice = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("冲突日期：\(conflict.diaryDate)")
                            .font(.headline)
                        Text("来源设备：\(conflict.sourceDevice)")
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                        Text("来源时间：\(conflict.sourceUpdatedAt)")
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                        Text("冲突 ID：\(conflict.id)")
                            .font(.caption2.monospaced())
                            .foregroundColor(.secondary)
                    }
                    Divider()
                    Text(conflict.contentMd.isEmpty ? "(空正文)" : conflict.contentMd)
                        .font(.body)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding()
            }
            .navigationTitle("冲突副本全文")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", action: onClose)
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button(copiedNotice ? "已复制全文 ✓" : "复制全文") {
                        UIPasteboard.general.string = conflict.contentMd
                        copiedNotice = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                            copiedNotice = false
                        }
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    Button("标记已解决", action: onResolve)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }
}

struct DiaryDetailView: View {
    @ObservedObject var vm: AppViewModel
    let diaryDate: String
    @State var contentText: String
    @State private var lastLoadedContent: String
    @State private var baseSyncSeq: Int64
    @State private var hasUnsavedEdits = false
    @State private var attachments: [MediaAttachment] = []
    @State private var imagesBySha: [String: UIImage] = [:]
    @State private var localPresentShas: Set<String> = []
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var isAttachingPhoto = false
    @State private var saveNotice: String?
    @State private var staleConflictLatest: DiaryEntry?
    @State private var showingStaleAlert = false

    init(vm: AppViewModel, diaryDate: String, initialContent: String, initialSyncSeq: Int64) {
        self.vm = vm
        self.diaryDate = diaryDate
        self._contentText = State(initialValue: initialContent)
        self._lastLoadedContent = State(initialValue: initialContent)
        self._baseSyncSeq = State(initialValue: initialSyncSeq)
    }

    var body: some View {
        Form {
            Section("正文 (Markdown)") {
                TextEditor(text: $contentText)
                    .frame(minHeight: 180)
                    .onChange(of: contentText) { newValue in
                        if !utf8Equal(newValue, lastLoadedContent) {
                            hasUnsavedEdits = true
                        }
                    }
                HStack {
                    Button("保存修改") {
                        Task {
                            let outcome = await vm.saveDiaryAsync(
                                date: diaryDate,
                                contentMd: contentText,
                                expectedSyncSeq: baseSyncSeq
                            )
                            switch outcome {
                            case .saved(let saved):
                                lastLoadedContent = saved.contentMd
                                contentText = saved.contentMd
                                baseSyncSeq = saved.syncSeq
                                hasUnsavedEdits = false
                                saveNotice = "已保存 (\(Self.currentLocalTimeString()))"
                            case .staleConflict(let latest):
                                staleConflictLatest = latest
                                showingStaleAlert = true
                            case .failed:
                                break
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    if let note = saveNotice {
                        Text(note)
                            .font(.caption)
                            .foregroundColor(.green)
                    }
                }
            }

            Section("关联附件 (\(attachments.count))") {
                PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                    if isAttachingPhoto {
                        HStack {
                            ProgressView().padding(.trailing, 6)
                            Text("正在压缩并保存图片…")
                        }
                    } else {
                        Label("从相册添加图片 (自动压缩)", systemImage: "photo.badge.plus")
                    }
                }
                .disabled(isAttachingPhoto)

                ForEach(attachments) { att in
                    VStack(alignment: .leading, spacing: 6) {
                        if att.mediaKind == .image {
                            if let img = imagesBySha[att.sha256] {
                                Image(uiImage: img)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(maxHeight: 220)
                                    .cornerRadius(8)
                            } else if localPresentShas.contains(att.sha256) {
                                HStack {
                                    Image(systemName: "photo.badge.exclamationmark")
                                    Text("图片已落盘但解码预览失败")
                                        .font(.caption)
                                        .foregroundColor(.orange)
                                }
                            } else {
                                HStack {
                                    Image(systemName: "photo")
                                    Text("本地尚未下载二进制（同步后可见）")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                        } else {
                            HStack(spacing: 8) {
                                Image(systemName: Self.iconName(for: att.mediaKind))
                                    .foregroundColor(.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(att.mediaKind.rawValue.uppercased()) 附件 (.\(att.ext))")
                                        .font(.subheadline)
                                    Text(localPresentShas.contains(att.sha256) ? "已同步到本机" : "尚未下载二进制")
                                        .font(.caption)
                                        .foregroundColor(localPresentShas.contains(att.sha256) ? .green : .secondary)
                                }
                            }
                        }
                        HStack {
                            Text("\(att.ext.uppercased()) · \(att.sizeBytes) B · \(att.sha256.prefix(10))…")
                                .font(.caption2.monospaced())
                                .foregroundColor(.secondary)
                            Spacer()
                            Button("删除", role: .destructive) {
                                Task {
                                    await vm.deleteMediaAsync(id: att.id)
                                }
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        .navigationTitle(diaryDate)
        .task(id: "\(vm.currentSyncSeq)-\(vm.blobRefreshToken)") {
            if !hasUnsavedEdits,
               let latest = vm.diaries.first(where: { $0.date == diaryDate })
            {
                if !utf8Equal(latest.contentMd, contentText) {
                    lastLoadedContent = latest.contentMd
                    contentText = latest.contentMd
                }
                baseSyncSeq = latest.syncSeq
            }
            let loaded = await vm.loadDiaryAttachmentsAsync(date: diaryDate)
            attachments = loaded.attachments
            imagesBySha = loaded.thumbnails
            localPresentShas = loaded.localPresentShas
        }
        .onChange(of: selectedPhotoItem) { newItem in
            guard let newItem = newItem else { return }
            Task { @MainActor in
                isAttachingPhoto = true
                defer {
                    isAttachingPhoto = false
                    selectedPhotoItem = nil
                }
                if let data = try? await newItem.loadTransferable(type: Data.self) {
                    await vm.attachPhotoAsync(to: diaryDate, rawImageData: data)
                }
            }
        }
        .alert("检测到同步更新", isPresented: $showingStaleAlert) {
            Button("覆盖保存当前草稿", role: .destructive) {
                Task {
                    if case .saved(let saved) = await vm.saveDiaryAsync(
                        date: diaryDate,
                        contentMd: contentText,
                        expectedSyncSeq: nil
                    ) {
                        lastLoadedContent = saved.contentMd
                        contentText = saved.contentMd
                        baseSyncSeq = saved.syncSeq
                        hasUnsavedEdits = false
                        saveNotice = "已覆盖保存 (\(Self.currentLocalTimeString()))"
                    }
                }
            }
            if let latest = staleConflictLatest {
                Button("加载最新同步内容") {
                    lastLoadedContent = latest.contentMd
                    contentText = latest.contentMd
                    baseSyncSeq = latest.syncSeq
                    hasUnsavedEdits = false
                    saveNotice = "已切换为最新同步内容"
                }
            }
            Button("取消（保留当前草稿）", role: .cancel) {}
        } message: {
            if let latest = staleConflictLatest {
                Text("此日记在你编辑期间已被局域网同步更新（最新 \(latest.wordCount) 字）。为防静默覆盖 Windows 新内容，请确认是否加载最新版或强制覆盖。")
            } else {
                Text("此日记在你编辑期间已被同步删除或变更。请确认是否强制保存当前草稿。")
            }
        }
    }

    private static func iconName(for kind: MediaKind) -> String {
        switch kind {
        case .image: return "photo"
        case .video: return "film"
        case .audio: return "waveform"
        case .file: return "doc"
        }
    }

    private static func currentLocalTimeString() -> String {
        let c = Calendar(identifier: .gregorian).dateComponents([.hour, .minute, .second], from: Date())
        return String(format: "%02d:%02d:%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }
}
