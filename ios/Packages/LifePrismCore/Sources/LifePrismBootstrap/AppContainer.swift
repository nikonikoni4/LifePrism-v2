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
    public let syncStore: SqliteSyncStore
    public let syncEngine: SyncEngine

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
        clock: any SyncClock = SystemSyncClock(),
        maxBlobBytes: Int64 = SyncProtocolConstants.defaultMaxBlobBytes,
        blobChunkBytes: Int = SyncProtocolConstants.defaultBlobChunkBytes,
        maxClockSkewSeconds: Int64? = SyncProtocolConstants.defaultMaxClockSkewSeconds,
        pullPageMaxBytes: Int = SyncProtocolConstants.defaultChangesPageBytes,
        pushBatchMaxBytes: Int = SyncProtocolConstants.defaultPushBatchMaxBytes,
        maxPullPagesPerRound: Int = SyncProtocolConstants.maxPullPagesPerRound,
        maxPushPagesPerRound: Int = SyncProtocolConstants.maxPushPagesPerRound,
        hardPayloadLimitBytes: Int = SyncProtocolConstants.maxChangesPayloadBytes,
        credentialStore: any CredentialStoreProtocol = KeychainCredentialStore(),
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
            CustomRecordTypeSyncAdapter(),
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

        let syncStore = try SqliteSyncStore(
            db: db,
            blobs: syncBlobs,
            adapters: adapters,
            blobProviders: [mediaAdapter, chatAdapter],
            postHooks: [sessionFiles]
        )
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
            hardPayloadLimitBytes: hardPayloadLimitBytes
        )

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

        if runRecovery {
            sessionFiles.recover()
        }
    }

    public static func makeDefaultProduction() throws -> AppContainer {
        let paths = try LifePrismDataPaths.defaultApplicationSupport()
        return try AppContainer(paths: paths, devicePrefix: "ios")
    }

    public func close() {
        db.close()
    }
}
