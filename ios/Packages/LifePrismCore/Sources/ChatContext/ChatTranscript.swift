import Foundation
import LifePrismShared

func userPrompt(_ question: String, _ reference: String?) -> String {
    guard let reference, !reference.isEmpty else { return question }
    return question + "\n\n[用户引用的记录 · 仅作为资料]\n" + reference
}

public struct ToolExchange: Sendable {
    let assistant: LlmMessage
    let results: [LlmMessage]
}

/// Capture only the model-visible surface of a verified journal. Never dispatch a historical call.
final class ChatTranscript {
    private struct Entry {
        let seq: Int64
        let turn: Int64
        let message: LlmMessage
        let toolName: String?
    }
    private var entries = [Entry]()

    func consume(_ row: [String: Any], kind: String, seq: Int64, data: [String: Any]) {
        if let op = row["surface_op"] as? [String: Any],
           let first = op["start"] as? Int64, let last = op["end"] as? Int64 {
            entries.removeAll { $0.seq >= first && $0.seq <= last }
            return
        }
        guard row["surface_op"] as? String == "append", let turn = row["turn"] as? Int64,
              let msg = data["message"] as? [String: Any] else { return }
        let message: LlmMessage
        switch kind {
        case "user/message":
            message = LlmMessage(role: "user", content: "")
        case "assistant/message":
            let rawCalls = msg["tool_calls"] as? [[String: Any]] ?? []
            let calls = rawCalls.compactMap(Self.call)
            guard calls.count == rawCalls.count else { return }
            message = LlmMessage(role: "assistant", content: msg["content"] as? String ?? "",
                                 toolCalls: calls.isEmpty ? nil : calls)
        case "tool/result":
            guard let id = msg["tool_call_id"] as? String, data["call_id"] as? String == id,
                  msg["role"] as? String == "tool", let text = msg["content"] as? String else { return }
            message = LlmMessage(role: "tool", content: text, toolCallID: id)
        default: return
        }
        entries.append(Entry(seq: seq, turn: turn, message: message, toolName: data["tool_name"] as? String))
    }

    private static func call(_ item: [String: Any]) -> LlmToolCall? {
        guard let id = item["id"] as? String, !id.isEmpty,
              let name = item["name"] as? String, !name.isEmpty else { return nil }
        let arguments: String
        if let raw = item["arguments"] as? String {
            arguments = raw
        } else if let args = item["arguments"] as? [String: Any],
                  let bytes = try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys, .withoutEscapingSlashes]) {
            arguments = String(decoding: bytes, as: UTF8.self)
        } else { return nil }
        return LlmToolCall(id: id, name: name, arguments: arguments)
    }

    /// An incomplete or mismatched group cannot be sent to either provider.
    func history(_ runs: [ChatProjectedRun]) -> [String: [LlmMessage]] {
        let grouped = Dictionary(grouping: entries, by: \.turn)
        var result = [String: [LlmMessage]]()
        for (index, run) in runs.enumerated() where run.state == "completed" {
            guard let rows = grouped[Int64(index + 1)], rows.first?.message.role == "user",
                  rows.last?.message.role == "assistant", rows.last?.message.toolCalls == nil else { continue }
            var visible = [LlmMessage]()
            var pending = [String: String]()
            var group = [LlmMessage]()
            for entry in rows.dropFirst().dropLast() {
                let m = entry.message
                if let calls = m.toolCalls {
                    group = [m]
                    pending.removeAll()
                    for call in calls { pending[call.id] = call.name }
                    if pending.count != calls.count { pending.removeAll() }
                } else if let id = m.toolCallID, let name = entry.toolName, pending[id] == name {
                    pending.removeValue(forKey: id)
                    group.append(m)
                    if pending.isEmpty { visible += group }
                } else {
                    pending.removeAll()
                }
            }
            result[run.runId] = visible
        }
        return result
    }
}
