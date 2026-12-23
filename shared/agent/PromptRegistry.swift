import Foundation

/// Implemented by the tools offered to the model for the current turn.
public protocol ToolPromptSource {
    var promptFiles: [String] { get }
}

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
    private let toolText: [String: String]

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
        // Only common and native resources can be referenced. No file names from
        // the user, model or session are used to read the file system.
        var guides = [String: String]()
        for scope in ["common", "ios"] {
            let directory = root.deletingLastPathComponent().appendingPathComponent(scope)
            if !FileManager.default.fileExists(atPath: directory.path) { continue }
            for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                where url.pathExtension == "md" {
                let key = scope + "/" + url.deletingPathExtension().lastPathComponent
                guides[key] = try String(contentsOf: url, encoding: .utf8)
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        toolText = guides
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

    public func render(tools: [any ToolPromptSource], values: [String: String]) throws -> RenderedPrompt {
        var system = [(id: String, order: Int, text: String)]()
        let policy = tools.isEmpty ? "common/text_only" : "common/tool_policy"
        var seen = Set<String>()
        let keys = [policy] + tools.flatMap { $0.promptFiles }
        for key in keys where seen.insert(key).inserted {
            guard let text = toolText[key], !text.isEmpty else { throw Invalid.section(key) }
            system.append((key, 10, text))
        }
        var reminders = [String]()
        var runtime = [String]()
        for (section, body) in templates {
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
                system.append((section.id, section.order, text))
            case .system_reminder: reminders.append(text)
            case .runtime: runtime.append(text)
            }
        }
        system.sort { $0.order < $1.order }
        let ids = system.map { $0.id }
        guard ids.contains("identity"), ids.contains("safety_guardrails") else { throw Invalid.registry }
        return RenderedPrompt(systemIDs: ids, system: system.map { $0.text }.joined(separator: "\n"),
                              reminder: reminders.joined(separator: "\n"), runtime: runtime.joined(separator: "\n"))
    }
}
