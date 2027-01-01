import Combine
import Foundation
import LifePrismInfra
import LifePrismShared
import MediaContext
import MoodContext
import SwiftUI
import UIKit

private struct MoodLoadPayload: Sendable {
    let entries: [MoodEntry]
    let words: [MoodWord]
    let factors: [MoodFactor]
}

private struct MoodMediaLoad: Sendable {
    let items: [MediaAttachment]
    let blobs: LocalBlobStore
}

@MainActor
final class MoodViewModel: ObservableObject {
    @Published var mode: MoodScreenMode
    @Published private(set) var entries: [MoodEntry] = []
    @Published private(set) var words: [MoodWord] = []
    @Published private(set) var factors: [MoodFactor] = []
    @Published private(set) var isLoading: Bool = false
    @Published private(set) var isSaving: Bool = false
    @Published var errorBanner: String?

    // Present / Editor Draft State
    @Published var score: Double = 64
    @Published var selectedWords: [String] = []
    @Published var selectedFactors: [String] = []
    @Published var note: String = ""
    @Published var writing = false
    @Published var occurredAtDate: Date = Date()
    @Published var occurredAtTouched: Bool = false
    @Published private(set) var editingEntry: MoodEntry?
    @Published private(set) var draftEntryId: String = UUIDv7Generator.shared.next()
    @Published private(set) var draftGallery = MediaGallery<UIImage>()
    @Published private(set) var isAttachingPhoto = false
    private var mediaSubscription: AnyCancellable?
    private weak var draftRefresh: JournalMediaRefresh?

    // Timeline Filter State
    @Published var filterDate: String
    @Published var filterKeyword: String = ""
    @Published var filterWord: String?
    @Published var filterFactor: String?

    private var draftCommitted: Bool = false

    init(initialMode: MoodScreenMode, initialDay: String?) {
        self.mode = initialMode
        self.filterDate = initialDay ?? ""
        if initialMode == .present { prepareNewEntry(day: initialDay) }
    }

    func prepareNewEntry(day: String?) {
        writing = false
        occurredAtDate = Date()
        occurredAtTouched = false
        errorBanner = nil
        if let day, !day.isEmpty {
            do {
                occurredAtDate = try MoodEntry.dateForLocalDay(day)
                occurredAtTouched = true
            } catch {
                errorBanner = error.localizedDescription
                return
            }
        }
        mode = .present
    }

    var hasDraft: Bool {
        editingEntry != nil || !selectedWords.isEmpty || !selectedFactors.isEmpty
            || !note.isEmpty || !draftGallery.items.isEmpty
    }

    var clampedScoreInt: Int64 {
        MoodColorScale.clamp(Int64(score.rounded()))
    }

    var activeMediaOwnerId: String {
        editingEntry?.id ?? draftEntryId
    }

    var filteredEntries: [MoodEntry] {
        let q = filterKeyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return entries.filter { entry in
            if !filterDate.isEmpty {
                guard DateFormatters.utcMicrosToLocalDateKey(entry.occurredAt) == filterDate else {
                    return false
                }
            }
            if let fw = filterWord, !fw.isEmpty, !entry.moodWords.contains(where: { utf8Equal($0, fw) }) {
                return false
            }
            if let ff = filterFactor, !ff.isEmpty, !entry.factors.contains(where: { utf8Equal($0, ff) }) {
                return false
            }
            if !q.isEmpty {
                let hit = entry.content.lowercased().contains(q)
                    || (entry.moodWords.isEmpty && MoodScene.descriptor(entry.score).label.lowercased().contains(q))
                    || entry.moodWords.contains { $0.lowercased().contains(q) }
                    || entry.factors.contains { $0.lowercased().contains(q) }
                if !hit { return false }
            }
            return true
        }
    }

    var hasActiveFilter: Bool {
        !filterDate.isEmpty || !filterKeyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || filterWord != nil || filterFactor != nil
    }

