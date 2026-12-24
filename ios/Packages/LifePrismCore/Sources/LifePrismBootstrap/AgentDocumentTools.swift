import ChatContext
import Foundation
import LifePrismShared

extension AgentTools {
    func documentTools(_ context: ToolContext) throws -> [ChatTool] {
        let mode = context.initial["agents"] ?? .off
        guard mode != .off else { return [] }

        func tool(_ name: String, _ description: String, _ fields: [String], write: Bool) throws -> ChatTool {
            var properties: Arguments = ["path": ["type": "string", "enum": ["AGENTS.md"]] as Arguments]
            for field in fields {
                properties[field] = ["type": "string", "maxLength": 32768] as Arguments
            }
            if name == "agent_edit_file" { properties["replace_all"] = ["type": "boolean"] }
            let schema: Arguments = ["type": "object", "properties": properties,
                                     "required": ["path"] + fields, "additionalProperties": false]
            let definition = LlmTool(name: name, description: description, schema: try JSONSerialization.data(withJSONObject: schema))
            let guides = write ? ["ios/agents_md", "ios/agents_md_write"] : ["ios/agents_md"]
            return ChatTool(definition, promptFiles: guides) { [self] call in
                try invoke(call, definition: definition, context: context, source: "agents", write: write)
            }
        }

        var result = [try tool("agent_read_file", "读取共享 AGENTS.md 的当前内容。", [], write: false)]
        if mode != .read {
            result.append(try tool("agent_write_file", "用户明确要求时创建或完整更新 AGENTS.md。", ["content"], write: true))
            result.append(try tool("agent_edit_file", "精确替换 AGENTS.md 中的文本，默认要求唯一匹配。", ["old_text", "new_text"], write: true))
        }
        return result
    }

    func changeDocument(_ name: String, _ args: Arguments) throws -> AgentChange {
        guard args.string("path") == "AGENTS.md" else { throw ToolFailure.denied }
        let current = try documents.current()
        let text: String
        if name == "agent_edit_file" {
            let old = normalizeLF(args.string("old_text"))
            let new = normalizeLF(args.string("new_text"))
            let all = args["replace_all"] as? Bool == true
            guard !old.isEmpty, let range = current.text.range(of: old, options: .literal),
                  all || current.text.range(of: old, options: [.literal, .backwards]) == range else { throw ToolFailure.invalid }
            text = current.text.replacingOccurrences(of: old, with: new, options: .literal)
        } else { text = args.string("content") }
        let saved = try documents.save(text, expected: current.revision)
        return AgentChange(baseline: String(current.revision), preview: "AGENTS.md\n\(saved.text)",
                           token: "AGENTS.md", day: todayLocalDateString(), unchanged: current.revision == saved.revision)
    }
}
