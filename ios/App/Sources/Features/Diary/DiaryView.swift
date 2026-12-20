import DiaryContext
import LifePrismShared
import MediaContext
import MoodContext
import PhotosUI
import SwiftUI
import UIKit

struct DiaryView: View {
    @ObservedObject var store: AppStore
    @StateObject private var vm: DiaryViewModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var editor = DiaryEditorController()
    @State private var isEditorFocused = false
    @State private var readingPhase: DayPhase?
    @State private var importingPhotos = false
    @State private var showingMore = false
    @State private var deferredAction: (() -> Void)?

    @State private var showingCalendarSheet = false
    @State private var showingConflictsSheet = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showingCameraPicker = false
    @State private var showingFormatStrip = false
    @State private var showingDeleteConfirm = false
    @State private var pendingDateSwitch: String?
    @State private var showingUnsavedSwitchAlert = false
    @State private var lightboxStartIndex: Int?

    private var palette: LifePrismPalette {
        readingPhase.map { LifePrismPalette.forPhase($0) } ?? store.palette
    }

    init(store: AppStore, initialDate: String, startInEdit: Bool) {
        self.store = store
        self._vm = StateObject(wrappedValue: DiaryViewModel(initialDate: initialDate, startInEdit: startInEdit))
    }

    var body: some View {
        VStack(spacing: 0) {
            navigationRow

            if let deletedMsg = vm.syncDeletedNotice {
                noticeStrip(text: deletedMsg, color: palette.warning)
            }
            if let err = vm.errorBanner {
                noticeStrip(text: err, color: palette.danger)
            }
            if !vm.conflicts.isEmpty {
                conflictBanner
            }

            if vm.isLoading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if vm.mode == .read {
                readModeBody
            } else {
                editModeBody
            }
        }
        .background(palette.diaryCanvas.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .environment(\.colorScheme, palette.colorScheme)
        .sheet(isPresented: $showingMore, onDismiss: sheetDismissed) { moreSheet }
        .task(id: "\(store.dataVersion)-\(store.blobRefreshToken)") {
            await vm.load(store: store, forceResetDraft: false)
        }
        .onChange(of: vm.mode) { newMode in
            if newMode == .read {
                endEditingFocus()
                showingFormatStrip = false
            }
        }
        .onDisappear {
            endEditingFocus()
        }
        .onChange(of: selectedPhotoItems) { newItems in
            guard !newItems.isEmpty else { return }
            importingPhotos = true
            let picked = newItems
            selectedPhotoItems = []
            Task { @MainActor in
                defer { importingPhotos = false }
                var payloads: [Data] = []
                for item in picked {
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        payloads.append(data)
                    }
                }
                if !payloads.isEmpty {
                    await vm.attachPhotos(rawDataList: payloads, store: store)
                }
                if payloads.count < picked.count {
                    vm.errorBanner = "部分照片未能读取，请重新选择。"
                }
            }
        }
        .sheet(isPresented: $showingCameraPicker) {
            CameraImagePickerSheet(
                onCapture: { data in
                    showingCameraPicker = false
                    Task { await vm.attachPhoto(rawData: data, store: store) }
                },
                onCancel: {
                    showingCameraPicker = false
                }
            )
        }
        .fullScreenCover(isPresented: Binding(
            get: { lightboxStartIndex != nil },
            set: { if !$0 { lightboxStartIndex = nil } }
        )) {
            PhotoLightboxSheet(
                items: vm.imageLightboxItems,
                initialIndex: lightboxStartIndex ?? 0,
                onClose: { lightboxStartIndex = nil }
            )
        }
        .sheet(isPresented: $showingCalendarSheet, onDismiss: sheetDismissed) {
            DiaryCalendarSheet(
                selectedDate: vm.selectedDate,
                diaries: vm.allDiaries,
                streakDays: vm.streakDays,
                palette: palette,
                onSelectDate: { target in
                    deferredAction = { requestDateSwitch(to: target) }
                    showingCalendarSheet = false
                },
                onDeleteEntry: { entry in
                    Task { await vm.deleteEntryFromArchive(entry, store: store) }
                },
                onClose: {
                    showingCalendarSheet = false
                }
            )
            .presentationDetents([.large])
        }
        .sheet(isPresented: $showingConflictsSheet) {
            DiaryConflictsSheet(
                conflicts: vm.conflicts,
                palette: palette,
                onResolve: { id in
                    Task { await vm.resolveConflict(id: id, store: store) }
                },
                onClose: {
                    showingConflictsSheet = false
                }
            )
        }
        .alert("当前草稿尚未保存", isPresented: $showingUnsavedSwitchAlert) {
            Button("保存") { continueAfterDraft(save: true) }
            Button("放弃正文修改", role: .destructive) { continueAfterDraft(save: false) }
            Button("取消", role: .cancel) { pendingDateSwitch = nil }
        } message: {
            Text("是否保存 \(vm.selectedDate) 的正文？已添加或移除的图片会单独保存。")
        }
        .alert("确认删除当日日记？", isPresented: $showingDeleteConfirm) {
            Button("删除", role: .destructive) {
                endEditingFocus()
                Task { await vm.deleteCurrentDiary(store: store) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将软删除 \(vm.selectedDate) 的日记正文并在下次同步时传播。")
        }
        .alert("检测到同步更新", isPresented: $vm.showingStaleAlert) {
            Button("覆盖保存当前草稿", role: .destructive) {
                guard let ctx = vm.staleConflict,
                      let confirmed = try? ctx.actualExpectedVersion()
                else { return }
                Task {
                    let ok = await vm.save(store: store, overrideExpected: confirmed)
                    if ok {
                        vm.mode = .read
                    }
                }
            }
            if let ctx = vm.staleConflict, ctx.latestDiary != nil {
                Button("加载最新同步内容") {
                    vm.applyLatestFromConflict(ctx)
                }
            }
            Button("取消（保留当前草稿）", role: .cancel) {}
        } message: {
            if let ctx = vm.staleConflict {
                if ctx.code == .instanceMismatch {
                    Text("本地数据库实例已变更（\(ctx.actualInstanceId)），旧编辑基线已失效。请确认覆盖或取消。")
                } else if let latest = ctx.latestDiary {
                    Text("此日记在你编辑期间已被局域网同步更新（最新 \(latest.wordCount) 字，sync_seq=\(ctx.actualSyncSeq)）。为防静默覆盖新内容，请确认操作。")
                } else if ctx.actualState == .deleted {
                    Text("此日记存在软删除记录（sync_seq=\(ctx.actualSyncSeq)）。确认覆盖将在保留历史版本链的基础上重建该日日记。")
                } else {
                    Text("此日记状态已变更（\(ctx.actualState.rawValue)@\(ctx.actualSyncSeq)），请确认是否保存当前草稿。")
                }
            }
        }
        .alert("删除冲突：日记已变更", isPresented: $vm.showingDeleteConflictAlert) {
            if let ctx = vm.deleteConflict, ctx.actualState == .active {
                Button("确认删除最新版本", role: .destructive) {
                    guard let confirmed = try? ctx.actualExpectedVersion() else { return }
                    Task { await vm.deleteCurrentDiary(store: store, overrideExpected: confirmed) }
                }
            }
            Button("取消", role: .cancel) {
                vm.deleteConflict = nil
            }
        } message: {
            if let ctx = vm.deleteConflict {
                if let latest = ctx.latestDiary {
                    Text("日期 \(ctx.resourceId) 的日记刚刚被同步更新（最新 \(latest.wordCount) 字）。为防误删新内容，请确认是否删除最新版本。")
                } else {
                    Text("日期 \(ctx.resourceId) 的日记状态已变更。")
                }
            }
        }
    }

    private var busy: Bool {
        vm.isSaving || vm.isLoading || vm.isAttachingPhoto || importingPhotos
    }

    private var navigationRow: some View {
        let date = DateFormatters.chineseHeroDate(vm.selectedDate)
        return ZStack {
            HStack(spacing: 0) {
                Button(action: requestBack) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 20, weight: .medium))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("返回")
                Spacer()
                Button {
                    endEditingFocus()
                    showingMore = true
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("更多操作")
                Button {
                    if vm.mode == .edit {
                        endEditingFocus()
                        showingFormatStrip = false
                        Task { await vm.finishEditing(store: store) }
                    } else {
                        vm.mode = .edit
                    }
                } label: {
                    if vm.isSaving {
                        ProgressView().frame(width: 44, height: 44)
                    } else {
                        Text(vm.mode == .edit ? "完成" : "编辑")
                            .font(.system(size: 16, weight: .medium))
                            .frame(width: 44, height: 44)
                    }
                }
            }
            Button {
                endEditingFocus()
                showingCalendarSheet = true
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        Text("\(date.month)月\(date.day)日")
                        Text(date.weekday.replacingOccurrences(of: "星期", with: "周"))
                            .font(.system(size: 13))
                            .foregroundColor(palette.diaryMute)
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    HStack(spacing: 4) {
                        Text("\(date.month)月\(date.day)日")
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                }
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(palette.diaryInk)
                .frame(height: 44)
            }
            .accessibilityLabel("\(DateFormatters.chineseFullDate(vm.selectedDate))，打开日历")
            .padding(.horizontal, 89)
        }
        .buttonStyle(.plain)
        .foregroundColor(palette.diaryAccent)
        .padding(.horizontal, 8)
        .frame(height: 52)
        .disabled(busy)
    }

    private var moreSheet: some View {
        let photos = vm.attachments.filter { $0.mediaKind == .image }.count
        let today = todayLocalDateString()
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("日记").font(.headline)
                    Spacer()
                    Button { showingMore = false } label: {
                        Image(systemName: "xmark.circle.fill").font(.title2)
                            .foregroundColor(palette.diaryMute)
                    }
                    .accessibilityLabel("关闭")
                }
                HStack {
                    Text("\(vm.wordCount) 字 · \(photos) 张图片 · 连续 \(vm.streakDays) 天")
                    Spacer()
                    Text(vm.hasUnsavedEdits ? "未保存" : vm.saveNotice ?? (vm.baseState == .active ? "已保存" : "未记录"))
                        .foregroundColor(palette.diaryAccent)
                }
                .font(.footnote)
                .foregroundColor(palette.diaryMute)

                HStack {
                    Button { afterMore { shiftDay(-1) } } label: {
                        Label("前一天", systemImage: "chevron.left").frame(maxWidth: .infinity, minHeight: 44)
                    }
                    Divider().frame(height: 18)
                    Button { afterMore { shiftDay(1) } } label: {
                        HStack { Text("后一天"); Image(systemName: "chevron.right") }
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .disabled(vm.selectedDate >= today)
                }
                .background(palette.diarySurfaceMuted, in: RoundedRectangle(cornerRadius: 12))

                moreButton("日历与历史归档", icon: "calendar") {
                    afterMore { showingCalendarSheet = true }
                }
                moreButton(palette.phase.isDark ? "浅色阅读" : "深色阅读", icon: palette.phase.isDark ? "sun.max" : "moon") {
                    readingPhase = palette.phase.isDark ? .day : .night
                    showingMore = false
                }
                if vm.baseState == .active {
                    moreButton("删除这篇日记", icon: "trash") {
                        afterMore { showingDeleteConfirm = true }
                    }
                    .foregroundColor(palette.danger)
                }
            }
            .foregroundColor(palette.diaryInk)
            .buttonStyle(.plain)
            .font(.system(size: 15))
            .padding(22)
        }
        .background(palette.diaryCanvas.ignoresSafeArea())
        .presentationDetents([.height(390), .large])
        .presentationDragIndicator(.visible)
    }

    private func moreButton(_ text: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(text, systemImage: icon)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .overlay(Rectangle().fill(palette.diaryBorder).frame(height: 0.5), alignment: .top)
    }

    private func afterMore(_ action: @escaping () -> Void) {
        deferredAction = action
        showingMore = false
    }

    private func sheetDismissed() {
        let action = deferredAction
        deferredAction = nil
        action?()
    }

    private func noticeStrip(text: String, color: Color) -> some View {
        Text(text)
            .font(.caption)
            .foregroundColor(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(color.opacity(0.1))
    }

    private var conflictBanner: some View {
        Button {
            endEditingFocus()
            showingConflictsSheet = true
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(palette.danger)
                Text("存在 \(vm.conflicts.count) 条并发冲突副本（点击查看/合并）")
                    .font(.caption.weight(.medium))
                    .foregroundColor(palette.danger)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundColor(palette.danger)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(palette.danger.opacity(0.1))
        }
        .buttonStyle(.plain)
    }

    // MARK: - View Mode (Apple Journal style: Photos on top, editorial text below)

    private var readModeBody: some View {
        let hasText = !vm.contentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAttachments = !vm.attachments.isEmpty

        return ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                if hasAttachments {
                    JournalPhotoCollageView(
                        attachments: vm.attachments,
                        thumbnails: vm.thumbnails,
                        localPresentShas: vm.localPresentShas,
                        surfaceColor: palette.diarySurfaceMuted,
                        muteColor: palette.diaryMute,
                        allowDelete: false,
                        onTapPhoto: { imageIdx in
                            let items = vm.imageLightboxItems
                            if !items.isEmpty {
                                lightboxStartIndex = vm.lightboxIndex(forImageAttachmentIndex: imageIdx)
                            }
                        }
                    )
                }

                if hasText {
                    editorialMarkdownContent(vm.contentText)
                } else if !hasAttachments {
                    VStack(spacing: 14) {
                        Spacer(minLength: 42)
                        Image(systemName: "text.book.closed")
                            .font(.system(size: 34, weight: .light))
                            .foregroundColor(palette.diaryAccent.opacity(0.75))
                        Text("这一天还没有日记")
                            .font(.system(size: 14))
                            .foregroundColor(palette.diaryMute)
                        Button {
                            vm.mode = .edit
                        } label: {
                            Label("开始记录", systemImage: "pencil.line")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundColor(palette.diaryCanvas)
                                .padding(.horizontal, 22)
                                .padding(.vertical, 11)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(palette.diaryAccent)
                                )
                        }
                        .buttonStyle(.plain)
                        Spacer(minLength: 20)
                    }
                    .frame(maxWidth: .infinity)
                }
                dayMoodSummary
                    .padding(.top, 8)
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .padding(.bottom, 36)
        }
        .id(vm.selectedDate)
        .simultaneousGesture(
            DragGesture(minimumDistance: 24).onEnded { value in
                let dx = value.translation.width
                guard abs(dx) > 65, abs(dx) > 1.8 * abs(value.translation.height) else { return }
                if value.startLocation.x < 24 {
                    if dx > 0 { requestBack() }
                } else {
                    shiftDay(dx > 0 ? -1 : 1)
                }
            }
        )
    }

    private func editorialMarkdownContent(_ markdown: String) -> some View {
        let blocks = markdown.components(separatedBy: "\n")
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, rawLine in
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    Color.clear.frame(height: 4)
                } else if trimmed == "---" || trimmed == "***" {
                    Rectangle()
                        .fill(palette.diaryBorder)
                        .frame(height: 1)
                        .padding(.vertical, 8)
                } else if trimmed.hasPrefix("### ") {
                    Text(String(trimmed.dropFirst(4)))
                        .font(.system(size: 17, weight: .semibold, design: .serif))
                        .foregroundColor(palette.diaryInk)
                        .padding(.top, 6)
                } else if trimmed.hasPrefix("## ") {
                    Text(String(trimmed.dropFirst(3)))
                        .font(.system(size: 19.5, weight: .semibold, design: .serif))
                        .foregroundColor(palette.diaryInk)
                        .padding(.top, 8)
                } else if trimmed.hasPrefix("# ") {
                    Text(String(trimmed.dropFirst(2)))
                        .font(.system(size: 23, weight: .semibold, design: .serif))
                        .foregroundColor(palette.diaryInk)
                        .padding(.top, 4)
                } else if trimmed.hasPrefix("> ") {
                    HStack(spacing: 10) {
                        Rectangle()
                            .fill(palette.diaryAccent.opacity(0.65))
                            .frame(width: 2.5)
                        inlineMarkdownText(String(trimmed.dropFirst(2)))
                            .font(.system(size: 15.5, design: .serif))
                            .foregroundColor(palette.diaryMute)
                            .lineSpacing(6)
                    }
                    .padding(.vertical, 8)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.diarySurfaceMuted.opacity(0.65))
                } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                    HStack(alignment: .top, spacing: 8) {
                        Text("•")
                            .foregroundColor(palette.diaryAccent)
                            .fontWeight(.bold)
                        inlineMarkdownText(String(trimmed.dropFirst(2)))
                            .font(.system(size: 16, design: .serif))
                            .foregroundColor(palette.diaryInk)
                            .lineSpacing(7)
                    }
                } else {
                    inlineMarkdownText(rawLine)
                        .font(.system(size: 16.5, design: .serif))
                        .foregroundColor(palette.diaryInk)
                        .lineSpacing(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .textSelection(.enabled)
    }

    private func inlineMarkdownText(_ raw: String) -> Text {
        if let attr = try? AttributedString(markdown: raw) {
            return Text(attr)
        }
        return Text(raw)
    }

    // MARK: - Edit Mode (Apple Journal style: Photos on top, seamless canvas, floating bottom pill)

    private var editModeBody: some View {
        VStack(spacing: 0) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    if !vm.attachments.isEmpty {
                        JournalPhotoCollageView(
                            attachments: vm.attachments,
                            thumbnails: vm.thumbnails,
                            localPresentShas: vm.localPresentShas,
                            surfaceColor: palette.diarySurfaceMuted,
                            muteColor: palette.diaryMute,
                            allowDelete: true,
                            onDelete: { att in
                                Task { await vm.deleteMedia(id: att.id, store: store) }
                            }
                        )
                    }

                    ZStack(alignment: .topLeading) {
                        if vm.contentText.isEmpty {
                            Text("开始记录今天的想法、片段或心情…")
                                .font(.system(size: 17, design: .serif))
                                .foregroundColor(palette.diaryMute.opacity(0.65))
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                        DiaryMarkdownEditor(
                            controller: editor, text: vm.contentText, ink: palette.diaryInk,
                            editable: !vm.isSaving, focused: $isEditorFocused, onEdit: vm.handleTextEdited
                        )
                        .frame(minHeight: 280)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)

            // Expandable Markdown formatting bar (only shown when Format button toggled)
            if showingFormatStrip {
                markdownFormatStrip
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // Apple Journal-style floating bottom action pill (Gallery + Camera + Format + Dismiss Keyboard)
            floatingEditActionBar
        }
        .disabled(vm.isSaving)
        .animation(.easeOut(duration: 0.18), value: showingFormatStrip)
    }

    private var markdownFormatStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                formatButton(title: "标题") { editor.insert("## ", placeholder: "小节标题") }
                formatButton(title: "粗体") { editor.insert("**", after: "**", placeholder: "重点") }
                formatButton(title: "斜体") { editor.insert("*", after: "*", placeholder: "强调") }
                formatButton(title: "列表") { editor.insert("- ", placeholder: "条目") }
                formatButton(title: "引用") { editor.insert("> ", placeholder: "摘录") }
                formatButton(title: "分隔线") { editor.insert("\n---\n") }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .background(palette.diarySurfaceMuted.opacity(0.85))
        .overlay(Divider().background(palette.diaryBorder), alignment: .top)
    }

    private var floatingEditActionBar: some View {
        let attachingPhoto = busy
        let accent = palette.diaryAccent
        let ink = palette.diaryInk

        return HStack(spacing: 12) {
            // Main floating media & format pill (mirrors Apple Journal bottom capsule)
            HStack(spacing: 4) {
                PhotosPicker(
                    selection: $selectedPhotoItems,
                    maxSelectionCount: 9,
                    matching: .images
                ) {
                    HStack(spacing: 5) {
                        if attachingPhoto {
                            ProgressView()
                                .scaleEffect(0.75)
                        } else {
                            Image(systemName: "photo.on.rectangle.angled")
                                .font(.system(size: 17, weight: .medium))
                        }
                        Text("相册")
                            .font(.system(size: 13.5, weight: .medium))
                    }
                    .foregroundColor(ink)
                    .padding(.horizontal, isEditorFocused ? 9 : 13)
                    .frame(height: 44)
                    .contentShape(Rectangle())
                }
                .disabled(attachingPhoto)
                .accessibilityLabel("从相册添加图片")

                Rectangle()
                    .fill(palette.diaryBorder)
                    .frame(width: 0.8, height: 18)

                Button {
                    endEditingFocus()
                    showingCameraPicker = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "camera")
                            .font(.system(size: 16.5, weight: .medium))
                        Text("拍照")
                            .font(.system(size: 13.5, weight: .medium))
                    }
                    .foregroundColor(ink)
                    .padding(.horizontal, isEditorFocused ? 9 : 13)
                    .frame(height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(attachingPhoto)
                .accessibilityLabel("拍照添加图片")

                Rectangle()
                    .fill(palette.diaryBorder)
                    .frame(width: 0.8, height: 18)

                Button {
                    showingFormatStrip.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "textformat")
                            .font(.system(size: 15.5, weight: .medium))
                        Text("格式")
                            .font(.system(size: 13.5, weight: .medium))
                    }
                    .foregroundColor(showingFormatStrip ? accent : ink)
                    .padding(.horizontal, isEditorFocused ? 9 : 13)
                    .frame(height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("切换文字格式栏")
            }
            .background(
                Capsule(style: .continuous)
                    .fill(palette.diarySurface)
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(palette.diaryBorder, lineWidth: 0.9)
                    )
                    .shadow(color: palette.cardShadow, radius: 10, x: 0, y: 3)
            )

            if isEditorFocused {
                Button {
                    endEditingFocus()
                } label: {
                    ZStack {
                        Circle()
                            .fill(palette.diarySurface)
                            .frame(width: 40, height: 40)
                            .overlay(
                                Circle()
                                    .stroke(palette.diaryBorder, lineWidth: 0.9)
                            )
                            .shadow(color: palette.cardShadow, radius: 8, x: 0, y: 2)
                        Image(systemName: "keyboard.chevron.compact.down")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(ink)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("收起键盘")
                .transition(.scale.combined(with: .opacity))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(palette.diaryCanvas)
        .animation(.easeOut(duration: 0.16), value: isEditorFocused)
    }

    private func formatButton(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(palette.diaryInk)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(
                    Capsule(style: .continuous)
                        .fill(palette.diarySurface)
                        .overlay(
                            Capsule(style: .continuous)
                                .stroke(palette.diaryBorder, lineWidth: 0.7)
                        )
                )
        }
        .buttonStyle(.plain)
    }

    private var dayMoodSummary: some View {
        let latest = vm.dayMoods.last
        return Button {
            store.push(.mood(mode: latest == nil ? .present : .record, initialDay: vm.selectedDate))
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "face.smiling")
                    .font(.system(size: 17))
                    .foregroundColor(palette.diaryAccent)
                if let latest {
                    let style = MoodColorScale.style(for: latest.score)
                    Text(vm.dayMoods.count > 1 ? "当日心情 · \(vm.dayMoods.count)" : "当日心情")
                        .fixedSize()
                    Spacer()
                    Circle().fill(style.accent).frame(width: 7, height: 7)
                    Text(latest.moodWords.isEmpty ? style.label : latest.moodWords.prefix(2).joined(separator: " · "))
                        .foregroundColor(palette.diaryInk)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                } else {
                    Text("记一笔心情")
                    Spacer()
                    Image(systemName: "plus")
                }
            }
            .font(.system(size: 13.5))
            .foregroundColor(palette.diaryMute)
            .frame(minHeight: 50)
            .padding(.top, 4)
            .overlay(Rectangle().fill(palette.diaryBorder).frame(height: 0.5), alignment: .top)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func endEditingFocus() {
        isEditorFocused = false
        dismissKeyboard()
    }

    private func requestBack() {
        guard !busy else { return }
        endEditingFocus()
        if vm.hasUnsavedEdits {
            pendingDateSwitch = nil
            showingUnsavedSwitchAlert = true
        } else {
            dismiss()
        }
    }

    private func shiftDay(_ delta: Int) {
        requestDateSwitch(to: DateFormatters.shiftDateString(vm.selectedDate, byDays: delta))
    }

    private func requestDateSwitch(to targetDate: String) {
        guard !busy, targetDate <= todayLocalDateString(), !utf8Equal(targetDate, vm.selectedDate) else { return }
        endEditingFocus()
        if vm.hasUnsavedEdits {
            pendingDateSwitch = targetDate
            showingUnsavedSwitchAlert = true
        } else {
            Task { await vm.switchDate(to: targetDate, store: store, startInEdit: false) }
        }
    }

    private func continueAfterDraft(save: Bool) {
        let next = pendingDateSwitch
        pendingDateSwitch = nil
        Task {
            if save {
                guard await vm.save(store: store), !vm.hasUnsavedEdits, !vm.showingStaleAlert else { return }
            }
            if let next {
                await vm.switchDate(to: next, store: store, startInEdit: false)
            } else {
                dismiss()
            }
        }
    }
}
