import Foundation
import LifePrismShared

private let invalidOffer = SyncCoreError.validation(
    code: "INVALID_PROVIDER_TRANSFER", detail: "模型配置无效或授权已变化，请在电脑上重新授权。"
)

/// The preview is safe to display. No credentials travel with this response.
public struct ProviderOffer: Decodable, Equatable, Sendable {
    public struct Service: Decodable, Equatable, Identifiable, Sendable {
        public let id: String
        public let name: String
        public let capability: String
        public let adapter: String
        public let baseURL: String
        public let models: [String]
        public let includesKey: Bool

        enum CodingKeys: String, CodingKey {
            case id, name, capability, adapter, models
            case baseURL = "base_url"
            case includesKey = "includes_key"
        }

        var kind: LlmProviderKind { adapter == "anthropic" ? .anthropic : .openAICompatible }

        fileprivate func validate() throws {
            guard capability == "llm", ["openai", "custom", "anthropic"].contains(adapter),
                  validID(id), validLabel(name), (1...256).contains(models.count),
                  models.allSatisfy(validLabel), Set(models).count == models.count,
                  baseURL.utf8.count <= 4096, !baseURL.contains("\\"),
                  baseURL.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
                  let parts = URLComponents(string: baseURL), parts.scheme?.lowercased() == "https",
                  parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
                  let host = parts.host?.lowercased(),
                  host.range(of: #"^(?:[a-z0-9-]+\.)+[a-z]{2,63}$"#, options: .regularExpression) != nil,
                  ![".lan", ".home", ".local", ".localhost", ".internal", ".home.arpa", ".invalid", ".test", ".onion"].contains(where: { host.hasSuffix($0) }),
                  (1...65535).contains(parts.port ?? 443)
            else { throw invalidOffer }
        }
    }

    public let grantId: String
    public let peerId: String
    public let hostInstanceId: String
    public let expiresAt: String
    public let includeKeys: Bool
    public let providers: [Service]

    enum CodingKeys: String, CodingKey {
        case grantId = "grant_id"
        case peerId = "peer_id"
        case hostInstanceId = "host_instance_id"
        case expiresAt = "expires_at"
        case includeKeys = "include_keys"
        case providers
    }

    func validate(host: String, peer: String) throws {
        guard !host.isEmpty, !peer.isEmpty, utf8Equal(hostInstanceId, host), utf8Equal(peerId, peer), validID(grantId),
              (1...32).contains(providers.count), Set(providers.map(\.id)).count == providers.count,
              includeKeys == providers.contains(where: { $0.includesKey })
        else { throw invalidOffer }
        _ = try parseUtcMicros(expiresAt)
        for service in providers { try service.validate() }
    }
}

private func validID(_ id: String) -> Bool {
    (1...64).contains(id.utf8.count) && id.utf8.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
    }
}

private func validLabel(_ text: String) -> Bool {
    !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.count <= 160
        && text.rangeOfCharacter(from: .controlCharacters) == nil
}

/// Only passed from the pinned transport to the vault. Never pass this type to SwiftUI.
struct ProviderDelivery: Decodable, Sendable {
    let offer: ProviderOffer
    let keys: [String: String]
}

public struct LlmServiceSummary: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let kind: LlmProviderKind
    public let baseURL: String
    public let models: [String]
    public let hasKey: Bool
    public let selectedModel: String?
}

public struct ProviderImportPreview: Equatable, Sendable {
    public let offer: ProviderOffer
    public let replacements: [String]
    public let changedEndpoints: [String]
    let version: String
}

struct LlmLibrary: Codable, Sendable {
    struct Entry: Codable, Sendable {
        let id: String
        var source: String?
        var name: String
        var models: [String]
        var config: LlmProviderConfig

        func matches(_ service: ProviderOffer.Service) -> Bool {
            config.providerKind == service.kind && utf8Equal(endpoint(config.baseURL), endpoint(service.baseURL))
        }
    }

    var entries: [Entry] = []
    var current: String?
    var version = "empty"

    var active: LlmProviderConfig? { entries.first(where: { $0.id == current })?.config }

    var summaries: [LlmServiceSummary] {
        entries.map { e in
            LlmServiceSummary(id: e.id, name: e.name, kind: e.config.providerKind,
                              baseURL: e.config.baseURL, models: e.models,
                              hasKey: !e.config.apiKey.isEmpty, selectedModel: current == e.id ? e.config.model : nil)
        }
    }

    static func decode(_ data: Data?) throws -> Self {
        guard let data else { return Self() }
        let decoder = JSONDecoder()
        if let library = try? decoder.decode(Self.self, from: data) { return library }
        guard let config = try? decoder.decode(LlmProviderConfig.self, from: data) else {
            throw SyncCoreError.dataIntegrity(code: "KEYCHAIN_CORRUPT", detail: "无法读取本机模型配置。")
        }
        var legacy = Self()
        legacy.entries = [Entry(id: "original", name: URL(string: config.baseURL)?.host ?? "本机配置", models: [config.model], config: config)]
        legacy.current = "original"
        legacy.version = "original"
        return legacy
    }

