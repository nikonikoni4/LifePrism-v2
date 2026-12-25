import ActivityContext
import ChatContext
import Combine
import DiaryContext
import Foundation
import LifePrismAdapters
import LifePrismBootstrap
import LifePrismInfra
import LifePrismShared
import MediaContext
import MoodContext
import RecordsContext
import ReportContext
import SwiftUI
import SyncContext
import TimeBlocksContext
import UIKit
import ValuesContext

// MARK: - V3 Navigation Types

enum AppTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case home
    case browse
    case chat
    case review
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return "首页"
        case .browse: return "浏览"
        case .chat: return "聊天"
        case .review: return "回顾"
        case .settings: return "设置"
        }
    }

    var systemImage: String {
        switch self {
        case .home: return "house"
        case .browse: return "square.grid.2x2"
        case .chat: return "bubble.left"
        case .review: return "calendar"
        case .settings: return "gearshape"
        }
    }

    var selectedSystemImage: String {
        switch self {
        case .home: return "house.fill"
        case .browse: return "square.grid.2x2.fill"
        case .chat: return "bubble.left.fill"
        case .review: return "calendar"
        case .settings: return "gearshape.fill"
        }
    }
}

enum MoodScreenMode: String, Hashable, Sendable {
    case present
    case record
}

enum AppDestination: Hashable, Sendable {
    case diary(date: String, startInEdit: Bool)
    case mood(mode: MoodScreenMode, initialDay: String?, entryID: String? = nil)
    case chatRecord(ChatRecordTarget)
    case valuesPlaceholder
    case commitmentsPlaceholder
    case records(external: Bool = false, day: String? = nil)
    case timeTimeline(date: String?)
    case timeOverview(date: String?)
    case chatSessionsPlaceholder
    case settingsSync
    case settingsLlm
    case settingsStorage
    case settingsVoice
    case settingsAppearance
    case settingsDiagnostics
}

struct SyncConnectionTestResult: Equatable, Sendable {
    let ok: Bool
    let latencyMs: Int
    let testedAt: Date
    let resolvedUrl: String
    let summary: String
    let detail: String?
}

// MARK: - Shared AppStore (Composition Bridge & Sync/Navigation Coordinator)

@MainActor
final class AppStore: ObservableObject {
    // Theme & Appearance
    @Published var themePreference: ThemePhasePreference {
        didSet {
            UserDefaults.standard.set(themePreference.rawValue, forKey: Self.themePrefKey)
            resolvedPhase = themePreference.resolvedPhase()
        }
    }
    @Published private(set) var resolvedPhase: DayPhase = DayPhase.current()

    var palette: LifePrismPalette {
        LifePrismPalette.forPhase(resolvedPhase)
    }

    // Navigation (5 independent tab stacks)
    @Published var selectedTab: AppTab = .home
    @Published var homePath: [AppDestination] = []
    @Published var browsePath: [AppDestination] = []
    @Published var chatPath: [AppDestination] = []
    @Published var reviewPath: [AppDestination] = []
    @Published var settingsPath: [AppDestination] = []

    // Toast overlay message
    @Published var toastMessage: String?

    // Core Node & Sync State
    @Published private(set) var startupError: String?
    @Published private(set) var currentSyncSeq: Int64 = 0
    @Published private(set) var dataVersion: Int = 0
    @Published private(set) var blobRefreshToken: Int = 0
    // Local edits carry a single committed row. Sync still invalidates complete snapshots.
    let journalMediaChanges = PassthroughSubject<JournalMediaChange, Never>()
    @Published private(set) var discoveredHosts: [DiscoveredSyncHost] = []
    @Published private(set) var pairedCredential: PairedHostCredential?
    @Published private(set) var isSyncing: Bool = false
    @Published private(set) var isPairing: Bool = false
    @Published private(set) var isTestingConnection: Bool = false
    @Published private(set) var lastConnectionTest: SyncConnectionTestResult?
    @Published private(set) var lastSyncSummary: SyncSummary?
    @Published var lastErrorBanner: String?
    @Published private(set) var keychainWarning: String?
    @Published private(set) var keychainCorrupt: Bool = false

