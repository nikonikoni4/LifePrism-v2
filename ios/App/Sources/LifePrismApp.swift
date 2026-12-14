import ImageIO
import LifePrismSyncCore
import SwiftUI
import UIKit

enum ImageCompressor {
    /// Downsample oversized iPhone photos directly via ImageIO without decoding full-resolution bitmaps,
    /// applying EXIF orientation and encoding as JPEG.
    static func compressToJPEG(
        data: Data,
        maxDimension: CGFloat = 2048,
        quality: CGFloat = 0.82
    ) throws -> Data {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil)
        else {
            throw SyncCoreError.validation(
                code: "INVALID_IMAGE",
                detail: "Selected file could not be decoded as an image"
            )
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(maxDimension)),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) else {
            throw SyncCoreError.validation(
                code: "INVALID_IMAGE",
                detail: "ImageIO failed to downsample selected image"
            )
        }
        let uiImage = UIImage(cgImage: cgImage)
        guard let jpeg = uiImage.jpegData(compressionQuality: quality) else {
            throw SyncCoreError.storage(detail: "Failed to encode JPEG image data")
        }
        return jpeg
    }
}

enum ImageThumbnailLoader {
    /// Stream-downsample an image directly from disk URL via ImageIO (never loads full-res pixels or large blobs into RAM).
    static func loadThumbnail(at url: URL, maxPixelSize: Int = 800) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}

enum SaveDiaryOutcome: Sendable {
    case saved(DiaryEntry)
    case staleConflict(StaleVersionContext)
    case failed(String)
}

enum DeleteDiaryOutcome: Sendable {
    case deleted(DiaryDeleteResult)
    case staleConflict(StaleVersionContext)
    case failed(String)
}

private struct LoadedThumbnails: Sendable {
    let thumbs: [String: UIImage]
    let present: Set<String>
}

private struct LocalDataSnapshot: Sendable {
    let diaries: [DiaryEntry]
    let conflicts: [DiaryConflictCopy]
    let currentSyncSeq: Int64
}

@MainActor
final class AppViewModel: ObservableObject {
    @Published var diaries: [DiaryEntry] = []
    @Published var conflicts: [DiaryConflictCopy] = []
    @Published var discoveredHosts: [DiscoveredSyncHost] = []
    @Published var pairedCredential: PairedHostCredential?
    @Published var currentSyncSeq: Int64 = 0
    @Published var blobRefreshToken: Int = 0
    @Published var isSyncing: Bool = false
    @Published var isPairing: Bool = false
    @Published var lastSyncSummary: SyncSummary?
    @Published var lastErrorBanner: String?
    @Published var keychainWarning: String?
    @Published var keychainCorrupt: Bool = false
    @Published var startupError: String?

    nonisolated let logs = DiagnosticsLog()

    private let storageQueue = DispatchQueue(label: "com.lifeprism.app.storage", qos: .userInitiated)
    private var store: SqliteSyncStore?
    private var syncEngine: SyncEngine?
    private let credentialStore: KeychainCredentialStore
    private var bonjourBrowser: LanSyncBonjourBrowser?

    private var credentialGeneration: Int = 0
    private var activeSyncTask: Task<Void, Never>?
    private var activeSyncClient: HttpSyncClient?
    private var activeBonjourVerifyTask: Task<Void, Never>?

    var instanceId: String {
        store?.instanceId ?? "<uninitialized>"
    }

    init() {
        self.credentialStore = KeychainCredentialStore()
        bootstrap()
    }

