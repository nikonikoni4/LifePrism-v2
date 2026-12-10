import Foundation
import Security

/// URLSessionDelegate enforcing pre-transmission leaf DER SHA-256 certificate pinning
/// and unconditionally refusing HTTP redirects.
public final class PinnedTlsSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    public let expectedFingerprint: String
    private let lock = NSLock()
    private var lastObservedMismatch: String?

    public init(expectedFingerprint: String) throws {
        self.expectedFingerprint = try validateSha256(expectedFingerprint, code: "INVALID_CERT_FINGERPRINT")
        super.init()
    }

    public func clearPinMismatch() {
        lock.lock()
        lastObservedMismatch = nil
        lock.unlock()
    }

    public func consumePinMismatch() -> String? {
        lock.lock()
        defer { lock.unlock() }
        let val = lastObservedMismatch
        lastObservedMismatch = nil
        return val
    }

    private func recordPinMismatch(_ observed: String) {
        lock.lock()
        lastObservedMismatch = observed
        lock.unlock()
    }

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust
        else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        var chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate]
        if chain == nil || chain?.isEmpty == true {
            // Some iOS builds populate the certificate chain lazily only after evaluation.
            _ = SecTrustEvaluateWithError(trust, nil)
            chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate]
        }
        guard let leaf = chain?.first else {
            recordPinMismatch("<missing-certificate>")
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        let der = SecCertificateCopyData(leaf) as Data
        guard !der.isEmpty else {
            recordPinMismatch("<empty-certificate>")
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        let actual = sha256Hex(der)
        guard constantTimeUTF8Equal(actual, expectedFingerprint) else {
            recordPinMismatch(actual)
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Never follow redirects (prevents Bearer token leakage or downgrade to http://).
        completionHandler(nil)
    }
}

private func makePinnedSession(
    delegate: PinnedTlsSessionDelegate,
    timeoutSeconds: TimeInterval
) -> URLSession {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.httpCookieAcceptPolicy = .never
    cfg.httpShouldSetCookies = false
    cfg.urlCache = nil
    cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    cfg.waitsForConnectivity = false
    cfg.timeoutIntervalForRequest = timeoutSeconds
    cfg.timeoutIntervalForResource = max(timeoutSeconds * 4, 120)
    cfg.tlsMinimumSupportedProtocolVersion = .TLSv12
    return URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
}

private func validateHttpsBaseURL(_ raw: String) throws -> URL {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let stripped = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
    guard let url = URL(string: stripped),
          let scheme = url.scheme?.lowercased(),
          scheme == "https",
          let host = url.host,
          !host.isEmpty
    else {
        throw SyncCoreError.validation(
            code: "TLS_REQUIRED",
            detail: "Sync host URL must be a valid https:// URL, got '\(raw)'"
        )
    }
    return url
}

private func makeWireEncoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    return encoder
}

private func decodeErrorEnvelope(data: Data, statusCode: Int) -> (code: String, detail: String) {
    if let env = try? JSONDecoder().decode(ErrorEnvelopeWire.self, from: data) {
        let code = env.code ?? "HTTP_\(statusCode)"
        let detail = env.detail ?? "HTTP \(statusCode)"
        return (code, detail)
    }
    if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
        let code = (obj["code"] as? String) ?? "HTTP_\(statusCode)"
        let detail: String
        if let strDetail = obj["detail"] as? String {
            detail = strDetail
        } else if let rawDetail = obj["detail"],
                  JSONSerialization.isValidJSONObject(rawDetail),
                  let encoded = try? JSONSerialization.data(withJSONObject: rawDetail),
                  let encodedStr = String(data: encoded, encoding: .utf8)
        {
            detail = encodedStr
        } else {
            detail = "HTTP \(statusCode)"
        }
        return (code, detail)
    }
    let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    return ("HTTP_\(statusCode)", (text?.isEmpty == false ? text! : "HTTP \(statusCode)"))
}

private func mapHttpStatusError(statusCode: Int, data: Data) -> SyncCoreError {
    let (code, detail) = decodeErrorEnvelope(data: data, statusCode: statusCode)
    switch statusCode {
    case 400, 401, 403, 413, 422, 429:
        return .validation(code: code, detail: detail)
    case 404:
        return .notFound(code: code, detail: detail)
    case 409:
        return .conflict(code: code, detail: detail)
    default:
        if statusCode >= 500 && (code.hasPrefix("BLOB_") || code == "DATA_INTEGRITY_ERROR") {
            return .dataIntegrity(code: code, detail: detail)
        }
        return .network(statusCode: statusCode, code: code, detail: detail)
    }
}

