import Foundation
import LifePrismShared
import Security
import SyncContext

/// Stored credential binding iOS to one paired Windows Sync Host (persisted in Keychain).
public struct PairedHostCredential: Sendable, Codable, Equatable {
    public let hostInstanceId: String
    public let clientInstanceId: String?
    public let baseUrl: String
    public let pinnedCertFingerprint: String
    public let bearerToken: String
    public let peerId: String
    public let displayName: String
    public let pairedAt: String

    public init(
        hostInstanceId: String,
        clientInstanceId: String? = nil,
        baseUrl: String,
        pinnedCertFingerprint: String,
        bearerToken: String,
        peerId: String,
        displayName: String,
        pairedAt: String
    ) {
        self.hostInstanceId = hostInstanceId
        self.clientInstanceId = clientInstanceId
        self.baseUrl = baseUrl
        self.pinnedCertFingerprint = pinnedCertFingerprint
        self.bearerToken = bearerToken
        self.peerId = peerId
        self.displayName = displayName
        self.pairedAt = pairedAt
    }

    public func updatingBaseUrl(_ newBaseUrl: String) -> PairedHostCredential {
        PairedHostCredential(
            hostInstanceId: hostInstanceId,
            clientInstanceId: clientInstanceId,
            baseUrl: newBaseUrl,
            pinnedCertFingerprint: pinnedCertFingerprint,
            bearerToken: bearerToken,
            peerId: peerId,
            displayName: displayName,
            pairedAt: pairedAt
        )
    }
}

/// JSON payload scanned from QR code or pasted on iOS to pair with a Windows Sync Host.
public struct PairingQRPayload: Sendable, Codable, Equatable {
    public let url: String?
    public let pairCode: String
    public let certFingerprint: String?
    public let hostInstanceId: String?

    enum CodingKeys: String, CodingKey {
        case url
        case pairCode = "pair_code"
        case certFingerprint = "cert_fingerprint"
        case hostInstanceId = "host_instance_id"
    }

    public static func parse(from raw: String) throws -> PairingQRPayload {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8) else {
            throw SyncCoreError.validation(code: "INVALID_PAIR_PAYLOAD", detail: "Invalid UTF-8 pairing payload")
        }
        do {
            let decoded = try JSONDecoder().decode(PairingQRPayload.self, from: data)
            _ = try requireIdentifier(decoded.pairCode, label: "pair_code")
            if let fp = decoded.certFingerprint {
                _ = try validateSha256(fp, code: "INVALID_CERT_FINGERPRINT")
            }
            return decoded
        } catch let err as SyncCoreError {
            throw err
        } catch {
            throw SyncCoreError.validation(
                code: "INVALID_PAIR_PAYLOAD",
                detail: "Expected JSON pairing payload with 'pair_code': \(error.localizedDescription)"
            )
        }
    }
}

public protocol CredentialStoreProtocol: Sendable {
    func load() throws -> PairedHostCredential?
    func save(_ credential: PairedHostCredential) throws
    func delete() throws
}

/// Generic Apple Keychain JSON item helper (omits custom access group for Sideloadly/AltStore compatibility).
private func keychainLoadData(service: String, account: String) throws -> Data? {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
        kSecReturnData as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var result: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound {
        return nil
    }
    guard status == errSecSuccess, let data = result as? Data else {
        throw SyncCoreError.storage(detail: "Keychain read failed (OSStatus \(status))")
    }
    return data
}

private func keychainSaveData(_ data: Data, service: String, account: String) throws {
    let attrs: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        kSecValueData as String: data,
    ]
    let addStatus = SecItemAdd(attrs as CFDictionary, nil)
    if addStatus == errSecSuccess {
        return
    }
    guard addStatus == errSecDuplicateItem else {
        throw SyncCoreError.storage(detail: "Keychain save failed (OSStatus \(addStatus))")
    }
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
    ]
    let updates: [String: Any] = [
        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        kSecValueData as String: data,
    ]
    let updateStatus = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
    guard updateStatus == errSecSuccess else {
        throw SyncCoreError.storage(detail: "Keychain update failed (OSStatus \(updateStatus))")
    }
}