    func clearFilters() {
        filterDate = ""
        filterKeyword = ""
        filterWord = nil
        filterFactor = nil
    }

    func load(store: AppStore) async {
        if mediaSubscription == nil {
            mediaSubscription = store.journalMediaChanges.sink { [weak self] change in
                guard let self, change.item.ownerType == "mood_entry",
                      change.item.ownerId == self.activeMediaOwnerId else { return }
                self.draftRefresh?.changes.append(change)
                change.apply(to: &self.draftGallery)
            }
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let payload: MoodLoadPayload = try await store.runOnStorage { c in
                let words = try c.mood.listWords(seedDefaults: true)
                let factors = try c.mood.listFactors(seedDefaults: true)
                let entries = try c.mood.listEntries()
                return MoodLoadPayload(entries: entries, words: words, factors: factors)
            }
            self.words = payload.words
            self.factors = payload.factors
            self.entries = payload.entries
            self.errorBanner = nil
            if editingEntry != nil || !draftGallery.items.isEmpty {
                await reloadDraftAttachments(store: store)
            }
        } catch {
            self.errorBanner = error.localizedDescription
            store.logs.append("Mood load error: \(error.localizedDescription)")
        }
    }

    func toggleWord(_ name: String) {
        if let idx = selectedWords.firstIndex(where: { utf8Equal($0, name) }) {
            selectedWords.remove(at: idx)
        } else {
            selectedWords.append(name)
        }
    }

    func toggleFactor(_ name: String) {
        if let idx = selectedFactors.firstIndex(where: { utf8Equal($0, name) }) {
            selectedFactors.remove(at: idx)
        } else {
            selectedFactors.append(name)
        }
    }

    func saveEntry(store: AppStore) async -> Bool {
        guard !isSaving, !isAttachingPhoto else { return false }
        isSaving = true
        errorBanner = nil
        defer { isSaving = false }

        let finalScore = clampedScoreInt
        let finalWords = selectedWords
        let description = finalWords.first ?? MoodScene.descriptor(finalScore).label
        let finalFactors = selectedFactors
        let finalNote = note

        let occurredIso: String?
        if let editing = editingEntry {
            occurredIso = occurredAtTouched
                ? DateFormatters.dateToUtcMicrosIso(occurredAtDate)
                : editing.occurredAt
        } else if occurredAtTouched {
            occurredIso = DateFormatters.dateToUtcMicrosIso(occurredAtDate)
        } else {
            occurredIso = nil
        }

        do {
            if let editing = editingEntry {
                let expected = try ExpectedVersion.active(
                    instanceId: store.instanceId,
                    syncSeq: editing.syncSeq
                )
                let updated: MoodEntry = try await store.runOnStorage { c in
                    try c.mood.updateEntry(
                        id: editing.id,
                        score: finalScore,
                        moodWords: finalWords,
                        factors: finalFactors,
                        content: finalNote,
                        occurredAt: occurredIso,
                        expected: expected
                    )
                }
                store.logs.append("Updated mood entry \(updated.id) (score=\(updated.score))")
                resetDraft(cleanUnusedMedia: false, store: store)
                await store.notifyLocalMutation()
                await load(store: store)
                store.showToast("已更新心情 · \(finalScore) \(description)")
            } else {
                let newId = draftEntryId
                let created: MoodEntry = try await store.runOnStorage { c in
                    try c.mood.createEntry(
                        score: finalScore,
                        moodWords: finalWords,
                        factors: finalFactors,
                        content: finalNote,
                        occurredAt: occurredIso,
                        entryId: newId
                    )
                }
                draftCommitted = true
                store.logs.append("Created mood entry \(created.id) (score=\(created.score))")
                resetDraft(cleanUnusedMedia: false, store: store)
                await store.notifyLocalMutation()
                await load(store: store)
                store.showToast("已保存心情 · \(finalScore) \(description)")
            }
            return true
        } catch {
            errorBanner = error.localizedDescription
            store.logs.append("Save mood entry error: \(error.localizedDescription)")
            return false
        }
    }

