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
    @FocusState private var isEditorFocused: Bool

    @State private var showingCalendarSheet = false
    @State private var showingConflictsSheet = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showingCameraPicker = false
    @State private var showingFormatStrip = false
    @State private var showingDeleteConfirm = false
    @State private var pendingDateSwitch: String?
    @State private var showingUnsavedSwitchAlert = false
    @State private var lightboxStartIndex: Int?

    private var palette: LifePrismPalette { store.palette }

    init(store: AppStore, initialDate: String, startInEdit: Bool) {
        self.store = store
        self._vm = StateObject(wrappedValue: DiaryViewModel(initialDate: initialDate, startInEdit: startInEdit))
    }

    var body: some View {
        VStack(spacing: 0) {
            topUtilityHeader

            if let deletedMsg = vm.syncDeletedNotice {
                noticeStrip(text: deletedMsg, color: palette.warning)
            }
            if let err = vm.errorBanner {
                noticeStrip(text: err, color: palette.danger)
            }
            if !vm.conflicts.isEmpty {
                conflictBanner
            }

            if vm.mode == .read {
                readModeBody
            } else {
                editModeBody
            }
        }
        .background(palette.diaryCanvas.ignoresSafeArea())
        .toolbarBackground(palette.diaryCanvas, for: .navigationBar)
        .navigationTitle("日记")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        endEditingFocus()
                        showingCalendarSheet = true
                    } label: {
                        Label("日历与历史归档", systemImage: "calendar")
                    }

                    if vm.baseState == .active {
                        Button(role: .destructive) {
                            endEditingFocus()
                            showingDeleteConfirm = true
                        } label: {
                            Label("删除当日日记", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 18))
                        .foregroundColor(palette.diaryAccent)
                }
                .accessibilityLabel("更多操作")

                // Single unified toggle button between View and Edit modes (Apple Journal style).
                if vm.mode == .edit {
                    Button {
                        endEditingFocus()
                        showingFormatStrip = false
                        Task { await vm.finishEditing(store: store) }
                    } label: {
                        if vm.isSaving {
                            ProgressView()
                                .frame(width: 30, height: 30)
                        } else {
                            ZStack {
                                Circle()
                                    .fill(palette.diaryAccent)
                                    .frame(width: 30, height: 30)
                                Image(systemName: "checkmark")
                                    .font(.system(size: 13.5, weight: .bold))
                                    .foregroundColor(palette.diaryCanvas)
                            }
                        }
                    }
                    .disabled(vm.isSaving)
                    .accessibilityLabel("完成并保存编辑")
                } else {
                    Button {
                        vm.mode = .edit
                    } label: {
                        Text("编辑")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(palette.diaryInk)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 5)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(palette.diarySurfaceMuted)
                                    .overlay(
                                        Capsule(style: .continuous)
                                            .stroke(palette.diaryBorder, lineWidth: 0.7)
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("编辑日记")
                }
            }
        }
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
                    await vm.attachPhotos(rawDataList: payloads, store: store)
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
        .sheet(isPresented: $showingCalendarSheet) {
            DiaryCalendarSheet(
                selectedDate: vm.selectedDate,
                diaries: vm.allDiaries,
                streakDays: vm.streakDays,
                palette: palette,
                onSelectDate: { target in
                    showingCalendarSheet = false
                    requestDateSwitch(to: target)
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
            Button("保存并切换") {
                guard let target = pendingDateSwitch else { return }
                pendingDateSwitch = nil
                endEditingFocus()
                Task {
                    let ok = await vm.save(store: store)
                    if ok && !vm.hasUnsavedEdits && !vm.showingStaleAlert {
                        await vm.switchDate(to: target, store: store)
                    }
                }
            }
            Button("放弃修改并切换", role: .destructive) {
                guard let target = pendingDateSwitch else { return }
                pendingDateSwitch = nil
                endEditingFocus()
                Task { await vm.switchDate(to: target, store: store) }
            }
            Button("取消", role: .cancel) {
                pendingDateSwitch = nil
            }
        } message: {
            Text("切换到其他日期前，是否保存当前对 \(vm.selectedDate) 的修改？")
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

    // MARK: - Compact Date Header (No redundant Read/Edit segmented picker)

    private var topUtilityHeader: some View {
        let info = DateFormatters.chineseHeroDate(vm.selectedDate)
        let isToday = vm.selectedDate == todayLocalDateString()

        return VStack(spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    requestDateSwitch(to: DateFormatters.shiftDateString(vm.selectedDate, byDays: -1))
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(palette.diaryAccent)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(palette.diarySurfaceMuted))
                }
                .buttonStyle(.plain)

                Button {
                    endEditingFocus()
                    showingCalendarSheet = true
                } label: {
                    HStack(spacing: 5) {
                        Text("\(info.month)月\(info.day)日")
                            .font(.system(size: 15.5, weight: .semibold, design: .serif))
                            .foregroundColor(palette.diaryInk)
                        Text(info.weekday)
                            .font(.system(size: 12))
                            .foregroundColor(palette.diaryMute)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(palette.diaryMute)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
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

                Button {
                    requestDateSwitch(to: DateFormatters.shiftDateString(vm.selectedDate, byDays: 1))
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(palette.diaryAccent)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(palette.diarySurfaceMuted))
                }
                .buttonStyle(.plain)

                if !isToday {
                    Button("今天") {
                        requestDateSwitch(to: todayLocalDateString())
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(palette.diaryAccent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule(style: .continuous)
                            .fill(palette.diaryAccent.opacity(0.14))
                    )
                }

                Spacer(minLength: 4)

                if vm.streakDays > 0 {
                    Label("连续 \(vm.streakDays) 天", systemImage: "flame.fill")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(palette.diaryAccent)
                }
            }

            HStack(spacing: 6) {
                Text("\(vm.wordCount) 字")
                    .monospacedDigit()
                if !vm.attachments.isEmpty {
                    Text("·")
                    Text("\(vm.attachments.count) 张图片")
                        .monospacedDigit()
                }
                Text("·")
                if vm.hasUnsavedEdits {
                    Text("编辑中（点击右上角 ✓ 保存）")
                        .foregroundColor(palette.diaryAccent)
                        .fontWeight(.medium)
                } else if let note = vm.saveNotice {
                    Text(note)
                        .foregroundColor(palette.success)
                } else if vm.baseState == .active {
                    Text("本地已保存")
                } else {
                    Text("空白纸页")
                }
                Spacer()
            }
            .font(.system(size: 11.5))
            .foregroundColor(palette.diaryMute)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(palette.diaryCanvas)
        .overlay(
            Divider().background(palette.diaryBorder),
            alignment: .bottom
        )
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
                topMoodPillStrip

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
                        Text(DateFormatters.chineseFullDate(vm.selectedDate))
                            .font(.system(size: 18, weight: .medium, design: .serif))
                            .foregroundColor(palette.diaryInk)
                        Text("这一天还没有留下记录。")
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
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
        }
        .scrollDismissesKeyboard(.interactively)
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
                    VStack(alignment: .leading, spacing: 6) {
                        Text(String(trimmed.dropFirst(2)))
                            .font(.system(size: 23, weight: .semibold, design: .serif))
                            .foregroundColor(palette.diaryInk)
                        Rectangle()
                            .fill(palette.diaryBorder)
                            .frame(height: 1)
                    }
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
                        TextEditor(text: $vm.contentText)
                            .focused($isEditorFocused)
                            .font(.system(size: 17, design: .serif))
                            .foregroundColor(palette.diaryInk)
                            .lineSpacing(6.5)
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 280)
                            .disabled(vm.isSaving)
                            .onChange(of: vm.contentText) { newValue in
                                vm.handleTextEdited(newValue)
                            }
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
        .animation(.easeOut(duration: 0.18), value: showingFormatStrip)
    }

    private var markdownFormatStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                formatButton(title: "标题") { vm.insertMarkdownSnippet("## ", placeholder: "小节标题") }
                formatButton(title: "粗体") { vm.insertMarkdownSnippet("**", after: "**", placeholder: "重点") }
                formatButton(title: "斜体") { vm.insertMarkdownSnippet("*", after: "*", placeholder: "强调") }
                formatButton(title: "列表") { vm.insertMarkdownSnippet("- ", placeholder: "条目") }
                formatButton(title: "引用") { vm.insertMarkdownSnippet("> ", placeholder: "摘录") }
                formatButton(title: "分隔线") { vm.insertMarkdownSnippet("\n---\n") }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .background(palette.diarySurfaceMuted.opacity(0.85))
        .overlay(Divider().background(palette.diaryBorder), alignment: .top)
    }

    private var floatingEditActionBar: some View {
        let attachingPhoto = vm.isAttachingPhoto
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
                    .padding(.horizontal, 14)
                    .frame(height: 40)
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
                    .padding(.horizontal, 14)
                    .frame(height: 40)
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
                    .padding(.horizontal, 14)
                    .frame(height: 40)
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

    // MARK: - Top Mood Pill Strip (Matches Windows Diary header mood strip)

    private var topMoodPillStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Image(systemName: "face.smiling")
                        .font(.system(size: 12.5))
                    Text("当日心情")
                        .font(.system(size: 12.5, weight: .medium))
                }
                .foregroundColor(palette.diaryMute)

                ForEach(vm.dayMoods.reversed()) { entry in
                    let style = MoodColorScale.style(for: entry.score)
                    let words = entry.moodWords.isEmpty
                        ? style.label
                        : entry.moodWords.prefix(2).joined(separator: " · ")
                    let clock = DateFormatters.localClockString(fromUtcIso: entry.occurredAt)

                    Button {
                        store.push(.mood(mode: .record, initialDay: vm.selectedDate))
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(style.accent)
                                .frame(width: 7, height: 7)
                            Text("\(entry.score)")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(palette.diaryInk)
                                .monospacedDigit()
                            Text(words)
                                .font(.system(size: 12.5))
                                .foregroundColor(palette.diaryInk)
                                .lineLimit(1)
                            if !clock.isEmpty {
                                Text(clock)
                                    .font(.system(size: 11))
                                    .foregroundColor(palette.diaryMute)
                                    .monospacedDigit()
                            }
                        }
                        .padding(.horizontal, 10)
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

                Button {
                    store.push(.mood(mode: .present, initialDay: vm.selectedDate))
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .semibold))
                        Text(vm.dayMoods.isEmpty ? "记一笔心情" : "再记一笔")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundColor(palette.diaryMute)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        Capsule(style: .continuous)
                            .strokeBorder(
                                palette.diaryBorder,
                                style: StrokeStyle(lineWidth: 1, dash: [3.5, 2.5])
                            )
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(.vertical, 2)
        }
    }

    private func endEditingFocus() {
        isEditorFocused = false
        dismissKeyboard()
    }

    private func requestDateSwitch(to targetDate: String) {
        guard !utf8Equal(targetDate, vm.selectedDate) else { return }
        endEditingFocus()
        if vm.hasUnsavedEdits {
            pendingDateSwitch = targetDate
            showingUnsavedSwitchAlert = true
        } else {
            Task { await vm.switchDate(to: targetDate, store: store) }
        }
    }
}
