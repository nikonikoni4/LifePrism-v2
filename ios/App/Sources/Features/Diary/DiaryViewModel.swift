import DiaryContext
import Foundation
import LifePrismAdapters
import LifePrismInfra
import LifePrismShared
import MediaContext
import MoodContext
import SwiftUI
import UIKit

enum DiaryScreenMode: String, CaseIterable, Identifiable {
    case read
    case edit

    var id: String { rawValue }

    var label: String {
        switch self {
        case .read: return "阅读"
        case .edit: return "编辑"
        }
    }
}

private struct DiaryDayLoadPayload: Sendable {
    let snapshot: DiaryVersionSnapshot
    let allDiaries: [DiaryEntry]
    let conflicts: [DiaryConflictCopy]
    let attachments: [MediaAttachment]
    let dayMoods: [MoodEntry]
}

private struct LoadedMediaThumbnails: Sendable {
    let thumbs: [String: UIImage]
    let present: Set<String>
}

@MainActor
final class DiaryViewModel: ObservableObject {
    @Published var selectedDate: String
    @Published var mode: DiaryScreenMode
    @Published var contentText: String = ""
    @Published private(set) var lastLoadedContent: String = ""
    @Published private(set) var hasUnsavedEdits: Bool = false
    @Published private(set) var isSaving: Bool = false
    @Published private(set) var isLoading: Bool = false
    @Published var saveNotice: String?
    @Published var errorBanner: String?
    @Published var syncDeletedNotice: String?

    // OCC state (preserves P1-03 safety)
    @Published private(set) var baseState: ResourceState = .absent
    @Published private(set) var baseSyncSeq: Int64 = 0
    @Published private(set) var baseInstanceId: String = ""
    @Published var staleConflict: StaleVersionContext?
    @Published var showingStaleAlert: Bool = false
    @Published var deleteConflict: StaleVersionContext?
    @Published var showingDeleteConflictAlert: Bool = false

    // Archive, Conflicts, Media, Linked Mood
    @Published private(set) var allDiaries: [DiaryEntry] = []
    @Published private(set) var conflicts: [DiaryConflictCopy] = []
    @Published private(set) var attachments: [MediaAttachment] = []
    @Published private(set) var thumbnails: [String: UIImage] = [:]
    @Published private(set) var localPresentShas: Set<String> = []
    @Published var isAttachingPhoto: Bool = false
    @Published private(set) var dayMoods: [MoodEntry] = []

    private var draftRevision: Int = 0
    private var loadedDate: String?

    init(initialDate: String, startInEdit: Bool) {
        self.selectedDate = initialDate
        self.mode = startInEdit ? .edit : .read
    }

    var wordCount: Int64 {
        countDiaryWords(contentText)
    }

    var currentDateConflicts: [DiaryConflictCopy] {
        conflicts.filter { utf8Equal($0.diaryDate, selectedDate) }
    }

    var streakDays: Int {
        let today = todayLocalDateString()
        let byDate = Dictionary(uniqueKeysWithValues: allDiaries.map { ($0.date, $0) })
        var streak = 0
        var cursor = today
        if (byDate[cursor]?.wordCount ?? 0) == 0 {
            cursor = DateFormatters.shiftDateString(today, byDays: -1)
        }
        while (byDate[cursor]?.wordCount ?? 0) > 0 {
            streak += 1
            cursor = DateFormatters.shiftDateString(cursor, byDays: -1)
        }
        return streak
    }

    var imageLightboxItems: [PhotoLightboxItem] {
        attachments.compactMap { att in
            guard att.mediaKind == .image, let img = thumbnails[att.sha256] else { return nil }
            return PhotoLightboxItem(id: att.id, image: img)
        }
    }

    func lightboxIndex(forImageAttachmentIndex idx: Int) -> Int {
        let images = attachments.filter { $0.mediaKind == .image }
        guard idx >= 0, idx < images.count else { return 0 }
        let targetId = images[idx].id
        return imageLightboxItems.firstIndex(where: { $0.id == targetId }) ?? 0
    }

