import Foundation

public struct RenderedPrompt: Sendable {
    public let systemIDs: [String]
    public let system: String
    public let reminder: String
    public let runtime: String
}

/// The bundle contains only trusted application templates. Document text and
/// device values are inserted literally and never interpreted as templates.
public struct PromptRegistry: Sendable {
    private enum Channel: String, Decodable, Sendable {
        case system, system_reminder, runtime
    }

    private struct Section: Decodable, Sendable {
        let id: String
        let type: Channel
        let order: Int
        let file: String?
        let source: String?
        let params: [String]?
        let requires_tools: Bool?
        let requires_any_tool: [String]?
        let when_present: String?
    }

    private struct Manifest: Decodable {
        let version: Int
        let sections: [Section]
    }

    private enum Invalid: Error {
        case registry, section(String), parameter(String)
    }

    private let templates: [(Section, String)]

    private static let bundled = Result {
        guard let root = Bundle.module.url(forResource: "prompts", withExtension: nil) else {
            throw Invalid.registry
        }
        return try PromptRegistry(root: root)
    }

    public static func load() throws -> PromptRegistry {
        try bundled.get()
    }

    public init(root: URL) throws {
        let data = try Data(contentsOf: root.appendingPathComponent("registry.json"))
        let registry = try JSONDecoder().decode(Manifest.self, from: data)
        guard registry.version == 1 else { throw Invalid.registry }
        let root = root.resolvingSymlinksInPath()
        var ids = Set<String>()
        var items = [(Section, String)]()
        for section in registry.sections.sorted(by: { $0.order < $1.order }) {
            guard ids.insert(section.id).inserted, (section.source == nil) != (section.file == nil) else {
                throw Invalid.section(section.id)
            }
            var body = ""
            if let file = section.file {
                let url = root.appendingPathComponent(file).standardizedFileURL.resolvingSymlinksInPath()
                guard url.path.hasPrefix(root.path + "/"), url.pathExtension == "md" else {
                    throw Invalid.section(section.id)
                }
                body = try String(contentsOf: url, encoding: .utf8)
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !body.isEmpty else { throw Invalid.section(section.id) }
            } else if section.source != "agents_md" && section.source != "model_prompt" {
                throw Invalid.section(section.id)
            }
            var keys = Set<String>()
            let rest = try Self.replace(body) { key in
                keys.insert(key)
                return ""
            }
            guard keys == Set(section.params ?? []), !rest.contains("{{"), !rest.contains("}}") else {
                throw Invalid.section(section.id)
            }
            items.append((section, body))
        }
        templates = items
    }

    private static func replace(_ body: String, value: (String) throws -> String) throws -> String {
        let token = try NSRegularExpression(pattern: #"\{\{([a-z][a-z0-9_]*)\}\}"#)
        let text = body as NSString
        var result = ""
        var cursor = 0
        for match in token.matches(in: body, range: NSRange(location: 0, length: text.length)) {
            result += text.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += (try value(text.substring(with: match.range(at: 1))))
            cursor = NSMaxRange(match.range)
        }
        return result + text.substring(from: cursor)
    }

    public func render(tools: Set<String>, values: [String: String]) throws -> RenderedPrompt {
        var ids = [String]()
        var system = [String]()
        var reminders = [String]()
        var runtime = [String]()
        for (section, body) in templates {
            if let needsTools = section.requires_tools, needsTools != (!tools.isEmpty) { continue }
            if let any = section.requires_any_tool, !any.isEmpty, tools.isDisjoint(with: any) { continue }
            if let key = section.when_present,
               (values[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            let text: String
            if let source = section.source {
                text = (values[source] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty { continue }
            } else {
                text = try Self.replace(body) { key in
                    guard let value = values[key] else { throw Invalid.parameter(key) }
                    return value
                }
            }
            switch section.type {
            case .system:
                ids.append(section.id)
                system.append(text)
            case .system_reminder: reminders.append(text)
            case .runtime: runtime.append(text)
            }
        }
        guard ids.contains("identity"), ids.contains("safety_guardrails") else { throw Invalid.registry }
        return RenderedPrompt(systemIDs: ids, system: system.joined(separator: "\n"),
                              reminder: reminders.joined(separator: "\n"), runtime: runtime.joined(separator: "\n"))
    }
}
