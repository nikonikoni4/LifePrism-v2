import Foundation
import LifePrismShared
import Security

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

/// Device-local Keychain store for BYOK LLM API keys & provider config (NEVER synced across devices).
public final class LlmProviderKeychainStore: @unchecked Sendable {
    private let service: String
    private let account: String

    public init(
        service: String = "com.lifeprism.llm.provider",
        account: String = "primary-byok-config"
    ) {
        self.service = service
        self.account = account
    }

    public func load() throws -> LlmProviderConfig? {
        guard let data = try keychainLoadData(service: service, account: account) else { return nil }
        do {
            return try JSONDecoder().decode(LlmProviderConfig.self, from: data)
        } catch {
            throw SyncCoreError.dataIntegrity(
                code: "KEYCHAIN_CORRUPT",
                detail: "Failed to decode BYOK LLM provider config: \(error)"
            )
        }
    }

    public func save(_ config: LlmProviderConfig) throws {
        let encoded = try JSONEncoder().encode(config)
        try keychainSaveData(encoded, service: service, account: account)
    }

    public func delete() throws {
        try keychainDeleteData(service: service, account: account)
    }
}