private func keychainDeleteData(service: String, account: String) throws {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
    ]
    let status = SecItemDelete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
        throw SyncCoreError.storage(detail: "Keychain delete failed (OSStatus \(status))")
    }
}

/// Apple Keychain credential store for the paired Windows host.
public final class KeychainCredentialStore: CredentialStoreProtocol, @unchecked Sendable {
    private let service: String
    private let account: String

    public init(
        service: String = "com.lifeprism.sync.credential",
        account: String = "primary-windows-host"
    ) {
        self.service = service
        self.account = account
    }

    public func load() throws -> PairedHostCredential? {
        guard let data = try keychainLoadData(service: service, account: account) else { return nil }
        do {
            return try JSONDecoder().decode(PairedHostCredential.self, from: data)
        } catch {
            throw SyncCoreError.dataIntegrity(
                code: "KEYCHAIN_CORRUPT",
                detail: "Failed to decode stored pairing credential: \(error)"
            )
        }
    }

    public func save(_ credential: PairedHostCredential) throws {
        let encoded = try JSONEncoder().encode(credential)
        try keychainSaveData(encoded, service: service, account: account)
    }

    public func delete() throws {
        try keychainDeleteData(service: service, account: account)
    }
}

public final class InMemoryCredentialStore: CredentialStoreProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var current: PairedHostCredential?

    public init(initial: PairedHostCredential? = nil) {
        self.current = initial
    }

    public func load() throws -> PairedHostCredential? {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    public func save(_ credential: PairedHostCredential) throws {
        lock.lock()
        defer { lock.unlock() }
        current = credential
    }

    public func delete() throws {
        lock.lock()
        defer { lock.unlock() }
        current = nil
    }
}

/// One device-only Keychain item keeps imports atomic and supports legacy single-model data.
public final class LlmProviderKeychainStore: @unchecked Sendable {
    private let service: String
    private let account: String
    private let lock = NSLock()

    public init(
        service: String = "com.lifeprism.llm.provider",
        account: String = "primary-byok-config"
    ) {
        self.service = service
        self.account = account
    }

    private func library() throws -> LlmLibrary {
        try LlmLibrary.decode(keychainLoadData(service: service, account: account))
    }

    private func mutate(_ edit: (inout LlmLibrary) throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        var values = try library()
        try edit(&values)
        if values.entries.isEmpty {
            try keychainDeleteData(service: service, account: account)
        } else {
            try keychainSaveData(JSONEncoder().encode(values), service: service, account: account)
        }
    }

    public func load() throws -> LlmProviderConfig? {
        try library().active
    }

    public func summaries() throws -> [LlmServiceSummary] {
        try library().summaries
    }

    public func selectedConfig(id: String, model: String) throws -> LlmProviderConfig {
        let values = try library()
        guard values.current == id, let config = values.active, config.model == model,
              !config.apiKey.isEmpty else {
            throw SyncCoreError.validation(code: "MODEL_CHANGED", detail: "请重新确认要使用的模型和密钥。")
        }
        return config
    }

    public func select(id: String, model: String) throws {
        try mutate { try $0.select(id: id, model: model) }
    }

    public func save(_ config: LlmProviderConfig) throws {
        try mutate { try $0.update(config) }
    }

    public func delete() throws {
        try mutate { $0.removeCurrent() }
    }

    func preview(_ offer: ProviderOffer) throws -> ProviderImportPreview {
        try library().preview(offer)
    }

    func apply(_ delivery: ProviderDelivery, reviewed: ProviderImportPreview, replace: Bool) throws {
        try mutate { $0 = try $0.importing(delivery, reviewed: reviewed, replace: replace) }
    }
}

/// Production Apple Keychain store for S3 operational device keys (NEVER persists `admin_seed_32b`!).
/// Throws `S3KeyStoreUnavailableError` on Keychain storage failure, strictly distinct from `nil` (absent).
public final class KeychainS3KeyStore: S3KeyStorePort, @unchecked Sendable {
    private struct Wire: Codable {
        let vaultId: String
        let rdkB64: String
        let adminPubkeyB64: String
        let adminSeedB64: String?
        let localSlotId: String?
        let deviceSeedB64: String?
        let devicePubkeyB64: String?

