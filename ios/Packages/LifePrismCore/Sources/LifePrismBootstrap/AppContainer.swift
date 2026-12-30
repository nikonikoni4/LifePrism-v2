import ActivityContext
import ChatContext
import DiaryContext
import Foundation
import HabitsContext
import LifePrismAdapters
import LifePrismInfra
import LifePrismShared
import MediaContext
import MoodContext
import RecordsContext
import ReportContext
import SyncContext
import TimeBlocksContext
import ValuesContext

/// Single explicit composition root for the iOS client mirroring Windows `backend/src/lifeprism/bootstrap.py`.
/// Wires the sync adapters, dual-partition `RoutedSyncBlobStore`, `SyncEngine`, and business services.
public final class AppContainer: @unchecked Sendable {
    public let paths: LifePrismDataPaths
    public let db: SqliteDatabase
    public let mediaBlobs: LocalBlobStore
    public let sessionSnapshots: LocalBlobStore
    public let sessionFiles: SessionFilesManager
    public let syncBlobs: RoutedSyncBlobStore
    public let syncOutbox: SyncPublishOutboxStore
    public let syncCoordinator: SyncCoordinator
    public let syncStore: SqliteSyncStore
    public let syncEngine: SyncEngine
    public let deviceIdentity: DeviceIdentityStore
    public let s3StateStore: SqliteS3StateStore
    public let s3Staging: LocalS3FileStaging
    public let s3EngineBackend: SqliteS3EngineBackend
    public let s3KeyStore: any S3KeyStorePort
    public let s3PreMergeVerifier: any PreMergeBackupVerifierPort
    public let s3Crypto: S3CryptoAdapter

    public let diary: DiaryService
    public let media: MediaService
    public let mood: MoodService
    public let values: ValuesService
    public let commitments: CommitmentService
    public let records: RecordsService
    public let activity: ActivityQueryService
    public let habits: HabitService
    public let timeBlocks: TimeBlockService
    public let chat: ChatService
    public let agentTools: AgentTools
    public let report: ReportService
    public let homeLayout: HomeLayoutStore

    public let credentialStore: any CredentialStoreProtocol
    public let llmKeyStore: LlmProviderKeychainStore
    public let providerImporter: ProviderImporter
    public let llmClient: any LlmClientProtocol
    public let voiceRecorder: any VoiceRecorderProtocol
    public let speechInput: any SpeechInputProtocol

    public var instanceId: String { db.instanceId }