    func beginEditing(_ entry: MoodEntry, store: AppStore) async {
        await cleanupAbandonedDraftMediaIfNeeded(store: store)
        draftRefresh = nil
        draftGallery = MediaGallery()
        editingEntry = entry
        writing = true
        score = Double(entry.score)
        selectedWords = entry.moodWords
        selectedFactors = entry.factors
        note = entry.content
        occurredAtDate = DateFormatters.utcMicrosToLocalDate(entry.occurredAt) ?? Date()
        occurredAtTouched = false
        errorBanner = nil
        mode = .present
        await reloadDraftAttachments(store: store)
    }

    func cancelEditing(store: AppStore) {
        resetDraft(cleanUnusedMedia: true, store: store)
    }

    func deleteEntry(_ entry: MoodEntry, store: AppStore) async {
        do {
            let expected = try ExpectedVersion.active(
                instanceId: store.instanceId,
                syncSeq: entry.syncSeq
            )
            try await store.runOnStorageVoid { c in
                _ = try c.mood.deleteEntry(id: entry.id, expected: expected)
                _ = try c.media.softDeleteAllForOwner(ownerType: "mood_entry", ownerId: entry.id)
            }
            if editingEntry?.id == entry.id {
                resetDraft(cleanUnusedMedia: false, store: store)
            }
            await store.notifyLocalMutation(blobsChanged: true)
            await load(store: store)
            store.showToast("已删除该条心情记录")
        } catch {
            errorBanner = error.localizedDescription
            store.logs.append("Delete mood entry error: \(error.localizedDescription)")
        }
    }

    // MARK: - Lexicon Operations

