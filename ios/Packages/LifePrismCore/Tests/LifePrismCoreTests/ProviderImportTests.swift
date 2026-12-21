import Foundation
@testable import LifePrismAdapters
import LifePrismShared
import XCTest

private let fixtureOffer = """
    {"grant_id":"approved","host_instance_id":"win#fixture","peer_id":"paired",
     "expires_at":"2026-12-21T00:02:00.000000Z","include_keys":true,
     "providers":[{"id":"cloud","name":"示例","capability":"llm","adapter":"openai",
     "base_url":"https://api.example.com/v1","models":["one","two"],"includes_key":true}]}
    """

// The importer tests never reach the real Keychain or the network.
private final class ImportFixture: ImportVault, ImportTransport, SyncClock, @unchecked Sendable {
    var library = LlmLibrary()
    var actions: [String] = []
    var offer = fixtureOffer
    var disconnectAfterClaim = false
    var dropReceipt = false
    var now: Int64 = 0
    var credentials = InMemoryCredentialStore(initial: PairedHostCredential(
        hostInstanceId: "win#fixture", clientInstanceId: "ios#fixture",
        baseUrl: "https://example.com", pinnedCertFingerprint: "fixture", bearerToken: "fixture",
        peerId: "paired", displayName: "示例", pairedAt: "2026-12-20T00:00:00.000000Z"
    ))

    func nowUtcMicros() -> Int64 { now }
    var importer: ProviderImporter {
        ProviderImporter(credentials: credentials, vault: self, localId: "ios#fixture", clock: self) { _ in self }
    }