    mutating func update(_ config: LlmProviderConfig) throws {
        if let i = entries.firstIndex(where: { $0.id == current }) {
            let old = entries[i].config
            if config.providerKind != old.providerKind || !utf8Equal(endpoint(config.baseURL), endpoint(old.baseURL)) {
                guard old.apiKey.isEmpty || !utf8Equal(old.apiKey, config.apiKey) else {
                    throw SyncCoreError.validation(code: "CREDENTIAL_REBIND", detail: "接口地址或协议已更改，请重新填写或移除密钥。")
                }
                entries[i].source = nil
                entries[i].name = URL(string: config.baseURL)?.host ?? "本机配置"
                entries[i].models = []
            }
            if !entries[i].models.contains(config.model) { entries[i].models.append(config.model) }
            entries[i].config = config
        } else {
            let id = UUID().uuidString
            entries.append(Entry(id: id, name: URL(string: config.baseURL)?.host ?? "本机配置", models: [config.model], config: config))
            current = id
        }
        version = UUID().uuidString
    }

    mutating func select(id: String, model: String) throws {
        guard let i = entries.firstIndex(where: { $0.id == id }), entries[i].models.contains(model) else {
            throw SyncCoreError.validation(code: "NO_SUCH_MODEL", detail: "请重新选择模型。")
        }
        let old = entries[i].config
        current = id
        try update(LlmProviderConfig(providerKind: old.providerKind, baseURL: old.baseURL, model: model,
                                     apiKey: old.apiKey, systemPrompt: old.systemPrompt))
    }

    mutating func removeCurrent() {
        entries.removeAll { $0.id == current }
        current = entries.first?.id
        version = UUID().uuidString
    }

    private func match(_ service: ProviderOffer.Service, host: String) throws -> Entry? {
        let source = host + "/" + service.id
        let candidates = entries.filter { $0.source == source || $0.matches(service) }
        guard candidates.count <= 1 else { throw invalidOffer }
        return candidates.first
    }

    func preview(_ offer: ProviderOffer) throws -> ProviderImportPreview {
        try offer.validate(host: offer.hostInstanceId, peer: offer.peerId)
        var replacements: [String] = []
        var changed: [String] = []
        var seen = Set<String>()
        for service in offer.providers {
            guard seen.insert(service.kind.rawValue + ":" + endpoint(service.baseURL)).inserted else { throw invalidOffer }
            if let old = try match(service, host: offer.hostInstanceId) {
                guard seen.insert(old.id).inserted else { throw invalidOffer }
                replacements.append(old.name)
                if !old.matches(service) { changed.append(old.name) }
            }
        }
        return ProviderImportPreview(offer: offer, replacements: replacements, changedEndpoints: changed, version: version)
    }

    func importing(_ delivery: ProviderDelivery, reviewed: ProviderImportPreview, replace: Bool) throws -> Self {
        let offer = reviewed.offer
        guard delivery.offer == offer, try preview(offer) == reviewed,
              zip(delivery.offer.providers, offer.providers).allSatisfy({ utf8Equal($0.0.baseURL, $0.1.baseURL) }),
              reviewed.replacements.isEmpty || replace,
              Set(delivery.keys.keys) == Set(offer.providers.filter(\.includesKey).map(\.id)),
              delivery.keys.values.allSatisfy({ key in
                  (1...1024).contains(key.utf8.count) && key.utf8.allSatisfy { (33...126).contains($0) }
              }) else { throw invalidOffer }
        var result = self
        for service in offer.providers {
            let old = try match(service, host: offer.hostInstanceId)
            let bound = old?.matches(service) == true ? old?.config : nil
            // Never silently reuse credentials or a private system prompt at a different endpoint.
            let key = delivery.keys[service.id] ?? bound?.apiKey ?? ""
            let model = bound.map(\.model).flatMap { service.models.contains($0) ? $0 : nil } ?? service.models[0]
            let config = LlmProviderConfig(providerKind: service.kind, baseURL: service.baseURL, model: model,
                                           apiKey: key, systemPrompt: bound?.systemPrompt ?? "")
            let entry = Entry(id: old?.id ?? UUID().uuidString, source: offer.hostInstanceId + "/" + service.id,
                              name: service.name, models: service.models, config: config)
            if let i = result.entries.firstIndex(where: { $0.id == entry.id }) {
                result.entries[i] = entry
            } else {
                result.entries.append(entry)
            }
        }
        if result.current == nil {
            result.current = result.entries.first(where: { !$0.config.apiKey.isEmpty })?.id ?? result.entries.first?.id
        }
        result.version = UUID().uuidString
        return result
    }
}

private func endpoint(_ url: String) -> String {
    url.hasSuffix("/") ? String(url.dropLast()) : url
}
