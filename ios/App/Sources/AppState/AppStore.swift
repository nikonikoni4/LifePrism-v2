import ActivityContext
import BackgroundTasks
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
    case habits
    case records(external: Bool = false, day: String? = nil, typeId: String? = nil, query: String = "", createOnOpen: Bool = false)
    case timeTimeline(date: String?)
    case timeOverview(date: String?)
    case chatSessionsPlaceholder
    case personalTransfer
    case settingsSync
    case settingsLlm
    case settingsStorage
    case settingsVoice
    case settingsAppearance
    case settingsDiagnostics
}

enum SyncConnectionState: Equatable, Sendable {
    case idle
    case checking(isReconnecting: Bool)
    case connected(latencyMs: Int, checkedAt: Date, resolvedUrl: String)
    case unreachable(detail: String, checkedAt: Date)
    case credentialInvalid(detail: String, checkedAt: Date)

    var isChecking: Bool {
        if case .checking = self { return true }
        return false
    }

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var isUnreachable: Bool {
        if case .unreachable = self { return true }
        return false
    }

    var isCredentialInvalid: Bool {
        if case .credentialInvalid = self { return true }
        return false
    }
}

enum ConflictResolveOutcome: Sendable {
    case resolved
    case stale(StaleVersionContext)
    case failed(String)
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
    @Published private(set) var currentSyncSeq: Int64 = 0 {
        didSet {
            if currentSyncSeq != oldValue, storageReady, !isSyncingCloud {
                Task { await refreshStorageStatus() }
            }
        }
    }
    @Published private(set) var dataVersion: Int = 0
    @Published private(set) var blobRefreshToken: Int = 0
    // Local edits carry a single committed row. Sync still invalidates complete snapshots.
    let journalMediaChanges = PassthroughSubject<JournalMediaChange, Never>()
    @Published private(set) var discoveredHosts: [DiscoveredSyncHost] = []
    @Published private(set) var pairedCredential: PairedHostCredential?
    @Published private(set) var isSyncing: Bool = false
    @Published private(set) var isPairing: Bool = false
    @Published private(set) var connectionState: SyncConnectionState = .idle
    @Published private(set) var lanActivity = SyncActivity()
    @Published private(set) var lanFailure: String?
    @Published private var preferredSyncChannel: SyncChannel?
    @Published var lastErrorBanner: String?
    @Published private(set) var keychainWarning: String?
    @Published private(set) var keychainCorrupt: Bool = false

    var isTestingConnection: Bool { connectionState.isChecking }

    let composer = ChatComposer()
    private var chatOrigin: AppTab = .home
    @Published var activeChatSessionID = defaultChatSessionId
    var activeChatSessionName: String {
        chatSessions.first { $0.id == activeChatSessionID }?.name ?? "日常记录"
    }
    @Published private(set) var chatSessions: [ChatSessionSummary] = []

    // Lightweight counts for Settings & Placeholder badges
    @Published private(set) var registeredSyncTableCount: Int = 19
    @Published private(set) var localDeviceName: String = ""
    @Published private(set) var knownDevices: [KnownDevice] = []
    @Published private(set) var unresolvedConflictCount: Int = 0
    @Published private(set) var syncConflictReviews: [DiaryConflictReview] = []

    nonisolated let logs = DiagnosticsLog()

    private static let themePrefKey = "lifeprism.theme.phase.preference.v1"
    private let storageQueue = DispatchQueue(label: "com.lifeprism.app.storage", qos: .userInitiated)
    private var container: AppContainer?
    var objectStorage: MobileObjectStorage? { container?.objectStorage }
    #if targetEnvironment(simulator)
    lazy var transferPreview = TransferPreviewThread.isolatedExample()
    #endif
    var fileTransfers: FileTransferService? {
        #if targetEnvironment(simulator)
        if Self.isNavigationTest { return nil }
        #endif
        return container?.personalTransfers
    }
    @Published private(set) var storageStatus: MobileS3Status?
    @Published private(set) var storageStatusUnavailable = false
    @Published private(set) var isSyncingCloud = false
    var storageReady: Bool { storageStatus?.ready == true }
    var isSyncingLAN: Bool { activeSyncTask != nil }
    var syncBusy: Bool { isSyncing || isSyncingCloud || isPairing || isTestingConnection || receivingStorage }
    var activeSyncChannel: SyncChannel {
        if pairedCredential == nil && (storageStatusUnavailable || storageStatus?.canRetryGrant == true) {
            return .cloud
        }
        return SyncChannel.active(preferred: preferredSyncChannel, cloud: storageReady, lan: pairedCredential != nil)
    }

    func selectSyncChannel(_ channel: SyncChannel) {
        guard channel == .cloud ? storageReady : pairedCredential != nil else { return }
        preferredSyncChannel = channel
    }

    @Published var storageInvitation: S3ConfigOffer?
    @Published var storageAlert: String?
    @Published private(set) var receivingStorage = false
    @Published private(set) var storageRevision = 0
    private var invitationWatcher: Task<Void, Never>?
    private var lastOfferedID: String?
    private var storageTask: Task<Void, Never>?

    func presentInvitation(_ offer: S3ConfigOffer) {
        guard offer.fullAccess, !receivingStorage, offer.peer_id == pairedCredential?.peerId else { return }
        lastOfferedID = offer.grant_id
        storageInvitation = offer
    }

    private func watchStorageInvitations(generation: Int) {
        invitationWatcher = Task { @MainActor [weak self] in
            var delay: UInt64 = 3
            while !Task.isCancelled {
                guard let self, self.isAppActive, self.credentialGeneration == generation,
                      let service = self.objectStorage else { return }
                if !self.receivingStorage && !self.isPairing && !self.isSyncing && self.storageAlert == nil {
                    do {
                        let offer = try await service.preview()
                        guard !Task.isCancelled, self.isAppActive, self.credentialGeneration == generation,
                              !self.receivingStorage else { return }
                        if let offer, offer.fullAccess, offer.grant_id != self.lastOfferedID {
                            self.presentInvitation(offer)
                        } else if offer == nil {
                            self.storageInvitation = nil
                        }
                        delay = 3
                    } catch { delay = min(30, delay * 2) }
                }
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            }
        }
    }