    private func runOnStorage<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let queue = storageQueue
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func runOnStorageVoid(
        _ work: @escaping @Sendable () throws -> Void
    ) async throws {
        let queue = storageQueue
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try work()
                    continuation.resume(returning: ())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func bootstrap() {
        do {
            let appSupport = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            var dataDir = appSupport.appendingPathComponent("LifePrism", isDirectory: true)
            try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)

            // Exclude local SQLite DB, WAL, media blobs, and staging files from iCloud/iTunes backup
            // so personal diaries remain strictly local-first and consistent with ThisDeviceOnly Keychain.
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            try dataDir.setResourceValues(resourceValues)

            let dbPath = dataDir.appendingPathComponent("lifeprism.db").path
            let mediaDir = dataDir.appendingPathComponent("media", isDirectory: true)

            let db = try SqliteDatabase(path: dbPath, devicePrefix: "ios")
            let blobs = try LocalBlobStore(rootURL: mediaDir)
            let syncStore = SqliteSyncStore(db: db, blobs: blobs)
            self.store = syncStore
            self.syncEngine = SyncEngine(store: syncStore)

            logs.append("Initialized iOS node: instance_id=\(syncStore.instanceId) (iCloud backup excluded)")

            // Degrade gracefully if Keychain is unreadable/corrupt: offline diary flows MUST stay usable.
            do {
                let loaded = try credentialStore.load()
                if let cred = loaded {
                    if let boundClient = cred.clientInstanceId, !utf8Equal(boundClient, syncStore.instanceId) {
                        self.pairedCredential = cred
                        self.keychainWarning = "检测到应用重装或本地库重建（本机 ID 已变为 \(syncStore.instanceId)），旧配对凭据对应 \(boundClient)。请解除本地配对并在 Windows 吊销旧设备后重新配对。"
                        logs.append("WARNING: Keychain clientInstanceId (\(boundClient)) != local instanceId (\(syncStore.instanceId))")
                    } else {
                        self.pairedCredential = cred
                        logs.append("Loaded paired host from Keychain: \(cred.hostInstanceId) @ \(cred.baseUrl)")
                    }
                } else {
                    logs.append("No paired Windows host configured yet")
                }
            } catch {
                self.keychainCorrupt = true
                self.keychainWarning = "Keychain 凭据读取失败（离线日记仍可正常使用）：\(error.localizedDescription)。请前往「配对」页清除损坏凭据并重新配对。"
                logs.append("Keychain load error (degraded to offline mode): \(error.localizedDescription)")
            }

            Task { @MainActor [weak self] in
                await self?.reloadLocalDataAsync()
            }
            startBonjourDiscovery()
        } catch {
            startupError = error.localizedDescription
            logs.append("FATAL startup error: \(error.localizedDescription)")
        }
    }

    func startBonjourDiscovery() {
        bonjourBrowser?.stop()
        let logger = self.logs
        let browser = LanSyncBonjourBrowser(
            onHostsChanged: { [weak self] hosts in
                Task { @MainActor [weak self] in
                    self?.handleDiscoveredHosts(hosts)
                }
            },
            onLog: { msg in
                logger.append(msg)
            }
        )
        self.bonjourBrowser = browser
        browser.start()
    }

