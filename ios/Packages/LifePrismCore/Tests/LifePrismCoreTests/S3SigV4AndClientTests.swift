import CryptoKit
import Foundation
import LifePrismAdapters
import LifePrismShared
import SyncContext
import XCTest

#if canImport(Darwin)
import Darwin
#endif

final class S3SigV4AndClientTests: XCTestCase {
    private func repoRootURL(filePath: StaticString = #filePath) -> URL {
        URL(fileURLWithPath: "\(filePath)")
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    // MARK: - Character-for-Character SigV4 Parity Against Python Botocore Golden Vectors

    func testSigV4MatchesBotocoreGoldenVectorsCharacterForCharacter() throws {
        let url = repoRootURL().appendingPathComponent("contracts/fixtures/s3_sigv4_v1.json")
        let data = try Data(contentsOf: url)
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let vectors = try XCTUnwrap(root["vectors"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(vectors.count, 9)

        for vec in vectors {
            let name = try XCTUnwrap(vec["name"] as? String)
            let styleRaw = try XCTUnwrap(vec["addressing_style"] as? String)
            let cfg = try S3Config(
                endpoint: try XCTUnwrap(vec["endpoint"] as? String),
                region: try XCTUnwrap(vec["region"] as? String),
                bucket: try XCTUnwrap(vec["bucket"] as? String),
                addressingStyle: try XCTUnwrap(S3AddressingStyle(rawValue: styleRaw))
            )
            let creds = try S3Credentials(
                accessKeyId: try XCTUnwrap(vec["access_key_id"] as? String),
                secretAccessKey: try XCTUnwrap(vec["secret_access_key"] as? String)
            )
            let body = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(vec["body_b64"] as? String)))
            let extra = try XCTUnwrap(vec["extra_signed_headers"] as? [String: String])

            let signed = try S3SigV4Signer.signRawRequest(
                method: try XCTUnwrap(vec["method"] as? String),
                config: cfg,
                credentials: creds,
                encodedPath: try XCTUnwrap(vec["raw_path"] as? String),
                encodedQuery: try XCTUnwrap(vec["raw_query"] as? String),
                extraHeaders: extra,
                body: body,
                amzDate: try XCTUnwrap(vec["amz_date"] as? String)
            )
            XCTAssertEqual(signed.payloadSha256, vec["expected_payload_sha256"] as? String, "payload hash mismatch in \(name)")
            XCTAssertEqual(signed.signedHeadersList, vec["expected_signed_headers"] as? String, "signed headers mismatch in \(name)")
            XCTAssertEqual(signed.authorizationHeader, vec["expected_authorization"] as? String, "Authorization mismatch in \(name)")
            XCTAssertEqual(signed.url.absoluteString, vec["url"] as? String, "URL mismatch in \(name)")
        }
    }

    func testProductionPlaintextHTTPAndCredentialRedaction() throws {
        XCTAssertThrowsError(
            try S3Config(endpoint: "http://127.0.0.1:9000", region: "us-east-1", bucket: "lifeprism-test")
        ) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "S3_TLS_REQUIRED")
        }
        XCTAssertThrowsError(
            try S3Config(
                endpoint: "http://s3.example.com",
                region: "us-east-1",
                bucket: "lifeprism-test",
                allowInsecureLoopbackHTTP: true
            )
        ) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "S3_TLS_REQUIRED")
        }
        let creds = try S3Credentials(accessKeyId: "AKIA_SECRET_ID", secretAccessKey: "SK_SECRET_VALUE")
        XCTAssertFalse(String(describing: creds).contains("AKIA_SECRET_ID"))
        XCTAssertFalse(String(describing: creds).contains("SK_SECRET_VALUE"))
    }

    // MARK: - Loopback FakeS3 End-to-End Integration & Fault Injection Tests

    #if canImport(Darwin)
    private func withResponseServer(
        _ check: (LoopbackFakeS3Server, S3Client) async throws -> Void
    ) async throws {
        let server = try LoopbackFakeS3Server(bucket: "lifeprism-test")
        defer { server.stop() }
        let cfg = try S3Config(endpoint: server.endpoint, region: "us-east-1", bucket: server.bucket,
                               addressingStyle: .path, allowInsecureLoopbackHTTP: true)
        let client = try S3Client(config: cfg, credentials: S3Credentials(accessKeyId: "AK1", secretAccessKey: "SK1"))
        defer { client.close() }
        try await check(server, client)
    }

    func testLargeAttachmentHeadAndFinalRange() async throws {
        try await withResponseServer { _, client in
            // Even one 4 MiB plaintext chunk is larger than 4 MiB once sealed.
            let step = S3WalConstants.downloadRangeStepBytes
            let size = try expectedLpb2CiphertextSize(plainSize: step)
            let data = Data(repeating: 0x5a, count: Int(size))
            let key = "blobs/large.lpb"
            let put = try await client.putObject(relKey: key, body: data)
            let head = try await client.headObject(relKey: key)
            XCTAssertEqual(head?.contentLength, size)
            XCTAssertEqual(head?.etag, put.etag)
            let first = try await client.getObject(relKey: key, ifMatch: put.etag, byteRange: (0, step - 1))
            let tail = try await client.getObject(relKey: key, ifMatch: put.etag, byteRange: (step, size - 1))
            XCTAssertEqual(first?.body, Data(data.prefix(Int(step))))
            XCTAssertEqual(tail?.body, Data(data.suffix(Int(size - step))))
        }
    }

    func testNotModifiedLengthDescribesRepresentationOnly() async throws {
        try await withResponseServer { _, client in
            let key = "items/unchanged.lpe"
            let put = try await client.putObject(relKey: key, body: Data(repeating: 1, count: 128))
            let unchanged = try await client.getObject(relKey: key, ifNoneMatch: put.etag, maxBytes: 1)
            XCTAssertEqual(unchanged?.notModified, true)
        }
    }

    func testSmallRangeAndStreamErrorsKeepTheirStatus() async throws {
        try await withResponseServer { server, client in
            let key = "items/tail.lpb"
            _ = try await client.putObject(relKey: key, body: Data(repeating: 1, count: 32))
            for omitLength in [false, true] {
                server.omitGetLength = omitLength
                // The last range can be shorter than the provider's 412/404 XML.
                do {
                    _ = try await client.getObject(relKey: key, ifMatch: "\"stale\"", byteRange: (31, 31))
                    XCTFail("Expected a version conflict")
                } catch let error as SyncCoreError { XCTAssertEqual(error.code, "S3_PRECONDITION_FAILED") }
                let missing = try await client.getObject(relKey: "items/missing.lpb", byteRange: (0, 0))
                XCTAssertNil(missing)
                server.denyProbeRead = true
                let sink = DataBufferWriter()
                do {
                    _ = try await client.getObjectStream(relKey: key, sink: sink, maxBytes: 1)
                    XCTFail("Expected access denied")
                } catch let error as SyncCoreError { XCTAssertEqual(error.code, "S3_ACCESS_DENIED") }
                XCTAssertTrue(sink.buffer.isEmpty)
                server.denyProbeRead = false
            }
        }
    }

    func testActualObjectAndErrorBodyLimitsStillApply() async throws {
        try await withResponseServer { server, client in
            let key = "items/large.lpe"
            _ = try await client.putObject(relKey: key, body: Data(repeating: 0, count: 17))
            server.oversizeGetErrorKeys.insert("items/huge-error.lpe")
            for omitLength in [false, true] {
                server.omitGetLength = omitLength
                do {
                    _ = try await client.getObject(relKey: key, maxBytes: 16)
                    XCTFail("Object exceeded its read budget")
                } catch let error as SyncCoreError { XCTAssertEqual(error.code, "S3_RESPONSE_TOO_LARGE") }
                let sink = DataBufferWriter()
                do {
                    _ = try await client.getObjectStream(relKey: "items/huge-error.lpe", sink: sink, maxBytes: 1)
                    XCTFail("Unexpectedly accepted an oversized error body")
                } catch let error as SyncCoreError { XCTAssertEqual(error.code, "S3_RESPONSE_TOO_LARGE") }
                XCTAssertTrue(sink.buffer.isEmpty)
            }
        }
    }
    #endif

    func testLoopbackFakeS3PrimitivesProbeAndFaultInjections() async throws {
        #if canImport(Darwin)
        let server = try LoopbackFakeS3Server(bucket: "lifeprism-test")
        defer { server.stop() }

        let cfg = try S3Config(
            endpoint: server.endpoint,
            region: "us-east-1",
            bucket: "lifeprism-test",
            prefix: "vault-pfx",
            addressingStyle: .path,
            tlsMode: .system,
            allowInsecureLoopbackHTTP: true
        )
        let creds = try S3Credentials(accessKeyId: "AK1", secretAccessKey: "SK1")
        let client = try S3Client(config: cfg, credentials: creds)
        defer { client.close() }

        // 1. Complete capability probe passes (incl. concurrent race & Multipart conditional create)
        let report = await client.probeCapabilities(probeId: "swift-probe-1")
        XCTAssertTrue(report.writable, "Probe failed: \(report.detail)")
        XCTAssertFalse(report.readOnlyRestoreOnly)
        XCTAssertTrue(report.concurrentCreateRaceSafe)
        XCTAssertTrue(report.multipartIfNoneMatchSupported)

        // 2. HTTP 200 embedded XML <Error><Code>PreconditionFailed</Code> on CompleteMultipartUpload
        server.completeMp200XmlError = true
        let report200 = await client.probeCapabilities(probeId: "swift-probe-2")
        XCTAssertTrue(report200.writable, "200-XML probe failed: \(report200.detail)")
        server.completeMp200XmlError = false

        // 3. 304 NotModified vs 302 Redirect blocked
        let putR = try await client.putObject(relKey: "items/a.lpe", body: Data("hello-swift-s3".utf8), ifNoneMatch: "*")
        let got304 = try await client.getObject(relKey: "items/a.lpe", ifNoneMatch: putR.etag)
        XCTAssertEqual(got304?.notModified, true)

        server.redirectKeys.insert("vault-pfx/items/redir.lpe")
        do {
            _ = try await client.getObject(relKey: "items/redir.lpe")
            XCTFail("Expected S3_REDIRECT_BLOCKED")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "S3_REDIRECT_BLOCKED")
        }

        // 4. Streaming GetObject + >4 MiB error response cap on GetObject 403!
        let sink = DataBufferWriter()
        let streamRes = try await client.getObjectStream(relKey: "items/a.lpe", sink: sink)
        XCTAssertEqual(streamRes?.contentLength, 14)
        XCTAssertEqual(sink.buffer, Data("hello-swift-s3".utf8))

        server.oversizeGetErrorKeys.insert("vault-pfx/items/bigerr.lpe")
        do {
            _ = try await client.getObject(relKey: "items/bigerr.lpe")
            XCTFail("Expected S3_RESPONSE_TOO_LARGE on >4 MiB GetObject 403 error body")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "S3_RESPONSE_TOO_LARGE")
        }

        // 5. XXE rejected
        server.xxeKeys.insert("vault-pfx/items/xxe.lpe")
        do {
            _ = try await client.getObject(relKey: "items/xxe.lpe")
            XCTFail("Expected S3_UNSAFE_XML")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "S3_UNSAFE_XML")
        }

        // 6. Range returning HTTP 200 rejected
        server.rangeReturnFull200 = true
        do {
            _ = try await client.getObject(relKey: "items/a.lpe", byteRange: (0, 3))
            XCTFail("Expected S3_RANGE_UNSUPPORTED")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "S3_RANGE_UNSUPPORTED")
        }
        server.rangeReturnFull200 = false

        // 7. Multi-page ListObjectsV2 & multi-page ListParts resume
        server.seedBulkKeys(prefix: "vault-pfx/bulk/", count: 1050)
        var allKeys: [String] = []
        var tok: String? = nil
        while true {
            let page = try await client.listObjects(prefix: "bulk/", continuationToken: tok)
            allKeys.append(contentsOf: page.objects.map(\.relKey))
            if !page.isTruncated { break }
            tok = page.nextContinuationToken
        }
        XCTAssertEqual(allKeys.count, 1050)

        let uid = try await client.createMultipartUpload(relKey: "blobs/mp.lpb")
        var parts: [S3UploadedPart] = []
        for pn in 1...5 {
            parts.append(try await client.uploadPart(relKey: "blobs/mp.lpb", uploadId: uid, partNumber: pn, body: Data("p\(pn)".utf8)))
        }
        let listed = try await client.listParts(relKey: "blobs/mp.lpb", uploadId: uid)
        XCTAssertEqual(listed.map(\.partNumber), [1, 2, 3, 4, 5])
        _ = try await client.completeMultipartUpload(relKey: "blobs/mp.lpb", uploadId: uid, parts: parts, ifNoneMatch: "*")
        let gotMp = try await client.getObject(relKey: "blobs/mp.lpb")
        XCTAssertEqual(gotMp?.body, Data("p1p2p3p4p5".utf8))

        // 8. Stalled pagination rejected
        server.stallPagination = true
        do {
            _ = try await client.listObjects(prefix: "bulk/", continuationToken: "0")
            XCTFail("Expected S3_PAGINATION_STALLED")
        } catch let err as SyncCoreError {
            XCTAssertEqual(err.code, "S3_PAGINATION_STALLED")
        }
        server.stallPagination = false

        // A provider ignoring conditions must still allow verified basic read/write.
        server.disableConditionalWrites = true
        let limited = await client.probeCapabilities(probeId: "swift-probe-limited")
        XCTAssertTrue(limited.writable, limited.detail)
        XCTAssertFalse(limited.readOnlyRestoreOnly)
        XCTAssertFalse(limited.putIfNoneMatchSupported)
        XCTAssertFalse(limited.concurrentCreateRaceSafe)
        XCTAssertFalse(limited.putIfMatchSupported)
        XCTAssertFalse(limited.multipartIfNoneMatchSupported)
        XCTAssertTrue(limited.rangeIfMatchSupported)
        XCTAssertFalse(limited.failedChecks.isEmpty)

        let guarded = try S3Client(config: cfg, credentials: creds, capabilities: limited)
        defer { guarded.close() }
        let first = try await guarded.putObject(relKey: "guard.bin", body: Data("first".utf8), ifNoneMatch: "*")
        do {
            _ = try await guarded.putObject(relKey: "guard.bin", body: Data("overwrite".utf8), ifNoneMatch: "*")
            XCTFail("Expected a local duplicate rejection")
        } catch let err as SyncCoreError { XCTAssertEqual(err.code, "S3_PRECONDITION_FAILED") }
        do {
            _ = try await guarded.putObject(relKey: "guard.bin", body: Data("stale".utf8), ifMatch: "stale")
            XCTFail("Expected a local stale update rejection")
        } catch let err as SyncCoreError { XCTAssertEqual(err.code, "S3_PRECONDITION_FAILED") }
        _ = try await guarded.putObject(relKey: "guard.bin", body: Data("valid".utf8), ifMatch: first.etag)
        let guardedBody = try await guarded.getObject(relKey: "guard.bin")
        XCTAssertEqual(guardedBody?.body, Data("valid".utf8))
        let reprobe = await guarded.probeCapabilities()
        XCTAssertFalse(reprobe.putIfNoneMatchSupported)
        server.rejectConditionalHeaders = true
        let unsupported = await client.probeCapabilities()
        XCTAssertTrue(unsupported.writable, unsupported.detail)
        let fallback = try S3Client(config: cfg, credentials: creds, capabilities: unsupported)
        defer { fallback.close() }
        let initial = try await fallback.putObject(relKey: "fallback.bin", body: Data("first".utf8), ifNoneMatch: "*")
        _ = try await fallback.putObject(relKey: "fallback.bin", body: Data("next".utf8), ifMatch: initial.etag)
        let upload = try await fallback.createMultipartUpload(relKey: "fallback-mp.bin")
        let piece = try await fallback.uploadPart(relKey: "fallback-mp.bin", uploadId: upload, partNumber: 1, body: Data("sample".utf8))
        _ = try await fallback.completeMultipartUpload(relKey: "fallback-mp.bin", uploadId: upload, parts: [piece], ifNoneMatch: "*")
        server.rejectConditionalHeaders = false
        server.denyProbeRead = true
        let denied = await client.probeCapabilities(probeId: "swift-probe-denied")
        XCTAssertFalse(denied.writable)
        XCTAssertTrue(denied.readOnlyRestoreOnly)
        XCTAssertTrue(denied.failedChecks.contains("S3_ACCESS_DENIED"))
        #else
        throw XCTSkip("Loopback socket test requires Darwin")
        #endif
    }
}