    func answerInvitation(_ offer: S3ConfigOffer, accept: Bool) {
        guard !receivingStorage, let service = objectStorage else { return }
        storageInvitation = nil
        receivingStorage = true
        if accept { showToast("正在检测连接并加入…", durationSeconds: 12) }
        Task { @MainActor in
            defer { receivingStorage = false }
            do {
                try await service.respond(offer, accept: accept)
                if accept {
                    preferredSyncChannel = .cloud
                    showToast("已接入云端同步")
                    await refreshNodeCounters()
                    dataVersion &+= 1
                }
            } catch {
                toastMessage = nil
                storageAlert = storageFailureMessage(error)
            }
            await refreshStorageStatus()
            storageRevision &+= 1
        }
    }
    private var backgroundID: UIBackgroundTaskIdentifier = .invalid

    func refreshStorageStatus() async {
        #if targetEnvironment(simulator)
        if Self.isNavigationTest { return }
        #endif
        guard let service = objectStorage else { return }
        do {
            let next = try await service.status()
            if storageStatus != next { storageStatus = next }
            if storageStatusUnavailable { storageStatusUnavailable = false }
        } catch {
            // A temporary Keychain / SQLite failure does not mean the vault was disconnected.
            storageStatusUnavailable = true
        }
    }

    func pollStorage(active: Bool) async {
        guard let service = objectStorage else { return }
        let attempted = await service.poll(active: active) { [weak self] in self?.isSyncingCloud = true }
        guard attempted else { return }
        defer { isSyncingCloud = false }
        await refreshStorageStatus()
        await notifyLocalMutation(blobsChanged: true)
    }

    private func startStorageLoop() {
        guard storageTask == nil, objectStorage != nil else { return }
        storageTask = Task { [weak self] in
            await self?.refreshStorageStatus()
            var activation = true
            while !Task.isCancelled, self?.isAppActive == true {
                await self?.pollStorage(active: activation)
                activation = false
                if self?.isAppActive == true { try? await Task.sleep(nanoseconds: 2_000_000_000) }
            }
            if !Task.isCancelled {
                self?.storageTask = nil
                self?.finishStorageBackgroundTask()
            }
        }
    }

    func scheduleStorageRefresh() {
        guard storageReady else { return }
        let request = BGAppRefreshTaskRequest(identifier: "com.lifeprism.app.sync")
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    private func finishStorageBackgroundTask() {
        guard backgroundID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundID)
        backgroundID = .invalid
    }
    var providerImporter: ProviderImporter? { container?.providerImporter }
    var speechInput: (any SpeechInputProtocol)? { container?.speechInput }
    @Published private(set) var models: [LlmServiceSummary] = []
    private var bonjourBrowser: LanSyncBonjourBrowser?
    private var bonjourGeneration: UInt64 = 0
    private var networkWatcher: NetworkPathWatcher?
    private var lastBackgroundedAt: Date?
    private var lastObservedNetworkChangeAt: Date?
    private var lastSilentProbeAt: Date?
    private var activeSilentProbeTask: Task<Void, Never>?
    private var credentialGeneration: Int = 0
    private var activeSyncTask: Task<SyncRunOutcome, Never>?
    private var activeSyncClient: HttpSyncClient?
    private var activeBonjourVerifyTask: Task<Void, Never>?
    private var syncRequestWatcherTask: Task<Void, Never>?
    private var syncRequestWatcherClient: HttpSyncClient?
    private var isAppActive: Bool = true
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

