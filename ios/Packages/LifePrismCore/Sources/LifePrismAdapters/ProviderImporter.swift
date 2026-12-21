import Foundation
import LifePrismShared

protocol ImportVault: Sendable {
    func preview(_ offer: ProviderOffer) throws -> ProviderImportPreview
    func apply(_ delivery: ProviderDelivery, reviewed: ProviderImportPreview, replace: Bool) throws
}

extension LlmProviderKeychainStore: ImportVault {}

protocol ImportTransport: Sendable {
    func providerTransfer(_ action: HttpSyncClient.ProviderAction, grantId: String?) async throws -> Data
    func close()
}

extension HttpSyncClient: ImportTransport {}

/// A user-initiated operation, deliberately separate from the sync engine and from pairing.
public struct ProviderImporter: Sendable {
    public enum Result: Sendable, Equatable {
        case imported
        case savedWithoutReceipt
    }

    private let credentials: any CredentialStoreProtocol
    private let vault: any ImportVault
    private let localId: String
    private let clock: any SyncClock
    private let connect: @Sendable (PairedHostCredential) throws -> any ImportTransport

    public init(credentials: any CredentialStoreProtocol, vault: LlmProviderKeychainStore,
                localId: String, clock: any SyncClock = SystemSyncClock()) {
        self.init(credentials: credentials, vault: vault, localId: localId, clock: clock) { binding in
            try HttpSyncClient(baseURLString: binding.baseUrl,
                               pinnedCertFingerprint: binding.pinnedCertFingerprint,
                               bearerToken: binding.bearerToken, timeoutSeconds: 15)
        }
    }

    init(credentials: any CredentialStoreProtocol, vault: any ImportVault,
         localId: String, clock: any SyncClock,
         connect: @escaping @Sendable (PairedHostCredential) throws -> any ImportTransport) {
        self.credentials = credentials
        self.vault = vault
        self.localId = localId
        self.clock = clock
        self.connect = connect
    }

    private func binding() throws -> PairedHostCredential {
        guard let host = try credentials.load(), let client = host.clientInstanceId,
              utf8Equal(client, localId) else {
            throw SyncCoreError.validation(code: "PAIRING_REQUIRED", detail: "请先在本机与电脑重新配对。")
        }
        return host
    }

    private func validate(_ offer: ProviderOffer, for host: PairedHostCredential) throws {
        try offer.validate(host: host.hostInstanceId, peer: host.peerId)
        guard try parseUtcMicros(offer.expiresAt) > clock.nowUtcMicros() else {
            throw SyncCoreError.validation(code: "TRANSFER_EXPIRED", detail: "授权已过期，请在电脑上重新授权。")
        }
    }

    private func checkPairing(_ expected: PairedHostCredential) throws {
        try Task.checkCancellation()
        guard try binding() == expected else {
            throw SyncCoreError.validation(code: "PAIRING_CHANGED", detail: "配对已更改，请重新查看授权。")
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch {
            // DecodingError can include a value from the response. Never send it to diagnostics.
            throw SyncCoreError.validation(code: "INVALID_TRANSFER", detail: "无法读取授权内容，请重新授权。")
        }
    }

    public func pending() async throws -> ProviderImportPreview? {
        let host = try binding()
        let client = try connect(host)
        defer { client.close() }
        let data = try await client.providerTransfer(.pending, grantId: nil)
        try checkPairing(host)
        guard let offer = try decode(ProviderOffer?.self, from: data) else { return nil }
        try validate(offer, for: host)
        return try vault.preview(offer)
    }

    public func decline(_ preview: ProviderImportPreview) async throws {
        let host = try binding()
        try validate(preview.offer, for: host)
        let client = try connect(host)
        defer { client.close() }
        _ = try await client.providerTransfer(.decline, grantId: preview.offer.grantId)
    }

    public func accept(_ preview: ProviderImportPreview, replace: Bool) async throws -> Result {
        let host = try binding()
        let offer = preview.offer
        try validate(offer, for: host)
        guard (replace || preview.replacements.isEmpty), try vault.preview(offer) == preview else {
            throw SyncCoreError.validation(code: "IMPORT_REVIEW_REQUIRED", detail: "请重新查看配置并确认是否替换。")
        }
        let client = try connect(host)
        defer { client.close() }
        try checkPairing(host)
        let data = try await client.providerTransfer(.claim, grantId: offer.grantId)
        let delivery = try decode(ProviderDelivery.self, from: data)
        try validate(delivery.offer, for: host)
        try checkPairing(host)
        // Re-check the reviewed revision under the same lock as the single Keychain write.
        try vault.apply(delivery, reviewed: preview, replace: replace)
        do {
            _ = try await client.providerTransfer(.confirm, grantId: offer.grantId)
            return .imported
        } catch {
            // The device already has the configuration. Never consume a second grant to retry a receipt.
            return .savedWithoutReceipt
        }
    }
}