    public init(
        paths: LifePrismDataPaths,
        devicePrefix: String = "ios",
        defaultDeviceName: String? = nil,
        clock: any SyncClock = SystemSyncClock(),
        maxBlobBytes: Int64 = SyncProtocolConstants.defaultMaxBlobBytes,
        blobChunkBytes: Int = SyncProtocolConstants.defaultBlobChunkBytes,
        maxClockSkewSeconds: Int64? = SyncProtocolConstants.defaultMaxClockSkewSeconds,
        pullPageMaxBytes: Int = SyncProtocolConstants.defaultChangesPageBytes,
        pushBatchMaxBytes: Int = SyncProtocolConstants.defaultPushBatchMaxBytes,
        maxPullPagesPerRound: Int = SyncProtocolConstants.maxPullPagesPerRound,
        maxPushPagesPerRound: Int = SyncProtocolConstants.maxPushPagesPerRound,
        hardPayloadLimitBytes: Int = SyncProtocolConstants.maxChangesPayloadBytes,
        localSyncRole: SyncRole? = nil,
        credentialStore: any CredentialStoreProtocol = KeychainCredentialStore(),
        s3KeyStore: (any S3KeyStorePort)? = nil,
        s3PreMergeVerifier: (any PreMergeBackupVerifierPort)? = nil,
        llmKeyStore: LlmProviderKeychainStore = LlmProviderKeychainStore(),
        llmClient: any LlmClientProtocol = ByokLlmClient(),
        voiceRecorder: (any VoiceRecorderProtocol)? = nil,
        speechInput: any SpeechInputProtocol = OnDeviceSpeechInput(),
        runRecovery: Bool = true
    ) throws {
        self.paths = paths
        let db = try SqliteDatabase(path: paths.dbURL.path, devicePrefix: devicePrefix, clock: clock)
        self.db = db

        let mediaBlobs = try LocalBlobStore(rootURL: paths.mediaDirURL)
        let sessionSnapshots = try LocalBlobStore(rootURL: paths.sessionSnapshotsDirURL)
        let sessionFiles = try SessionFilesManager(
            db: db,
            sessionRootURL: paths.sessionRootURL,
            snapshots: sessionSnapshots,
            maxBlobBytes: maxBlobBytes
        )
        let syncBlobs = RoutedSyncBlobStore(
            mediaBlobs: mediaBlobs,
            sessionSnapshots: sessionSnapshots,
            sessionFiles: sessionFiles
        )

        self.mediaBlobs = mediaBlobs
        self.sessionSnapshots = sessionSnapshots
        self.sessionFiles = sessionFiles
        self.syncBlobs = syncBlobs

        let mediaAdapter = MediaSyncAdapter()
        let chatAdapter = ChatSessionSyncAdapter(maxBlobBytes: maxBlobBytes)
        let customTypeAdapter = CustomRecordTypeSyncAdapter()
        let adapters: [any SqliteSyncTableAdapterProtocol] = [
            DiarySyncAdapter(),
            DiaryConflictSyncAdapter(),
            MoodEntrySyncAdapter(),
            MoodWordSyncAdapter(),
            MoodFactorSyncAdapter(),
            CoreValueSyncAdapter(),
            ValueScenarioSyncAdapter(),
            ValueFilamentSyncAdapter(),
            CommitmentSyncAdapter(),
            customTypeAdapter,
            CustomRecordSyncAdapter(),
            TimeBlockSyncAdapter(),
            HabitSyncAdapter(),
            WindowActivitySyncAdapter(),
            ActivityCategorySyncAdapter(),
            mediaAdapter,
            ActivityLabelSyncAdapter(),
            chatAdapter,
            AgentDocuments(db: db),
        ]

        let resolvedRole: SyncRole = localSyncRole ?? (devicePrefix == "win" ? .windowsPrimary : .mobileClient)
        let syncOutbox = SyncPublishOutboxStore(db: db)
        let syncCoordinator = SyncCoordinator(clock: clock, s3Enabled: false)
        let s3StateStore = SqliteS3StateStore(db: db)
        let s3Staging = try LocalS3FileStaging(dataDirURL: paths.rootURL)
        let resolvedS3KeyStore: any S3KeyStorePort
        if let provided = s3KeyStore {
            resolvedS3KeyStore = provided
        } else {
            resolvedS3KeyStore = try LocalFileS3KeyStore(
                rootURL: paths.rootURL.appendingPathComponent(".s3-keys", isDirectory: true)
            )
        }
        let resolvedPreMergeVerifier = s3PreMergeVerifier ?? FailClosedPreMergeBackupVerifier(
            backupRootURL: paths.rootURL.appendingPathComponent("pre_merge_backups", isDirectory: true)
        )
        let s3Crypto = S3CryptoAdapter()

        let syncStore = try SqliteSyncStore(
            db: db,
            blobs: syncBlobs,
            adapters: adapters,
            blobProviders: [mediaAdapter, chatAdapter],
            acceptedCreationRegistries: [customTypeAdapter],
            postHooks: [sessionFiles],
            outboxStore: syncOutbox,
            localRole: resolvedRole
        )
        let s3EngineBackend = SqliteS3EngineBackend(
            db: db,
            syncStore: syncStore,
            stateStore: s3StateStore,
            outboxStore: syncOutbox
        )

        // Late-bind Phase 3 cross-module protections without introducing cyclic imports.
        sessionFiles.setSnapshotPinChecker { txDb, sha in
            try s3StateStore.isSnapshotUploadPinnedInTx(db: txDb, sha256: sha)
        }
        syncStore.setOutboxDestinationsProvider {
            s3StateStore.activeOutboxDestinations()
        }
        syncStore.setOnMutatedInTx { txDb, reason in
            try s3StateStore.onSyncMutationInTx(db: txDb, reason: reason)
        }
        db.registerBeforeCommitSyncSeqHook { txDb, prevSeq, lastSeq in
            try syncStore.recordLocalSyncSeqOutboxInTx(db: txDb, prevSeq: prevSeq, lastSeq: lastSeq)
            try s3StateStore.onLocalSyncSeqCommittedInTx(db: txDb, prevSeq: prevSeq, lastSeq: lastSeq)
        }

        if let s3State = try s3StateStore.getState(),
           s3State.initState == .ready,
           !s3State.readOnlyRestoreOnly,
           s3State.remoteHaltReason == nil
        {
            syncCoordinator.setS3EnabledImmediate(true)
        }

        self.syncOutbox = syncOutbox
        self.syncCoordinator = syncCoordinator
        self.syncStore = syncStore
        self.syncEngine = SyncEngine(
            store: syncStore,
            maxBlobBytes: maxBlobBytes,
            blobChunkBytes: blobChunkBytes,
            maxClockSkewSeconds: maxClockSkewSeconds,
            pullPageMaxBytes: pullPageMaxBytes,
            pushBatchMaxBytes: pushBatchMaxBytes,
            maxPullPagesPerRound: maxPullPagesPerRound,
            maxPushPagesPerRound: maxPushPagesPerRound,
            hardPayloadLimitBytes: hardPayloadLimitBytes,
            localRole: resolvedRole,
            coordinator: syncCoordinator
        )
        self.deviceIdentity = DeviceIdentityStore(
            db: db,
            localPlatform: devicePrefix == "win" ? .windows : .ios,
            defaultDeviceName: defaultDeviceName
        )
        self.s3StateStore = s3StateStore
        self.s3Staging = s3Staging
        self.s3EngineBackend = s3EngineBackend
        self.s3KeyStore = resolvedS3KeyStore
        self.s3PreMergeVerifier = resolvedPreMergeVerifier
        self.s3Crypto = s3Crypto

        self.diary = DiaryService(db: db)
        let media = MediaService(db: db, blobs: mediaBlobs)
        self.media = media
        self.mood = MoodService(db: db)
        self.values = ValuesService(db: db)
        self.commitments = CommitmentService(db: db)
        self.records = RecordsService(db: db)
        self.activity = ActivityQueryService(db: db)
        self.habits = HabitService(db: db)
        self.timeBlocks = TimeBlockService(db: db)
        let agentTools = AgentTools(db: db, diary: diary, mood: mood, records: records,
                                    activity: activity, values: values, commitments: commitments)
        self.agentTools = agentTools
        self.chat = ChatService(db: db, files: sessionFiles, images: ChatImageStorage(media: media), provider: agentTools)
        self.report = ReportService(db: db)
        self.homeLayout = HomeLayoutStore(db: db)

        self.credentialStore = credentialStore
        self.llmKeyStore = llmKeyStore
        self.providerImporter = ProviderImporter(credentials: credentialStore, vault: llmKeyStore,
                                                localId: db.instanceId, clock: clock)
        self.llmClient = llmClient
        self.voiceRecorder = voiceRecorder ?? AudioVoiceRecorder(tempDirURL: paths.voiceTempDirURL)
        self.speechInput = speechInput

        // Phase 1 startup backfill: capture any pre-upgrade locally created iOS types
        // before SyncEngine starts.
        if resolvedRole == .mobileClient {
            _ = try backfillMobileTypeCreations(db: db)
        }

        if runRecovery {
            sessionFiles.recover()
            _ = try syncStore.drainDeferredRows()
        }
    }