private func performPinnedRequest(
    session: URLSession,
    delegate: PinnedTlsSessionDelegate,
    request: URLRequest
) async throws -> (Data, HTTPURLResponse) {
    delegate.clearPinMismatch()
    let data: Data
    let response: URLResponse
    do {
        (data, response) = try await session.data(for: request)
    } catch {
        if let observed = delegate.consumePinMismatch() {
            throw SyncCoreError.dataIntegrity(
                code: "TLS_PIN_MISMATCH",
                detail: "Sync host TLS fingerprint mismatch: expected \(delegate.expectedFingerprint), got \(observed)"
            )
        }
        throw SyncCoreError.network(
            statusCode: nil,
            code: "NETWORK_ERROR",
            detail: error.localizedDescription
        )
    }
    guard let httpResp = response as? HTTPURLResponse else {
        throw SyncCoreError.network(
            statusCode: nil,
            code: "INVALID_RESPONSE",
            detail: "Non-HTTP response received from sync host"
        )
    }
    return (data, httpResp)
}

/// Exchange a one-time pairing code for a per-device Bearer token over pinned HTTPS.
public func claimPairingCode(
    baseURLString: String,
    pinnedCertFingerprint: String,
    pairCode: String,
    displayName: String,
    clientInstanceId: String,
    timeoutSeconds: TimeInterval = 15.0
) async throws -> PairClaimResponseWire {
    let baseURL = try validateHttpsBaseURL(baseURLString)
    let delegate = try PinnedTlsSessionDelegate(expectedFingerprint: pinnedCertFingerprint)
    let session = makePinnedSession(delegate: delegate, timeoutSeconds: timeoutSeconds)
    defer { session.finishTasksAndInvalidate() }

    let endpoint = baseURL.appendingPathComponent("sync/v1/pair/claim")
    var req = URLRequest(url: endpoint)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let payload = PairClaimRequestWire(
        pairCode: pairCode.trimmingCharacters(in: .whitespacesAndNewlines),
        displayName: displayName.trimmingCharacters(in: .whitespacesAndNewlines),
        clientInstanceId: clientInstanceId
    )
    req.httpBody = try makeWireEncoder().encode(payload)

    let (data, httpResp) = try await performPinnedRequest(
        session: session,
        delegate: delegate,
        request: req
    )
    guard (200..<300).contains(httpResp.statusCode) else {
        throw mapHttpStatusError(statusCode: httpResp.statusCode, data: data)
    }
    do {
        return try JSONDecoder().decode(PairClaimResponseWire.self, from: data)
    } catch {
        throw SyncCoreError.validation(
            code: "INVALID_WIRE",
            detail: "Failed to decode PairClaimResponse: \(error)"
        )
    }
}

/// HTTPS LAN sync client enforcing leaf DER SHA-256 certificate pinning on every request.
public final class HttpSyncClient: SyncTransportProtocol, @unchecked Sendable {
    public let baseURL: URL
    public let pinnedCertFingerprint: String

    private let bearerHeader: String
    private let delegate: PinnedTlsSessionDelegate
    private let session: URLSession

    public init(
        baseURLString: String,
        pinnedCertFingerprint: String,
        bearerToken: String,
        timeoutSeconds: TimeInterval = 30.0
    ) throws {
        let trimmedToken = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bearerToken.isEmpty, utf8Equal(bearerToken, trimmedToken) else {
            throw SyncCoreError.validation(code: "INVALID_TOKEN", detail: "bearerToken must be non-empty trimmed")
        }
        self.baseURL = try validateHttpsBaseURL(baseURLString)
        self.delegate = try PinnedTlsSessionDelegate(expectedFingerprint: pinnedCertFingerprint)
        self.pinnedCertFingerprint = self.delegate.expectedFingerprint
        self.bearerHeader = "Bearer \(bearerToken)"
        self.session = makePinnedSession(delegate: self.delegate, timeoutSeconds: timeoutSeconds)
    }

    public func close() {
        session.finishTasksAndInvalidate()
    }

    deinit {
        session.invalidateAndCancel()
    }

