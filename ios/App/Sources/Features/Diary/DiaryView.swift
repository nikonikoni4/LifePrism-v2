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

    @State private var showingCalendarSheet = false
    @State private var showingConflictsSheet = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var showingDeleteConfirm = false
    @State private var pendingDateSwitch: String?
    @State private var showingUnsavedSwitchAlert = false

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
        .navigationTitle("日记")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button {
                    showingCalendarSheet = true
                } label: {
                    Image(systemName: "calendar")
                        .foregroundColor(palette.diaryAccent)
                }
                .accessibilityLabel("打开日历与历史日记")

                if vm.mode == .edit {
                    Button {
                        Task { await vm.save(store: store) }
                    } label: {
                        if vm.isSaving {
                            ProgressView()
                        } else {
                            Text("保存")
                                .fontWeight(.semibold)
                                .foregroundColor(palette.diaryAccent)
                        }
                    }
                    .disabled(vm.isSaving)
                } else {
                    Button {
                        vm.mode = .edit
                    } label: {
                        Image(systemName: "square.and.pencil")
                            .foregroundColor(palette.diaryAccent)
                    }
                    .accessibilityLabel("编辑日记")
                }
            }
        }
        .task(id: "\(store.dataVersion)-\(store.blobRefreshToken)") {
            await vm.load(store: store, forceResetDraft: false)
        }
        .onChange(of: selectedPhotoItem) { newItem in
            guard let newItem = newItem else { return }
            Task { @MainActor in
                defer { selectedPhotoItem = nil }
                if let data = try? await newItem.loadTransferable(type: Data.self) {
                    await vm.attachPhoto(rawData: data, store: store)
                }
            }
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
                Task {
                    await vm.save(store: store)
                    if !vm.hasUnsavedEdits && !vm.showingStaleAlert {
                        await vm.switchDate(to: target, store: store)
                    }
                }
            }
            Button("放弃修改并切换", role: .destructive) {
                guard let target = pendingDateSwitch else { return }
                pendingDateSwitch = nil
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
                Task { await vm.save(store: store, overrideExpected: confirmed) }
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

    // MARK: - Top Header Bar

    private var topUtilityHeader: some View {
        let info = DateFormatters.chineseHeroDate(vm.selectedDate)
        let isToday = vm.selectedDate == todayLocalDateString()

        return VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    requestDateSwitch(to: DateFormatters.shiftDateString(vm.selectedDate, byDays: -1))
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(palette.diaryAccent)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(palette.diarySurfaceMuted))
                }
                .buttonStyle(.plain)

                Button {
                    showingCalendarSheet = true
                } label: {
                    HStack(spacing: 5) {
                        Text("\(info.month)月\(info.day)日")
                            .font(.system(size: 16, weight: .semibold, design: .serif))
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
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(palette.diarySurfaceMuted))
                }
                .buttonStyle(.plain)

                if !isToday {
                    Button("今天") {
                        requestDateSwitch(to: todayLocalDateString())
                    }
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(palette.diaryAccent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule(style: .continuous)
                            .fill(palette.diaryAccent.opacity(0.14))
                    )
                }

                Spacer(minLength: 4)

                Picker("模式", selection: $vm.mode) {
                    ForEach(DiaryScreenMode.allCases) { m in
                        Text(m.label).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 112)
            }

            HStack(spacing: 8) {
                Text("\(vm.wordCount) 字")
                    .monospacedDigit()
                Text("·")
                if vm.hasUnsavedEdits {
                    Text("有未保存更改")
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
                if vm.streakDays > 0 {
                    Label("连续 \(vm.streakDays) 天", systemImage: "flame.fill")
                        .foregroundColor(palette.diaryAccent)
                }
            }
            .font(.system(size: 11.5))
            .foregroundColor(palette.diaryMute)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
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

    // MARK: - Read Mode (Editorial Paper Canvas)

    private var readModeBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if vm.contentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(spacing: 14) {
                        Spacer(minLength: 36)
                        Image(systemName: "text.book.closed")
                            .font(.system(size: 34, weight: .light))
                            .foregroundColor(palette.diaryAccent.opacity(0.75))
                        Text(DateFormatters.chineseFullDate(vm.selectedDate))
                            .font(.system(size: 18, weight: .medium, design: .serif))
                            .foregroundColor(palette.diaryInk)
                        Text("这一天还没有留下文字。")
                            .font(.system(size: 14))
                            .foregroundColor(palette.diaryMute)
                        Button {
                            vm.mode = .edit
                        } label: {
                            Label("开始写作", systemImage: "pencil.line")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundColor(palette.diarySurface)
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
                } else {
                    editorialMarkdownContent(vm.contentText)
                }

                if !vm.attachments.isEmpty {
                    attachmentsSection(allowDelete: false)
                }

                linkedMoodBar
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
        }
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

    // MARK: - Edit Mode

    private var editModeBody: some View {
        VStack(spacing: 0) {
            // Compact Markdown formatting bar matching Windows DiaryWorkspace
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    formatButton(title: "H2") { vm.insertMarkdownSnippet("## ", placeholder: "标题") }
                    formatButton(title: "粗体") { vm.insertMarkdownSnippet("**", after: "**", placeholder: "重点") }
                    formatButton(title: "斜体") { vm.insertMarkdownSnippet("*", after: "*", placeholder: "强调") }
                    formatButton(title: "列表") { vm.insertMarkdownSnippet("- ", placeholder: "条目") }
                    formatButton(title: "引用") { vm.insertMarkdownSnippet("> ", placeholder: "摘录") }
                    formatButton(title: "分隔线") { vm.insertMarkdownSnippet("\n---\n") }

                    let attachingPhoto = vm.isAttachingPhoto
                    PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                        HStack(spacing: 4) {
                            if attachingPhoto {
                                ProgressView().scaleEffect(0.75)
                            } else {
                                Image(systemName: "photo.on.rectangle.angled")
                            }
                            Text("图片")
                        }
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(palette.diaryAccent)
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
                    .disabled(attachingPhoto)

                    if vm.baseState == .active {
                        Button {
                            showingDeleteConfirm = true
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 13))
                                .foregroundColor(palette.danger)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(palette.danger.opacity(0.1))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .background(palette.diarySurfaceMuted.opacity(0.55))
            .overlay(Divider().background(palette.diaryBorder), alignment: .bottom)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ZStack(alignment: .topLeading) {
                        if vm.contentText.isEmpty {
                            Text("写下今天的记录、想法或对话片段（支持 Markdown）…")
                                .font(.system(size: 16, design: .serif))
                                .foregroundColor(palette.diaryMute.opacity(0.7))
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $vm.contentText)
                            .font(.system(size: 16, design: .serif))
                            .foregroundColor(palette.diaryInk)
                            .lineSpacing(6)
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 280)
                            .disabled(vm.isSaving)
                            .onChange(of: vm.contentText) { newValue in
                                vm.handleTextEdited(newValue)
                            }
                    }
                    .padding(12)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(palette.diarySurface)
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(palette.diaryBorder, lineWidth: 0.8)
                            )
                    )

                    if !vm.attachments.isEmpty {
                        attachmentsSection(allowDelete: true)
                    }
                }
                .padding(16)
            }
        }
    }

    private func formatButton(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(palette.diaryInk)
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

    // MARK: - Media Attachments & Linked Mood Bar

    private func attachmentsSection(allowDelete: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("关联图片与附件 (\(vm.attachments.count))")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(palette.diaryMute)

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(vm.attachments) { att in
                    VStack(alignment: .leading, spacing: 6) {
                        if att.mediaKind == .image, let img = vm.thumbnails[att.sha256] {
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFill()
                                .frame(height: 124)
                                .frame(maxWidth: .infinity)
                                .clipped()
                                .cornerRadius(10)
                        } else {
                            ZStack {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(palette.diarySurfaceMuted)
                                    .frame(height: 92)
                                VStack(spacing: 4) {
                                    Image(systemName: att.mediaKind == .image ? "photo" : "doc")
                                        .foregroundColor(palette.diaryMute)
                                    Text(vm.localPresentShas.contains(att.sha256) ? "已同步到本机" : "待同步二进制")
                                        .font(.caption2)
                                        .foregroundColor(palette.diaryMute)
                                }
                            }
                        }

                        HStack {
                            Text("\(att.ext.uppercased()) · \(att.sizeBytes / 1024) KB")
                                .font(.caption2.monospaced())
                                .foregroundColor(palette.diaryMute)
                                .lineLimit(1)
                            Spacer()
                            if allowDelete {
                                Button(role: .destructive) {
                                    Task { await vm.deleteMedia(id: att.id, store: store) }
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption)
                                        .foregroundColor(palette.danger)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(palette.diarySurface)
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(palette.diaryBorder, lineWidth: 0.7)
                            )
                    )
                }
            }
        }
    }

    private var linkedMoodBar: some View {
        Button {
            store.push(
                .mood(mode: vm.dayMoods.isEmpty ? .present : .record, initialDay: vm.selectedDate)
            )
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "face.smiling")
                    .foregroundColor(palette.diaryAccent)
                if let latest = vm.dayMoods.last {
                    let words = latest.moodWords.isEmpty
                        ? MoodColorScale.label(for: latest.score)
                        : latest.moodWords.prefix(3).joined(separator: " · ")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("这一天的心情（共 \(vm.dayMoods.count) 次）")
                            .font(.caption)
                            .foregroundColor(palette.diaryMute)
                        Text("\(words) · \(latest.score) 分")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(palette.diaryInk)
                    }
                } else {
                    Text("记录这一天的心情")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(palette.diaryInk)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(palette.diaryMute)
            }
            .padding(13)
            .background(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(palette.diarySurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .stroke(palette.diaryBorder, lineWidth: 0.8)
                    )
            )
        }
        .buttonStyle(.plain)
        .padding(.top, 6)
    }

    private func requestDateSwitch(to targetDate: String) {
        guard !utf8Equal(targetDate, vm.selectedDate) else { return }
        if vm.hasUnsavedEdits {
            pendingDateSwitch = targetDate
            showingUnsavedSwitchAlert = true
        } else {
            Task { await vm.switchDate(to: targetDate, store: store) }
        }
    }
}