    func quickAddWord(name: String, store: AppStore) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !words.contains(where: { utf8Equal($0.name, trimmed) }) {
            let colorHex = MoodColorScale.style(for: clampedScoreInt).accentHex
            await createWord(name: trimmed, colorHex: colorHex, suggestedScore: clampedScoreInt, store: store)
        }
        if words.contains(where: { utf8Equal($0.name, trimmed) }),
           !selectedWords.contains(where: { utf8Equal($0, trimmed) }) {
            selectedWords.append(trimmed)
        }
    }

    func quickAddFactor(name: String, store: AppStore) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !factors.contains(where: { utf8Equal($0.name, trimmed) }) {
            await createFactor(name: trimmed, store: store)
        }
        if factors.contains(where: { utf8Equal($0.name, trimmed) }),
           !selectedFactors.contains(where: { utf8Equal($0, trimmed) }) {
            selectedFactors.append(trimmed)
        }
    }

    func createWord(name: String, colorHex: String, suggestedScore: Int64, store: AppStore) async {
        do {
            try await store.runOnStorageVoid { c in
                _ = try c.mood.createWord(
                    name: name,
                    icon: "Sparkles",
                    color: colorHex.lowercased(),
                    suggestedScore: suggestedScore
                )
            }
            await store.notifyLocalMutation()
            await load(store: store)
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func updateWord(id: String, name: String, colorHex: String, suggestedScore: Int64, store: AppStore) async {
        do {
            try await store.runOnStorageVoid { c in
                _ = try c.mood.updateWord(
                    id: id,
                    name: name,
                    color: colorHex.lowercased(),
                    suggestedScore: suggestedScore
                )
            }
            await store.notifyLocalMutation()
            await load(store: store)
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func deleteWord(id: String, store: AppStore) async {
        do {
            try await store.runOnStorageVoid { c in
                _ = try c.mood.deleteWord(id: id)
            }
            await store.notifyLocalMutation()
            await load(store: store)
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func createFactor(name: String, store: AppStore) async {
        do {
            try await store.runOnStorageVoid { c in
                _ = try c.mood.createFactor(name: name)
            }
            await store.notifyLocalMutation()
            await load(store: store)
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func updateFactor(id: String, name: String, store: AppStore) async {
        do {
            try await store.runOnStorageVoid { c in
                _ = try c.mood.updateFactor(id: id, name: name)
            }
            await store.notifyLocalMutation()
            await load(store: store)
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func deleteFactor(id: String, store: AppStore) async {
        do {
            try await store.runOnStorageVoid { c in
                _ = try c.mood.deleteFactor(id: id)
            }
            await store.notifyLocalMutation()
            await load(store: store)
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    // MARK: - Mood Media Attachments

    func attachDraftPhotos(_ sources: [JournalPhotoSource], store: AppStore) async {
        guard !isAttachingPhoto, !isSaving else { return }
        let ownerId = activeMediaOwnerId
        isAttachingPhoto = true
        defer { isAttachingPhoto = false }
        if let error = await JournalMediaEditor.add(sources, ownerType: "mood_entry", ownerId: ownerId, size: 1000, store: store),
           activeMediaOwnerId == ownerId {
            errorBanner = error
        }
    }

    func deleteDraftMedia(_ item: MediaAttachment, store: AppStore) async {
        guard !isAttachingPhoto, !isSaving, item.ownerId == activeMediaOwnerId else { return }
        isAttachingPhoto = true
        defer { isAttachingPhoto = false }
        do {
            try await JournalMediaEditor.remove(item, store: store)
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func reloadDraftAttachments(store: AppStore) async {
        let ownerId = activeMediaOwnerId
        let refresh = JournalMediaRefresh()
        draftRefresh = refresh
        do {
            let result = try await Self.loadGallery(ownerId: ownerId, cached: draftGallery.previews, store: store)
            guard activeMediaOwnerId == ownerId, draftRefresh === refresh else { return }
            draftGallery = refresh.merging(result)
        } catch is CancellationError {
            return
        } catch {
            store.logs.append("Load mood media error: \(error.localizedDescription)")
        }
    }

    static func loadGallery(
        ownerId: String, cached: [String: UIImage], store: AppStore
    ) async throws -> MediaGallery<UIImage> {
        let loaded = try await store.runOnStorage { c in
            let items = try c.media.listActiveMedia(ownerType: "mood_entry", ownerId: ownerId)
            return MoodMediaLoad(items: items, blobs: c.mediaBlobs)
        }
        try Task.checkCancellation()
        guard !loaded.items.isEmpty else { return MediaGallery() }
        return await MediaGallery<UIImage>.load(items: loaded.items, blobs: loaded.blobs, cached: cached, size: 1000)
    }

    private func resetDraft(cleanUnusedMedia: Bool, store: AppStore) {
        if cleanUnusedMedia {
            let orphanId = draftEntryId
            let shouldClean = (editingEntry == nil && !draftCommitted && !draftGallery.items.isEmpty)
            if shouldClean {
                Task {
                    try? await store.runOnStorageVoid { c in
                        _ = try c.media.softDeleteAllForOwner(ownerType: "mood_entry", ownerId: orphanId)
                    }
                }
            }
        }
        editingEntry = nil
        draftEntryId = UUIDv7Generator.shared.next()
        draftCommitted = false
        writing = false
        selectedWords = []
        selectedFactors = []
        note = ""
        occurredAtDate = Date()
        occurredAtTouched = false
        draftRefresh = nil
        draftGallery = MediaGallery()
        errorBanner = nil
    }

    private func cleanupAbandonedDraftMediaIfNeeded(store: AppStore) async {
        guard editingEntry == nil, !draftCommitted, !draftGallery.items.isEmpty else { return }
        let orphanId = draftEntryId
        try? await store.runOnStorageVoid { c in
            _ = try c.media.softDeleteAllForOwner(ownerType: "mood_entry", ownerId: orphanId)
        }
    }
}
