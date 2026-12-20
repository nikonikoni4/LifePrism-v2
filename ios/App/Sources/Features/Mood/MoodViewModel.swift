import Foundation
import LifePrismAdapters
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

private struct MoodDraftMediaLoad: Sendable {
    let items: [MediaAttachment]
    let blobs: LocalBlobStore
}

private struct MoodTimelineMediaLoad: Sendable {
    let byEntry: [String: [MediaAttachment]]
    let blobs: LocalBlobStore
}

private struct MoodDecodedMediaResult: Sendable {
    let thumbs: [String: UIImage]
    let present: Set<String>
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
    @Published var occurredAtDate: Date = Date()
    @Published var occurredAtTouched: Bool = false
    @Published private(set) var editingEntry: MoodEntry?
    @Published private(set) var draftEntryId: String = UUIDv7Generator.shared.next()
    @Published private(set) var draftAttachments: [MediaAttachment] = []
    @Published private(set) var draftThumbnails: [String: UIImage] = [:]
    @Published private(set) var draftLocalPresentShas: Set<String> = []
    @Published private(set) var entryAttachments: [String: [MediaAttachment]] = [:]
    @Published private(set) var entryThumbnails: [String: UIImage] = [:]
    @Published private(set) var entryLocalPresentShas: Set<String> = []
    @Published var isAttachingPhoto: Bool = false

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
            || !note.isEmpty || !draftAttachments.isEmpty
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
            await reloadDraftAttachments(store: store)
            await reloadTimelineAttachments(entries: payload.entries, store: store)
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
                store.showToast("已更新心情 · \(finalScore) \(MoodColorScale.label(for: finalScore))")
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
                store.showToast("已保存心情 · \(finalScore) \(MoodColorScale.label(for: finalScore))")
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
        draftAttachments = []
        draftThumbnails = [:]
        draftLocalPresentShas = []
        editingEntry = entry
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

    func attachDraftPhoto(rawData: Data, store: AppStore) async {
        await attachDraftPhotos(rawDataList: [rawData], store: store)
    }

    func attachDraftPhotos(rawDataList: [Data], store: AppStore) async {
        guard !rawDataList.isEmpty else { return }
        let ownerId = activeMediaOwnerId
        isAttachingPhoto = true
        defer { isAttachingPhoto = false }
        var addedCount = 0
        for rawData in rawDataList {
            do {
                let compressed = try await Task.detached(priority: .userInitiated) {
                    try ImageCompressor.compressToJPEG(data: rawData)
                }.value
                try await store.runOnStorageVoid { c in
                    _ = try c.media.attachBytes(
                        ownerType: "mood_entry",
                        ownerId: ownerId,
                        data: compressed,
                        mediaKind: .image,
                        ext: "jpg",
                        mimeType: "image/jpeg"
                    )
                }
                addedCount += 1
            } catch {
                errorBanner = error.localizedDescription
            }
        }
        if addedCount > 0 {
            await store.notifyLocalMutation(blobsChanged: true)
            await reloadDraftAttachments(store: store)
        }
    }

