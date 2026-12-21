import Combine
import DiaryContext
import Foundation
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
    let blobs: LocalBlobStore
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
    @Published private(set) var gallery = MediaGallery<UIImage>()
    @Published private(set) var isAttachingPhoto = false
    private var mediaSubscription: AnyCancellable?
    private weak var mediaRefresh: JournalMediaRefresh?
    var attachments: [MediaAttachment] { gallery.items }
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

    var diariesByDate: [String: DiaryEntry] {
        Dictionary(uniqueKeysWithValues: allDiaries.map { ($0.date, $0) })
    }

    func handleTextEdited(_ newValue: String) {
        guard !utf8Equal(contentText, newValue) else { return }
        contentText = newValue
        hasUnsavedEdits = !utf8Equal(newValue, lastLoadedContent)
        draftRevision += 1
    }

    func load(store: AppStore, forceResetDraft: Bool = false) async {
        if mediaSubscription == nil {
            mediaSubscription = store.journalMediaChanges.sink { [weak self] change in
                guard let self, change.item.ownerType == "diary", change.item.ownerId == self.selectedDate else { return }
                self.mediaRefresh?.changes.append(change)
                change.apply(to: &self.gallery)
            }
        }
        let refresh = JournalMediaRefresh()
        mediaRefresh = refresh
        let targetDate = selectedDate
        let revBefore = draftRevision
        let switchingDay = (loadedDate != targetDate) || forceResetDraft

        if switchingDay {
            isLoading = true
        }
        defer { if mediaRefresh === refresh { isLoading = false } }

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
                    dayMoods: moods,
                    blobs: c.mediaBlobs
                )
            }

            guard utf8Equal(selectedDate, targetDate), mediaRefresh === refresh else { return }
            self.allDiaries = payload.allDiaries
            self.conflicts = payload.conflicts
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

            let loaded = await MediaGallery<UIImage>.load(
                items: payload.attachments, blobs: payload.blobs, cached: gallery.previews, size: 1200
            )
            if selectedDate == targetDate && mediaRefresh === refresh {
                gallery = refresh.merging(loaded)
            }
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

    func attachPhotos(_ sources: [JournalPhotoSource], store: AppStore) async {
        guard !isAttachingPhoto, !isSaving, !isLoading else { return }
        isAttachingPhoto = true
        defer { isAttachingPhoto = false }
        let date = selectedDate
        if let error = await JournalMediaEditor.add(sources, ownerType: "diary", ownerId: date, size: 1200, store: store),
           selectedDate == date {
            errorBanner = error
        }
    }

    func deleteMedia(_ item: MediaAttachment, store: AppStore) async {
        guard !isAttachingPhoto, !isSaving, item.ownerId == selectedDate else { return }
        isAttachingPhoto = true
        defer { isAttachingPhoto = false }
        do {
            try await JournalMediaEditor.remove(item, store: store)
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private static func clockNow() -> String {
        let c = Calendar(identifier: .gregorian).dateComponents([.hour, .minute], from: Date())
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
}