    func openSyncSettings() {
        if selectedTab == .home {
            if homePath.last != .settingsSync { push(.settingsSync, in: .home) }
        } else {
            if selectedTab != .settings { selectedTab = .settings }
            if settingsPath.last != .settingsSync { settingsPath.append(.settingsSync) }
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

    func handleAppDidLeaveActive() {
        isAppActive = false
        scheduleStorageRefresh()
        if storageTask != nil && storageReady && backgroundID == .invalid {
            backgroundID = UIApplication.shared.beginBackgroundTask(withName: "LifePrism Sync") { [weak self] in
                Task { @MainActor in
                    self?.storageTask?.cancel()
                    self?.storageTask = nil
                    self?.finishStorageBackgroundTask()
                }
            }
        }
        lastBackgroundedAt = Date()
        stopSyncRequestWatcher()
    }

    /// Rebuild LAN discovery when returning from real suspension or a network transition,
    /// and send a throttled lightweight hello so both iOS and Windows see fresh reachability.
    func handleAppBecameActive() {
        isAppActive = true
        refreshPhaseNow()
        Task { await refreshNodeCounters() }
        #if targetEnvironment(simulator)
        if Self.isNavigationTest { return }
        #endif

        finishStorageBackgroundTask()
        startStorageLoop()
        let now = Date()
        let backgroundSeconds = lastBackgroundedAt.map { now.timeIntervalSince($0) } ?? 0
        let networkChanged = (lastObservedNetworkChangeAt ?? .distantPast) > (lastSilentProbeAt ?? .distantPast)
        let needsDiscoveryRefresh = backgroundSeconds >= 5.0 || networkChanged || connectionState.isUnreachable

        if needsDiscoveryRefresh {
            restartBonjourDiscovery(clearResolved: networkChanged)
        }
        if backgroundSeconds >= 2.0 || networkChanged || !connectionState.isConnected {
            triggerSilentProbeIfNeeded(minInterval: networkChanged ? 1.5 : 3.0)
        }
        restartSyncRequestWatcher()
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

    #if targetEnvironment(simulator)
    private static let isNavigationTest = ProcessInfo.processInfo.arguments.contains("-LifePrismNavigationTest")
    #endif

    private func bootstrap() {
        do {
            #if targetEnvironment(simulator)
            if Self.isNavigationTest {
                // Each launch has fresh storage. Never load pairing credentials or start LAN discovery.
                let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                container = try AppContainer(paths: LifePrismDataPaths(rootURL: root, excludeFromBackup: false))
                if let fixture = ProcessInfo.processInfo.environment["LP_TEST_STORAGE_OFFER"] {
                    storageInvitation = try JSONDecoder().decode(S3ConfigOffer.self, from: Data(fixture.utf8))
                }
                return
            }
            #endif
            let appContainer = try AppContainer.makeDefaultProduction(
                defaultDeviceName: UIDevice.current.name
            )
            self.container = appContainer
            startStorageLoop()
            self.registeredSyncTableCount = appContainer.syncStore.registeredTables.count
            if let profile = try? appContainer.deviceIdentity.getLocalProfile() {
                self.localDeviceName = profile.deviceName
            }
            if let devices = try? appContainer.deviceIdentity.listKnownDevices() {
                self.knownDevices = devices
            }

            logs.append(
                "Initialized iOS node: instance_id=\(appContainer.instanceId), tables=\(appContainer.syncStore.registeredTables.count) (iCloud backup excluded)"
            )

            do {
                let loaded = try appContainer.credentialStore.load()
                if let cred = loaded {
                    if let boundClient = cred.clientInstanceId, !utf8Equal(boundClient, appContainer.instanceId) {
                        self.pairedCredential = cred
                        self.keychainWarning = "本机记录库已变更。请解除旧配对，在电脑上移除旧设备后重新配对。"
                        logs.append("WARNING: Keychain clientInstanceId (\(boundClient)) != local instanceId (\(appContainer.instanceId))")
                    } else {
                        self.pairedCredential = cred
                        self.lanActivity = (try? appContainer.syncActivity.load(.lan(
                            hostID: cred.hostInstanceId, peerID: cred.peerId))) ?? SyncActivity()
                        logs.append("Loaded paired host from Keychain: \(cred.hostInstanceId) @ \(cred.baseUrl)")
                    }
                } else {
                    logs.append("No paired Windows host configured yet")
                }
            } catch {
                self.keychainCorrupt = true
                self.keychainWarning = "无法读取配对信息。请在「设备与同步」中清除本地凭据并重新配对。"
                logs.append("Keychain load error (degraded to offline mode): \(error.localizedDescription)")
            }

            Task { @MainActor [weak self] in
                await self?.refreshNodeCounters()
                self?.dataVersion += 1
            }
            startNetworkPathWatcher()
            startBonjourDiscovery()
            if pairedCredential != nil {
                triggerSilentProbeIfNeeded(minInterval: 0)
                restartSyncRequestWatcher()
            }
        } catch {
            startupError = error.localizedDescription
            logs.append("FATAL startup error: \(error.localizedDescription)")
        }
    }

    private struct NodeCountersSnapshot: Sendable {
        let syncSeq: Int64
        let conflicts: [DiaryConflictReview]
        let sessions: [ChatSessionSummary]
        let localDeviceName: String
        let knownDevices: [KnownDevice]
    }

    func refreshNodeCounters() async {
        do {
            let result: NodeCountersSnapshot = try await runOnStorage { c in
                let seq = try c.syncStore.currentSyncSeq()
                let conflicts = try c.diary.listConflictReviews(includeResolved: false)
                let sessions = try c.chat.listSessions()
                let profile = try c.deviceIdentity.getLocalProfile()
                let devices = try c.deviceIdentity.listKnownDevices()
                return NodeCountersSnapshot(
                    syncSeq: seq,
                    conflicts: conflicts,
                    sessions: sessions,
                    localDeviceName: profile.deviceName,
                    knownDevices: devices
                )
            }
            self.currentSyncSeq = result.syncSeq
            self.syncConflictReviews = result.conflicts
            self.unresolvedConflictCount = result.conflicts.count
            self.localDeviceName = result.localDeviceName
            self.knownDevices = result.knownDevices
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

    var pairedHostDisplayName: String {
        guard let hostId = pairedCredential?.hostInstanceId else { return "Windows 电脑" }
        let resolved = resolveDeviceLabel(for: hostId, fallback: "Windows 电脑")
        return utf8Equal(resolved, hostId) ? "Windows 电脑" : resolved
    }

    func resolveDeviceLabel(for sourceInstanceId: String?, fallback: String) -> String {
        guard let source = sourceInstanceId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !source.isEmpty
        else { return fallback }
        let label = DeviceNamePolicy.formatDisplayLabel(for: source, knownDevices: knownDevices)
        if !utf8Equal(label, source) {
            return label
        }
        if utf8Equal(source, instanceId) {
            return localDeviceName.isEmpty ? "手机版本" : localDeviceName
        }
        if let host = pairedCredential?.hostInstanceId, utf8Equal(source, host) {
            return "电脑版本"
        }
        return source
    }

    @discardableResult
    func renameLocalDevice(_ rawName: String) async -> Bool {
        lastErrorBanner = nil
        do {
            let (profile, devices): (LocalDeviceProfile, [KnownDevice]) = try await runOnStorage { c in
                let updated = try c.deviceIdentity.renameLocalDevice(rawName)
                let all = try c.deviceIdentity.listKnownDevices()
                return (updated, all)
            }
            self.localDeviceName = profile.deviceName
            self.knownDevices = devices
            showToast("已保存本机设备名称")
            Task { @MainActor [weak self] in
                await self?.exchangeDeviceProfileIfPaired()
            }
            return true
        } catch {
            lastErrorBanner = error.localizedDescription
            return false
        }
    }

    private func exchangeDeviceProfileWithHost(
        using client: HttpSyncClient,
        expectedHostInstanceId: String
    ) async {
        let currentName = localDeviceName.isEmpty ? UIDevice.current.name : localDeviceName
        let safeName = DeviceNamePolicy.normalizeDefault(currentName, fallback: "iPhone")
        do {
            guard let hostProfile = try await client.exchangeDeviceProfile(
                instanceId: instanceId,
                deviceName: safeName,
                platform: .ios
            ) else {
                return
            }
            guard utf8Equal(hostProfile.instanceId, expectedHostInstanceId) else {
                logs.append("Ignored device-profile response with mismatched host instance_id")
                return
            }
            let updatedDevices: [KnownDevice] = try await runOnStorage { c in
                _ = try c.deviceIdentity.upsertKnownDevice(
                    scope: DeviceNamePolicy.lanScope,
                    instanceId: hostProfile.instanceId,
                    displayName: hostProfile.deviceName,
                    platform: hostProfile.platform
                )
                return try c.deviceIdentity.listKnownDevices()
            }
            self.knownDevices = updatedDevices
        } catch {
            logs.append("Device profile exchange skipped: \(error.localizedDescription)")
        }
    }

    func exchangeDeviceProfileIfPaired() async {
        guard let cred = pairedCredential else { return }
        if let boundClient = cred.clientInstanceId, !utf8Equal(boundClient, instanceId) { return }
        let targetURL: String
        if case .connected(_, _, let resolvedUrl) = connectionState {
            targetURL = resolvedUrl
        } else {
            targetURL = cred.baseUrl
        }
        guard let client = try? HttpSyncClient(
            baseURLString: targetURL,
            pinnedCertFingerprint: cred.pinnedCertFingerprint,
            bearerToken: cred.bearerToken,
            timeoutSeconds: 6.0
        ) else { return }
        defer { client.close() }
        await exchangeDeviceProfileWithHost(using: client, expectedHostInstanceId: cred.hostInstanceId)
    }

    func resolveSyncConflict(
        review: DiaryConflictReview,
        choice: DiaryConflictResolutionChoice
    ) async -> ConflictResolveOutcome {
        do {
            let expected = try review.currentSnapshot.toExpectedVersion()
            _ = try await runOnStorage { c in
                try c.diary.resolveConflict(id: review.id, choice: choice, expected: expected)
            }
            await notifyLocalMutation()
            showToast("已保存")
            return .resolved
        } catch let SyncCoreError.staleVersion(ctx) {
            logs.append("Blocked stale conflict resolution on \(review.conflict.diaryDate): \(ctx.detail)")
            await refreshNodeCounters()
            return .stale(ctx)
        } catch {
            logs.append("Resolve sync conflict error: \(error.localizedDescription)")
            await refreshNodeCounters()
            return .failed(error.localizedDescription)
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

    private func startNetworkPathWatcher() {
        networkWatcher?.stop()
        let watcher = NetworkPathWatcher { [weak self] isSatisfied in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.lastObservedNetworkChangeAt = Date()
                Task { await self.objectStorage?.networkRecovered() }
                self.logs.append("Network path changed (satisfied=\(isSatisfied)); refreshing LAN discovery")
                self.restartBonjourDiscovery(clearResolved: true)
                if isSatisfied && self.pairedCredential != nil {
                    self.triggerSilentProbeIfNeeded(minInterval: 1.5)
                    self.restartSyncRequestWatcher()
                }
            }
        }
        self.networkWatcher = watcher
        watcher.start()
    }

    func startBonjourDiscovery() {
        bonjourGeneration &+= 1
        let activeGen = bonjourGeneration
        bonjourBrowser?.stop()
        let logger = self.logs
        let browser = LanSyncBonjourBrowser(
            onHostsChanged: { [weak self] hosts in
                Task { @MainActor [weak self] in
                    self?.handleDiscoveredHosts(hosts, fromGeneration: activeGen)
                }
            },
            onLog: { msg in
                logger.append(msg)
            }
        )
        self.bonjourBrowser = browser
        browser.start()
    }

    func restartBonjourDiscovery(clearResolved: Bool = false) {
        if let existing = bonjourBrowser {
            existing.restart(clearResolved: clearResolved)
        } else {
            startBonjourDiscovery()
        }
    }

    private func handleDiscoveredHosts(_ hosts: [DiscoveredSyncHost], fromGeneration gen: UInt64) {
        guard gen == bonjourGeneration else { return }
        self.discoveredHosts = hosts
        guard let cred = pairedCredential else { return }
        guard let match = hosts.first(where: {
            utf8Equal($0.hostInstanceId, cred.hostInstanceId)
                && constantTimeUTF8Equal($0.certFingerprint, cred.pinnedCertFingerprint)
        }) else {
            return
        }

        let addressChanged = !utf8Equal(match.baseURLString, cred.baseUrl)
        guard addressChanged || connectionState.isUnreachable || connectionState == .idle else {
            return
        }

        let candidateURL = match.baseURLString
        let credGen = credentialGeneration
        activeBonjourVerifyTask?.cancel()
        activeBonjourVerifyTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            do {
                let (hello, latencyMs) = try await self.probeSingleCandidate(
                    url: candidateURL,
                    cred: cred,
                    timeoutSeconds: 6.0
                )
                guard !Task.isCancelled, self.credentialGeneration == credGen else { return }
                if !utf8Equal(candidateURL, cred.baseUrl) {
                    let updated = cred.updatingBaseUrl(candidateURL)
                    try await self.runOnStorageVoid { c in
                        try c.credentialStore.save(updated)
                    }
                    guard self.credentialGeneration == credGen else { return }
                    self.pairedCredential = updated
                    self.logs.append("Verified & updated paired host LAN address via Bonjour: \(updated.baseUrl)")
                }
                if !self.isSyncing && !self.connectionState.isChecking {
                    self.connectionState = .connected(
                        latencyMs: latencyMs,
                        checkedAt: Date(),
                        resolvedUrl: candidateURL
                    )
                }
                if addressChanged {
                    self.restartSyncRequestWatcher()
                }
                _ = hello
            } catch {
                if !Task.isCancelled {
                    self.logs.append("Skipped unverified Bonjour address \(candidateURL): \(error.localizedDescription)")
                }
            }
        }
    }

    func triggerSilentProbeIfNeeded(minInterval: TimeInterval = 3.0) {
        guard pairedCredential != nil, !isSyncing, !isPairing, !connectionState.isChecking else { return }
        if let last = lastSilentProbeAt, Date().timeIntervalSince(last) < minInterval {
            return
        }
        lastSilentProbeAt = Date()
        activeSilentProbeTask?.cancel()
        activeSilentProbeTask = Task { @MainActor [weak self] in
            await self?.probeHostSilentlyIfPaired()
        }
    }

    func probeHostSilentlyIfPaired() async {
        guard let cred = pairedCredential, !isSyncing, !isPairing, !connectionState.isChecking else { return }
        if let boundClient = cred.clientInstanceId, !utf8Equal(boundClient, instanceId) {
            connectionState = .credentialInvalid(
                detail: "本机实例 ID 已变更，请解除配对后重新扫码。",
                checkedAt: Date()
            )
            return
        }
        let gen = credentialGeneration
        do {
            let outcome = try await resolveReachableHost(
                cred: cred,
                overrideBaseURL: nil,
                allowRediscovery: false,
                timeoutSeconds: 4.0,
                gen: gen
            )
            guard !Task.isCancelled, self.credentialGeneration == gen, !self.isSyncing, !self.connectionState.isChecking else { return }
            switch outcome {
            case .reachable(let url, _, let latencyMs):
                self.connectionState = .connected(latencyMs: latencyMs, checkedAt: Date(), resolvedUrl: url)
            case .failed(let error):
                self.applyConnectionFailure(error, for: cred, invalidateBonjour: false)
            }
        } catch is CancellationError {
            return
        } catch {
            return
        }
    }

    func cancelActiveSync() {
        activeSyncTask?.cancel()
        activeSyncClient?.cancelAndClose()
        activeSyncClient = nil
    }

    func stopSyncRequestWatcher() {
        invitationWatcher?.cancel()
        invitationWatcher = nil
        if storageInvitation != nil { lastOfferedID = nil }
        storageInvitation = nil
        syncRequestWatcherTask?.cancel()
        syncRequestWatcherTask = nil
        syncRequestWatcherClient?.cancelAndClose()
        syncRequestWatcherClient = nil
    }

    func restartSyncRequestWatcher() {
        stopSyncRequestWatcher()
        guard isAppActive, let initialCred = pairedCredential else { return }
        if let boundClient = initialCred.clientInstanceId, !utf8Equal(boundClient, instanceId) {
            return
        }
        let gen = credentialGeneration
        watchStorageInvitations(generation: gen)
        syncRequestWatcherTask = Task { @MainActor [weak self] in
            var backoffSeconds: Double = 2.0
            while !Task.isCancelled {
                guard let self = self,
                      self.isAppActive,
                      self.credentialGeneration == gen,
                      let cred = self.pairedCredential
                else { break }

                if let boundClient = cred.clientInstanceId, !utf8Equal(boundClient, self.instanceId) {
                    break
                }
                if self.isSyncing || self.isPairing || self.connectionState.isChecking {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    continue
                }

                let client: HttpSyncClient
                do {
                    client = try HttpSyncClient(
                        baseURLString: cred.baseUrl,
                        pinnedCertFingerprint: cred.pinnedCertFingerprint,
                        bearerToken: cred.bearerToken,
                        timeoutSeconds: 30.0
                    )
                } catch {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    continue
                }
                self.syncRequestWatcherClient = client

                let offer: SyncRequestOfferWire?
                do {
                    offer = try await client.waitForSyncRequest(timeoutSeconds: 20.0)
                    client.close()
                    if self.syncRequestWatcherClient === client {
                        self.syncRequestWatcherClient = nil
                    }
                } catch is CancellationError {
                    client.cancelAndClose()
                    if self.syncRequestWatcherClient === client {
                        self.syncRequestWatcherClient = nil
                    }
                    break
                } catch {
                    client.cancelAndClose()
                    if self.syncRequestWatcherClient === client {
                        self.syncRequestWatcherClient = nil
                    }
                    guard !Task.isCancelled, self.isAppActive, self.credentialGeneration == gen else { break }

                    if case .credentialInvalid(let msg, true) = classifySyncError(error) {
                        self.connectionState = .credentialInvalid(detail: msg, checkedAt: Date())
                        self.logs.append("Sync request watcher stopped due to invalid credentials: \(error.localizedDescription)")
                        break
                    }
                    // Older Windows host without /sync/v1/sync-requests/wait returns 404 -> sleep quietly.
                    if case SyncCoreError.notFound = error {
                        try? await Task.sleep(nanoseconds: 60_000_000_000)
                        continue
                    }
                    let waitNs = UInt64(backoffSeconds * 1_000_000_000)
                    backoffSeconds = min(backoffSeconds * 2.0, 20.0)
                    try? await Task.sleep(nanoseconds: waitNs)
                    continue
                }

                guard !Task.isCancelled, self.isAppActive, self.credentialGeneration == gen else { break }
                backoffSeconds = 2.0
                if !self.isSyncing && !self.connectionState.isChecking {
                    if self.connectionState == .idle || self.connectionState.isUnreachable {
                        self.connectionState = .connected(
                            latencyMs: 1,
                            checkedAt: Date(),
                            resolvedUrl: cred.baseUrl
                        )
                    }
                }

                if let offer = offer {
                    self.logs.append("Received Windows sync request \(offer.requestId); starting automatic sync")
                    self.showToast("收到电脑同步请求，正在同步…")
                    let outcome = await self.performSyncWithOutcome(overrideBaseURL: nil)
                    guard self.credentialGeneration == gen else { break }
                    await self.reportSyncRequestCompletion(
                        requestId: offer.requestId,
                        outcome: outcome,
                        fallbackCred: cred
                    )
                }
            }
        }
    }

    private func reportSyncRequestCompletion(
        requestId: String,
        outcome: SyncRunOutcome,
        fallbackCred: PairedHostCredential
    ) async {
        let cred = pairedCredential ?? fallbackCred
        let report: SyncRequestCompleteRequestWire
        switch outcome {
        case .succeeded(let summary):
            report = SyncRequestCompleteRequestWire(
                requestId: requestId,
                status: "completed",
                pulledRows: summary.pulledRows,
                pushedRows: summary.pushedRows,
                blobsDownloaded: summary.blobsDownloaded,
                blobsUploaded: summary.blobsUploaded,
                converged: summary.converged,
                errorDetail: nil
            )
        case .failed(let detail):
            report = SyncRequestCompleteRequestWire(
                requestId: requestId,
                status: "failed",
                errorDetail: String(detail.prefix(480))
            )
        case .cancelled:
            report = SyncRequestCompleteRequestWire(
                requestId: requestId,
                status: "failed",
                errorDetail: "手机端已取消同步"
            )
        }

        do {
            let client = try HttpSyncClient(
                baseURLString: cred.baseUrl,
                pinnedCertFingerprint: cred.pinnedCertFingerprint,
                bearerToken: cred.bearerToken,
                timeoutSeconds: 8.0
            )
            defer { client.close() }
            try await client.completeSyncRequest(report)
        } catch {
            logs.append("Failed to post sync request completion receipt: \(error.localizedDescription)")
        }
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
        stopSyncRequestWatcher()
        activeBonjourVerifyTask?.cancel()
        activeSilentProbeTask?.cancel()
        credentialGeneration += 1
        let gen = credentialGeneration

        isPairing = true
        lastErrorBanner = nil
        connectionState = .idle
        defer { isPairing = false }

        let trimmedURL = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedURL = trimmedURL.hasSuffix("/") ? String(trimmedURL.dropLast()) : trimmedURL
        let cleanedFP = certFingerprint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanedCode = pairCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedName = deviceDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultLocal = localDeviceName.isEmpty ? UIDevice.current.name : localDeviceName
        let finalName = DeviceNamePolicy.normalizeDefault(
            cleanedName.isEmpty ? defaultLocal : cleanedName,
            fallback: "iPhone"
        )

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
            self.lanActivity = SyncActivity()
            self.lanFailure = nil
            self.keychainCorrupt = false
            self.keychainWarning = nil
            self.connectionState = .connected(latencyMs: 1, checkedAt: Date(), resolvedUrl: normalizedURL)
            logs.append("Pairing succeeded! host=\(resp.hostInstanceId), peer_id=\(resp.peerId)")
            if let profileClient = try? HttpSyncClient(
                baseURLString: normalizedURL,
                pinnedCertFingerprint: cleanedFP,
                bearerToken: resp.bearerToken,
                timeoutSeconds: 6.0
            ) {
                defer { profileClient.close() }
                await exchangeDeviceProfileWithHost(
                    using: profileClient,
                    expectedHostInstanceId: resp.hostInstanceId
                )
            }
            restartSyncRequestWatcher()
            showToast("配对成功")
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
                deviceDisplayName: deviceDisplayName ?? (localDeviceName.isEmpty ? UIDevice.current.name : localDeviceName),
                expectedHostInstanceId: parsed.hostInstanceId
            )
        } catch {
            lastErrorBanner = "无法识别配对二维码：\(error.localizedDescription)"
            logs.append("QR payload parse FAILED: \(error.localizedDescription)")
            return false
        }
    }

    private enum HostProbeOutcome {
        case reachable(url: String, hello: SyncHello, latencyMs: Int)
        case failed(Error)
    }

    private func probeSingleCandidate(
        url: String,
        cred: PairedHostCredential,
        timeoutSeconds: TimeInterval
    ) async throws -> (SyncHello, Int) {
        let started = Date()
        let client = try HttpSyncClient(
            baseURLString: url,
            pinnedCertFingerprint: cred.pinnedCertFingerprint,
            bearerToken: cred.bearerToken,
            timeoutSeconds: timeoutSeconds
        )
        defer { client.close() }
        let hello = try await client.hello()
        let elapsedMs = max(1, Int((Date().timeIntervalSince(started) * 1000.0).rounded()))

        guard utf8Equal(hello.instanceId, cred.hostInstanceId) else {
            throw SyncCoreError.conflict(
                code: "PEER_INSTANCE_MISMATCH",
                detail: "目标电脑与当前已配对设备不一致"
            )
        }
        guard hello.protocolVersion == SyncProtocolConstants.protocolVersion else {
            throw SyncCoreError.validation(
                code: "UNSUPPORTED_SYNC_PROTOCOL",
                detail: "同步协议版本不兼容（电脑 v\(hello.protocolVersion)，手机 v\(SyncProtocolConstants.protocolVersion)）"
            )
        }
        return (hello, elapsedMs)
    }

    private func persistVerifiedHostURLIfNeeded(
        _ verifiedURL: String,
        cred: PairedHostCredential,
        gen: Int
    ) async {
        guard self.credentialGeneration == gen, !utf8Equal(verifiedURL, cred.baseUrl) else { return }
        let updated = cred.updatingBaseUrl(verifiedURL)
        do {
            try await runOnStorageVoid { c in
                try c.credentialStore.save(updated)
            }
            if self.credentialGeneration == gen {
                self.pairedCredential = updated
                self.logs.append("Persisted verified host LAN address: \(verifiedURL)")
            }
        } catch {
            self.logs.append("Failed to persist verified host URL in Keychain: \(error.localizedDescription)")
        }
    }

    private func resolveReachableHost(
        cred: PairedHostCredential,
        overrideBaseURL: String?,
        allowRediscovery: Bool,
        timeoutSeconds: TimeInterval,
        gen: Int
    ) async throws -> HostProbeOutcome {
        let initialCandidates = planSyncHostCandidates(
            overrideBaseURL: overrideBaseURL,
            discoveredHosts: discoveredHosts,
            pairedCredential: cred
        )
        var triedURLs: [String] = []
        var lastError: Error = SyncCoreError.network(statusCode: nil, code: "NO_CANDIDATE_URL", detail: "缺少可用局域网地址")

        for candidateURL in initialCandidates {
            try Task.checkCancellation()
            triedURLs.append(candidateURL)
            do {
                let (hello, elapsedMs) = try await probeSingleCandidate(
                    url: candidateURL,
                    cred: cred,
                    timeoutSeconds: timeoutSeconds
                )
                await persistVerifiedHostURLIfNeeded(candidateURL, cred: cred, gen: gen)
                return .reachable(url: candidateURL, hello: hello, latencyMs: elapsedMs)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                self.logs.append("Host probe failed on \(candidateURL): \(error.localizedDescription)")
                if case .credentialInvalid(_, let failFast) = classifySyncError(error), failFast {
                    return .failed(error)
                }
            }
        }

        // Phase 2: Automatic short-window Bonjour rediscovery when direct candidates failed.
        if allowRediscovery, normalizeSyncBaseURL(overrideBaseURL) == nil {
            self.logs.append("All cached candidates failed; restarting Bonjour discovery for \(cred.hostInstanceId)")
            self.bonjourBrowser?.invalidateHost(hostInstanceId: cred.hostInstanceId)
            var retriedAfterRediscovery = false
            for _ in 0..<10 {
                try await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, self.credentialGeneration == gen else {
                    throw CancellationError()
                }
                let matchingDiscovered = discoveredHosts.filter {
                    utf8Equal($0.hostInstanceId, cred.hostInstanceId)
                        && constantTimeUTF8Equal($0.certFingerprint, cred.pinnedCertFingerprint)
                }
                for host in matchingDiscovered {
                    guard let candidateURL = normalizeSyncBaseURL(host.baseURLString) else { continue }
                    let isNewURL = !triedURLs.contains(where: { utf8Equal($0, candidateURL) })
                    guard isNewURL || !retriedAfterRediscovery else { continue }
                    if !isNewURL { retriedAfterRediscovery = true }
                    triedURLs.append(candidateURL)
                    do {
                        let (hello, elapsedMs) = try await probeSingleCandidate(
                            url: candidateURL,
                            cred: cred,
                            timeoutSeconds: timeoutSeconds
                        )
                        await persistVerifiedHostURLIfNeeded(candidateURL, cred: cred, gen: gen)
                        return .reachable(url: candidateURL, hello: hello, latencyMs: elapsedMs)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        lastError = error
                        self.logs.append("Rediscovered host probe failed on \(candidateURL): \(error.localizedDescription)")
                        if case .credentialInvalid(_, let failFast) = classifySyncError(error), failFast {
                            return .failed(error)
                        }
                    }
                }
            }
        }

        return .failed(lastError)
    }

    private func applyConnectionFailure(
        _ error: Error,
        for cred: PairedHostCredential,
        invalidateBonjour: Bool
    ) {
        let now = Date()
        switch classifySyncError(error) {
        case .credentialInvalid(let msg, _):
            connectionState = .credentialInvalid(detail: msg, checkedAt: now)
        case .unreachable(let msg):
            connectionState = .unreachable(detail: msg, checkedAt: now)
            if invalidateBonjour {
                bonjourBrowser?.invalidateHost(hostInstanceId: cred.hostInstanceId)
            }
        case .other(let msg):
            connectionState = .unreachable(detail: msg, checkedAt: now)
        }
    }

    func testHostConnection(overrideBaseURL: String? = nil) async {
        guard let cred = pairedCredential else {
            lastErrorBanner = "尚未配对 Windows 电脑"
            return
        }
        guard !isTestingConnection && !isSyncing else { return }
        if let boundClient = cred.clientInstanceId, !utf8Equal(boundClient, instanceId) {
            connectionState = .credentialInvalid(
                detail: "本机实例 ID 已变更，请解除配对后重新扫码。",
                checkedAt: Date()
            )
            return
        }

        let gen = credentialGeneration
        let isReconnecting = connectionState.isUnreachable
        activeSilentProbeTask?.cancel()
        connectionState = .checking(isReconnecting: isReconnecting)
        lastErrorBanner = nil

        do {
            let outcome = try await resolveReachableHost(
                cred: cred,
                overrideBaseURL: overrideBaseURL,
                allowRediscovery: isReconnecting || normalizeSyncBaseURL(overrideBaseURL) == nil,
                timeoutSeconds: 5.0,
                gen: gen
            )
            guard self.credentialGeneration == gen else { return }
            switch outcome {
            case .reachable(let resolvedURL, let hello, let elapsedMs):
                self.connectionState = .connected(
                    latencyMs: elapsedMs,
                    checkedAt: Date(),
                    resolvedUrl: resolvedURL
                )
                self.logs.append("Connection test OK: \(resolvedURL) (\(elapsedMs)ms, host_seq=\(hello.currentSyncSeq))")
                self.restartSyncRequestWatcher()
                self.showToast(isReconnecting ? "连接已恢复" : "连接正常")
            case .failed(let error):
                self.applyConnectionFailure(error, for: cred, invalidateBonjour: false)
            }
        } catch is CancellationError {
            if self.credentialGeneration == gen {
                self.connectionState = .idle
            }
        } catch {
            if self.credentialGeneration == gen {
                self.applyConnectionFailure(error, for: cred, invalidateBonjour: false)
            }
        }
    }

    func unpairAsync() async {
        cancelActiveSync()
        stopSyncRequestWatcher()
        activeBonjourVerifyTask?.cancel()
        activeSilentProbeTask?.cancel()
        credentialGeneration += 1
        do {
            try await runOnStorageVoid { c in
                try c.credentialStore.delete()
            }
            self.pairedCredential = nil
            self.lanActivity = SyncActivity()
            self.lanFailure = nil
            if preferredSyncChannel == .lan { preferredSyncChannel = nil }
            self.lastErrorBanner = nil
            self.connectionState = .idle
            self.keychainCorrupt = false
            self.keychainWarning = nil
            logs.append("Cleared paired host credentials from Keychain (note: revoke peer on Windows if re-pairing)")
            showToast("已解除本地配对")
        } catch {
            lastErrorBanner = error.localizedDescription
            logs.append("Unpair error: \(error.localizedDescription)")
        }
    }

    private enum SyncRunOutcome: Sendable {
        case succeeded(SyncSummary)
        case failed(String)
        case cancelled
    }

    func runSync(_ channel: SyncChannel, overrideBaseURL: String? = nil) async {
        guard !syncBusy else { return }
        if channel == .cloud {
            guard let state = storageStatus, state.ready, state.freeze == "none", state.restore == "idle",
                  state.haltReason == nil,
                  !storageStatusUnavailable, let service = objectStorage else { return }
            isSyncing = true
            isSyncingCloud = true
            defer { isSyncing = false; isSyncingCloud = false }
            do {
                try await service.perform(state.writable ? .sync : .pull)
            } catch {
                if !Task.isCancelled && !(error is CancellationError) { showToast(storageFailureMessage(error)) }
            }
            await refreshStorageStatus()
            await notifyLocalMutation(blobsChanged: true)
            return
        }
        _ = await performSyncWithOutcome(overrideBaseURL: overrideBaseURL)
    }

    private func performSyncWithOutcome(overrideBaseURL: String? = nil) async -> SyncRunOutcome {
        guard let appContainer = container, let cred = pairedCredential else {
            lastErrorBanner = "请先配对 Windows 电脑"
            return .failed("请先配对 Windows 电脑")
        }
        guard !isSyncing else { return .failed("同步正在进行中") }
        if let boundClient = cred.clientInstanceId, !utf8Equal(boundClient, instanceId) {
            connectionState = .credentialInvalid(
                detail: "本机实例 ID 已变更，请解除配对后重新扫码。",
                checkedAt: Date()
            )
            lastErrorBanner = "本机实例 ID 与配对凭据不一致，请解除配对后重新扫码。"
            return .failed("本机实例 ID 与配对凭据不一致，请解除配对后重新扫码。")
        }

        let gen = credentialGeneration
        activeSilentProbeTask?.cancel()
        isSyncing = true
        lastErrorBanner = nil
        lanFailure = nil
        defer {
            isSyncing = false
            activeSyncClient = nil
            activeSyncTask = nil
        }

        let engine = appContainer.syncEngine
        let task = Task<SyncRunOutcome, Never> { @MainActor [weak self] in
            guard let self = self else { return .cancelled }

            do {
                let probe = try await self.resolveReachableHost(
                    cred: cred,
                    overrideBaseURL: overrideBaseURL,
                    allowRediscovery: true,
                    timeoutSeconds: 5.0,
                    gen: gen
                )
                guard !Task.isCancelled, self.credentialGeneration == gen else {
                    throw CancellationError()
                }
                let targetURL: String
                let preflightLatencyMs: Int
                switch probe {
                case .reachable(let url, _, let latencyMs):
                    targetURL = url
                    preflightLatencyMs = latencyMs
                    self.connectionState = .connected(
                        latencyMs: latencyMs,
                        checkedAt: Date(),
                        resolvedUrl: url
                    )
                case .failed(let error):
                    self.applyConnectionFailure(error, for: cred, invalidateBonjour: false)
                    let msg = classifySyncError(error).userMessage
                    self.logs.append("Sync preflight FAILED: \(error.localizedDescription)")
                    return .failed(msg)
                }

                self.logs.append("Starting sync with \(cred.hostInstanceId) @ \(targetURL)")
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

                await self.exchangeDeviceProfileWithHost(
                    using: client,
                    expectedHostInstanceId: cred.hostInstanceId
                )

                await self.notifyLocalMutation(blobsChanged: true)

                guard !Task.isCancelled, self.credentialGeneration == gen else {
                    self.logs.append("Ignored post-sync credential write-back because pairing state changed")
                    return .cancelled
                }
                let finishedAt = Date()
                self.connectionState = .connected(
                    latencyMs: preflightLatencyMs,
                    checkedAt: finishedAt,
                    resolvedUrl: targetURL
                )
                await self.persistVerifiedHostURLIfNeeded(targetURL, cred: cred, gen: gen)
                guard !Task.isCancelled, self.credentialGeneration == gen else { return .cancelled }

                self.logs.append(
                    "Sync COMPLETE: rounds=\(summary.rounds), pull_pages=\(summary.pullPages), push_pages=\(summary.pushPages), "
                    + "pulled=\(summary.pulledRows), pushed=\(summary.pushedRows), "
                    + "blobs_down=\(summary.blobsDownloaded), blobs_up=\(summary.blobsUploaded), "
                    + "blobs_missing=\(summary.blobsSkippedMissing), stop=\(summary.stopReason.rawValue), converged=\(summary.converged)"
                )
                self.showToast(summary.isComplete ? "同步完成" : "已保存部分进度，请再次同步")
                return .succeeded(summary)
            } catch is CancellationError {
                await self.notifyLocalMutation(blobsChanged: true)
                self.logs.append("Sync cancelled")
                self.showToast("已取消同步")
                return .cancelled
            } catch {
                await self.notifyLocalMutation(blobsChanged: true)
                if Task.isCancelled {
                    self.logs.append("Sync cancelled")
                    return .cancelled
                }
                let msg = classifySyncError(error).userMessage
                if self.credentialGeneration == gen {
                    self.applyConnectionFailure(error, for: cred, invalidateBonjour: true)
                }
                self.logs.append("Sync FAILED: \(error.localizedDescription)")
                return .failed(msg)
            }
        }
        self.activeSyncTask = task
        let outcome = await task.value
        guard credentialGeneration == gen else { return outcome }
        let result: SyncActivity.Outcome
        switch outcome {
        case .succeeded(let summary): result = .lan(summary)
        case .failed(let message):
            result = .failed
            lanFailure = message
        case .cancelled: result = .cancelled
        }
        let target = SyncActivityStore.Target.lan(hostID: cred.hostInstanceId, peerID: cred.peerId)
        let finished = Date()
        lanActivity.record(result, at: finished)
        try? await runOnStorageVoid { node in
            try node.syncActivity.record(result, for: target, at: finished)
        }
        return outcome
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
            // SQLite may keep most of the live database in its write-ahead log.
            let dbSize = ["", "-wal", "-shm", "-journal"].reduce(Int64(0)) { total, suffix in
                total + Self.fileSize(at: URL(fileURLWithPath: c.paths.dbURL.path + suffix))
            }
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
