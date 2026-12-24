import ActivityContext
import ChatContext
import CoreFoundation
import DiaryContext
import Foundation
import LifePrismInfra
import LifePrismShared
import MoodContext
import RecordsContext
import ValuesContext

typealias Arguments = [String: Any]

enum ToolFailure: String, Error {
    case invalid = "请检查参数、时间范围和字段，修改不能回退为新增。"
    case denied = "未授权访问或目标只读，请勿绕过权限。"
    case conflict = "记录或类型已变化，或引用来自另一台设备。请在本机重新查询并核对，不要覆盖。"
    case tooLong = "结果过长，请减少 limit 或缩小范围。"
    case diary = "只能更正唯一匹配的局部原文，不能替换整篇日记。"
}

func toolJSON(_ object: Arguments) throws -> String {
    let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    return String(decoding: bytes, as: UTF8.self)
}

func object(_ bytes: Data) throws -> Arguments {
    guard let args = try JSONSerialization.jsonObject(with: bytes) as? Arguments else { throw ToolFailure.invalid }
    return args
}

extension Dictionary where Key == String, Value == Any {
    func string(_ key: String, _ fallback: String = "") -> String { self[key] as? String ?? fallback }
    func int(_ key: String, _ fallback: Int = 0) -> Int { self[key] as? Int ?? fallback }
}

// Validate the subset emitted by the record tools even when a provider ignores its schema.
private func matches(_ value: Any, _ schema: Arguments) -> Bool {
    if let options = schema["anyOf"] as? [Arguments] { return options.contains { matches(value, $0) } }
    if let choices = schema["enum"] as? [String] { return choices.contains(value as? String ?? "") }
    switch schema.string("type") {
    case "object":
        guard let item = value as? Arguments else { return false }
        let properties = schema["properties"] as? [String: Arguments] ?? [:]
        for key in schema["required"] as? [String] ?? [] where item[key] == nil { return false }
        for (key, field) in item {
            guard let rule = properties[key] ?? schema["additionalProperties"] as? Arguments,
                  matches(field, rule) else { return false }
        }
        return true
    case "string":
        guard let text = value as? String, !text.utf8.contains(0),
              text.unicodeScalars.count >= schema.int("minLength"),
              text.unicodeScalars.count <= schema.int("maxLength", Int.max) else { return false }
        if let pattern = schema["pattern"] as? String {
            return text.range(of: pattern, options: .regularExpression) != nil
        }
        return true
    case "integer", "number":
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= Double(schema.int("minimum", Int.min)),
              number.doubleValue <= Double(schema.int("maximum", Int.max)) else { return false }
        return schema.string("type") == "number" || value is Int
    case "boolean":
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    case "array":
        guard let items = value as? [Any], let rule = schema["items"] as? Arguments,
              items.count >= schema.int("minItems"), items.count <= schema.int("maxItems", Int.max) else { return false }
        return items.allSatisfy { matches($0, rule) }
    default: return false
    }
}

public enum AgentAccess: Int, Codable, Sendable, CaseIterable {
    case off, read, confirm, direct
}

public final class AgentTools: ChatToolProvider, @unchecked Sendable {
    public static let defaults: [String: AgentAccess] = [
        "diary": .direct, "mood": .direct, "custom": .direct, "activity": .read, "values": .read, "agents": .direct,
    ]
    static let sources = ["diary", "mood", "custom", "activity", "values"]
    static let options = ["record_types": "custom", "mood_options": "mood", "activity_categories": "activity"]
    let db: SqliteDatabase
    public let documents: AgentDocuments
    let diary: DiaryService
    let mood: MoodService
    let records: RecordsService
    let activity: ActivityQueryService
    let values: ValuesService
    let commitments: CommitmentService

    init(db: SqliteDatabase, diary: DiaryService, mood: MoodService, records: RecordsService,
         activity: ActivityQueryService, values: ValuesService, commitments: CommitmentService) {
        self.db = db
        self.documents = AgentDocuments(db: db)
        self.diary = diary
        self.mood = mood
        self.records = records
        self.activity = activity
        self.values = values
        self.commitments = commitments
    }

    public func access() throws -> [String: AgentAccess] {
        guard let raw = try db.getMeta("chat.access") else { return Self.defaults }
        return (try? JSONDecoder().decode([String: AgentAccess].self, from: Data(raw.utf8))) ?? [:]
    }

    public func setAccess(_ modes: [String: AgentAccess]) throws {
        guard Set(modes.keys) == Set(Self.defaults.keys),
              ["activity", "values"].allSatisfy({ (modes[$0] ?? .off).rawValue <= AgentAccess.read.rawValue })
        else { throw ToolFailure.invalid }
        try db.setMeta("chat.access", value: String(decoding: try JSONEncoder().encode(modes), as: UTF8.self))
    }

