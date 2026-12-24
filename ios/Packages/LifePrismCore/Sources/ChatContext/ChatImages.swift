import Foundation
import LifePrismShared

/// Implemented by the composition root. Ownership is checked on every read.
public protocol ChatImageStore: Sendable {
    func save(_ data: Data, session: String, index: Int) throws -> String
    func load(_ id: String, session: String) throws -> Data?
    func removeAll(session: String) throws
}

public enum ChatImages {
    public static let limit = 4
    public static let byteLimit = 3 * 1024 * 1024

    public static func scope(_ config: LlmProviderConfig) -> String {
        let kind = config.providerKind == .anthropic ? "anthropic" : "openai"
        var base = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        return sha256Hex([kind, base, config.model].joined(separator: "\n"))
    }

    static func messages(history: [ChatTurnRecord], tools: [String: [LlmMessage]], scope: String, remaining: Int,
                         store: (any ChatImageStore)?) -> [LlmMessage] {
        var budget = remaining
        var selected = [Int64: [Data]]()
        for turn in history.suffix(12).reversed() where turn.state == "completed" && !turn.imageIds.isEmpty {
            guard turn.imageScope == scope, turn.imageIds.count <= budget, let store else { continue }
            let photos = turn.imageIds.compactMap { try? store.load($0, session: turn.sessionId) }
            guard photos.count == turn.imageIds.count else { continue }
            budget -= photos.count
            selected[turn.seq] = photos
        }
        var messages = [LlmMessage]()
        for turn in history where turn.state == "completed" {
            let photos = selected[turn.seq] ?? []
            guard let intermediate = tools[turn.currentRunId] else { continue }
            let omitted = photos.isEmpty && !turn.imageIds.isEmpty
            let text = userPrompt(turn.question, turn.reference) + (omitted ? "\n[本轮未附带这条历史消息的图片。]" : "")
            messages.append(LlmMessage(role: "user", content: text, images: photos))
            messages += intermediate
            messages.append(LlmMessage(role: "assistant", content: turn.answer))
        }
        return messages
    }
}
