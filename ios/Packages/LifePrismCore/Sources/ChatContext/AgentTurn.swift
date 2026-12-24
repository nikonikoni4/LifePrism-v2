import AgentPrompts
import Foundation
import LifePrismShared

public struct ChatTool: ToolPromptSource, Sendable {
    public let definition: LlmTool
    public let promptFiles: [String]
    public let execute: @Sendable (LlmToolCall) throws -> String

    public init(_ definition: LlmTool, promptFiles: [String],
                execute: @escaping @Sendable (LlmToolCall) throws -> String) {
        self.definition = definition
        self.promptFiles = promptFiles
        self.execute = execute
    }
}

public protocol ChatToolProvider: Sendable {
    func tools(session: String, run: String) throws -> [ChatTool]
    func reminder(session: String) throws -> String
    func recentDecisions(session: String) throws -> String
}

struct AgentTurn {
    let tools: [ChatTool]
    let config: LlmProviderConfig
    let client: any LlmClientProtocol
    var messages: [LlmMessage]
    var exchanges = [ToolExchange]()
    private(set) var usage = LlmUsage()

    private mutating func add(_ value: LlmUsage) {
        func total(_ a: Int64?, _ b: Int64?) -> Int64? {
            guard let b, b >= 0, (a ?? 0) <= Int64.max - b else { return a }
            return (a ?? 0) + b
        }
        usage = LlmUsage(inputTokens: total(usage.inputTokens, value.inputTokens),
                         outputTokens: total(usage.outputTokens, value.outputTokens))
    }

    mutating func run(onDelta: @escaping @Sendable (String) async -> Void,
                      reset: @Sendable () async -> Void, validate: () throws -> Void,
                      execute: (ChatTool, LlmToolCall) throws -> String) async throws -> String {
        let limit = 20
        var ids = Set<String>()
        let incomplete = SyncCoreError.network(statusCode: nil, code: "INCOMPLETE_LLM_RESPONSE", detail: "回复中断，请重试。")
        for step in 1...limit {
            try Task.checkCancellation()
            try validate()
            let stream = client.streamCompletion(config: config, messages: messages, tools: tools.map(\.definition))
            var next: LlmMessage?
            for try await event in stream {
                try Task.checkCancellation()
                switch event {
                case .delta(let text): await onDelta(text)
                case .completed(let answer, let value):
                    add(value)
                    return answer
                case .toolCalls(let text, let calls, let reasoning, let value):
                    guard !calls.isEmpty, calls.count <= 64, !tools.isEmpty,
                          calls.allSatisfy({ !$0.id.isEmpty && ids.insert($0.id).inserted }) else { throw incomplete }
                    add(value)
                    next = LlmMessage(role: "assistant", content: text, toolCalls: calls, reasoning: reasoning)
                }
                if next != nil { break }
            }
            guard let next, let calls = next.toolCalls else { throw incomplete }
            await reset()
            guard step < limit else { break }
            var results = [LlmMessage]()
            for call in calls {
                try Task.checkCancellation()
                let output: String
                if let tool = tools.first(where: { $0.definition.name == call.name }) {
                    output = try execute(tool, call)
                } else {
                    output = #"{"status":"error","error":"本轮未开放此工具"}"#
                }
                results.append(LlmMessage(role: "tool", content: output, toolCallID: call.id))
            }
            exchanges.append(ToolExchange(assistant: next, results: results))
            messages.append(next)
            messages += results
        }
        throw SyncCoreError.validation(code: "TOOL_STEP_LIMIT", detail: "工具调用已达上限，请缩小范围后再试。")
    }
}