    public static func makeDefaultProduction(defaultDeviceName: String? = nil) throws -> AppContainer {
        let paths = try LifePrismDataPaths.defaultApplicationSupport()
        return try AppContainer(
            paths: paths,
            devicePrefix: "ios",
            defaultDeviceName: defaultDeviceName,
            localSyncRole: .mobileClient
        )
    }

    public func buildObjectSyncEngine(
        store: any ObjectStorePort,
        crypto: (any SyncCryptoPort)? = nil,
        activeChatRunCount: (@Sendable () -> Int)? = nil,
        segmentSoftBudgetBytes: Int = S3WalConstants.segmentSoftBudgetBytes
    ) -> ObjectSyncEngine {
        let reconciler = AppSideEffectReconciler(
            db: db,
            sessionFiles: sessionFiles,
            activeChatRunCount: activeChatRunCount
        )
        let devProfile = AppS3DeviceProfileAdapter(deviceIdentity: deviceIdentity)
        return ObjectSyncEngine(
            backend: s3EngineBackend,
            store: store,
            crypto: crypto ?? s3Crypto,
            coordinator: syncCoordinator,
            keyStore: s3KeyStore,
            staging: s3Staging,
            partitionBlobs: syncBlobs,
            reconciler: reconciler,
            deviceProfile: devProfile,
            clock: db.clock,
            preMergeVerifier: s3PreMergeVerifier,
            segmentSoftBudgetBytes: segmentSoftBudgetBytes
        )
    }

