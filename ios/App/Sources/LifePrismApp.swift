import LifePrismSyncCore
import SwiftUI
import UIKit

enum ImageCompressor {
    /// Downscale oversized iPhone photos to a reasonable longest edge and compress to JPEG.
    static func compressToJPEG(
        data: Data,
        maxDimension: CGFloat = 2048,
        quality: CGFloat = 0.82
    ) throws -> Data {
        guard let image = UIImage(data: data) else {
            throw SyncCoreError.validation(code: "INVALID_IMAGE", detail: "Selected file could not be decoded as an image")
        }
        let size = image.size
        guard size.width > 0 && size.height > 0 else {
            throw SyncCoreError.validation(code: "INVALID_IMAGE", detail: "Selected image has zero dimensions")
        }
        let longest = max(size.width, size.height)
        let targetSize: CGSize
        if longest > maxDimension {
            let scale = maxDimension / longest
            targetSize = CGSize(
                width: max(1, floor(size.width * scale)),
                height: max(1, floor(size.height * scale))
            )
        } else {
            targetSize = size
        }

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1.0
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let rendered = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        guard let jpeg = rendered.jpegData(compressionQuality: quality) else {
            throw SyncCoreError.storage(detail: "Failed to encode JPEG image data")
        }
        return jpeg
    }
}

@MainActor
final class AppViewModel: ObservableObject {
    @Published var diaries: [DiaryEntry] = []
    @Published var conflicts: [DiaryConflictCopy] = []
    @Published var discoveredHosts: [DiscoveredSyncHost] = []
    @Published var pairedCredential: PairedHostCredential?
    @Published var currentSyncSeq: Int64 = 0
    @Published var isSyncing: Bool = false
    @Published var isPairing: Bool = false
    @Published var lastSyncSummary: SyncSummary?
    @Published var lastErrorBanner: String?
    @Published var startupError: String?

    nonisolated let logs = DiagnosticsLog()

    private var store: SqliteSyncStore?
    private var syncEngine: SyncEngine?
    private let credentialStore: KeychainCredentialStore
    private var bonjourBrowser: LanSyncBonjourBrowser?

    var instanceId: String {
        store?.instanceId ?? "<uninitialized>"
    }

    init() {
        self.credentialStore = KeychainCredentialStore()
        bootstrap()
    }

    private func bootstrap() {
        do {
            let appSupport = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            let dataDir = appSupport.appendingPathComponent("LifePrism", isDirectory: true)
            try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)

            let dbPath = dataDir.appendingPathComponent("lifeprism.db").path
            let mediaDir = dataDir.appendingPathComponent("media", isDirectory: true)

            let db = try SqliteDatabase(path: dbPath, devicePrefix: "ios")
            let blobs = try LocalBlobStore(rootURL: mediaDir)
            let syncStore = SqliteSyncStore(db: db, blobs: blobs)
            self.store = syncStore
            self.syncEngine = SyncEngine(store: syncStore)
            self.pairedCredential = try credentialStore.load()

            logs.append("Initialized iOS node: instance_id=\(syncStore.instanceId)")
            if let cred = pairedCredential {
                logs.append("Loaded paired host from Keychain: \(cred.hostInstanceId) @ \(cred.baseUrl)")
            } else {
                logs.append("No paired Windows host configured yet")
            }

            reloadLocalData()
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
        // Auto-follow DHCP IP changes for our already-paired Windows host when BOTH id & fp match.
        guard let cred = pairedCredential else { return }
        if let match = hosts.first(where: {
            utf8Equal($0.hostInstanceId, cred.hostInstanceId)
                && constantTimeUTF8Equal($0.certFingerprint, cred.pinnedCertFingerprint)
        }), !utf8Equal(match.baseURLString, cred.baseUrl) {
            let updated = cred.updatingBaseUrl(match.baseURLString)
            do {
                try credentialStore.save(updated)
                self.pairedCredential = updated
                logs.append("Updated paired host LAN address via Bonjour: \(updated.baseUrl)")
            } catch {
                logs.append("Failed to persist updated Bonjour URL: \(error.localizedDescription)")
            }
        }
    }

    func reloadLocalData() {
        guard let store = store else { return }
        do {
            self.diaries = try store.listActiveDiaries()
            self.conflicts = try store.listConflicts(includeResolved: false)
            self.currentSyncSeq = try store.currentSyncSeq()
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Reload error: \(error.localizedDescription)")
        }
    }

    @discardableResult
    func saveDiary(date: String, contentMd: String) -> Bool {
        guard let store = store else { return false }
        do {
            let entry = try store.saveDiary(date: date, contentMd: contentMd)
            logs.append("Saved diary \(entry.date) (words=\(entry.wordCount), seq=\(entry.syncSeq))")
            lastErrorBanner = nil
            reloadLocalData()
            return true
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Save diary error: \(error.localizedDescription)")
            return false
        }
    }

    func deleteDiary(date: String) {
        guard let store = store else { return }
        do {
            if try store.deleteDiary(date: date) {
                logs.append("Soft-deleted diary \(date)")
            }
            lastErrorBanner = nil
            reloadLocalData()
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Delete diary error: \(error.localizedDescription)")
        }
    }

