import LifePrismSyncCore
import PhotosUI
import SwiftUI
import UIKit

struct DiaryListView: View {
    @ObservedObject var vm: AppViewModel
    @State private var showingNewSheet = false
    @State private var newDate: String = todayLocalDateString()
    @State private var newContent: String = ""
    @State private var newLastLoadedContent: String = ""
    @State private var newSheetSessionId: UUID = UUID()
    @State private var newDraftRevision: Int = 0
    @State private var isSavingNewDraft: Bool = false
    @State private var newExpectedVersion: ExpectedVersion?
    @State private var newStaleConflict: StaleVersionContext?
    @State private var showingNewStaleAlert = false
    @State private var deleteConflict: StaleVersionContext?
    @State private var showingDeleteConflictAlert = false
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
                            let targets = offsets.map { vm.diaries[$0] }
                            let currentInstanceId = vm.instanceId
                            Task {
                                for entry in targets {
                                    guard let expected = try? ExpectedVersion.active(
                                        instanceId: currentInstanceId,
                                        syncSeq: entry.syncSeq
                                    ) else { continue }
                                    let outcome = await vm.deleteDiaryAsync(date: entry.date, expected: expected)
                                    if case .staleConflict(let ctx) = outcome {
                                        deleteConflict = ctx
                                        showingDeleteConflictAlert = true
                                        break
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("LifePrism 日记")
            .alert("删除冲突：日记已变更", isPresented: $showingDeleteConflictAlert) {
                if let ctx = deleteConflict, ctx.actualState == .active {
                    Button("确认删除最新版本", role: .destructive) {
                        Task {
                            guard let confirmed = try? ctx.actualExpectedVersion() else { return }
                            let retry = await vm.deleteDiaryAsync(date: ctx.resourceId, expected: confirmed)
                            switch retry {
                            case .deleted:
                                deleteConflict = nil
                            case .staleConflict(let newerCtx):
                                deleteConflict = newerCtx
                                await Task.yield()
                                showingDeleteConflictAlert = true
                            case .failed:
                                break
                            }
                        }
                    }
                }
                Button("取消", role: .cancel) {
                    deleteConflict = nil
                }
            } message: {
                if let ctx = deleteConflict {
                    if ctx.code == .instanceMismatch {
                        Text("本机实例已变更（\(ctx.actualInstanceId)），列表基线已过期。为防误删，请确认是否继续。")
                    } else if let latest = ctx.latestDiary {
                        Text("日期 \(ctx.resourceId) 的日记刚刚被同步更新（最新 \(latest.wordCount) 字）。为防误删新内容，请确认是否删除最新版本。")
                    } else {
                        Text("日期 \(ctx.resourceId) 的日记已被同步删除或不存在。")
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        let today = todayLocalDateString()
                        let session = UUID()
                        newDate = today
                        newContent = ""
                        newLastLoadedContent = ""
                        newSheetSessionId = session
                        newDraftRevision = 0
                        isSavingNewDraft = false
                        newExpectedVersion = try? ExpectedVersion.absent(instanceId: vm.instanceId)
                        newStaleConflict = nil
                        showingNewStaleAlert = false
                        vm.lastErrorBanner = nil
                        showingNewSheet = true
                        Task {
                            await refreshNewDateBaseline(
                                for: today,
                                sessionId: session,
                                expectedRevision: 0,
                                loadExistingContent: true
                            )
                        }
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
                                .disabled(isSavingNewDraft)
                                .onChange(of: newDate) { updatedDate in
                                    let session = UUID()
                                    newSheetSessionId = session
                                    newStaleConflict = nil
                                    showingNewStaleAlert = false
                                    if newDraftRevision == 0 {
                                        newExpectedVersion = nil
                                        Task {
                                            await refreshNewDateBaseline(
                                                for: updatedDate,
                                                sessionId: session,
                                                expectedRevision: 0,
                                                loadExistingContent: true
                                            )
                                        }
                                    } else {
                                        // User already typed a draft: bind to absent(0) so saving to an existing
                                        // or tombstoned date triggers an explicit OCC confirmation alert.
                                        newExpectedVersion = try? ExpectedVersion.absent(instanceId: vm.instanceId)
                                    }
                                }
                        }
                        Section("正文 Markdown") {
                            TextEditor(text: $newContent)
                                .frame(minHeight: 200)
                                .disabled(isSavingNewDraft)
                                .onChange(of: newContent) { updatedText in
                                    if !utf8Equal(updatedText, newLastLoadedContent) {
                                        newDraftRevision += 1
                                    }
                                }
                        }
                    }
                    .navigationTitle("写日记")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showingNewSheet = false }
                                .disabled(isSavingNewDraft)
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("保存") {
                                guard !isSavingNewDraft else { return }
                                let frozenDate = newDate
                                let frozenContent = newContent
                                let frozenSession = newSheetSessionId
                                let frozenRev = newDraftRevision
                                let expected: ExpectedVersion
                                if let base = newExpectedVersion {
                                    expected = base
                                } else if let fallback = try? ExpectedVersion.absent(instanceId: vm.instanceId) {
                                    expected = fallback
                                } else {
                                    vm.lastErrorBanner = "本地实例未初始化"
                                    return
                                }
                                isSavingNewDraft = true
                                Task {
                                    defer { isSavingNewDraft = false }
                                    let outcome = await vm.saveDiaryAsync(
                                        date: frozenDate,
                                        contentMd: frozenContent,
                                        expected: expected
                                    )
                                    guard newSheetSessionId == frozenSession,
                                          utf8Equal(newDate, frozenDate)
                                    else { return }
                                    switch outcome {
                                    case .saved(let saved):
                                        newStaleConflict = nil
                                        newExpectedVersion = try? ExpectedVersion.active(
                                            instanceId: vm.instanceId,
                                            syncSeq: saved.syncSeq
                                        )
                                        if newDraftRevision == frozenRev {
                                            showingNewSheet = false
                                        }
                                    case .staleConflict(let ctx):
                                        newStaleConflict = ctx
                                        showingNewStaleAlert = true
                                    case .failed:
                                        break
                                    }
                                }
                            }
                            .disabled(isSavingNewDraft)
                        }
                    }
                    .alert("目标日期已有较新版本", isPresented: $showingNewStaleAlert) {
                        Button("覆盖保存当前草稿", role: .destructive) {
                            guard !isSavingNewDraft,
                                  let ctx = newStaleConflict,
                                  utf8Equal(newDate, ctx.resourceId),
                                  let confirmedExpected = try? ctx.actualExpectedVersion()
                            else { return }
                            let targetDate = ctx.resourceId
                            let frozenContent = newContent
                            let frozenSession = newSheetSessionId
                            let frozenRev = newDraftRevision
                            isSavingNewDraft = true
                            Task {
                                defer { isSavingNewDraft = false }
                                let retry = await vm.saveDiaryAsync(
                                    date: targetDate,
                                    contentMd: frozenContent,
                                    expected: confirmedExpected
                                )
                                guard newSheetSessionId == frozenSession,
                                      utf8Equal(newDate, targetDate)
                                else { return }
                                switch retry {
                                case .saved(let saved):
                                    newStaleConflict = nil
                                    newExpectedVersion = try? ExpectedVersion.active(
                                        instanceId: vm.instanceId,
                                        syncSeq: saved.syncSeq
                                    )
                                    if newDraftRevision == frozenRev {
                                        showingNewSheet = false
                                    }
                                case .staleConflict(let newerCtx):
                                    newStaleConflict = newerCtx
                                    await Task.yield()
                                    if newSheetSessionId == frozenSession,
                                       utf8Equal(newDate, newerCtx.resourceId)
                                    {
                                        showingNewStaleAlert = true
                                    }
                                case .failed:
                                    break
                                }
                            }
                        }
                        if let ctx = newStaleConflict, let latest = ctx.latestDiary {
                            Button("加载已有内容") {
                                guard utf8Equal(newDate, ctx.resourceId) else {
                                    newStaleConflict = nil
                                    return
                                }
                                newLastLoadedContent = latest.contentMd
                                newContent = latest.contentMd
                                newDraftRevision = 0
                                newExpectedVersion = try? ctx.actualExpectedVersion()
                                newStaleConflict = nil
                            }
                        }
                        Button("取消", role: .cancel) {}
                    } message: {
                        if let ctx = newStaleConflict {
                            if ctx.code == .instanceMismatch {
                                Text("本地数据库实例已变更（\(ctx.actualInstanceId)），旧草稿基线已失效。请确认覆盖或取消。")
                            } else if ctx.actualState == .deleted {
                                Text("日期 \(ctx.resourceId) 存在软删除记录（sync_seq=\(ctx.actualSyncSeq)）。点击覆盖将在保留历史版本链的基础上重建该日日记。")
                            } else if let latest = ctx.latestDiary {
                                Text("日期 \(ctx.resourceId) 已存在较新正文（\(latest.wordCount) 字，sync_seq=\(ctx.actualSyncSeq)）。为防误覆盖，请确认操作。")
                            } else {
                                Text("日期 \(ctx.resourceId) 状态已变更（\(ctx.actualState.rawValue)@\(ctx.actualSyncSeq)）。请确认是否保存当前草稿。")
                            }
                        }
                    }
                }
            }
        }
    }

    private func refreshNewDateBaseline(
        for rawDate: String,
        sessionId: UUID,
        expectedRevision: Int,
        loadExistingContent: Bool
    ) async {
        guard (try? validateLocalDate(rawDate)) != nil else { return }
        guard let snap = try? await vm.getDiarySnapshotAsync(date: rawDate) else { return }
        guard !Task.isCancelled,
              !isSavingNewDraft,
              newSheetSessionId == sessionId,
              utf8Equal(newDate, rawDate),
              newDraftRevision == expectedRevision
        else { return }
        if snap.state == .deleted {
            // Keep absent(0) baseline so saving a previously soft-deleted date requires explicit
            // tombstone-recreation confirmation bound to the exact deleted(N) snapshot.
            newExpectedVersion = try? ExpectedVersion.absent(instanceId: snap.instanceId)
        } else {
            newExpectedVersion = try? snap.toExpectedVersion()
        }
        if loadExistingContent {
            let loaded = snap.latest?.contentMd ?? ""
            newLastLoadedContent = loaded
            newContent = loaded
        }
    }
}