    private func buildRequest(
        path: String,
        method: String,
        queryItems: [URLQueryItem] = [],
        contentType: String? = nil,
        body: Data? = nil
    ) throws -> URLRequest {
        guard var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false) else {
            throw SyncCoreError.validation(code: "INVALID_URL", detail: "Cannot build URL for path \(path)")
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw SyncCoreError.validation(code: "INVALID_URL", detail: "Invalid query URL for path \(path)")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(bearerHeader, forHTTPHeaderField: "Authorization")
        if let contentType = contentType {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        req.httpBody = body
        return req
    }

    public func hello() async throws -> SyncHello {
        let req = try buildRequest(path: "sync/v1/hello", method: "GET")
        let (data, httpResp) = try await performPinnedRequest(session: session, delegate: delegate, request: req)
        guard (200..<300).contains(httpResp.statusCode) else {
            throw mapHttpStatusError(statusCode: httpResp.statusCode, data: data)
        }
        do {
            return try JSONDecoder().decode(SyncHelloWire.self, from: data).toDomain()
        } catch let err as SyncCoreError {
            throw err
        } catch {
            throw SyncCoreError.validation(code: "INVALID_WIRE", detail: "Invalid SyncHello wire: \(error)")
        }
    }

    public func pullChanges(clientInstanceId: String, sinceSeq: Int64) async throws -> SyncChangesBatch {
        let req = try buildRequest(
            path: "sync/v1/changes",
            method: "GET",
            queryItems: [
                URLQueryItem(name: "client_instance_id", value: clientInstanceId),
                URLQueryItem(name: "since_seq", value: String(sinceSeq)),
            ]
        )
        let (data, httpResp) = try await performPinnedRequest(session: session, delegate: delegate, request: req)
        guard (200..<300).contains(httpResp.statusCode) else {
            throw mapHttpStatusError(statusCode: httpResp.statusCode, data: data)
        }
        do {
            return try JSONDecoder().decode(SyncChangesBatchWire.self, from: data).toDomain()
        } catch let err as SyncCoreError {
            throw err
        } catch {
            throw SyncCoreError.validation(code: "INVALID_WIRE", detail: "Invalid pull batch wire: \(error)")
        }
    }

    public func pushChanges(_ batch: SyncChangesBatch) async throws -> PushAck {
        let wireBody = try makeWireEncoder().encode(SyncChangesBatchWire(from: batch, hasMore: false))
        let req = try buildRequest(
            path: "sync/v1/changes",
            method: "POST",
            contentType: "application/json",
            body: wireBody
        )
        let (data, httpResp) = try await performPinnedRequest(session: session, delegate: delegate, request: req)
        guard (200..<300).contains(httpResp.statusCode) else {
            throw mapHttpStatusError(statusCode: httpResp.statusCode, data: data)
        }
        do {
            return try JSONDecoder().decode(PushAckWire.self, from: data).toDomain()
        } catch let err as SyncCoreError {
            throw err
        } catch {
            throw SyncCoreError.validation(code: "INVALID_WIRE", detail: "Invalid PushAck wire: \(error)")
        }
    }

    public func missingBlobs(_ sha256List: [String]) async throws -> [String] {
        let wireBody = try makeWireEncoder().encode(MissingBlobsRequestWire(sha256List: sha256List))
        let req = try buildRequest(
            path: "sync/v1/blobs/missing",
            method: "POST",
            contentType: "application/json",
            body: wireBody
        )
        let (data, httpResp) = try await performPinnedRequest(session: session, delegate: delegate, request: req)
        guard (200..<300).contains(httpResp.statusCode) else {
            throw mapHttpStatusError(statusCode: httpResp.statusCode, data: data)
        }
        do {
            let decoded = try JSONDecoder().decode(MissingBlobsResponseWire.self, from: data)
            return try decoded.missing.map { try validateSha256($0) }
        } catch let err as SyncCoreError {
            throw err
        } catch {
            throw SyncCoreError.validation(code: "INVALID_WIRE", detail: "Invalid missing_blobs wire: \(error)")
        }
    }

    public func downloadBlobChunk(sha256: String, offset: Int64, length: Int) async throws -> BlobChunk? {
        let checked = try validateSha256(sha256)
        let maxAllowed = min(max(length, 0), SyncProtocolConstants.maxBlobChunkBytes)
        let req = try buildRequest(
            path: "sync/v1/blobs/\(checked)/chunks",
            method: "GET",
            queryItems: [
                URLQueryItem(name: "offset", value: String(offset)),
                URLQueryItem(name: "length", value: String(length)),
            ]
        )
        let (data, httpResp) = try await performPinnedRequest(session: session, delegate: delegate, request: req)
        if httpResp.statusCode == 404 {
            let (code, _) = decodeErrorEnvelope(data: data, statusCode: 404)
            if code == "BLOB_NOT_FOUND" {
                return nil
            }
            throw mapHttpStatusError(statusCode: 404, data: data)
        }
        guard (200..<300).contains(httpResp.statusCode) else {
            throw mapHttpStatusError(statusCode: httpResp.statusCode, data: data)
        }
        guard data.count <= maxAllowed else {
            throw SyncCoreError.dataIntegrity(
                code: "BLOB_CHUNK_INVALID",
                detail: "Downloaded chunk (\(data.count) bytes) exceeded allowed \(maxAllowed)"
            )
        }
        guard let rawSha = httpResp.value(forHTTPHeaderField: "X-Blob-Sha256"),
              let rawOffset = httpResp.value(forHTTPHeaderField: "X-Blob-Offset"),
              let rawTotal = httpResp.value(forHTTPHeaderField: "X-Blob-Total-Size"),
              let rawEof = httpResp.value(forHTTPHeaderField: "X-Blob-EOF"),
              let hdrOffset = Int64(rawOffset.trimmingCharacters(in: .whitespaces)),
              let hdrTotal = Int64(rawTotal.trimmingCharacters(in: .whitespaces))
        else {
            throw SyncCoreError.dataIntegrity(
                code: "BLOB_CHUNK_INVALID",
                detail: "Missing or malformed X-Blob-* response headers for \(checked)"
            )
        }
        let hdrSha = try validateSha256(rawSha.trimmingCharacters(in: .whitespaces))
        let eofLower = rawEof.trimmingCharacters(in: .whitespaces).lowercased()
        guard eofLower == "true" || eofLower == "false" else {
            throw SyncCoreError.dataIntegrity(
                code: "BLOB_CHUNK_INVALID",
                detail: "Invalid X-Blob-EOF header: '\(rawEof)'"
            )
        }
        return BlobChunk(
            sha256: hdrSha,
            offset: hdrOffset,
            totalSize: hdrTotal,
            data: data,
            eof: eofLower == "true"
        )
    }

    public func blobUploadOffset(sha256: String) async throws -> Int64 {
        let checked = try validateSha256(sha256)
        let req = try buildRequest(path: "sync/v1/blobs/\(checked)/upload-offset", method: "GET")
        let (data, httpResp) = try await performPinnedRequest(session: session, delegate: delegate, request: req)
        guard (200..<300).contains(httpResp.statusCode) else {
            throw mapHttpStatusError(statusCode: httpResp.statusCode, data: data)
        }
        do {
            let wire = try JSONDecoder().decode(BlobUploadOffsetResponseWire.self, from: data)
            guard utf8Equal(wire.sha256, checked) else {
                throw SyncCoreError.dataIntegrity(
                    code: "BLOB_OFFSET_INVALID",
                    detail: "Upload offset sha256 mismatch: expected \(checked), got \(wire.sha256)"
                )
            }
            return wire.offset
        } catch let err as SyncCoreError {
            throw err
        } catch {
            throw SyncCoreError.dataIntegrity(code: "BLOB_OFFSET_INVALID", detail: "Invalid upload-offset wire: \(error)")
        }
    }

    public func uploadBlobChunk(sha256: String, offset: Int64, data chunkData: Data) async throws -> Int64 {
        let checked = try validateSha256(sha256)
        let req = try buildRequest(
            path: "sync/v1/blobs/\(checked)/chunks",
            method: "PUT",
            queryItems: [URLQueryItem(name: "offset", value: String(offset))],
            contentType: "application/octet-stream",
            body: chunkData
        )
        let (data, httpResp) = try await performPinnedRequest(session: session, delegate: delegate, request: req)
        guard (200..<300).contains(httpResp.statusCode) else {
            throw mapHttpStatusError(statusCode: httpResp.statusCode, data: data)
        }
        do {
            let wire = try JSONDecoder().decode(BlobChunkAckResponseWire.self, from: data)
            guard utf8Equal(wire.sha256, checked) else {
                throw SyncCoreError.dataIntegrity(
                    code: "BLOB_OFFSET_INVALID",
                    detail: "Upload chunk ack sha256 mismatch"
                )
            }
            return wire.nextOffset
        } catch let err as SyncCoreError {
            throw err
        } catch {
            throw SyncCoreError.dataIntegrity(code: "BLOB_OFFSET_INVALID", detail: "Invalid chunk ack wire: \(error)")
        }
    }

    public func finalizeBlobUpload(sha256: String) async throws {
        let checked = try validateSha256(sha256)
        let req = try buildRequest(path: "sync/v1/blobs/\(checked)/finalize", method: "POST")
        let (data, httpResp) = try await performPinnedRequest(session: session, delegate: delegate, request: req)
        guard (200..<300).contains(httpResp.statusCode) else {
            throw mapHttpStatusError(statusCode: httpResp.statusCode, data: data)
        }
        do {
            let wire = try JSONDecoder().decode(BlobFinalizeResponseWire.self, from: data)
            guard wire.committed && utf8Equal(wire.sha256, checked) else {
                throw SyncCoreError.dataIntegrity(
                    code: "BLOB_FINALIZE_INVALID",
                    detail: "Unexpected finalize response for \(checked)"
                )
            }
        } catch let err as SyncCoreError {
            throw err
        } catch {
            throw SyncCoreError.dataIntegrity(code: "BLOB_FINALIZE_INVALID", detail: "Invalid finalize wire: \(error)")
        }
    }
}