    let composer = ChatComposer()
    private var chatOrigin: AppTab = .home
    @Published var activeChatSessionID = defaultChatSessionId
    var activeChatSessionName: String {
        chatSessions.first { $0.id == activeChatSessionID }?.name ?? "日常记录"
    }
    @Published private(set) var chatSessions: [ChatSessionSummary] = []

    // Lightweight counts for Settings & Placeholder badges
    @Published private(set) var registeredSyncTableCount: Int = 17
    @Published private(set) var unresolvedConflictCount: Int = 0
    @Published private(set) var syncConflictReviews: [DiaryConflictReview] = []

    nonisolated let logs = DiagnosticsLog()

    private static let themePrefKey = "lifeprism.theme.phase.preference.v1"
    private let storageQueue = DispatchQueue(label: "com.lifeprism.app.storage", qos: .userInitiated)
    private var container: AppContainer?
    var providerImporter: ProviderImporter? { container?.providerImporter }
    var speechInput: (any SpeechInputProtocol)? { container?.speechInput }
    @Published private(set) var models: [LlmServiceSummary] = []
    private var bonjourBrowser: LanSyncBonjourBrowser?
    private var credentialGeneration: Int = 0
    private var activeSyncTask: Task<Void, Never>?
    private var activeSyncClient: HttpSyncClient?
    private var activeBonjourVerifyTask: Task<Void, Never>?
    private var toastClearTask: Task<Void, Never>?
    private var phaseTimerTask: Task<Void, Never>?

    var instanceId: String {
        container?.instanceId ?? "<uninitialized>"
    }

    var voiceRecorder: (any VoiceRecorderProtocol)? {
        container?.voiceRecorder
    }

    var isHomeRoot: Bool {
        selectedTab == .home && homePath.isEmpty
    }

    var isChatRoot: Bool {
        selectedTab == .chat && chatPath.isEmpty
    }

    init() {
        let savedPref = UserDefaults.standard.string(forKey: Self.themePrefKey)
            .flatMap(ThemePhasePreference.init(rawValue:)) ?? .auto
        self.themePreference = savedPref
        self.resolvedPhase = savedPref.resolvedPhase()
        bootstrap()
        startMinutePhaseWatcher()
    }

    // MARK: - Storage Dispatch Helpers