    func deleteDraftMedia(id: String, store: AppStore) async {
        do {
            try await store.runOnStorageVoid { c in
                _ = try c.media.deleteMedia(id: id)
            }
            await store.notifyLocalMutation(blobsChanged: true)
            await reloadDraftAttachments(store: store)
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func reloadDraftAttachments(store: AppStore) async {
        let ownerId = activeMediaOwnerId
        do {
            let loaded: MoodDraftMediaLoad = try await store.runOnStorage { c in
                let list = try c.media.listActiveMedia(ownerType: "mood_entry", ownerId: ownerId)
                return MoodDraftMediaLoad(items: list, blobs: c.mediaBlobs)
            }
            let items = loaded.items
            let blobs = loaded.blobs
            let decoded: MoodDecodedMediaResult = await Task.detached(priority: .userInitiated) {
                var out: [String: UIImage] = [:]
                var present = Set<String>()
                for att in items {
                    guard (try? blobs.has(att.sha256)) == true else { continue }
                    present.insert(att.sha256)
                    if att.mediaKind == .image, out[att.sha256] == nil {
                        if let url = try? blobs.blobURL(for: att.sha256),
                           let img = ImageThumbnailLoader.loadThumbnail(at: url, maxPixelSize: 900)
                        {
                            out[att.sha256] = img
                        }
                    }
                }
                return MoodDecodedMediaResult(thumbs: out, present: present)
            }.value
            guard activeMediaOwnerId == ownerId else { return }
            self.draftAttachments = items
            self.draftThumbnails = decoded.thumbs
            self.draftLocalPresentShas = decoded.present
        } catch {
            store.logs.append("Load mood media error: \(error.localizedDescription)")
        }
    }

    func reloadTimelineAttachments(entries: [MoodEntry], store: AppStore) async {
        let targetIds = Array(entries.prefix(80)).map(\.id)
        guard !targetIds.isEmpty else {
            self.entryAttachments = [:]
            self.entryThumbnails = [:]
            self.entryLocalPresentShas = []
            return
        }
        do {
            let loaded: MoodTimelineMediaLoad = try await store.runOnStorage { c in
                var map: [String: [MediaAttachment]] = [:]
                for entryId in targetIds {
                    let list = try c.media.listActiveMedia(ownerType: "mood_entry", ownerId: entryId)
                    if !list.isEmpty {
                        map[entryId] = list
                    }
                }
                return MoodTimelineMediaLoad(byEntry: map, blobs: c.mediaBlobs)
            }
            let allAttachments = loaded.byEntry.values.flatMap { $0 }
            let blobs = loaded.blobs
            let decoded: MoodDecodedMediaResult = await Task.detached(priority: .userInitiated) {
                var out: [String: UIImage] = [:]
                var present = Set<String>()
                for att in allAttachments {
                    guard (try? blobs.has(att.sha256)) == true else { continue }
                    present.insert(att.sha256)
                    if att.mediaKind == .image, out[att.sha256] == nil {
                        if let url = try? blobs.blobURL(for: att.sha256),
                           let img = ImageThumbnailLoader.loadThumbnail(at: url, maxPixelSize: 1000)
                        {
                            out[att.sha256] = img
                        }
                    }
                }
                return MoodDecodedMediaResult(thumbs: out, present: present)
            }.value
            self.entryAttachments = loaded.byEntry
            self.entryThumbnails = decoded.thumbs
            self.entryLocalPresentShas = decoded.present
        } catch {
            store.logs.append("Load mood timeline media error: \(error.localizedDescription)")
        }
    }

    func lightboxItems(for entryId: String) -> [PhotoLightboxItem] {
        let list = entryAttachments[entryId] ?? []
        return list.compactMap { att in
            guard att.mediaKind == .image, let img = entryThumbnails[att.sha256] else { return nil }
            return PhotoLightboxItem(id: att.id, image: img)
        }
    }

    func lightboxIndex(for entryId: String, imageAttachmentIndex idx: Int) -> Int {
        let images = (entryAttachments[entryId] ?? []).filter { $0.mediaKind == .image }
        guard idx >= 0, idx < images.count else { return 0 }
        let targetId = images[idx].id
        return lightboxItems(for: entryId).firstIndex(where: { $0.id == targetId }) ?? 0
    }

    private func resetDraft(cleanUnusedMedia: Bool, store: AppStore) {
        if cleanUnusedMedia {
            let orphanId = draftEntryId
            let shouldClean = (editingEntry == nil && !draftCommitted && !draftAttachments.isEmpty)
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
        selectedWords = []
        selectedFactors = []
        note = ""
        occurredAtDate = Date()
        occurredAtTouched = false
        draftAttachments = []
        draftThumbnails = [:]
        draftLocalPresentShas = []
        errorBanner = nil
    }

    private func cleanupAbandonedDraftMediaIfNeeded(store: AppStore) async {
        guard editingEntry == nil, !draftCommitted, !draftAttachments.isEmpty else { return }
        let orphanId = draftEntryId
        try? await store.runOnStorageVoid { c in
            _ = try c.media.softDeleteAllForOwner(ownerType: "mood_entry", ownerId: orphanId)
        }
    }
}