#if canImport(Darwin)
/// Minimal multi-threaded loopback HTTP/1.1 FakeS3 server for deterministic Swift client tests.
final class LoopbackFakeS3Server: @unchecked Sendable {
    let bucket: String
    private let listenFd: Int32
    let port: UInt16
    var endpoint: String { "http://127.0.0.1:\(port)" }

    private let lock = NSLock()
    private var running = true
    private var objects: [String: (Data, String)] = [:]
    private var uploads: [String: (String, [Int: (Data, String)])] = [:]
    private var uploadSeq = 0

    var disableConditionalWrites = false
    var denyProbeRead = false
    var rejectConditionalHeaders = false
    var completeMp200XmlError = false
    var rangeReturnFull200 = false
    var omitGetLength = false
    private var rejectedOffset: Int?
    var deniedRangeStart: Int? {
        get { lock.withLock { rejectedOffset } }
        set { lock.withLock { rejectedOffset = newValue } }
    }
    var stallPagination = false
    var redirectKeys: Set<String> = []
    var xxeKeys: Set<String> = []
    var oversizeGetErrorKeys: Set<String> = []

    init(bucket: String) throws {
        self.bucket = bucket
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "FakeS3", code: 1) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindRc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRc == 0, Darwin.listen(fd, 32) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "FakeS3", code: 2)
        }
        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = Darwin.getsockname(fd, $0, &addrLen)
            }
        }
        self.listenFd = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop()
        }
    }

    func seedBulkKeys(prefix: String, count: Int) {
        lock.lock()
        for i in 0..<count {
            objects[String(format: "%@k-%04d.lpe", prefix, i)] = (Data("x".utf8), "\"\(i)\"")
        }
        lock.unlock()
    }

    func stop() {
        lock.lock()
        running = false
        lock.unlock()
        Darwin.shutdown(listenFd, SHUT_RDWR)
        Darwin.close(listenFd)
    }

    private func acceptLoop() {
        while true {
            var clientAddr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFd = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFd, $0, &len)
                }
            }
            if clientFd < 0 {
                lock.lock()
                let stillRunning = running
                lock.unlock()
                if !stillRunning { break }
                continue
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(fd: clientFd)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { Darwin.close(fd) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        let sep = Data("\r\n\r\n".utf8)

        while raw.range(of: sep) == nil {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { return }
            raw.append(buf, count: n)
        }
        guard let sepRange = raw.range(of: sep) else { return }
        let headerData = raw.subdata(in: 0..<sepRange.lowerBound)
        var bodyData = raw.subdata(in: sepRange.upperBound..<raw.count)

        guard let headerStr = String(data: headerData, encoding: .utf8) else { return }
        let lines = headerStr.components(separatedBy: "\r\n")
        guard let reqLine = lines.first else { return }
        let reqParts = reqLine.split(separator: " ").map(String.init)
        guard reqParts.count >= 2 else { return }
        let method = reqParts[0].uppercased()
        let rawTarget = reqParts[1]

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }
        let contentLen = Int(headers["content-length"] ?? "0") ?? 0
        while bodyData.count < contentLen {
            let n = Darwin.read(fd, &buf, min(buf.count, contentLen - bodyData.count))
            if n <= 0 { break }
            bodyData.append(buf, count: n)
        }
        if bodyData.count > contentLen {
            bodyData = bodyData.prefix(contentLen)
        }

        let (status, respHeaders, respBody) = route(method: method, target: rawTarget, headers: headers, body: bodyData)
        var respStr = "HTTP/1.1 \(status) OK\r\nConnection: close\r\n"
        var finalHdrs = respHeaders
        if finalHdrs["Content-Length"] == nil && !(method == "GET" && omitGetLength) {
            finalHdrs["Content-Length"] = String(respBody.count)
        }
        for (k, v) in finalHdrs {
            respStr += "\(k): \(v)\r\n"
        }
        respStr += "\r\n"
        var wire = Data(respStr.utf8)
        if method != "HEAD" {
            wire.append(respBody)
        }
        wire.withUnsafeBytes { rawPtr in
            guard let base = rawPtr.baseAddress else { return }
            var sent = 0
            while sent < wire.count {
                let w = Darwin.write(fd, base.advanced(by: sent), wire.count - sent)
                if w <= 0 { break }
                sent += w
            }
        }
    }

    private func extractKey(from path: String) -> String {
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        if trimmed == bucket { return "" }
        if trimmed.hasPrefix(bucket + "/") {
            return String(trimmed.dropFirst(bucket.count + 1)).removingPercentEncoding ?? ""
        }
        return trimmed.removingPercentEncoding ?? ""
    }

    private func parseQuery(_ query: String?) -> [String: String] {
        guard let q = query, !q.isEmpty else { return [:] }
        var out: [String: String] = [:]
        for item in q.split(separator: "&") {
            if let eq = item.firstIndex(of: "=") {
                let k = String(item[..<eq]).removingPercentEncoding ?? String(item[..<eq])
                let v = String(item[item.index(after: eq)...]).removingPercentEncoding ?? String(item[item.index(after: eq)...])
                out[k] = v
            } else {
                let k = String(item).removingPercentEncoding ?? String(item)
                out[k] = ""
            }
        }
        return out
    }

    private func xmlError(_ code: String, _ msg: String = "err") -> Data {
        Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?><Error><Code>\(code)</Code><Message>\(msg)</Message></Error>".utf8)
    }

    private func route(method: String, target: String, headers: [String: String], body: Data) -> (Int, [String: String], Data) {
        let parts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let path = parts[0]
        let qs = parseQuery(parts.count > 1 ? parts[1] : nil)
        let key = extractKey(from: path)

        if rejectConditionalHeaders, method == "PUT" || method == "POST",
           headers["if-none-match"] != nil || headers["if-match"] != nil {
            return (501, ["Content-Type": "application/xml"], xmlError("NotImplemented"))
        }
        if method == "GET", denyProbeRead {
            return (403, ["Content-Type": "application/xml"], xmlError("AccessDenied"))
        }
        if method == "HEAD" {
            lock.lock(); let obj = objects[key]; lock.unlock()
            guard let obj else { return (404, ["Content-Length": "0"], Data()) }
            return (200, ["ETag": obj.1, "Content-Length": String(obj.0.count)], Data())
        }

        if method == "GET" {
            if qs["list-type"] == "2" {
                let pfx = qs["prefix"] ?? ""
                let maxK = min(Int(qs["max-keys"] ?? "1000") ?? 1000, 500)
                let tok = qs["continuation-token"]
                lock.lock()
                let matched = objects.keys.filter { $0.hasPrefix(pfx) }.sorted()
                let start = tok.flatMap(Int.init) ?? 0
                let end = min(start + maxK, matched.count)
                let pageKeys = start < matched.count ? Array(matched[start..<end]) : []
                let isTrunc = end < matched.count || stallPagination
                let nextTok = stallPagination ? (tok ?? "0") : (isTrunc ? String(end) : "")
                let entries = pageKeys.map { k -> String in
                    let (d, e) = objects[k]!
                    return "<Contents><Key>\(k)</Key><Size>\(d.count)</Size><ETag>\(e)</ETag></Contents>"
                }.joined()
                lock.unlock()
                let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><ListBucketResult>"
                    + "<IsTruncated>\(isTrunc ? "true" : "false")</IsTruncated>"
                    + (isTrunc ? "<NextContinuationToken>\(nextTok)</NextContinuationToken>" : "")
                    + entries + "</ListBucketResult>"
                return (200, ["Content-Type": "application/xml"], Data(xml.utf8))
            }

            if let uid = qs["uploadId"] {
                let marker = Int(qs["part-number-marker"] ?? "0") ?? 0
                lock.lock()
                guard let up = uploads[uid] else {
                    lock.unlock()
                    return (404, ["Content-Type": "application/xml"], xmlError("NoSuchUpload"))
                }
                let pns = up.1.keys.filter { $0 > marker }.sorted()
                let pagePns = Array(pns.prefix(2))
                let isTrunc = pns.count > 2
                let nextM = pagePns.last ?? marker
                let partsXml = pagePns.map { pn -> String in
                    let (d, e) = up.1[pn]!
                    return "<Part><PartNumber>\(pn)</PartNumber><ETag>\(e)</ETag><Size>\(d.count)</Size></Part>"
                }.joined()
                lock.unlock()
                let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><ListPartsResult>"
                    + "<IsTruncated>\(isTrunc ? "true" : "false")</IsTruncated>"
                    + "<NextPartNumberMarker>\(nextM)</NextPartNumberMarker>"
                    + partsXml + "</ListPartsResult>"
                return (200, ["Content-Type": "application/xml"], Data(xml.utf8))
            }

            if redirectKeys.contains(key) {
                return (302, ["Location": "https://evil.example.net/hijack"], Data())
            }
            if oversizeGetErrorKeys.contains(key) {
                var huge = Data("<Error><Code>AccessDenied</Code><Message>".utf8)
                huge.append(Data(repeating: 0x41, count: S3CryptoConstants.maxControlBodyBytes + 128 * 1024))
                huge.append(Data("</Message></Error>".utf8))
                return (403, ["Content-Type": "application/xml"], huge)
            }
            if xxeKeys.contains(key) {
                return (403, ["Content-Type": "application/xml"], Data("<?xml version=\"1.0\"?><!DOCTYPE x [<!ENTITY a \"b\">]><Error><Code>AccessDenied</Code></Error>".utf8))
            }
            lock.lock(); let obj = objects[key]; lock.unlock()
            guard let (data, etag) = obj else {
                return (404, ["Content-Type": "application/xml"], xmlError("NoSuchKey"))
            }
            if let inm = headers["if-none-match"], inm.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) == etag.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) {
                return (304, ["ETag": etag, "Content-Length": String(data.count)], Data())
            }
            if let im = headers["if-match"], im.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) != etag.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) {
                return (412, ["Content-Type": "application/xml"], xmlError("PreconditionFailed"))
            }
            if let rng = headers["range"] {
                if rangeReturnFull200 { return (200, ["ETag": etag], data) }
                let spec = rng.replacingOccurrences(of: "bytes=", with: "").split(separator: "-")
                let s = Int(spec[0])!, e = Int(spec[1])!
                if deniedRangeStart == s {
                    return (403, ["Content-Type": "application/xml"], xmlError("AccessDenied"))
                }
                let slice = data.subdata(in: s..<(e + 1))
                return (206, ["ETag": etag, "Content-Range": "bytes \(s)-\(e)/\(data.count)"], slice)
            }
            return (200, ["ETag": etag], data)
        }

        if method == "PUT" {
            let etag = "\"\(sha256Hex(body).prefix(32))\""
            if let uid = qs["uploadId"], let pnStr = qs["partNumber"], let pn = Int(pnStr) {
                lock.lock()
                guard var up = uploads[uid] else {
                    lock.unlock()
                    return (404, ["Content-Type": "application/xml"], xmlError("NoSuchUpload"))
                }
                up.1[pn] = (body, etag)
                uploads[uid] = up
                lock.unlock()
                return (200, ["ETag": etag], Data())
            }
            lock.lock()
            let existing = objects[key]
            if !disableConditionalWrites {
                if headers["if-none-match"] == "*" && existing != nil {
                    lock.unlock()
                    return (412, ["Content-Type": "application/xml"], xmlError("PreconditionFailed"))
                }
                if let im = headers["if-match"] {
                    let cur = existing?.1.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    if cur != im.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) {
                        lock.unlock()
                        return (412, ["Content-Type": "application/xml"], xmlError("PreconditionFailed"))
                    }
                }
            }
            objects[key] = (body, etag)
            lock.unlock()
            return (200, ["ETag": etag], Data())
        }

        if method == "POST" {
            if qs["uploads"] != nil {
                lock.lock()
                uploadSeq += 1
                let uid = "up~\(uploadSeq)+a/b=c"
                uploads[uid] = (key, [:])
                lock.unlock()
                let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><InitiateMultipartUploadResult><UploadId>\(uid)</UploadId></InitiateMultipartUploadResult>"
                return (200, ["Content-Type": "application/xml"], Data(xml.utf8))
            }
            if let uid = qs["uploadId"] {
                lock.lock()
                guard let up = uploads[uid] else {
                    lock.unlock()
                    return (404, ["Content-Type": "application/xml"], xmlError("NoSuchUpload"))
                }
                if !disableConditionalWrites && headers["if-none-match"] == "*" && objects[key] != nil {
                    lock.unlock()
                    if completeMp200XmlError {
                        return (200, ["Content-Type": "application/xml"], xmlError("PreconditionFailed", "200-embedded"))
                    }
                    return (412, ["Content-Type": "application/xml"], xmlError("PreconditionFailed"))
                }
                var combined = Data()
                for pn in up.1.keys.sorted() { combined.append(up.1[pn]!.0) }
                let etag = "\"\(sha256Hex(combined).prefix(32))-mp\""
                objects[key] = (combined, etag)
                uploads.removeValue(forKey: uid)
                lock.unlock()
                let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><CompleteMultipartUploadResult><ETag>\(etag)</ETag></CompleteMultipartUploadResult>"
                return (200, ["Content-Type": "application/xml"], Data(xml.utf8))
            }
            return (400, ["Content-Type": "application/xml"], xmlError("InvalidRequest"))
        }

        if method == "DELETE" {
            lock.lock()
            if let uid = qs["uploadId"] {
                uploads.removeValue(forKey: uid)
            } else {
                objects.removeValue(forKey: key)
            }
            lock.unlock()
            return (204, [:], Data())
        }

        return (405, [:], Data())
    }
}
#endif
