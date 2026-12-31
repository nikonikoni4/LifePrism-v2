import Foundation
import LifePrismAdapters
import LifePrismShared
import SyncContext
import XCTest

/// Opt-in real S3 provider compatibility & Python<->Swift live interop test suite.
/// Skips automatically unless `LIFEPRISM_LIVE_S3_ENDPOINT`, `LIFEPRISM_LIVE_S3_BUCKET`,
/// `LIFEPRISM_LIVE_S3_ACCESS_KEY`, and `LIFEPRISM_LIVE_S3_SECRET_KEY` are set.
final class S3LiveProviderInteropTests: XCTestCase {
    func testLiveProviderCapabilitiesAndRoundTrip() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let endpoint = env["LIFEPRISM_LIVE_S3_ENDPOINT"],
              let bucket = env["LIFEPRISM_LIVE_S3_BUCKET"],
              let ak = env["LIFEPRISM_LIVE_S3_ACCESS_KEY"],
              let sk = env["LIFEPRISM_LIVE_S3_SECRET_KEY"],
              !endpoint.isEmpty, !bucket.isEmpty, !ak.isEmpty, !sk.isEmpty
        else {
            throw XCTSkip("Set LIFEPRISM_LIVE_S3_* env vars to run live Swift S3 provider verification")
        }

        let style = S3AddressingStyle(rawValue: env["LIFEPRISM_LIVE_S3_ADDRESSING_STYLE"] ?? "path") ?? .path
        let tlsMode = S3TlsMode(rawValue: env["LIFEPRISM_LIVE_S3_TLS_MODE"] ?? "system") ?? .system
        let cfg = try S3Config(
            endpoint: endpoint,
            region: env["LIFEPRISM_LIVE_S3_REGION"] ?? "us-east-1",
            bucket: bucket,
            prefix: env["LIFEPRISM_LIVE_S3_PREFIX"] ?? "lifeprism-live-matrix-swift",
            addressingStyle: style,
            tlsMode: tlsMode,
            caCertPem: env["LIFEPRISM_LIVE_S3_CA_CERT_PEM"],
            pinnedCertFingerprint: env["LIFEPRISM_LIVE_S3_PINNED_SHA256"],
            allowInsecureLoopbackHTTP: env["LIFEPRISM_LIVE_S3_ALLOW_LOOPBACK_HTTP"]?.lowercased() == "true"
        )
        let client = try S3Client(config: cfg, credentials: try S3Credentials(accessKeyId: ak, secretAccessKey: sk))
        defer { client.close() }

        let report = await client.probeCapabilities()
        XCTAssertTrue(report.failedChecks.isEmpty, "Live S3 provider lacks full protection: \(report.detail)")
        XCTAssertTrue(report.writable, "Live S3 provider failed probe: \(report.detail)")

        let runId = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let key = "live/\(runId)/a b+c%20中文~-_.lpe"
        let res = try await client.putObject(relKey: key, body: Data("swift-live-ok".utf8), ifNoneMatch: "*")
        defer { Task { try? await client.deleteObject(relKey: key) } }
        let got = try await client.getObject(relKey: key, ifMatch: res.etag)
        XCTAssertEqual(got?.body, Data("swift-live-ok".utf8))
    }
}