    /// The settings form saves shared instructions and device-only permissions together.
    @discardableResult
    public func saveSettings(text: String, expectedRevision: Int64, access: [String: AgentAccess]) throws -> AgentDocument {
        try db.inTransaction {
            let document = try documents.save(text, expected: expectedRevision)
            try setAccess(access)
            return document
        }
    }

    func recheck(_ initial: [String: AgentAccess]) throws -> [String: AgentAccess] {
        let current = try access()
        return initial.merging(current) { $0.rawValue < $1.rawValue ? $0 : $1 }
            .filter { initial[$0.key] != nil && current[$0.key] != nil && $0.value != .off }
    }

    public func reminder(session: String) throws -> String {
        guard (try access()["agents"] ?? .off) != .off else { return "" }
        return try documents.current().text
    }

    public func recentDecisions(session: String) throws -> String {
        try db.queryAll("""
            SELECT a.id,a.status FROM chat_tool_actions a
            JOIN chat_turns t ON a.session_id=t.session_id AND a.run_id=t.current_run
            WHERE a.session_id=? AND a.status IN ('saved','cancelled','conflict')
            ORDER BY a.rowid DESC LIMIT 5
            """, params: [.text(session)]) { $0.text(0) + " " + $0.text(1) }.joined(separator: "\n")
    }

    public func tools(session: String, run: String) throws -> [ChatTool] {
        let initial = try access()
        let context = ToolContext(session: session, run: run, initial: initial, revision: try documents.current().revision)
        let allowed = Self.sources.filter { (initial[$0] ?? .off) != .off }
        let kinds = Self.options.keys.filter { allowed.contains(Self.options[$0] ?? "") }.sorted()
        let operations = try RecordOperation.allCases.compactMap { op -> ChatTool? in
            let spec = op.spec
            guard !allowed.isEmpty, spec.source.isEmpty || allowed.contains(spec.source),
                  op != .list_options || !kinds.isEmpty else { return nil }
            let write = op.rawValue.hasPrefix("write_")
            if write && (initial[spec.source] ?? .off).rawValue < AgentAccess.confirm.rawValue { return nil }
            var schema = try object(spec.schema)
            if var fields = schema["properties"] as? [String: Arguments] {
                if op == .list_options { fields["kind"]?["enum"] = kinds }
                if op == .search_records { fields["sources"]?["items"] = ["type": "string", "enum": allowed] }
                schema["properties"] = fields
            }
            let definition = LlmTool(name: op.rawValue, description: spec.description,
                                     schema: try JSONSerialization.data(withJSONObject: schema))
            return ChatTool(definition, promptFiles: spec.prompts) { [self] call in
                try invoke(call, definition: definition, context: context, source: spec.source, write: write)
            }
        }
        return try operations + documentTools(context)
    }

    struct ToolContext: Sendable {
        let session: String
        let run: String
        let initial: [String: AgentAccess]
        let revision: Int64
    }

    func invoke(_ call: LlmToolCall, definition: LlmTool, context: ToolContext, source: String, write: Bool) throws -> String {
        do {
            guard call.name == definition.name, call.arguments.utf8.count <= 1_048_576 else { throw ToolFailure.invalid }
            let args = try object(Data(call.arguments.utf8))
            guard matches(args, try object(definition.schema)) else { throw ToolFailure.invalid }
            return try db.inTransaction {
                try Task.checkCancellation()
                let modes = try recheck(context.initial)
                guard source.isEmpty || modes[source] != nil else { throw ToolFailure.denied }
                if write {
                    return try performWrite(call.name, args, source: source, context: context, mode: modes[source] ?? .off)
                }
                if source == "agents" {
                    let doc = try documents.current()
                    return try toolJSON(["path": "AGENTS.md", "content": doc.text])
                }
                let result = try query(call.name, args, access: modes)
                let text = try toolJSON(result)
                guard text.unicodeScalars.count <= 48000 else { throw ToolFailure.tooLong }
                return text
            }
        } catch is CancellationError { throw CancellationError() }
        catch {
            return try toolJSON(["status": "error", "error": ((error as? ToolFailure) ?? .invalid).rawValue])
        }
    }

    func ref(_ kind: String, _ id: String, _ version: Any) -> String {
        let body = kind + ":" + id
        return body + ":" + sha256Hex("\(db.instanceId)/\(body)/\(version)").prefix(16)
    }

    func key(_ token: String, kind: String) throws -> String {
        guard token.hasPrefix(kind + ":"), let end = token.lastIndex(of: ":"),
              token.distance(from: token.startIndex, to: end) > kind.count + 1 else { throw ToolFailure.invalid }
        return String(token[..<end].dropFirst(kind.count + 1))
    }
}