    func resolveConflict(id: String) {
        guard let store = store else { return }
        do {
            let resolved = try store.resolveConflict(id: id)
            logs.append("Resolved conflict \(resolved.id) (seq=\(resolved.syncSeq))")
            lastErrorBanner = nil
            reloadLocalData()
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Resolve conflict error: \(error.localizedDescription)")
        }
    }

    func mediaForDiary(date: String) -> [MediaAttachment] {
        guard let store = store else { return [] }
        return (try? store.listActiveMedia(ownerType: "diary", ownerId: date)) ?? []
    }

    func loadImagesAsync(for attachments: [MediaAttachment]) async -> [String: UIImage] {
        guard let blobs = store?.blobs else { return [:] }
        let shas = Array(Set(attachments.map { $0.sha256 }))
        return await Task.detached(priority: .userInitiated) {
            var loaded: [String: UIImage] = [:]
            for sha in shas {
                if let data = try? blobs.readBytes(sha), let img = UIImage(data: data) {
                    loaded[sha] = img
                }
            }
            return loaded
        }.value
    }

    func attachPhotoAsync(to diaryDate: String, rawImageData: Data) async {
        guard let store = store else { return }
        do {
            let compressed = try await Task.detached(priority: .userInitiated) {
                try ImageCompressor.compressToJPEG(data: rawImageData)
            }.value
            let att = try store.attachMediaBytes(
                ownerType: "diary",
                ownerId: diaryDate,
                data: compressed,
                mediaKind: .image,
                ext: "jpg",
                mimeType: "image/jpeg"
            )
            logs.append("Attached image \(att.sha256.prefix(12))... (\(att.sizeBytes) bytes) to \(diaryDate)")
            lastErrorBanner = nil
            reloadLocalData()
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Attach photo error: \(error.localizedDescription)")
        }
    }

    func deleteMedia(id: String) {
        guard let store = store else { return }
        do {
            _ = try store.deleteMedia(id: id)
            logs.append("Soft-deleted media attachment \(id)")
            lastErrorBanner = nil
            reloadLocalData()
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Delete media error: \(error.localizedDescription)")
        }
    }

    func pairWithHost(
        baseURLString: String,
        certFingerprint: String,
        pairCode: String,
        deviceDisplayName: String
    ) async {
        guard let store = store else { return }
        isPairing = true
        lastErrorBanner = nil
        defer { isPairing = false }

        let cleanedURL = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedFP = certFingerprint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanedCode = pairCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedName = deviceDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = cleanedName.isEmpty ? UIDevice.current.name : cleanedName

        logs.append("Pairing with \(cleanedURL) (fp=\(cleanedFP.prefix(12))...)")
        do {
            let resp = try await claimPairingCode(
                baseURLString: cleanedURL,
                pinnedCertFingerprint: cleanedFP,
                pairCode: cleanedCode,
                displayName: finalName,
                clientInstanceId: store.instanceId
            )
            let cred = PairedHostCredential(
                hostInstanceId: resp.hostInstanceId,
                baseUrl: cleanedURL,
                pinnedCertFingerprint: cleanedFP,
                bearerToken: resp.bearerToken,
                peerId: resp.peerId,
                displayName: resp.displayName,
                pairedAt: resp.createdAt
            )
            try credentialStore.save(cred)
            self.pairedCredential = cred
            logs.append("Pairing succeeded! host=\(resp.hostInstanceId), peer_id=\(resp.peerId)")
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Pairing FAILED: \(error.localizedDescription)")
        }
    }

    func unpair() {
        do {
            try credentialStore.delete()
            self.pairedCredential = nil
            self.lastSyncSummary = nil
            logs.append("Cleared paired host credentials from Keychain")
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
        isSyncing = true
        lastErrorBanner = nil
        defer { isSyncing = false }

        let targetURL = (overrideBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? cred.baseUrl

        logs.append("Starting sync with \(cred.hostInstanceId) @ \(targetURL)")
        do {
            let client = try HttpSyncClient(
                baseURLString: targetURL,
                pinnedCertFingerprint: cred.pinnedCertFingerprint,
                bearerToken: cred.bearerToken
            )
            defer { client.close() }

            let logger = self.logs
            let summary = try await engine.syncWith(
                transport: client,
                maxRounds: 4,
                syncBlobs: true,
                onLog: { msg in logger.append(msg) }
            )
            self.lastSyncSummary = summary
            if !utf8Equal(targetURL, cred.baseUrl) {
                let updated = cred.updatingBaseUrl(targetURL)
                try? credentialStore.save(updated)
                self.pairedCredential = updated
            }
            reloadLocalData()
            logs.append(
                "Sync COMPLETE: rounds=\(summary.rounds), pulled=\(summary.pulledRows), pushed=\(summary.pushedRows), "
                + "blobs_down=\(summary.blobsDownloaded), blobs_up=\(summary.blobsUploaded), converged=\(summary.converged)"
            )
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Sync FAILED: \(error.localizedDescription)")
        }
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