    private func handleDiscoveredHosts(_ hosts: [DiscoveredSyncHost]) {
        self.discoveredHosts = hosts
        // Auto-follow DHCP IP changes for our already-paired Windows host ONLY after pinned hello() verifies host_instance_id.
        guard let cred = pairedCredential else { return }
        guard let match = hosts.first(where: {
            utf8Equal($0.hostInstanceId, cred.hostInstanceId)
                && constantTimeUTF8Equal($0.certFingerprint, cred.pinnedCertFingerprint)
        }), !utf8Equal(match.baseURLString, cred.baseUrl) else {
            return
        }

        let candidateURL = match.baseURLString
        let gen = credentialGeneration
        activeBonjourVerifyTask?.cancel()
        activeBonjourVerifyTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            do {
                let probe = try HttpSyncClient(
                    baseURLString: candidateURL,
                    pinnedCertFingerprint: cred.pinnedCertFingerprint,
                    bearerToken: cred.bearerToken,
                    timeoutSeconds: 8.0
                )
                defer { probe.close() }
                let hello = try await probe.hello()
                guard !Task.isCancelled,
                      self.credentialGeneration == gen,
                      utf8Equal(hello.instanceId, cred.hostInstanceId)
                else { return }
                let updated = cred.updatingBaseUrl(candidateURL)
                try await self.runOnStorageVoid { [credentialStore = self.credentialStore] in
                    try credentialStore.save(updated)
                }
                guard self.credentialGeneration == gen else { return }
                self.pairedCredential = updated
                self.logs.append("Verified & updated paired host LAN address via Bonjour: \(updated.baseUrl)")
            } catch {
                if !Task.isCancelled {
                    self.logs.append("Skipped unverified Bonjour address \(candidateURL): \(error.localizedDescription)")
                }
            }
        }
    }

    func reloadLocalDataAsync() async {
        guard let store = store else { return }
        do {
            let snap: LocalDataSnapshot = try await runOnStorage {
                LocalDataSnapshot(
                    diaries: try store.listActiveDiaries(),
                    conflicts: try store.listConflicts(includeResolved: false),
                    currentSyncSeq: try store.currentSyncSeq()
                )
            }
            self.diaries = snap.diaries
            self.conflicts = snap.conflicts
            self.currentSyncSeq = snap.currentSyncSeq
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Reload error: \(error.localizedDescription)")
        }
    }

    func getDiarySnapshotAsync(date: String) async throws -> DiaryVersionSnapshot {
        guard let store = store else {
            throw SyncCoreError.storage(detail: "本地存储未初始化")
        }
        return try await runOnStorage {
            try store.getDiarySnapshot(date: date)
        }
    }

    func saveDiaryAsync(
        date: String,
        contentMd: String,
        expected: ExpectedVersion
    ) async -> SaveDiaryOutcome {
        guard let store = store else { return .failed("本地存储未初始化") }
        do {
            let entry: DiaryEntry = try await runOnStorage {
                try store.saveDiary(date: date, contentMd: contentMd, expected: expected)
            }
            logs.append("Saved diary \(entry.date) (words=\(entry.wordCount), seq=\(entry.syncSeq))")
            lastErrorBanner = nil
            await reloadLocalDataAsync()
            return .saved(entry)
        } catch let SyncCoreError.staleVersion(ctx) {
            // ADR A: Use the atomic in-transaction conflict snapshot directly (zero TOCTOU re-query).
            logs.append("Blocked \(ctx.code.rawValue) save on \(date): \(ctx.detail)")
            await reloadLocalDataAsync()
            return .staleConflict(ctx)
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Save diary error: \(error.localizedDescription)")
            return .failed(error.localizedDescription)
        }
    }

    func deleteDiaryAsync(
        date: String,
        expected: ExpectedVersion
    ) async -> DeleteDiaryOutcome {
        guard let store = store else { return .failed("本地存储未初始化") }
        do {
            let result: DiaryDeleteResult = try await runOnStorage {
                try store.deleteDiary(date: date, expected: expected)
            }
            if result.deleted {
                logs.append("Soft-deleted diary \(date) (seq=\(result.syncSeq))")
            } else {
                logs.append("Idempotent delete no-op on diary \(date) (state=\(result.resourceState.rawValue), seq=\(result.syncSeq))")
            }
            lastErrorBanner = nil
            await reloadLocalDataAsync()
            return .deleted(result)
        } catch let SyncCoreError.staleVersion(ctx) {
            logs.append("Blocked \(ctx.code.rawValue) delete on \(date): \(ctx.detail)")
            await reloadLocalDataAsync()
            return .staleConflict(ctx)
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Delete diary error: \(error.localizedDescription)")
            return .failed(error.localizedDescription)
        }
    }

    func resolveConflictAsync(id: String) async {
        guard let store = store else { return }
        do {
            let resolved: DiaryConflictCopy = try await runOnStorage {
                try store.resolveConflict(id: id)
            }
            logs.append("Resolved conflict \(resolved.id) (seq=\(resolved.syncSeq))")
            lastErrorBanner = nil
            await reloadLocalDataAsync()
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Resolve conflict error: \(error.localizedDescription)")
        }
    }

    func loadDiaryAttachmentsAsync(date: String) async -> (
        attachments: [MediaAttachment],
        thumbnails: [String: UIImage],
        localPresentShas: Set<String>
    ) {
        guard let store = store else { return ([], [:], []) }
        do {
            let attachments: [MediaAttachment] = try await runOnStorage {
                try store.listActiveMedia(ownerType: "diary", ownerId: date)
            }
            let blobs = store.blobs
            let loaded = await Task.detached(priority: .userInitiated) {
                var loadedThumbs: [String: UIImage] = [:]
                var presentSet = Set<String>()
                for att in attachments {
                    guard (try? blobs.has(att.sha256)) == true else { continue }
                    presentSet.insert(att.sha256)
                    if att.mediaKind == .image, loadedThumbs[att.sha256] == nil {
                        if let url = try? blobs.blobURL(for: att.sha256),
                           let img = ImageThumbnailLoader.loadThumbnail(at: url, maxPixelSize: 800)
                        {
                            loadedThumbs[att.sha256] = img
                        }
                    }
                }
                return LoadedThumbnails(thumbs: loadedThumbs, present: presentSet)
            }.value
            return (attachments, loaded.thumbs, loaded.present)
        } catch {
            logs.append("Load attachments error: \(error.localizedDescription)")
            return ([], [:], [])
        }
    }

    func attachPhotoAsync(to diaryDate: String, rawImageData: Data) async {
        guard let store = store else { return }
        do {
            let compressed = try await Task.detached(priority: .userInitiated) {
                try ImageCompressor.compressToJPEG(data: rawImageData)
            }.value
            let att: MediaAttachment = try await runOnStorage {
                try store.attachMediaBytes(
                    ownerType: "diary",
                    ownerId: diaryDate,
                    data: compressed,
                    mediaKind: .image,
                    ext: "jpg",
                    mimeType: "image/jpeg"
                )
            }
            logs.append("Attached image \(att.sha256.prefix(12))... (\(att.sizeBytes) bytes) to \(diaryDate)")
            lastErrorBanner = nil
            await reloadLocalDataAsync()
            blobRefreshToken += 1
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Attach photo error: \(error.localizedDescription)")
        }
    }

    func deleteMediaAsync(id: String) async {
        guard let store = store else { return }
        do {
            try await runOnStorageVoid {
                _ = try store.deleteMedia(id: id)
            }
            logs.append("Soft-deleted media attachment \(id)")
            lastErrorBanner = nil
            await reloadLocalDataAsync()
            blobRefreshToken += 1
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Delete media error: \(error.localizedDescription)")
        }
    }

    func cancelActiveSync() {
        activeSyncTask?.cancel()
        activeSyncClient?.cancelAndClose()
        activeSyncClient = nil
    }

    func pairWithHost(
        baseURLString: String,
        certFingerprint: String,
        pairCode: String,
        deviceDisplayName: String,
        expectedHostInstanceId: String? = nil
    ) async {
        guard let store = store else { return }
        cancelActiveSync()
        activeBonjourVerifyTask?.cancel()
        credentialGeneration += 1
        let gen = credentialGeneration

        isPairing = true
        lastErrorBanner = nil
        defer { isPairing = false }

        let trimmedURL = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedURL = trimmedURL.hasSuffix("/") ? String(trimmedURL.dropLast()) : trimmedURL
        let cleanedFP = certFingerprint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanedCode = pairCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedName = deviceDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = cleanedName.isEmpty ? UIDevice.current.name : cleanedName

        logs.append("Pairing with \(normalizedURL) (fp=\(cleanedFP.prefix(12))...)")
        do {
            let resp = try await claimPairingCode(
                baseURLString: normalizedURL,
                pinnedCertFingerprint: cleanedFP,
                pairCode: cleanedCode,
                displayName: finalName,
                clientInstanceId: store.instanceId,
                expectedHostInstanceId: expectedHostInstanceId
            )
            guard self.credentialGeneration == gen else {
                logs.append("Discarded stale pairing result because credentials changed mid-flight")
                return
            }
            let cred = PairedHostCredential(
                hostInstanceId: resp.hostInstanceId,
                clientInstanceId: store.instanceId,
                baseUrl: normalizedURL,
                pinnedCertFingerprint: cleanedFP,
                bearerToken: resp.bearerToken,
                peerId: resp.peerId,
                displayName: resp.displayName,
                pairedAt: resp.createdAt
            )
            // Persist to Keychain BEFORE updating in-memory state.
            try await runOnStorageVoid { [credentialStore = self.credentialStore] in
                try credentialStore.save(cred)
            }
            guard self.credentialGeneration == gen else { return }
            self.pairedCredential = cred
            self.keychainCorrupt = false
            self.keychainWarning = nil
            logs.append("Pairing succeeded! host=\(resp.hostInstanceId), peer_id=\(resp.peerId)")
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Pairing FAILED: \(error.localizedDescription)")
        }
    }

    func unpairAsync() async {
        cancelActiveSync()
        activeBonjourVerifyTask?.cancel()
        credentialGeneration += 1
        do {
            try await runOnStorageVoid { [credentialStore = self.credentialStore] in
                try credentialStore.delete()
            }
            self.pairedCredential = nil
            self.lastSyncSummary = nil
            self.keychainCorrupt = false
            self.keychainWarning = nil
            logs.append("Cleared paired host credentials from Keychain (note: revoke peer on Windows if re-pairing)")
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Unpair error: \(error.localizedDescription)")
        }
    }

    func runSync(overrideBaseURL: String? = nil) async {
        guard let engine = syncEngine, let cred = pairedCredential else {
            lastErrorBanner = "请先在「配对」页连接 Windows 宿主"
            return
        }
        guard !isSyncing else { return }
        if let boundClient = cred.clientInstanceId, !utf8Equal(boundClient, instanceId) {
            lastErrorBanner = "本机实例 ID 与 Keychain 凭据不一致，请先解除配对并重新配对"
            return
        }

        let gen = credentialGeneration
        let rawOverride = overrideBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetURL: String = {
            if let ov = rawOverride, !ov.isEmpty {
                return ov.hasSuffix("/") ? String(ov.dropLast()) : ov
            }
            return cred.baseUrl
        }()

        isSyncing = true
        lastErrorBanner = nil

        let task = Task { @MainActor [weak self] in
            guard let self = self else { return }
            defer {
                self.isSyncing = false
                self.activeSyncClient = nil
                self.activeSyncTask = nil
            }

            self.logs.append("Starting sync with \(cred.hostInstanceId) @ \(targetURL)")
            do {
                let client = try HttpSyncClient(
                    baseURLString: targetURL,
                    pinnedCertFingerprint: cred.pinnedCertFingerprint,
                    bearerToken: cred.bearerToken
                )
                self.activeSyncClient = client
                defer { client.close() }

                let logger = self.logs
                let summary = try await engine.syncWith(
                    transport: client,
                    expectedPeerInstanceId: cred.hostInstanceId,
                    maxRounds: 4,
                    syncBlobs: true,
                    onLog: { msg in logger.append(msg) }
                )

                // Always refresh local metadata & blob thumbnails even if credentials rotated later.
                await self.reloadLocalDataAsync()
                self.blobRefreshToken += 1

                guard self.credentialGeneration == gen else {
                    self.logs.append("Ignored post-sync credential write-back because pairing state changed")
                    return
                }
                self.lastSyncSummary = summary

                if !utf8Equal(targetURL, cred.baseUrl) {
                    let updated = cred.updatingBaseUrl(targetURL)
                    do {
                        try await self.runOnStorageVoid { [credentialStore = self.credentialStore] in
                            try credentialStore.save(updated)
                        }
                        if self.credentialGeneration == gen {
                            self.pairedCredential = updated
                        }
                    } catch {
                        self.logs.append("Failed to persist override URL in Keychain: \(error.localizedDescription)")
                    }
                }

                self.logs.append(
                    "Sync COMPLETE: rounds=\(summary.rounds), pull_pages=\(summary.pullPages), push_pages=\(summary.pushPages), "
                    + "pulled=\(summary.pulledRows), pushed=\(summary.pushedRows), "
                    + "blobs_down=\(summary.blobsDownloaded), blobs_up=\(summary.blobsUploaded), "
                    + "blobs_missing=\(summary.blobsSkippedMissing), stop=\(summary.stopReason.rawValue), converged=\(summary.converged)"
                )
            } catch is CancellationError {
                await self.reloadLocalDataAsync()
                self.blobRefreshToken += 1
                self.logs.append("Sync cancelled")
            } catch {
                // Partial metadata or blobs may already have been committed before failure: refresh UI anyway.
                await self.reloadLocalDataAsync()
                self.blobRefreshToken += 1
                if Task.isCancelled {
                    self.logs.append("Sync cancelled")
                    return
                }
                if self.credentialGeneration == gen {
                    self.lastErrorBanner = error.localizedDescription
                }
                if let syncErr = error as? SyncCoreError, case .network = syncErr {
                    self.bonjourBrowser?.invalidateHost(hostInstanceId: cred.hostInstanceId)
                }
                self.logs.append("Sync FAILED: \(error.localizedDescription)")
            }
        }
        self.activeSyncTask = task
        await task.value
    }
}

@main
struct LifePrismApp: App {
    @StateObject private var vm = AppViewModel()

    var body: some Scene {
        WindowGroup {
            RootTabView(vm: vm)
        }
    }
}
