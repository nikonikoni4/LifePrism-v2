import Foundation
import LifePrismAdapters
import LifePrismBootstrap
import LifePrismShared
import XCTest

final class SyncRecoveryTests: XCTestCase {
    private let validFp = String(repeating: "a", count: 64)
    private let otherFp = String(repeating: "b", count: 64)

    private func makeCredential(baseUrl: String = "https://192.168.1.10:64306") -> PairedHostCredential {
        PairedHostCredential(
            hostInstanceId: "win-host-1",
            clientInstanceId: "ios-client-1",
            baseUrl: baseUrl,
            pinnedCertFingerprint: validFp,
            bearerToken: "tok_secret_value",
            peerId: "peer-1",
            displayName: "My-Windows-PC",
            pairedAt: "2026-12-25T10:00:00.000000Z"
        )
    }

    func testPlanSyncHostCandidatesPrefersMatchingBonjourThenFallsBackToPersisted() {
        let cred = makeCredential(baseUrl: "https://192.168.1.10:64306/")
        let matchingNew = DiscoveredSyncHost(
            serviceName: "svc-new",
            hostInstanceId: "win-host-1",
            protocolVersion: 2,
            certFingerprint: validFp,
            host: "192.168.1.42",
            port: 64306
        )
        let matchingDup = DiscoveredSyncHost(
            serviceName: "svc-dup",
            hostInstanceId: "win-host-1",
            protocolVersion: 2,
            certFingerprint: validFp,
            host: "192.168.1.10",
            port: 64306
        )
        let wrongFingerprint = DiscoveredSyncHost(
            serviceName: "svc-bad-fp",
            hostInstanceId: "win-host-1",
            protocolVersion: 2,
            certFingerprint: otherFp,
            host: "192.168.1.99",
            port: 64306
        )
        let otherHost = DiscoveredSyncHost(
            serviceName: "svc-other",
            hostInstanceId: "win-host-2",
            protocolVersion: 2,
            certFingerprint: validFp,
            host: "192.168.1.88",
            port: 64306
        )

        let planned = planSyncHostCandidates(
            overrideBaseURL: nil,
            discoveredHosts: [wrongFingerprint, otherHost, matchingNew, matchingDup],
            pairedCredential: cred
        )
        XCTAssertEqual(planned, [
            "https://192.168.1.42:64306",
            "https://192.168.1.10:64306",
        ])

        // Manual override replaces automatic candidates cleanly.
        let overridden = planSyncHostCandidates(
            overrideBaseURL: "  https://10.0.0.5:64306/  ",
            discoveredHosts: [matchingNew],
            pairedCredential: cred
        )
        XCTAssertEqual(overridden, ["https://10.0.0.5:64306"])
    }

    func testClassifySyncErrorSeparatesCredentialFailuresFromReachability() {
        let unauth = classifySyncError(SyncCoreError.validation(code: "SYNC_UNAUTHORIZED", detail: "revoked"))
        if case .credentialInvalid(_, let failFast) = unauth {
            XCTAssertTrue(failFast)
        } else {
            XCTFail("Expected fail-fast credentialInvalid for SYNC_UNAUTHORIZED")
        }

        let pinMismatch = classifySyncError(SyncCoreError.dataIntegrity(code: "TLS_PIN_MISMATCH", detail: "pin"))
        if case .credentialInvalid(_, let failFast) = pinMismatch {
            XCTAssertFalse(failFast)
        } else {
            XCTFail("Expected non-fail-fast credentialInvalid for TLS_PIN_MISMATCH")
        }

        let netErr = classifySyncError(SyncCoreError.network(statusCode: nil, code: "NETWORK_ERROR", detail: "timeout"))
        if case .unreachable = netErr {
            // expected
        } else {
            XCTFail("Expected unreachable for network error")
        }
    }

    func testNormalizeSyncBaseURLTrimsWhitespaceAndTrailingSlash() {
        XCTAssertEqual(normalizeSyncBaseURL("  https://192.168.1.2:64306/ "), "https://192.168.1.2:64306")
        XCTAssertNil(normalizeSyncBaseURL("   "))
        XCTAssertNil(normalizeSyncBaseURL(nil))
    }

    func testSyncRequestWireCodableMatchesBackendSnakeCaseContract() throws {
        let waitJSON = """
        {"request":{"request_id":"req_abc123","requested_at":"2026-12-25T12:00:00.000000Z","expires_at":"2026-12-25T12:00:30.000000Z"}}
        """
        let decoded = try JSONDecoder().decode(SyncRequestWaitResponseWire.self, from: Data(waitJSON.utf8))
        XCTAssertEqual(decoded.request?.requestId, "req_abc123")
        XCTAssertEqual(decoded.request?.requestedAt, "2026-12-25T12:00:00.000000Z")
        XCTAssertEqual(decoded.request?.expiresAt, "2026-12-25T12:00:30.000000Z")

        let emptyWait = try JSONDecoder().decode(SyncRequestWaitResponseWire.self, from: Data("{\"request\":null}".utf8))
        XCTAssertNil(emptyWait.request)

        let complete = SyncRequestCompleteRequestWire(
            requestId: "req_abc123",
            status: "completed",
            pulledRows: 4,
            pushedRows: 2,
            blobsDownloaded: 1,
            blobsUploaded: 0,
            converged: true,
            errorDetail: nil
        )
        let encoded = try JSONEncoder().encode(complete)
        let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(dict["request_id"] as? String, "req_abc123")
        XCTAssertEqual(dict["status"] as? String, "completed")
        XCTAssertEqual(dict["pulled_rows"] as? Int, 4)
        XCTAssertEqual(dict["pushed_rows"] as? Int, 2)
        XCTAssertEqual(dict["blobs_downloaded"] as? Int, 1)
        XCTAssertEqual(dict["blobs_uploaded"] as? Int, 0)
        XCTAssertEqual(dict["converged"] as? Bool, true)
    }

    func testHomeLayoutDefaultIncludesSyncWidgetAndSupportsHalfWidthAndLegacyDecode() throws {
        let def = HomeLayoutConfig.default
        XCTAssertTrue(def.enabledModules.contains(.syncConnection))
        XCTAssertTrue(def.isWide(.syncConnection))

        let halfLayout = HomeLayoutConfig(
            enabledModules: [.recentDiary, .moodOverview, .syncConnection],
            wideModules: [.recentDiary]
        )
        XCTAssertFalse(halfLayout.isWide(.syncConnection))

        // Legacy saved home_layout_v1 JSON without "sync" must keep decoding cleanly.
        let legacyJSON = """
        {"enabledModules":["diary","mood","commitments","activity"],"wideModules":["diary","activity"]}
        """
        let decoded = try JSONDecoder().decode(HomeLayoutConfig.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.enabledModules, [.recentDiary, .moodOverview, .commitments, .activitySunburst])
        XCTAssertFalse(decoded.isWide(.syncConnection))
    }
}
