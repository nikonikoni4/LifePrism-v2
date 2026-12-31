import Foundation

enum HelpSlot: Equatable {
    case intro
    case page(String)
    case setting(String)

    var key: String {
        switch self {
        case .intro: return "intro"
        case .page(let id): return "page:" + id
        case .setting(let id): return "setting:" + id
        }
    }

    var title: String {
        switch self {
        case .intro: return "功能介绍"
        case .page: return "本页帮助"
        case .setting: return "配置说明"
        }
    }
}

struct HelpTopic: Identifiable {
    struct Media {
        let url: URL
        let alt: String
    }

    let id: String
    let slots: [String]
    let title: String
    let category: String
    let text: String
    let order: Int
    let edition: Int
    let media: Media?

    private struct Manifest: Decodable {
        struct Asset: Decodable { let file, alt: String }
        let id, title, category: String
        let text: String?
        let slots: [String]
        let order, edition: Int?
        let platforms: [String]?
        let media: Asset?
    }

    init?(file: URL, resources: [String: URL]) {
        guard let data = try? Data(contentsOf: file),
              let item = try? JSONDecoder().decode(Manifest.self, from: data),
              item.id.range(of: #"^[a-z0-9][a-z0-9._-]*$"#, options: .regularExpression) != nil,
              !item.slots.isEmpty, item.slots.allSatisfy({
                  $0.range(of: #"^(intro|(page|setting):[a-z0-9][a-z0-9._-]*)$"#, options: .regularExpression) != nil
              }), item.platforms?.contains("ios") ?? true,
              item.platforms?.allSatisfy({ ["ios", "windows"].contains($0) }) ?? true else { return nil }
        id = item.id
        slots = item.slots
        title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        category = item.category.trimmingCharacters(in: .whitespacesAndNewlines)
        text = item.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        order = item.order ?? 0
        edition = item.edition ?? 1
        guard !title.isEmpty, !category.isEmpty, order >= 0, edition > 0 else { return nil }

        if let asset = item.media {
            let name = asset.file.trimmingCharacters(in: .whitespacesAndNewlines)
            let alt = asset.alt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !alt.isEmpty else { return nil }
            if name.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9._-]*\.(png|jpg|jpeg|gif|mp4|m4v|mov)$"#,
                          options: .regularExpression) != nil, let url = resources[name] {
                media = Media(url: url, alt: alt)
            } else {
                media = nil
            }
        } else {
            media = nil
        }
        guard media != nil || !text.isEmpty else { return nil }
    }
}

// Loading the bundle once avoids global mutations from SwiftUI's retained, inactive tab stacks.
struct HelpCatalog {
    static let preview: Bool = {
        #if DEBUG && targetEnvironment(simulator)
        return ProcessInfo.processInfo.arguments.contains("-LifePrismHelpPreview")
        #else
        return false
        #endif
    }()
    static let bundled = HelpCatalog(folder: Bundle.main.resourceURL?
        .appendingPathComponent(preview ? "HelpPreview" : "HelpContent"))

    private let topics: [HelpTopic]

    init(folder: URL?) {
        guard let folder,
              let urls = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles
              ) else { topics = []; return }
        var resources: [String: URL] = [:]
        for url in urls where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            resources[url.lastPathComponent] = url
        }
        let entries = resources.values.filter { $0.pathExtension == "json" }
            .compactMap { HelpTopic(file: $0, resources: resources) }
        topics = Dictionary(grouping: entries, by: \.id).values
            .compactMap { $0.count == 1 ? $0.first : nil }
            .sorted { ($0.order, $0.id) < ($1.order, $1.id) }
    }

    func topics(for slot: HelpSlot) -> [HelpTopic] {
        topics.filter { $0.slots.contains(slot.key) }
    }
}

struct HelpPrompt {
    let defaults: UserDefaults
    private let prefix: String

    init(defaults: UserDefaults = .standard, preview: Bool = HelpCatalog.preview) {
        self.defaults = defaults
        prefix = preview ? "lifeprism.help.preview." : "lifeprism.help."
    }

    var muted: Bool {
        get { defaults.bool(forKey: prefix + "muted") }
        nonmutating set { defaults.set(newValue, forKey: prefix + "muted") }
    }

    // Manual replay never claims a new edition or changes the checkbox on its own.
    func claim(_ topics: [HelpTopic]) -> Bool {
        guard !muted, let edition = topics.map(\.edition).max(),
              edition > defaults.integer(forKey: prefix + "seen") else { return false }
        defaults.set(edition, forKey: prefix + "seen")
        return true
    }
}