private struct ConflictDetailSheet: View {
    let conflict: DiaryConflictCopy
    let onResolve: () -> Void
    let onClose: () -> Void

    @State private var copiedNotice = false

    private var formattedSourceTime: String {
        guard let micros = try? parseUtcMicros(conflict.sourceUpdatedAt) else {
            return conflict.sourceUpdatedAt
        }
        let date = Date(timeIntervalSince1970: TimeInterval(micros) / 1_000_000.0)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone.autoupdatingCurrent
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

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
                        Text("来源时间：\(formattedSourceTime)")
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
    @State private var baseState: ResourceState
    @State private var baseSyncSeq: Int64
    @State private var baseInstanceId: String
    @State private var hasUnsavedEdits = false
    @State private var draftRevision: Int = 0
    @State private var isSaving = false
    @State private var syncDeletedNotice: String?
    @State private var attachments: [MediaAttachment] = []
    @State private var imagesBySha: [String: UIImage] = [:]
    @State private var localPresentShas: Set<String> = []
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var isAttachingPhoto = false
    @State private var saveNotice: String?
    @State private var staleConflict: StaleVersionContext?
    @State private var showingStaleAlert = false

    init(vm: AppViewModel, diaryDate: String, initialContent: String, initialSyncSeq: Int64) {
        self.vm = vm
        self.diaryDate = diaryDate
        self._contentText = State(initialValue: initialContent)
        self._lastLoadedContent = State(initialValue: initialContent)
        self._baseState = State(initialValue: .active)
        self._baseSyncSeq = State(initialValue: initialSyncSeq)
        self._baseInstanceId = State(initialValue: vm.instanceId)
    }

    var body: some View {
        Form {
            if let deletedMsg = syncDeletedNotice {
                Section {
                    Text(deletedMsg)
                        .font(.caption)
                        .foregroundColor(.orange)
                }
            }
            Section("正文 (Markdown)") {
                TextEditor(text: $contentText)
                    .frame(minHeight: 180)
                    .disabled(isSaving)
                    .onChange(of: contentText) { newValue in
                        if !utf8Equal(newValue, lastLoadedContent) {
                            hasUnsavedEdits = true
                            draftRevision += 1
                        }
                    }
                HStack {
                    Button("保存修改") {
                        guard !isSaving else { return }
                        guard let expected = try? ExpectedVersion(
                            instanceId: baseInstanceId,
                            state: baseState,
                            syncSeq: baseSyncSeq
                        ) else {
                            vm.lastErrorBanner = "本地版本基线无效，请返回重试"
                            return
                        }
                        let frozenContent = contentText
                        let frozenRev = draftRevision
                        isSaving = true
                        Task {
                            defer { isSaving = false }
                            let outcome = await vm.saveDiaryAsync(
                                date: diaryDate,
                                contentMd: frozenContent,
                                expected: expected
                            )
                            switch outcome {
                            case .saved(let saved):
                                baseState = .active
                                baseSyncSeq = saved.syncSeq
                                baseInstanceId = vm.instanceId
                                staleConflict = nil
                                syncDeletedNotice = nil
                                if draftRevision == frozenRev {
                                    lastLoadedContent = saved.contentMd
                                    contentText = saved.contentMd
                                    hasUnsavedEdits = false
                                }
                                saveNotice = "已保存 (\(Self.currentLocalTimeString()))"
                            case .staleConflict(let ctx):
                                staleConflict = ctx
                                showingStaleAlert = true
                            case .failed:
                                break
                            }
                        }
                    }
                    .disabled(isSaving)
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
            let revBefore = draftRevision
            if !hasUnsavedEdits && !isSaving,
               let snap = try? await vm.getDiarySnapshotAsync(date: diaryDate)
            {
                if !Task.isCancelled && !hasUnsavedEdits && !isSaving && draftRevision == revBefore {
                    if snap.state == .active, let latest = snap.latest {
                        baseState = .active
                        baseSyncSeq = snap.syncSeq
                        baseInstanceId = snap.instanceId
                        syncDeletedNotice = nil
                        if !utf8Equal(latest.contentMd, contentText) {
                            lastLoadedContent = latest.contentMd
                            contentText = latest.contentMd
                        }
                    } else if baseState == .active {
                        // P1-03: Never silently advance baseline to deleted/absent while retaining
                        // the old body in the editor. Keep the old active baseline so saving triggers
                        // explicit OCC confirmation, and surface a clear deletion banner immediately.
                        syncDeletedNotice = "此日记已被同步删除（当前编辑器仍保留旧草稿）；点击「保存修改」可按版本确认重建。"
                    }
                }
            }
            let loaded = await vm.loadDiaryAttachmentsAsync(date: diaryDate)
            if !Task.isCancelled {
                attachments = loaded.attachments
                imagesBySha = loaded.thumbnails
                localPresentShas = loaded.localPresentShas
            }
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
                guard !isSaving,
                      let ctx = staleConflict,
                      utf8Equal(ctx.resourceId, diaryDate),
                      let confirmedExpected = try? ctx.actualExpectedVersion()
                else { return }
                let frozenContent = contentText
                let frozenRev = draftRevision
                isSaving = true
                Task {
                    defer { isSaving = false }
                    let retry = await vm.saveDiaryAsync(
                        date: ctx.resourceId,
                        contentMd: frozenContent,
                        expected: confirmedExpected
                    )
                    switch retry {
                    case .saved(let saved):
                        baseState = .active
                        baseSyncSeq = saved.syncSeq
                        baseInstanceId = vm.instanceId
                        staleConflict = nil
                        syncDeletedNotice = nil
                        if draftRevision == frozenRev {
                            lastLoadedContent = saved.contentMd
                            contentText = saved.contentMd
                            hasUnsavedEdits = false
                        }
                        saveNotice = "已覆盖保存 (\(Self.currentLocalTimeString()))"
                    case .staleConflict(let newerCtx):
                        staleConflict = newerCtx
                        await Task.yield()
                        showingStaleAlert = true
                    case .failed:
                        break
                    }
                }
            }
            if let ctx = staleConflict, let latest = ctx.latestDiary {
                Button("加载最新同步内容") {
                    lastLoadedContent = latest.contentMd
                    contentText = latest.contentMd
                    baseState = .active
                    baseSyncSeq = latest.syncSeq
                    baseInstanceId = ctx.actualInstanceId
                    hasUnsavedEdits = false
                    staleConflict = nil
                    syncDeletedNotice = nil
                    saveNotice = "已切换为最新同步内容"
                }
            }
            Button("取消（保留当前草稿）", role: .cancel) {}
        } message: {
            if let ctx = staleConflict {
                if ctx.code == .instanceMismatch {
                    Text("本地数据库实例已变更（\(ctx.actualInstanceId)），旧编辑基线已失效。为防误覆盖，请确认覆盖或取消。")
                } else if let latest = ctx.latestDiary {
                    Text("此日记在你编辑期间已被局域网同步更新（最新 \(latest.wordCount) 字，sync_seq=\(ctx.actualSyncSeq)）。为防静默覆盖 Windows 新内容，请确认是否加载最新版或覆盖保存。")
                } else if ctx.actualState == .deleted {
                    Text("此日记在你编辑期间已被同步软删除（sync_seq=\(ctx.actualSyncSeq)）。确认覆盖将在保留历史版本链的基础上重建该日日记。")
                } else {
                    Text("此日记在你编辑期间状态已变更（\(ctx.actualState.rawValue)@\(ctx.actualSyncSeq)）。请确认是否保存当前草稿。")
                }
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