    var diariesByDate: [String: DiaryEntry] {
        Dictionary(uniqueKeysWithValues: allDiaries.map { ($0.date, $0) })
    }

    func handleTextEdited(_ newValue: String) {
        if !utf8Equal(newValue, lastLoadedContent) {
            hasUnsavedEdits = true
            draftRevision += 1
        } else {
            hasUnsavedEdits = false
        }
    }

    func insertMarkdownSnippet(_ before: String, after: String = "", placeholder: String = "") {
        if contentText.isEmpty || contentText.hasSuffix("\n") {
            contentText += before + placeholder + after
        } else {
            contentText += (before.hasPrefix("\n") ? "" : "\n") + before + placeholder + after
        }
        handleTextEdited(contentText)
    }

    func load(store: AppStore, forceResetDraft: Bool = false) async {
        let targetDate = selectedDate
        let revBefore = draftRevision
        let switchingDay = (loadedDate != targetDate) || forceResetDraft

        if switchingDay {
            isLoading = true
        }
        defer { isLoading = false }

        do {
            let payload: DiaryDayLoadPayload = try await store.runOnStorage { c in
                let snap = try c.diary.getDiarySnapshot(date: targetDate)
                let all = try c.diary.listActiveDiaries()
                let conflicts = try c.diary.listConflicts(includeResolved: false)
                let media = try c.media.listActiveMedia(ownerType: "diary", ownerId: targetDate)
                let bounds = try localDayUtcBounds(dateString: targetDate)
                let moods = try c.mood
                    .listEntries(startTime: bounds.startUtc, endTime: bounds.endUtc)
                    .sorted { utf8LessThan($0.occurredAt, $1.occurredAt) }
                return DiaryDayLoadPayload(
                    snapshot: snap,
                    allDiaries: all,
                    conflicts: conflicts,
                    attachments: media,
                    dayMoods: moods
                )
            }

            guard utf8Equal(selectedDate, targetDate) else { return }
            self.allDiaries = payload.allDiaries
            self.conflicts = payload.conflicts
            self.attachments = payload.attachments
            self.dayMoods = payload.dayMoods

            if switchingDay {
                applyFreshSnapshot(payload.snapshot)
                loadedDate = targetDate
            } else if !hasUnsavedEdits && !isSaving && draftRevision == revBefore {
                let snap = payload.snapshot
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
                    // P1-03: Retain active baseline so user gets explicit OCC confirmation if re-saving.
                    syncDeletedNotice = "此日记已被同步删除（当前仍保留旧正文）；点击「保存」可按版本确认重建。"
                } else {
                    applyFreshSnapshot(snap)
                }
            }

            await loadThumbnails(for: payload.attachments, date: targetDate, store: store)
        } catch {
            errorBanner = error.localizedDescription
            store.logs.append("Diary load error: \(error.localizedDescription)")
        }
    }

    private func applyFreshSnapshot(_ snap: DiaryVersionSnapshot) {
        if snap.state == .deleted {
            // Require explicit tombstone-recreation OCC confirmation if user saves over a tombstoned day.
            baseState = .absent
            baseSyncSeq = 0
            baseInstanceId = snap.instanceId
        } else {
            baseState = snap.state
            baseSyncSeq = snap.syncSeq
            baseInstanceId = snap.instanceId
        }
        let body = snap.latest?.contentMd ?? ""
        lastLoadedContent = body
        contentText = body
        hasUnsavedEdits = false
        draftRevision = 0
        syncDeletedNotice = nil
        staleConflict = nil
        saveNotice = nil
        errorBanner = nil
    }

    private func loadThumbnails(for items: [MediaAttachment], date: String, store: AppStore) async {
        guard !items.isEmpty else {
            thumbnails = [:]
            localPresentShas = []
            return
        }
        do {
            let blobs: LocalBlobStore = try await store.runOnStorage { $0.mediaBlobs }
            let loaded = await Task.detached(priority: .userInitiated) {
                var thumbs: [String: UIImage] = [:]
                var present = Set<String>()
                for att in items {
                    guard (try? blobs.has(att.sha256)) == true else { continue }
                    present.insert(att.sha256)
                    if att.mediaKind == .image, thumbs[att.sha256] == nil {
                        if let url = try? blobs.blobURL(for: att.sha256),
                           let img = ImageThumbnailLoader.loadThumbnail(at: url, maxPixelSize: 1200)
                        {
                            thumbs[att.sha256] = img
                        }
                    }
                }
                return LoadedMediaThumbnails(thumbs: thumbs, present: present)
            }.value
            guard utf8Equal(selectedDate, date) else { return }
            self.thumbnails = loaded.thumbs
            self.localPresentShas = loaded.present
        } catch {
            store.logs.append("Load diary thumbnails error: \(error.localizedDescription)")
        }
    }

    func switchDate(to newDate: String, store: AppStore, startInEdit: Bool? = nil) async {
        selectedDate = newDate
        if let startEdit = startInEdit {
            mode = startEdit ? .edit : .read
        }
        await load(store: store, forceResetDraft: true)
    }

    @discardableResult
    func save(store: AppStore, overrideExpected: ExpectedVersion? = nil) async -> Bool {
        guard !isSaving else { return false }
        let expected: ExpectedVersion
        if let explicit = overrideExpected {
            expected = explicit
        } else if let built = try? ExpectedVersion(
            instanceId: baseInstanceId.isEmpty ? store.instanceId : baseInstanceId,
            state: baseState,
            syncSeq: baseSyncSeq
        ) {
            expected = built
        } else {
            errorBanner = "本地版本基线无效，请刷新重试"
            return false
        }

        let targetDate = selectedDate
        let frozenContent = contentText
        let frozenRev = draftRevision
        isSaving = true
        errorBanner = nil
        defer { isSaving = false }

        do {
            let saved: DiaryEntry = try await store.runOnStorage { c in
                try c.diary.saveDiary(date: targetDate, contentMd: frozenContent, expected: expected)
            }
            store.logs.append("Saved diary \(saved.date) (words=\(saved.wordCount), seq=\(saved.syncSeq))")
            baseState = .active
            baseSyncSeq = saved.syncSeq
            baseInstanceId = store.instanceId
            staleConflict = nil
            syncDeletedNotice = nil
            if draftRevision == frozenRev {
                lastLoadedContent = saved.contentMd
                contentText = saved.contentMd
                hasUnsavedEdits = false
            }
            saveNotice = "已保存 \(Self.clockNow())"
            await store.notifyLocalMutation()
            await load(store: store, forceResetDraft: false)
            return true
        } catch let SyncCoreError.staleVersion(ctx) {
            store.logs.append("Blocked \(ctx.code.rawValue) save on \(targetDate): \(ctx.detail)")
            staleConflict = ctx
            showingStaleAlert = true
            return false
        } catch {
            errorBanner = error.localizedDescription
            store.logs.append("Save diary error: \(error.localizedDescription)")
            return false
        }
    }

    func finishEditing(store: AppStore) async {
        if hasUnsavedEdits {
            let saved = await save(store: store)
            if saved {
                mode = .read
            }
        } else {
            mode = .read
        }
    }

    func applyLatestFromConflict(_ ctx: StaleVersionContext) {
        guard let latest = ctx.latestDiary else { return }
        lastLoadedContent = latest.contentMd
        contentText = latest.contentMd
        baseState = .active
        baseSyncSeq = latest.syncSeq
        baseInstanceId = ctx.actualInstanceId
        hasUnsavedEdits = false
        draftRevision = 0
        staleConflict = nil
        syncDeletedNotice = nil
        saveNotice = "已加载最新同步内容"
    }

    func deleteCurrentDiary(store: AppStore, overrideExpected: ExpectedVersion? = nil) async {
        let targetDate = selectedDate
        let expected: ExpectedVersion
        if let explicit = overrideExpected {
            expected = explicit
        } else if let built = try? ExpectedVersion(
            instanceId: baseInstanceId.isEmpty ? store.instanceId : baseInstanceId,
            state: baseState,
            syncSeq: baseSyncSeq
        ) {
            expected = built
        } else {
            return
        }

        do {
            let res: DiaryDeleteResult = try await store.runOnStorage { c in
                try c.diary.deleteDiary(date: targetDate, expected: expected)
            }
            store.logs.append("Deleted diary \(targetDate) (deleted=\(res.deleted), seq=\(res.syncSeq))")
            deleteConflict = nil
            await store.notifyLocalMutation()
            await load(store: store, forceResetDraft: true)
            mode = .read
            store.showToast("已删除 \(targetDate) 日记")
        } catch let SyncCoreError.staleVersion(ctx) {
            deleteConflict = ctx
            showingDeleteConflictAlert = true
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func deleteEntryFromArchive(_ entry: DiaryEntry, store: AppStore) async {
        guard let expected = try? ExpectedVersion.active(
            instanceId: store.instanceId,
            syncSeq: entry.syncSeq
        ) else { return }
        do {
            let res: DiaryDeleteResult = try await store.runOnStorage { c in
                try c.diary.deleteDiary(date: entry.date, expected: expected)
            }
            store.logs.append("Deleted diary \(entry.date) from archive (deleted=\(res.deleted))")
            await store.notifyLocalMutation()
            await load(store: store, forceResetDraft: utf8Equal(entry.date, selectedDate))
        } catch let SyncCoreError.staleVersion(ctx) {
            deleteConflict = ctx
            showingDeleteConflictAlert = true
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func resolveConflict(id: String, store: AppStore) async {
        do {
            let resolved: DiaryConflictCopy = try await store.runOnStorage { c in
                try c.diary.resolveConflict(id: id)
            }
            store.logs.append("Resolved diary conflict \(resolved.id)")
            await store.notifyLocalMutation()
            await load(store: store, forceResetDraft: false)
            store.showToast("已标记冲突副本为已解决")
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func attachPhoto(rawData: Data, store: AppStore) async {
        await attachPhotos(rawDataList: [rawData], store: store)
    }

    func attachPhotos(rawDataList: [Data], store: AppStore) async {
        guard !rawDataList.isEmpty else { return }
        let targetDate = selectedDate
        isAttachingPhoto = true
        defer { isAttachingPhoto = false }
        var addedCount = 0
        for rawData in rawDataList {
            do {
                let compressed = try await Task.detached(priority: .userInitiated) {
                    try ImageCompressor.compressToJPEG(data: rawData)
                }.value
                let att: MediaAttachment = try await store.runOnStorage { c in
                    try c.media.attachBytes(
                        ownerType: "diary",
                        ownerId: targetDate,
                        data: compressed,
                        mediaKind: .image,
                        ext: "jpg",
                        mimeType: "image/jpeg"
                    )
                }
                addedCount += 1
                store.logs.append("Attached image \(att.sha256.prefix(10))... (\(att.sizeBytes) B) to \(targetDate)")
            } catch {
                errorBanner = error.localizedDescription
                store.logs.append("Attach photo error: \(error.localizedDescription)")
            }
        }
        if addedCount > 0 {
            await store.notifyLocalMutation(blobsChanged: true)
            await load(store: store, forceResetDraft: false)
        }
    }

    func deleteMedia(id: String, store: AppStore) async {
        do {
            try await store.runOnStorageVoid { c in
                _ = try c.media.deleteMedia(id: id)
            }
            await store.notifyLocalMutation(blobsChanged: true)
            await load(store: store, forceResetDraft: false)
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private static func clockNow() -> String {
        let c = Calendar(identifier: .gregorian).dateComponents([.hour, .minute], from: Date())
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
}
