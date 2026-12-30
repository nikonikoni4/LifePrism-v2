import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Clock Port

public protocol SyncClock: Sendable {
    func nowUtcMicros() -> Int64
}

public struct SystemSyncClock: SyncClock {
    public init() {}

    public func nowUtcMicros() -> Int64 {
        var ts = timespec()
        clock_gettime(CLOCK_REALTIME, &ts)
        return Int64(ts.tv_sec) * 1_000_000 + Int64(ts.tv_nsec) / 1_000
    }
}

// MARK: - Sync Outcomes & Blob Storage Port

public struct TableApplyOutcome: Sendable, Equatable {
    public let mutated: Int
    public let generatedLocalMerges: Int
    public let changedKeysByTable: [String: Set<String>]

    public init(
        mutated: Int = 0,
        generatedLocalMerges: Int = 0,
        changedKeysByTable: [String: Set<String>] = [:]
    ) {
        self.mutated = mutated
        self.generatedLocalMerges = generatedLocalMerges
        self.changedKeysByTable = changedKeysByTable
    }
}

public struct BatchApplyResult: Sendable, Equatable {
    public let mutated: Int
    public let generatedLocalMerges: Int
    public let localSyncSeq: Int64
    public let deferredCount: Int
    public let quarantinedCount: Int
    public let changedKeysByTable: [String: Set<String>]

    public init(
        mutated: Int,
        generatedLocalMerges: Int,
        localSyncSeq: Int64,
        deferredCount: Int = 0,
        quarantinedCount: Int = 0,
        changedKeysByTable: [String: Set<String>] = [:]
    ) {
        self.mutated = mutated
        self.generatedLocalMerges = generatedLocalMerges
        self.localSyncSeq = localSyncSeq
        self.deferredCount = deferredCount
        self.quarantinedCount = quarantinedCount
        self.changedKeysByTable = changedKeysByTable
    }
}

public protocol SyncBlobStoreProtocol: Sendable {
    func blobURL(for sha256: String) throws -> URL
    func has(_ sha256: String) throws -> Bool
    func hasVerified(_ sha256: String, expectedSize: Int64?) throws -> Bool
    func statSize(_ sha256: String) throws -> Int64?
    func missingFrom(_ hashes: [String]) throws -> [String]
    func putBytes(_ data: Data) throws -> (sha256: String, sizeBytes: Int64)
    func readBytes(_ sha256: String) throws -> Data?
    func readChunk(_ sha256: String, offset: Int64, length: Int) throws -> Data?
    func partialSize(_ sha256: String) throws -> Int64
    func writeChunk(_ sha256: String, offset: Int64, data: Data, expectedTotalSize: Int64) throws -> Int64
    func finalizePartial(_ sha256: String, expectedTotalSize: Int64) throws -> String
    func abortPartial(_ sha256: String) throws
}

public extension SyncBlobStoreProtocol {
    func hasVerified(_ sha256: String) throws -> Bool {
        try hasVerified(sha256, expectedSize: nil)
    }
}

// MARK: - Voice Recording (media files, separate from chat dictation)

public struct VoiceRecordingResult: Sendable, Equatable {
    public let fileURL: URL
    public let durationSeconds: TimeInterval

    public init(fileURL: URL, durationSeconds: TimeInterval) {
        self.fileURL = fileURL
        self.durationSeconds = durationSeconds
    }
}

public protocol VoiceRecorderProtocol: Sendable {
    /// Request mic permission and start recording to a temporary audio file.
    /// `onLevel` emits normalized RMS amplitude in `0.0 ... 1.0` for live waveform animation.
    func startRecording(onLevel: @escaping @Sendable (Float) -> Void) async throws
    /// Stop and return the recorded audio file (caller may discard or archive it).
    func stopRecording() async throws -> VoiceRecordingResult?
    /// Abort recording and delete the temporary audio file immediately.
    func cancelRecording() async
}

// MARK: - On-device dictation (no audio files, provider credentials or chat dependencies)

public enum SpeechInputEvent: Sendable, Equatable {
    case level(Float)
    case preview(String)
    case finalText(String)
}

public enum SpeechInputError: Error, LocalizedError, Sendable, Equatable {
    case microphoneDenied, speechDenied, unavailable, interrupted, noSpeech, timeout