    func providerTransfer(_ action: HttpSyncClient.ProviderAction, grantId: String?) async throws -> Data {
        actions.append(action.rawValue)
        XCTAssertEqual(grantId, action == .pending ? nil : "approved")
        switch action {
        case .pending: return Data(offer.utf8)
        case .claim:
            if disconnectAfterClaim { try credentials.delete() }
            return Data(#"{"offer":\#(offer),"keys":{"cloud":"fictional"}}"#.utf8)
        case .confirm:
            XCTAssertEqual(library.active?.apiKey, "fictional")
            if dropReceipt { throw URLError(.timedOut) }
            return Data()
        case .decline: return Data()
        }
    }

    func close() {}
    func preview(_ offer: ProviderOffer) throws -> ProviderImportPreview { try library.preview(offer) }
    func apply(_ delivery: ProviderDelivery, reviewed: ProviderImportPreview, replace: Bool) throws {
        library = try library.importing(delivery, reviewed: reviewed, replace: replace)
    }

    func review() async throws -> ProviderImportPreview {
        let value = try await importer.pending()
        return try XCTUnwrap(value)
    }
}

final class ProviderImportTests: XCTestCase {
    func testMixedImportPreservesCurrentModelAndKeepsKeysWithTheirProviders() async throws {
        let f = ImportFixture()
        let local = LlmProviderConfig(baseURL: "https://local.example.com/v1", model: "personal",
                                      apiKey: "fictional-local", systemPrompt: "private")
        try f.library.update(local)
        f.offer = fixtureOffer.replacingOccurrences(of: #""providers":["#, with: """
            "providers":[{"id":"empty","name":"无密钥","capability":"llm","adapter":"anthropic",
                          "base_url":"https://api.anthropic.com","models":["one"],"includes_key":false},
            """)
        let review = try await f.review()
        XCTAssertEqual(review.offer.providers.map(\.includesKey), [false, true])
        XCTAssertTrue(review.replacements.isEmpty)
        XCTAssertEqual(f.library.active, local)
        let delivered = ProviderDelivery(offer: review.offer, keys: ["cloud": "fictional"])
        var saved = try f.library.importing(delivered, reviewed: review, replace: false)
        XCTAssertEqual(saved.active, local)
        XCTAssertEqual(saved.summaries.map(\.hasKey), [true, false, true])
        let empty = try XCTUnwrap(saved.summaries.first { $0.kind == .anthropic })
        let cloud = try XCTUnwrap(saved.summaries.first { $0.name == "示例" })
        try saved.select(id: empty.id, model: "one")
        XCTAssertEqual(saved.active?.apiKey, "")
        XCTAssertEqual(saved.active?.systemPrompt, "")
        try saved.select(id: cloud.id, model: "one")
        XCTAssertEqual(saved.active?.apiKey, "fictional")
        XCTAssertEqual(saved.active?.systemPrompt, "")
        let unexpected = ProviderDelivery(offer: review.offer,
                                          keys: ["cloud": "fictional", "empty": "not-approved"])
        XCTAssertThrowsError(try f.library.importing(unexpected, reviewed: review, replace: false))
        XCTAssertEqual(f.library.active, local)
    }

    func testPreviewIsKeyFreeAndReceiptFollowsSave() async throws {
        for drop in [false, true] {
            let f = ImportFixture()
            f.dropReceipt = drop
            let review = try await f.review()
            XCTAssertEqual(f.actions, ["pending"])
            XCTAssertNil(f.library.active)
            let result = try await f.importer.accept(review, replace: false)
            XCTAssertEqual(result, drop ? .savedWithoutReceipt : .imported)
            XCTAssertEqual(f.actions, ["pending", "claim", "confirm"])
            XCTAssertTrue(f.library.summaries.first?.hasKey == true)
            let id = try XCTUnwrap(f.library.current)
            try f.library.select(id: id, model: "two")
            XCTAssertEqual(f.library.active?.model, "two")
            XCTAssertEqual(f.library.active?.apiKey, "fictional")
            XCTAssertThrowsError(try f.library.select(id: id, model: "unknown"))
            let saved = try LlmLibrary.decode(JSONEncoder().encode(f.library))
            XCTAssertEqual(saved.summaries, f.library.summaries)
        }
    }

    func testRejectOrExpireWithoutClaim() async throws {
        let f = ImportFixture()
        let first = try await f.review()
        try await f.importer.decline(first)
        XCTAssertEqual(f.actions, ["pending", "decline"])
        let second = try await f.review()
        f.now = try parseUtcMicros(second.offer.expiresAt)
        do {
            _ = try await f.importer.accept(second, replace: true)
            XCTFail("Expired offer")
        } catch { XCTAssertEqual((error as? SyncCoreError)?.code, "TRANSFER_EXPIRED") }
        XCTAssertEqual(f.actions, ["pending", "decline", "pending"])
        XCTAssertNil(f.library.active)
    }

    func testChangedLocalLibraryAndRemovedPairingCannotBeOverwritten() async throws {
        let f = ImportFixture()
        let review = try await f.review()
        try f.library.update(LlmProviderConfig(baseURL: "https://other.example.com", model: "local", apiKey: "local"))
        do {
            _ = try await f.importer.accept(review, replace: true)
            XCTFail("Must review the new state")
        } catch { XCTAssertEqual((error as? SyncCoreError)?.code, "IMPORT_REVIEW_REQUIRED") }
        XCTAssertEqual(f.actions, ["pending"])
        let next = try await f.review()
        f.disconnectAfterClaim = true
        do {
            _ = try await f.importer.accept(next, replace: true)
            XCTFail("Disconnected during transfer")
        } catch { XCTAssertEqual((error as? SyncCoreError)?.code, "PAIRING_REQUIRED") }
        XCTAssertEqual(f.actions, ["pending", "pending", "claim"])
        XCTAssertEqual(f.library.entries.count, 1)
        XCTAssertEqual(f.library.active?.apiKey, "local")
    }

    func testNoKeyImportMatchesLegacyEndpointAndRequiresReview() throws {
        let legacy = LlmProviderConfig(baseURL: "https://api.example.com/v1/", model: "two",
                                       apiKey: "local", systemPrompt: "private")
        let original = try LlmLibrary.decode(JSONEncoder().encode(legacy))
        let noKeys = fixtureOffer.replacingOccurrences(of: "true", with: "false")
        let offer = try JSONDecoder().decode(ProviderOffer.self, from: Data(noKeys.utf8))
        let review = try original.preview(offer)
        let delivery = ProviderDelivery(offer: offer, keys: [:])
        XCTAssertEqual(review.replacements.count, 1)
        XCTAssertThrowsError(try original.importing(delivery, reviewed: review, replace: false))
        let unrequested = ProviderDelivery(offer: offer, keys: ["cloud": "extra"])
        XCTAssertThrowsError(try original.importing(unrequested, reviewed: review, replace: true))
        var result = try original.importing(delivery, reviewed: review, replace: true)
        XCTAssertEqual(result.active?.apiKey, "local")
        XCTAssertEqual(result.active?.systemPrompt, "private")
        XCTAssertEqual(result.active?.model, "two")
        XCTAssertThrowsError(try result.update(LlmProviderConfig(baseURL: "https://other.example.com",
                                                                model: "two", apiKey: "local")))
        for text in [noKeys.replacingOccurrences(of: "api.example", with: "new.example"),
                     noKeys.replacingOccurrences(of: "openai", with: "anthropic")] {
            let changed = try JSONDecoder().decode(ProviderOffer.self, from: Data(text.utf8))
            let newReview = try result.preview(changed)
            XCTAssertEqual(newReview.changedEndpoints, ["示例"])
            let incoming = ProviderDelivery(offer: changed, keys: [:])
            XCTAssertThrowsError(try result.importing(incoming, reviewed: review, replace: true))
            let updated = try result.importing(incoming, reviewed: newReview, replace: true)
            XCTAssertEqual(updated.active?.apiKey, "")
            XCTAssertEqual(updated.active?.systemPrompt, "")
        }
    }

    func testNoLocalOrMismatchedOfferCanBeClaimed() async throws {
        for (find, replacement) in [("win#fixture", "another"), ("paired", "other"),
                                    ("https:", "http:"), ("api.example.com", "127.0.0.1"),
                                    ("api.example.com", "my.local"), ("llm", "asr"),
                                    ("api.example.com", "someone@api.example.com"),
                                    ("api.example.com", "api.example.com?x=y"),
                                    (#""one","two""#, "")] {
            let f = ImportFixture()
            f.offer = fixtureOffer.replacingOccurrences(of: find, with: replacement)
            do {
                _ = try await f.importer.pending()
                XCTFail("Must reject \(replacement)")
            } catch { XCTAssertEqual((error as? SyncCoreError)?.code, "INVALID_PROVIDER_TRANSFER") }
            XCTAssertEqual(f.actions, ["pending"])
        }
    }

    func testMissingKeyOrDifferentGrantAndLocalVersionFailAtomically() throws {
        let offer = try JSONDecoder().decode(ProviderOffer.self, from: Data(fixtureOffer.utf8))
        let other = fixtureOffer.replacingOccurrences(of: "approved", with: "different")
        let otherOffer = try JSONDecoder().decode(ProviderOffer.self, from: Data(other.utf8))
        let original = LlmLibrary()
        let review = try original.preview(offer)
        for keys in [[:], ["other": "wrong"], ["cloud": "line\nbreak"], ["cloud": ""]] {
            XCTAssertThrowsError(try original.importing(ProviderDelivery(offer: offer, keys: keys),
                                                        reviewed: review, replace: true))
        }
        let wrongGrant = ProviderDelivery(offer: otherOffer, keys: ["cloud": "fictional"])
        XCTAssertThrowsError(try original.importing(wrongGrant, reviewed: review, replace: true))
        let good = ProviderDelivery(offer: offer, keys: ["cloud": "fictional"])
        let committed = try original.importing(good, reviewed: review, replace: true)
        XCTAssertThrowsError(try committed.importing(good, reviewed: review, replace: true))
        XCTAssertThrowsError(try LlmLibrary.decode(Data("broken".utf8)))
    }
}
