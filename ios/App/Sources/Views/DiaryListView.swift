import LifePrismSyncCore
import PhotosUI
import SwiftUI
import UIKit

struct DiaryListView: View {
    @ObservedObject var vm: AppViewModel
    @State private var showingNewSheet = false
    @State private var newDate: String = todayLocalDateString()
    @State private var newContent: String = ""

    var body: some View {
        NavigationStack {
            List {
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
                                HStack {
                                    Text(conflict.id)
                                        .font(.caption2.monospaced())
                                        .foregroundColor(.secondary)
                                    Spacer()
                                    Button("标记已解决") {
                                        vm.resolveConflict(id: conflict.id)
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
                                DiaryDetailView(vm: vm, diaryDate: entry.date, initialContent: entry.contentMd)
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
                            for date in dates {
                                vm.deleteDiary(date: date)
                            }
                        }
                    }
                }
            }
            .navigationTitle("LifePrism 日记")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        newDate = todayLocalDateString()
                        newContent = vm.diaries.first(where: { $0.date == newDate })?.contentMd ?? ""
                        showingNewSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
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
                                if vm.saveDiary(date: newDate, contentMd: newContent) {
                                    showingNewSheet = false
                                }
                            }
                        }
                    }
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
    @State private var hasUnsavedEdits = false
    @State private var attachments: [MediaAttachment] = []
    @State private var imagesBySha: [String: UIImage] = [:]
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var isAttachingPhoto = false
    @State private var saveNotice: String?

    init(vm: AppViewModel, diaryDate: String, initialContent: String) {
        self.vm = vm
        self.diaryDate = diaryDate
        self._contentText = State(initialValue: initialContent)
        self._lastLoadedContent = State(initialValue: initialContent)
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
                        if vm.saveDiary(date: diaryDate, contentMd: contentText) {
                            lastLoadedContent = contentText
                            hasUnsavedEdits = false
                            saveNotice = "已保存 (\(Self.currentLocalTimeString()))"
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

            Section("关联图片附件 (\(attachments.count))") {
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
                        if let img = imagesBySha[att.sha256] {
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFit()
                                .frame(maxHeight: 220)
                                .cornerRadius(8)
                        } else {
                            HStack {
                                Image(systemName: "photo")
                                Text("本地尚未下载二进制（同步后可见）")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        HStack {
                            Text("\(att.ext.uppercased()) · \(att.sizeBytes) B · \(att.sha256.prefix(10))…")
                                .font(.caption2.monospaced())
                                .foregroundColor(.secondary)
                            Spacer()
                            Button("删除", role: .destructive) {
                                vm.deleteMedia(id: att.id)
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        .navigationTitle(diaryDate)
        .task(id: vm.currentSyncSeq) {
            if !hasUnsavedEdits,
               let latest = vm.diaries.first(where: { $0.date == diaryDate }),
               !utf8Equal(latest.contentMd, contentText)
            {
                lastLoadedContent = latest.contentMd
                contentText = latest.contentMd
            }
            let latestAttachments = vm.mediaForDiary(date: diaryDate)
            attachments = latestAttachments
            imagesBySha = await vm.loadImagesAsync(for: latestAttachments)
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
    }

    private static func currentLocalTimeString() -> String {
        let c = Calendar(identifier: .gregorian).dateComponents([.hour, .minute, .second], from: Date())
        return String(format: "%02d:%02d:%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }
}
