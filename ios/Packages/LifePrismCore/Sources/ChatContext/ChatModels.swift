import Foundation
import LifePrismShared

public struct ChatSessionSummary: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let traceId: String?
    public let installedSha: String?
    public let generation: Int64
    public let turnCount: Int
    public let lastQuestionPreview: String?
    public let lastUpdatedAt: String?

    public init(
        id: String,
        name: String,
        traceId: String?,
        installedSha: String?,
        generation: Int64,
        turnCount: Int,
        lastQuestionPreview: String?,
        lastUpdatedAt: String?
    ) {
        self.id = id
        self.name = name
        self.traceId = traceId
        self.installedSha = installedSha
        self.generation = generation
        self.turnCount = turnCount
        self.lastQuestionPreview = lastQuestionPreview
        self.lastUpdatedAt = lastUpdatedAt
    }
}

public struct ChatTurnRecord: Sendable, Equatable, Identifiable {
    public var id: Int64 { seq }
    public let seq: Int64
    public let sessionId: String
    public let createdAt: String
    public let question: String
    public let reference: String?
    public let currentRunId: String
    public let answer: String
    public let state: String
    public let error: String
    public let inputTokens: Int64?
    public let outputTokens: Int64?
    public let imageIds: [String]
    public let imageScope: String

    public init(
        seq: Int64,
        sessionId: String,
        createdAt: String,
        question: String,
        reference: String?,
        currentRunId: String,
        answer: String,
        state: String,
        error: String,
        inputTokens: Int64?,
        outputTokens: Int64?,
        imageIds: [String] = [],
        imageScope: String = ""
    ) {
        self.seq = seq
        self.sessionId = sessionId
        self.createdAt = createdAt
        self.question = question
        self.reference = reference
        self.currentRunId = currentRunId
        self.answer = answer
        self.state = state
        self.error = error
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.imageIds = imageIds
        self.imageScope = imageScope
    }
}