    public var errorDescription: String? {
        switch self {
        case .microphoneDenied: return "请在系统设置中允许 LifePrism 使用麦克风。"
        case .speechDenied: return "请在系统设置中允许 LifePrism 使用语音识别。"
        case .unavailable: return "当前语言的本机识别不可用，请使用键盘输入。"
        case .interrupted: return "语音输入已中断，请重试。"
        case .noSpeech: return "没有识别到文字，请重新说一次。"
        case .timeout: return "识别超时，请重试。"
        }
    }
}

public protocol SpeechInputProtocol: Sendable {
    /// The caller owns the ID, so lifting a finger while permission is pending can still cancel capture.
    func begin(id: UUID, language: String) async throws -> AsyncThrowingStream<SpeechInputEvent, Error>
    func finish(id: UUID) async
    func cancel(id: UUID) async
}

// MARK: - BYOK Direct LLM Client Port (Keys Never Synced)

public enum LlmProviderKind: String, Sendable, Codable, Equatable, CaseIterable {
    case openAICompatible = "openai_compatible"
    case anthropic = "anthropic"
}

public struct LlmProviderConfig: Sendable, Codable, Equatable {
    public let providerKind: LlmProviderKind
    public let baseURL: String
    public let model: String
    public let apiKey: String
    public let systemPrompt: String

    public init(
        providerKind: LlmProviderKind = .openAICompatible,
        baseURL: String,
        model: String,
        apiKey: String,
        systemPrompt: String = ""
    ) {
        self.providerKind = providerKind
        self.baseURL = baseURL
        self.model = model
        self.apiKey = apiKey
        self.systemPrompt = systemPrompt
    }
}

public struct LlmToolCall: Sendable, Codable, Equatable {
    public let id: String
    public let name: String
    public let arguments: String

    public init(id: String, name: String, arguments: String) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }
}

public struct LlmTool: Sendable, Equatable {
    public let name: String
    public let description: String
    public let schema: Data

    public init(name: String, description: String, schema: Data) {
        self.name = name
        self.description = description
        self.schema = schema
    }
}

public struct LlmMessage: Sendable, Codable, Equatable {
    public let role: String
    public let content: String

    /// Only used in memory when constructing the provider request.
    public let images: [Data]

    public let toolCalls: [LlmToolCall]?
    public let toolCallID: String?
    public let reasoning: String?

    private enum CodingKeys: String, CodingKey { case role, content, toolCalls, toolCallID }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(role: try fields.decode(String.self, forKey: .role),
                  content: try fields.decode(String.self, forKey: .content),
                  toolCalls: try fields.decodeIfPresent([LlmToolCall].self, forKey: .toolCalls),
                  toolCallID: try fields.decodeIfPresent(String.self, forKey: .toolCallID))
    }

    public init(role: String, content: String, images: [Data] = [],
                toolCalls: [LlmToolCall]? = nil, toolCallID: String? = nil, reasoning: String? = nil) {
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.reasoning = reasoning
        self.images = images
        self.role = role
        self.content = content
    }
}

public struct LlmUsage: Sendable, Codable, Equatable {
    public let inputTokens: Int64?
    public let outputTokens: Int64?

    public init(inputTokens: Int64? = nil, outputTokens: Int64? = nil) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }
}

public enum LlmStreamEvent: Sendable, Equatable {
    case delta(String)
    case toolCalls(text: String, calls: [LlmToolCall], reasoning: String?, usage: LlmUsage)
    case completed(fullText: String, usage: LlmUsage)
}

public protocol LlmClientProtocol: Sendable {
    func streamCompletion(config: LlmProviderConfig, messages: [LlmMessage], tools: [LlmTool])
        -> AsyncThrowingStream<LlmStreamEvent, Error>
    func streamCompletion(
        config: LlmProviderConfig,
        messages: [LlmMessage]
    ) -> AsyncThrowingStream<LlmStreamEvent, Error>
}

public extension LlmClientProtocol {
    func streamCompletion(config: LlmProviderConfig, messages: [LlmMessage], tools: [LlmTool])
        -> AsyncThrowingStream<LlmStreamEvent, Error> {
        streamCompletion(config: config, messages: messages)
    }
}