        enum CodingKeys: String, CodingKey {
            case vaultId = "vault_id"
            case rdkB64 = "rdk_b64"
            case adminPubkeyB64 = "admin_pubkey_b64"
            case adminSeedB64 = "admin_seed_b64"
            case localSlotId = "local_slot_id"
            case deviceSeedB64 = "device_seed_b64"
            case devicePubkeyB64 = "device_pubkey_b64"
        }
    }

    private let service: String
    private let lock = NSLock()

    public init(service: String = "com.lifeprism.s3.keystore.v1") {
        self.service = service
    }

    private func account(for keyRef: String) throws -> String {
        let checked = try requireIdentifier(keyRef, label: "key_ref")
        return sha256Hex(checked)
    }

    public func save(keyRef: String, material: S3KeyMaterial) throws {
        let acct = try account(for: keyRef)
        let wire = Wire(
            vaultId: material.vaultId,
            rdkB64: material.rdk32B.base64EncodedString(),
            adminPubkeyB64: material.adminPubkey32B.base64EncodedString(),
            adminSeedB64: nil,
            localSlotId: material.localSlotId,
            deviceSeedB64: material.deviceSeed32B?.base64EncodedString(),
            devicePubkeyB64: material.devicePubkey32B?.base64EncodedString()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let raw = try encoder.encode(wire)
        lock.lock()
        defer { lock.unlock() }
        do {
            try keychainSaveData(raw, service: service, account: acct)
        } catch {
            throw S3KeyStoreUnavailableError(detail: "Keychain S3 key save failed: \(error)")
        }
    }

    public func load(keyRef: String) throws -> S3KeyMaterial? {
        let acct = try account(for: keyRef)
        lock.lock()
        defer { lock.unlock() }
        let data: Data?
        do {
            data = try keychainLoadData(service: service, account: acct)
        } catch {
            throw S3KeyStoreUnavailableError(detail: "Keychain S3 key read failed: \(error)")
        }
        guard let data else { return nil }
        let wire: Wire
        do {
            wire = try JSONDecoder().decode(Wire.self, from: data)
        } catch {
            throw S3KeyStoreUnavailableError(detail: "Corrupt S3 key payload in Keychain: \(error)")
        }
        guard wire.adminSeedB64 == nil else {
            throw SyncCoreError.dataIntegrity(
                code: "ADMIN_SEED_PERSISTENCE_FORBIDDEN",
                detail: "Persisted S3 key material must never carry admin_seed_b64"
            )
        }
        return try S3KeyMaterial(
            vaultId: wire.vaultId,
            rdk32B: try decodeStrictBase64(wire.rdkB64, field: "rdk_b64", expectedLen: 32),
            adminPubkey32B: try decodeStrictBase64(wire.adminPubkeyB64, field: "admin_pubkey_b64", expectedLen: 32),
            localSlotId: wire.localSlotId,
            deviceSeed32B: try wire.deviceSeedB64.map { try decodeStrictBase64($0, field: "device_seed_b64", expectedLen: 32) },
            devicePubkey32B: try wire.devicePubkeyB64.map { try decodeStrictBase64($0, field: "device_pubkey_b64", expectedLen: 32) }
        )
    }

    public func delete(keyRef: String) throws {
        let acct = try account(for: keyRef)
        lock.lock()
        defer { lock.unlock() }
        do {
            try keychainDeleteData(service: service, account: acct)
        } catch {
            throw S3KeyStoreUnavailableError(detail: "Keychain S3 key delete failed: \(error)")
        }
    }
}

/// Device-local only. No connection data is placed in SQLite or pairing payloads.
public enum S3ConnectionKeychain {
    private static let service = "LifePrism.S3.Connection.v1"
    public static func remove(account: String) throws {
        try keychainDeleteData(service: service, account: account)
    }
    public static func read(account: String) throws -> Data? {
        try keychainLoadData(service: service, account: account)
    }
    public static func write(_ data: Data, account: String) throws {
        try keychainSaveData(data, service: service, account: account)
    }
}