    func runOnStorage<T: Sendable>(
        _ work: @escaping @Sendable (AppContainer) throws -> T
    ) async throws -> T {
        guard let appContainer = container else {
            throw SyncCoreError.storage(detail: "本地存储未初始化")
        }
        let queue = storageQueue
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try work(appContainer))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func runOnStorageVoid(
        _ work: @escaping @Sendable (AppContainer) throws -> Void
    ) async throws {
        guard let appContainer = container else {
            throw SyncCoreError.storage(detail: "本地存储未初始化")
        }
        let queue = storageQueue
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try work(appContainer)
                    continuation.resume(returning: ())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func notifyLocalMutation(blobsChanged: Bool = false) async {
        await refreshNodeCounters()
        dataVersion += 1
        if blobsChanged {
            blobRefreshToken += 1
        }
    }

    func publishMediaChange(_ change: JournalMediaChange, syncSeq: Int64) {
        journalMediaChanges.send(change)
        if syncSeq > currentSyncSeq { currentSyncSeq = syncSeq }
    }

    // MARK: - Navigation Helpers

    func selectTab(_ tab: AppTab) {
        if tab == .chat && selectedTab != .chat { chatOrigin = selectedTab }
        if selectedTab == tab {
            popToRoot(tab)
            return
        }
        selectedTab = tab
    }

    func leaveChat() {
        guard selectedTab == .chat else { return }
        if !chatPath.isEmpty { chatPath.removeLast(); return }
        selectedTab = chatOrigin
    }

    func popToRoot(_ tab: AppTab) {
        switch tab {
        case .home: homePath = []
        case .browse: browsePath = []
        case .chat: chatPath = []
        case .review: reviewPath = []
        case .settings: settingsPath = []
        }
    }

    func push(_ destination: AppDestination, in tab: AppTab? = nil) {
        let target = tab ?? selectedTab
        if selectedTab != target {
            selectTab(target)
        }
        switch target {
        case .home: homePath.append(destination)
        case .browse: browsePath.append(destination)
        case .chat: chatPath.append(destination)
        case .review: reviewPath.append(destination)
        case .settings: settingsPath.append(destination)
        }
    }

    func showToast(_ message: String, durationSeconds: Double = 2.4) {
        toastClearTask?.cancel()
        toastMessage = message
        toastClearTask = Task { @MainActor [weak self] in
            let ns = UInt64(max(0.5, durationSeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }

    func refreshPhaseNow() {
        resolvedPhase = themePreference.resolvedPhase()
    }

    /// Rebuild the LAN discovery state when the app returns to the foreground.
    /// The pairing credential remains local, while the host address may have
    /// changed during suspension or a Wi-Fi transition.
    func handleAppBecameActive() {
        refreshPhaseNow()
        startBonjourDiscovery()
        Task { await refreshNodeCounters() }
    }

    // MARK: - Bootstrap & Node Counters

    private func startMinutePhaseWatcher() {
        phaseTimerTask?.cancel()
        phaseTimerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard !Task.isCancelled, let self = self else { break }
                self.resolvedPhase = self.themePreference.resolvedPhase()
            }
        }
    }

    private func bootstrap() {
        do {
            let appContainer = try AppContainer.makeDefaultProduction()
            self.container = appContainer
            self.registeredSyncTableCount = appContainer.syncStore.registeredTables.count

            logs.append(
                "Initialized iOS node: instance_id=\(appContainer.instanceId), tables=\(appContainer.syncStore.registeredTables.count) (iCloud backup excluded)"
            )

            do {
                let loaded = try appContainer.credentialStore.load()
                if let cred = loaded {
                    if let boundClient = cred.clientInstanceId, !utf8Equal(boundClient, appContainer.instanceId) {
                        self.pairedCredential = cred
                        self.keychainWarning = "检测到应用重装或本地库重建（本机 ID 已变为 \(appContainer.instanceId)），旧配对凭据对应 \(boundClient)。请解除本地配对并在 Windows 吊销旧设备后重新配对。"
                        logs.append("WARNING: Keychain clientInstanceId (\(boundClient)) != local instanceId (\(appContainer.instanceId))")
                    } else {
                        self.pairedCredential = cred
                        logs.append("Loaded paired host from Keychain: \(cred.hostInstanceId) @ \(cred.baseUrl)")
                    }
                } else {
                    logs.append("No paired Windows host configured yet")
                }
            } catch {
                self.keychainCorrupt = true
                self.keychainWarning = "Keychain 凭据读取失败（离线功能仍可正常使用）：\(error.localizedDescription)。请前往「设置 → 配对与同步」清除损坏凭据并重新配对。"
                logs.append("Keychain load error (degraded to offline mode): \(error.localizedDescription)")
            }

            Task { @MainActor [weak self] in
                await self?.refreshNodeCounters()
                self?.dataVersion += 1
            }
            startBonjourDiscovery()
        } catch {
            startupError = error.localizedDescription
            logs.append("FATAL startup error: \(error.localizedDescription)")
        }
    }

    private struct NodeCountersSnapshot: Sendable {
        let syncSeq: Int64
        let conflicts: [DiaryConflictReview]
        let sessions: [ChatSessionSummary]
    }

    func refreshNodeCounters() async {
        do {
            let result: NodeCountersSnapshot = try await runOnStorage { c in
                let seq = try c.syncStore.currentSyncSeq()
                let conflicts = try c.diary.listConflictReviews(includeResolved: false)
                let sessions = try c.chat.listSessions()
                return NodeCountersSnapshot(syncSeq: seq, conflicts: conflicts, sessions: sessions)
            }
            self.currentSyncSeq = result.syncSeq
            self.syncConflictReviews = result.conflicts
            self.unresolvedConflictCount = result.conflicts.count
            let previous = chatSessions
            self.chatSessions = result.sessions
            if !result.sessions.contains(where: { $0.id == activeChatSessionID }),
               (previous.contains(where: { $0.id == activeChatSessionID }) ||
                (activeChatSessionID == defaultChatSessionId && !composer.hasDraft(activeChatSessionID) && !composer.running)) {
                activeChatSessionID = result.sessions.first?.id ?? defaultChatSessionId
            }
        } catch {
            logs.append("Refresh counters error: \(error.localizedDescription)")
        }
    }

    func resolveSyncConflict(id: String, choice: DiaryConflictResolutionChoice) async -> Bool {
        guard let review = syncConflictReviews.first(where: { $0.id == id }) else {
            lastErrorBanner = "冲突版本已更新，请重新加载后再试。"
            await refreshNodeCounters()
            return false
        }
        do {
            let expected = try review.currentSnapshot.toExpectedVersion()
            _ = try await runOnStorage { c in
                try c.diary.resolveConflict(id: id, choice: choice, expected: expected)
            }
            await notifyLocalMutation()
            await refreshNodeCounters()
            showToast("冲突已处理")
            return true
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Resolve sync conflict error: \(error.localizedDescription)")
            await refreshNodeCounters()
            return false
        }
    }

    func createChatSession(name: String? = nil) async {
        do {
            let finalName = name ?? "新对话 \(chatSessions.count + 1)"
            let createdId: String = try await runOnStorage { c in
                let created = try c.chat.createSession(name: finalName)
                return created.sessionId
            }
            activeChatSessionID = createdId
            await notifyLocalMutation()
            showToast("已新建会话「\(finalName)」")
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Create chat session error: \(error.localizedDescription)")
        }
    }

    // MARK: - Bonjour Discovery, Pairing & Bidirectional Sync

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
                try await self.runOnStorageVoid { c in
                    try c.credentialStore.save(updated)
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

    func cancelActiveSync() {
        activeSyncTask?.cancel()
        activeSyncClient?.cancelAndClose()
        activeSyncClient = nil
    }

    @discardableResult
    func pairWithHost(
        baseURLString: String,
        certFingerprint: String,
        pairCode: String,
        deviceDisplayName: String,
        expectedHostInstanceId: String? = nil
    ) async -> Bool {
        guard let appContainer = container else { return false }
        cancelActiveSync()
        activeBonjourVerifyTask?.cancel()
        credentialGeneration += 1
        let gen = credentialGeneration

        isPairing = true
        lastErrorBanner = nil
        lastConnectionTest = nil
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
                clientInstanceId: appContainer.instanceId,
                expectedHostInstanceId: expectedHostInstanceId
            )
            guard self.credentialGeneration == gen else {
                logs.append("Discarded stale pairing result because credentials changed mid-flight")
                return false
            }
            let cred = PairedHostCredential(
                hostInstanceId: resp.hostInstanceId,
                clientInstanceId: appContainer.instanceId,
                baseUrl: normalizedURL,
                pinnedCertFingerprint: cleanedFP,
                bearerToken: resp.bearerToken,
                peerId: resp.peerId,
                displayName: resp.displayName,
                pairedAt: resp.createdAt
            )
            try await runOnStorageVoid { c in
                try c.credentialStore.save(cred)
            }
            guard self.credentialGeneration == gen else { return false }
            self.pairedCredential = cred
            self.keychainCorrupt = false
            self.keychainWarning = nil
            logs.append("Pairing succeeded! host=\(resp.hostInstanceId), peer_id=\(resp.peerId)")
            showToast("配对成功，可立即双向同步")
            return true
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Pairing FAILED: \(error.localizedDescription)")
            return false
        }
    }

    /// Parse a Windows pairing QR JSON payload and immediately pair in one step.
    @discardableResult
    func pairFromQRPayload(_ raw: String, deviceDisplayName: String? = nil) async -> Bool {
        lastErrorBanner = nil
        do {
            let parsed = try PairingQRPayload.parse(from: raw)
            guard let fp = parsed.certFingerprint, !fp.isEmpty else {
                lastErrorBanner = "二维码缺少可信 TLS 证书指纹，请在 Windows 端重新生成二维码。"
                return false
            }
            let resolvedUrl: String? = {
                if let url = parsed.url?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty {
                    return url
                }
                if let hid = parsed.hostInstanceId,
                   let match = discoveredHosts.first(where: {
                       utf8Equal($0.hostInstanceId, hid) && constantTimeUTF8Equal($0.certFingerprint, fp)
                   })
                {
                    return match.baseURLString
                }
                return nil
            }()
            guard let targetUrl = resolvedUrl else {
                lastErrorBanner = "二维码缺少局域网地址且未发现同指纹电脑，请确认手机与电脑在同一局域网。"
                return false
            }
            return await pairWithHost(
                baseURLString: targetUrl,
                certFingerprint: fp,
                pairCode: parsed.pairCode,
                deviceDisplayName: deviceDisplayName ?? UIDevice.current.name,
                expectedHostInstanceId: parsed.hostInstanceId
            )
        } catch {
            lastErrorBanner = "无法识别配对二维码：\(error.localizedDescription)"
            logs.append("QR payload parse FAILED: \(error.localizedDescription)")
            return false
        }
    }

    func testHostConnection(overrideBaseURL: String? = nil) async {
        guard let cred = pairedCredential else {
            lastErrorBanner = "尚未配对 Windows 电脑"
            return
        }
        guard !isTestingConnection else { return }
        if let boundClient = cred.clientInstanceId, !utf8Equal(boundClient, instanceId) {
            lastConnectionTest = SyncConnectionTestResult(
                ok: false,
                latencyMs: 0,
                testedAt: Date(),
                resolvedUrl: cred.baseUrl,
                summary: "本地凭据已失效",
                detail: "本机实例 ID 已变更，请解除配对后重新扫码。"
            )
            return
        }

        let gen = credentialGeneration
        let rawOverride = overrideBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let primaryURL: String = {
            if let ov = rawOverride, !ov.isEmpty {
                return ov.hasSuffix("/") ? String(ov.dropLast()) : ov
            }
            return cred.baseUrl
        }()

        isTestingConnection = true
        lastErrorBanner = nil
        defer { isTestingConnection = false }

        // Build candidate URLs: primary first, plus verified Bonjour address fallback if LAN IP changed.
        var candidates = [primaryURL]
        if rawOverride == nil || rawOverride?.isEmpty == true {
            if let match = discoveredHosts.first(where: {
                utf8Equal($0.hostInstanceId, cred.hostInstanceId)
                    && constantTimeUTF8Equal($0.certFingerprint, cred.pinnedCertFingerprint)
                    && !utf8Equal($0.baseURLString, primaryURL)
            }) {
                candidates.append(match.baseURLString)
            }
        }

        var lastError: Error?
        for candidateURL in candidates {
            let started = Date()
            do {
                let client = try HttpSyncClient(
                    baseURLString: candidateURL,
                    pinnedCertFingerprint: cred.pinnedCertFingerprint,
                    bearerToken: cred.bearerToken,
                    timeoutSeconds: 6.0
                )
                defer { client.close() }
                let hello = try await client.hello()
                let elapsedMs = max(1, Int((Date().timeIntervalSince(started) * 1000.0).rounded()))

                guard utf8Equal(hello.instanceId, cred.hostInstanceId) else {
                    throw SyncCoreError.conflict(
                        code: "PEER_INSTANCE_MISMATCH",
                        detail: "目标宿主 ID（\(hello.instanceId)）与已配对电脑不匹配"
                    )
                }
                guard hello.protocolVersion == SyncProtocolConstants.protocolVersion else {
                    throw SyncCoreError.validation(
                        code: "UNSUPPORTED_SYNC_PROTOCOL",
                        detail: "同步协议版本不兼容（宿主 v\(hello.protocolVersion)，本机 v\(SyncProtocolConstants.protocolVersion)）"
                    )
                }

                guard self.credentialGeneration == gen else { return }

                // Persist new LAN address if discovered via Bonjour or overridden cleanly.
                if !utf8Equal(candidateURL, cred.baseUrl) {
                    let updated = cred.updatingBaseUrl(candidateURL)
                    try? await runOnStorageVoid { c in
                        try c.credentialStore.save(updated)
                    }
                    if self.credentialGeneration == gen {
                        self.pairedCredential = updated
                    }
                }

                let result = SyncConnectionTestResult(
                    ok: true,
                    latencyMs: elapsedMs,
                    testedAt: Date(),
                    resolvedUrl: candidateURL,
                    summary: "连接正常 · \(elapsedMs) ms",
                    detail: "电脑同步服务可用"
                )
                self.lastConnectionTest = result
                self.logs.append("Connection test OK: \(candidateURL) (\(elapsedMs)ms, host_seq=\(hello.currentSyncSeq))")
                self.showToast("连接正常（\(elapsedMs) ms）")
                return
            } catch {
                lastError = error
                self.logs.append("Connection test probe failed on \(candidateURL): \(error.localizedDescription)")
            }
        }

        guard self.credentialGeneration == gen else { return }
        let friendlyDetail = Self.friendlyConnectionFailure(lastError)
        self.lastConnectionTest = SyncConnectionTestResult(
            ok: false,
            latencyMs: 0,
            testedAt: Date(),
            resolvedUrl: primaryURL,
            summary: "连接失败",
            detail: friendlyDetail
        )
        self.bonjourBrowser?.invalidateHost(hostInstanceId: cred.hostInstanceId)
    }

    private static func friendlyConnectionFailure(_ error: Error?) -> String {
        guard let err = error else { return "无法连接到 Windows 电脑" }
        if let syncErr = err as? SyncCoreError {
            switch syncErr {
            case .dataIntegrity(let code, _) where code == "TLS_PIN_MISMATCH":
                return "TLS 证书指纹不匹配，请在电脑端重新生成二维码并扫码配对。"
            case .validation(let code, let detail):
                if code == "HTTP_401" || code == "HTTP_403" || code == "UNAUTHORIZED" || code == "REVOKED" {
                    return "配对凭据已失效或已被电脑端撤销，请重新扫码配对。"
                }
                return detail
            case .network:
                return "无法访问电脑同步端口，请确认手机与电脑在同一 Wi-Fi 且 Windows 端已开启同步服务。"
            default:
                return syncErr.localizedDescription
            }
        }
        return err.localizedDescription
    }

    func unpairAsync() async {
        cancelActiveSync()
        activeBonjourVerifyTask?.cancel()
        credentialGeneration += 1
        do {
            try await runOnStorageVoid { c in
                try c.credentialStore.delete()
            }
            self.pairedCredential = nil
            self.lastSyncSummary = nil
            self.lastConnectionTest = nil
            self.keychainCorrupt = false
            self.keychainWarning = nil
            logs.append("Cleared paired host credentials from Keychain (note: revoke peer on Windows if re-pairing)")
            showToast("已解除本地配对")
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Unpair error: \(error.localizedDescription)")
        }
    }

    func runSync(overrideBaseURL: String? = nil) async {
        guard let appContainer = container, let cred = pairedCredential else {
            lastErrorBanner = "请先在「设置 → 配对与同步」连接 Windows 宿主"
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
            if let discovered = discoveredHosts.first(where: {
                utf8Equal($0.hostInstanceId, cred.hostInstanceId)
                    && constantTimeUTF8Equal($0.certFingerprint, cred.pinnedCertFingerprint)
            }) {
                return discovered.baseURLString
            }
            return cred.baseUrl
        }()

        isSyncing = true
        lastErrorBanner = nil

        let engine = appContainer.syncEngine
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

                await self.notifyLocalMutation(blobsChanged: true)

                guard self.credentialGeneration == gen else {
                    self.logs.append("Ignored post-sync credential write-back because pairing state changed")
                    return
                }
                self.lastSyncSummary = summary

                if !utf8Equal(targetURL, cred.baseUrl) {
                    let updated = cred.updatingBaseUrl(targetURL)
                    do {
                        try await self.runOnStorageVoid { c in
                            try c.credentialStore.save(updated)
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
                self.showToast(summary.converged ? "同步完成（拉取 \(summary.pulledRows) · 推送 \(summary.pushedRows)）" : "已保存同步进度，请再次点击同步")
            } catch is CancellationError {
                await self.notifyLocalMutation(blobsChanged: true)
                self.logs.append("Sync cancelled")
                self.showToast("已取消同步")
            } catch {
                await self.notifyLocalMutation(blobsChanged: true)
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

    // MARK: - Device-local chat model settings

    func sendChat(session: String, name: String, text: String, modelID: String, model: String,
                  expectedScope: String, photos: [Data], retry: ChatTurnRecord?,
                  requestID: UUID, onStepReset: @Sendable () async -> Void,
                  onDelta: @escaping @Sendable (String) async -> Void) async throws {
        guard let container else { throw SyncCoreError.storage(detail: "本机服务尚未就绪") }
        let config = try await runOnStorage { node in
            try node.llmKeyStore.selectedConfig(id: modelID, model: model)
        }
        guard ChatImages.scope(config) == expectedScope else {
            throw SyncCoreError.conflict(code: "MODEL_CHANGED", detail: "模型地址已更换，请确认后再发送。")
        }
        try await container.chat.sendMessageStreaming(sessionId: session, sessionName: name,
            question: text, reference: retry?.reference, photos: photos, retry: retry, config: config,
            llmClient: container.llmClient, requestID: requestID, onStepReset: onStepReset, onDelta: onDelta)
    }

    func refreshModels() async {
        do { models = try await runOnStorage { try $0.llmKeyStore.summaries() } }
        catch {
            models = []
            showToast("无法读取本机模型配置")
        }
    }

    func selectModel(id: String, model: String) async throws {
        try await runOnStorageVoid { try $0.llmKeyStore.select(id: id, model: model) }
        await refreshModels()
    }

    func loadLlmConfig() async throws -> LlmProviderConfig? {
        return try await runOnStorage { c in
            try c.llmKeyStore.load()
        }
    }

    func saveLlmConfig(_ config: LlmProviderConfig) async throws {
        try await runOnStorageVoid { c in
            try c.llmKeyStore.save(config)
        }
        await refreshModels()
    }

    func clearLlmConfig() async throws {
        try await runOnStorageVoid { c in
            try c.llmKeyStore.delete()
        }
        await refreshModels()
    }

    // MARK: - Storage Overview Stats

    struct LocalStorageStats: Sendable {
        let dbBytes: Int64
        let mediaBytes: Int64
        let mediaCount: Int
        let snapshotBytes: Int64
        let diaryCount: Int
        let moodCount: Int
        let recordCount: Int
        let commitmentCount: Int
        let timeBlockCount: Int
        let activityCount: Int
        let chatSessionCount: Int
    }

    func loadStorageStats() async throws -> LocalStorageStats {
        return try await runOnStorage { c in
            let dbSize = Self.fileSize(at: c.paths.dbURL)
            let (mediaBytes, mediaCount) = Self.directorySize(at: c.paths.mediaDirURL)
            let (snapshotBytes, _) = Self.directorySize(at: c.paths.sessionSnapshotsDirURL)
            let diaryCount = try c.diary.listActiveDiaries().count
            let moodCount = try c.mood.listEntries().count
            let recordCount = try c.records.listRecords().count
            let commitmentCount = try c.commitments.listCommitments().count
            let timeBlockCount = try c.timeBlocks.countActive()
            let chatCount = try c.chat.listSessions().count
            let activityCount: Int64 = try c.db.inRead {
                try c.db.queryOne("SELECT COUNT(*) FROM window_activity WHERE deleted_at IS NULL") { $0.int64(0) } ?? 0
            }
            return LocalStorageStats(
                dbBytes: dbSize,
                mediaBytes: mediaBytes,
                mediaCount: mediaCount,
                snapshotBytes: snapshotBytes,
                diaryCount: diaryCount,
                moodCount: moodCount,
                recordCount: recordCount,
                commitmentCount: commitmentCount,
                timeBlockCount: timeBlockCount,
                activityCount: Int(activityCount),
                chatSessionCount: chatCount
            )
        }
    }

    private nonisolated static func fileSize(at url: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private nonisolated static func directorySize(at url: URL) -> (Int64, Int) {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return (0, 0)
        }
        var total: Int64 = 0
        var count = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true
            else { continue }
            total += Int64(vals.fileSize ?? 0)
            count += 1
        }
        return (total, count)
    }
}