    public func close() {
        db.close()
    }
}

private final class AppSideEffectReconciler: RuntimeSideEffectReconcilerPort, @unchecked Sendable {
    private let db: SqliteDatabase
    private let sessionFiles: SessionFilesManager
    private let activeChatRunCount: (@Sendable () -> Int)?

    init(
        db: SqliteDatabase,
        sessionFiles: SessionFilesManager,
        activeChatRunCount: (@Sendable () -> Int)?
    ) {
        self.db = db
        self.sessionFiles = sessionFiles
        self.activeChatRunCount = activeChatRunCount
    }

    func countRunningSessions() -> Int {
        let dbRunning = (try? sessionFiles.countRunningSessions()) ?? 0
        let liveRunning = activeChatRunCount?() ?? 0
        return max(dbRunning, liveRunning)
    }

    func reconcileOnline() -> SideEffectReconcileReport {
        let res = sessionFiles.reconcilePendingInstallsOnline(activeChatRunCount: activeChatRunCount)
        let status: SideEffectReconcileStatus
        if res.failed > 0 {
            status = .failed
        } else if res.deferred > 0 {
            status = .deferred
        } else {
            status = .completed
        }
        return SideEffectReconcileReport(
            status: status,
            remainingCount: res.deferred + res.failed,
            deferredCount: res.deferred,
            failedCount: res.failed,
            runningSessionsCount: res.runningCount
        )
    }

    func runPostSyncHooks(changedKeysByTable: [String: Set<String>]) throws -> Bool {
        try sessionFiles.onSyncApplied(db: db, changedKeysByTable: changedKeysByTable)
    }
}

private final class AppS3DeviceProfileAdapter: S3DeviceProfilePort, @unchecked Sendable {
    private let deviceIdentity: DeviceIdentityStore

    init(deviceIdentity: DeviceIdentityStore) {
        self.deviceIdentity = deviceIdentity
    }

    func getLocalDeviceName() throws -> String {
        try deviceIdentity.getLocalProfile().deviceName
    }

    func recordS3DeviceName(vaultId: String, instanceId: String, deviceName: String, role: SyncRole) throws {
        _ = try deviceIdentity.recordS3DeviceName(
            vaultId: vaultId,
            instanceId: instanceId,
            deviceName: deviceName,
            role: role
        )
    }
}
