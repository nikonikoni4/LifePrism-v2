import Foundation
import LifePrismShared
import Security
import SyncContext

/// URLSessionDelegate enforcing pre-transmission leaf DER SHA-256 certificate pinning,
/// streaming response byte limits, and unconditional HTTP redirect refusal.
public final class PinnedTlsSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, URLSessionDataDelegate, @unchecked Sendable {
    private struct TaskEntry {
        let maxBytes: Int
        var response: HTTPURLResponse?
        var data: Data
        var overflowError: SyncCoreError?
        var pinMismatch: String?
        var cancelledByCaller: Bool
        var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    }

    public let expectedFingerprint: String
    private let lock = NSLock()
    private var lastObservedMismatch: String?
    private var tasks: [Int: TaskEntry] = [:]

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
        for id in tasks.keys {
            tasks[id]?.pinMismatch = observed
        }
        lock.unlock()
    }

    private func markCancelled(taskId: Int) {
        lock.lock()
        tasks[taskId]?.cancelledByCaller = true
        lock.unlock()
    }

    fileprivate func performRequest(
        session: URLSession,
        request: URLRequest,
        maxResponseBytes: Int
    ) async throws -> (Data, HTTPURLResponse) {
        let task = session.dataTask(with: request)
        let taskId = task.taskIdentifier

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                lock.lock()
                lastObservedMismatch = nil
                tasks[taskId] = TaskEntry(
                    maxBytes: max(maxResponseBytes, 1),
                    response: nil,
                    data: Data(),
                    overflowError: nil,
                    pinMismatch: nil,
                    cancelledByCaller: false,
                    continuation: continuation
                )
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.markCancelled(taskId: taskId)
            task.cancel()
        }
    }

    public func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let httpResp = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        let id = dataTask.taskIdentifier
        lock.lock()
        if var entry = tasks[id] {
            entry.response = httpResp
            let expected = httpResp.expectedContentLength
            if expected > 0 && expected > Int64(entry.maxBytes) {
                entry.overflowError = SyncCoreError.dataIntegrity(
                    code: "RESPONSE_TOO_LARGE",
                    detail: "Response Content-Length (\(expected) bytes) exceeds ceiling of \(entry.maxBytes) bytes"
                )
                tasks[id] = entry
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            if expected > 0 && expected <= Int64(entry.maxBytes) {
                entry.data.reserveCapacity(Int(expected))
            }
            tasks[id] = entry
        }
        lock.unlock()
        completionHandler(.allow)
    }

    public func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        let id = dataTask.taskIdentifier
        var exceeded = false
        lock.lock()
        if var entry = tasks[id] {
            if entry.data.count + data.count > entry.maxBytes {
                entry.overflowError = SyncCoreError.dataIntegrity(
                    code: "RESPONSE_TOO_LARGE",
                    detail: "Streamed response exceeded ceiling of \(entry.maxBytes) bytes"
                )
                entry.data.removeAll(keepingCapacity: false)
                tasks[id] = entry
                exceeded = true
            } else {
                entry.data.append(data)
                tasks[id] = entry
            }
        }
        lock.unlock()
        if exceeded {
            dataTask.cancel()
        }
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        let id = task.taskIdentifier
        lock.lock()
        let entry = tasks.removeValue(forKey: id)
        let sessionPinMismatch = lastObservedMismatch
        if entry?.pinMismatch != nil || sessionPinMismatch != nil {
            lastObservedMismatch = nil
        }
        lock.unlock()

        guard let continuation = entry?.continuation else { return }

        if let overflow = entry?.overflowError {
            continuation.resume(throwing: overflow)
            return
        }
        if let error = error {
            if let observed = entry?.pinMismatch ?? sessionPinMismatch {
                continuation.resume(throwing: SyncCoreError.dataIntegrity(
                    code: "TLS_PIN_MISMATCH",
                    detail: "Sync host TLS fingerprint mismatch: expected \(expectedFingerprint), got \(observed)"
                ))
                return
            }
            if entry?.cancelledByCaller == true && (error as NSError).code == NSURLErrorCancelled {
                continuation.resume(throwing: CancellationError())
                return
            }
            continuation.resume(throwing: SyncCoreError.network(
                statusCode: nil,
                code: "NETWORK_ERROR",
                detail: error.localizedDescription
            ))
            return
        }
        guard let httpResp = entry?.response else {
            continuation.resume(throwing: SyncCoreError.network(
                statusCode: nil,
                code: "INVALID_RESPONSE",
                detail: "Non-HTTP response received from sync host"
            ))
            return
        }
        continuation.resume(returning: (entry?.data ?? Data(), httpResp))
    }

    public func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        lock.lock()
        let orphaned = Array(tasks.values)
        tasks.removeAll()
        lock.unlock()
        for entry in orphaned {
            guard let continuation = entry.continuation else { continue }
            if entry.cancelledByCaller {
                continuation.resume(throwing: CancellationError())
            } else {
                continuation.resume(throwing: SyncCoreError.network(
                    statusCode: nil,
                    code: "SESSION_INVALIDATED",
                    detail: error?.localizedDescription ?? "URLSession invalidated while request was in flight"
                ))
            }
        }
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

private func decodeErrorEnvelope(data: Data, statusCode: Int) -> (code: String, detail: String, envelope: ErrorEnvelopeWire?) {
    if let env = try? JSONDecoder().decode(ErrorEnvelopeWire.self, from: data) {
        let code = env.code ?? "HTTP_\(statusCode)"
        let detail = env.detail ?? "HTTP \(statusCode)"
        return (code, detail, env)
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
        return (code, detail, nil)
    }
    let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    return ("HTTP_\(statusCode)", (text?.isEmpty == false ? text! : "HTTP \(statusCode)"), nil)
}

private func mapHttpStatusError(statusCode: Int, data: Data) -> SyncCoreError {
    let (code, detail, env) = decodeErrorEnvelope(data: data, statusCode: statusCode)
    switch statusCode {
    case 413:
        return .payloadTooLarge(
            code: code,
            detail: detail,
            table: env?.table,
            pk: env?.pk,
            syncSeq: env?.syncSeq,
            limitBytes: env?.limitBytes
        )
    case 400, 401, 403, 422, 429:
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
    request: URLRequest,
    maxResponseBytes: Int = SyncProtocolConstants.maxJsonResponseBytes
) async throws -> (Data, HTTPURLResponse) {
    try await delegate.performRequest(
        session: session,
        request: request,
        maxResponseBytes: maxResponseBytes
    )
}

public struct DeviceProfileExchangeRequestWire: Codable, Sendable, Equatable {
    public let instanceId: String
    public let deviceName: String
    public let platform: String

    enum CodingKeys: String, CodingKey {
        case instanceId = "instance_id"
        case deviceName = "device_name"
        case platform
    }

    public init(instanceId: String, deviceName: String, platform: DevicePlatform = .ios) {
        self.instanceId = instanceId
        self.deviceName = deviceName
        self.platform = platform.rawValue
    }
}

public struct DeviceProfileExchangeResponseWire: Codable, Sendable, Equatable {
    public let instanceId: String
    public let deviceName: String
    public let platform: String

    enum CodingKeys: String, CodingKey {
        case instanceId = "instance_id"
        case deviceName = "device_name"
        case platform
    }

    public func toDomain() -> LocalDeviceProfile {
        LocalDeviceProfile(
            instanceId: instanceId,
            deviceName: deviceName,
            platform: DevicePlatform(rawValue: platform) ?? .unknown
        )
    }
}

public struct SyncRequestOfferWire: Codable, Sendable, Equatable {
    public let requestId: String
    public let requestedAt: String
    public let expiresAt: String

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case requestedAt = "requested_at"
        case expiresAt = "expires_at"
    }

    public init(requestId: String, requestedAt: String, expiresAt: String) {
        self.requestId = requestId
        self.requestedAt = requestedAt
        self.expiresAt = expiresAt
    }
}

public struct SyncRequestWaitResponseWire: Codable, Sendable, Equatable {
    public let request: SyncRequestOfferWire?

    public init(request: SyncRequestOfferWire?) {
        self.request = request
    }
}

public struct SyncRequestCompleteRequestWire: Codable, Sendable, Equatable {
    public let requestId: String
    public let status: String
    public let pulledRows: Int
    public let pushedRows: Int
    public let blobsDownloaded: Int
    public let blobsUploaded: Int
    public let converged: Bool
    public let errorDetail: String?

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case status
        case pulledRows = "pulled_rows"
        case pushedRows = "pushed_rows"
        case blobsDownloaded = "blobs_downloaded"
        case blobsUploaded = "blobs_uploaded"
        case converged
        case errorDetail = "error_detail"
    }

    public init(
        requestId: String,
        status: String,
        pulledRows: Int = 0,
        pushedRows: Int = 0,
        blobsDownloaded: Int = 0,
        blobsUploaded: Int = 0,
        converged: Bool = true,
        errorDetail: String? = nil
    ) {
        self.requestId = requestId
        self.status = status
        self.pulledRows = pulledRows
        self.pushedRows = pushedRows
        self.blobsDownloaded = blobsDownloaded
        self.blobsUploaded = blobsUploaded
        self.converged = converged
        self.errorDetail = errorDetail
    }
}

/// Exchange a one-time pairing code for a per-device Bearer token over pinned HTTPS.
public func claimPairingCode(
    baseURLString: String,
    pinnedCertFingerprint: String,
    pairCode: String,
    displayName: String,
    clientInstanceId: String,
    expectedHostInstanceId: String? = nil,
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
        request: req,
        maxResponseBytes: 64 * 1024
    )
    guard (200..<300).contains(httpResp.statusCode) else {
        throw mapHttpStatusError(statusCode: httpResp.statusCode, data: data)
    }
    let decoded: PairClaimResponseWire
    do {
        decoded = try JSONDecoder().decode(PairClaimResponseWire.self, from: data)
    } catch {
        throw SyncCoreError.validation(
            code: "INVALID_WIRE",
            detail: "Failed to decode PairClaimResponse: \(error)"
        )
    }
    guard utf8Equal(decoded.peerInstanceId, clientInstanceId) else {
        throw SyncCoreError.validation(
            code: "PAIR_RESPONSE_MISMATCH",
            detail: "Host returned unexpected peer_instance_id '\(decoded.peerInstanceId)' (expected '\(clientInstanceId)')"
        )
    }
    guard decoded.protocolVersion == SyncProtocolConstants.protocolVersion else {
        throw SyncCoreError.validation(
            code: "UNSUPPORTED_SYNC_PROTOCOL",
            detail: "Host returned unsupported protocol_version=\(decoded.protocolVersion) (local requires v\(SyncProtocolConstants.protocolVersion)); please upgrade both Windows and iOS clients"
        )
    }
    if let expectedHost = expectedHostInstanceId?.trimmingCharacters(in: .whitespacesAndNewlines),
       !expectedHost.isEmpty,
       !utf8Equal(decoded.hostInstanceId, expectedHost)
    {
        throw SyncCoreError.conflict(
            code: "PEER_INSTANCE_MISMATCH",
            detail: "Paired host_instance_id '\(decoded.hostInstanceId)' does not match expected '\(expectedHost)'"
        )
    }
    return decoded
}

/// HTTPS LAN sync client enforcing leaf DER SHA-256 certificate pinning on every request.
public final class HttpSyncClient: SyncTransportProtocol, @unchecked Sendable {
    public let baseURL: URL
    public let pinnedCertFingerprint: String

    private let bearerHeader: String
    private let delegate: PinnedTlsSessionDelegate
    private let session: URLSession
    private let sessionLeaseLock = NSLock()
    private var activeSessionLease: LanSyncSessionLease?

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

    public func cancelAndClose() {
        session.invalidateAndCancel()
    }

    deinit {
        session.invalidateAndCancel()
    }

    private func buildRequest(
        path: String,
        method: String,
        queryItems: [URLQueryItem] = [],
        additionalHeaders: [String: String] = [:],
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
        for (name, value) in additionalHeaders {
            req.setValue(value, forHTTPHeaderField: name)
        }
        if let contentType = contentType {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        req.httpBody = body
        return req
    }

    enum ProviderAction: String { case pending, claim, decline, confirm }

    public func personalTransfer(_ body: Data) async throws -> Data {
        guard body.count <= 600_000 else {
            throw SyncCoreError.validation(code: "TRANSFER_TOO_LARGE", detail: "分片过大")
        }
        let request = try buildRequest(path: "sync/v1/personal-transfer", method: "POST",
            additionalHeaders: ["Cache-Control": "no-store"], contentType: "application/json", body: body)
        let (data, response) = try await performPinnedRequest(session: session, delegate: delegate,
            request: request, maxResponseBytes: 600_000)
        guard response.statusCode == 200 else {
            throw SyncCoreError.network(statusCode: response.statusCode, code: "TRANSFER_DENIED",
                                        detail: "请检查配对和电脑上的文件传输开关")
        }
        return data
    }

    /// This route is deliberately outside SyncTransportProtocol and the background sync engine.
    public enum S3TransferAction: String, Sendable { case create, pending, claim, confirm, decline }

    public func s3Transfer(_ action: S3TransferAction, fields: [String: String] = [:]) async throws -> Data {
        let body = action == .pending ? nil : try JSONEncoder().encode(fields)
        guard (body?.count ?? 0) <= 4096 else {
            throw SyncCoreError.validation(code: "TRANSFER_TOO_LARGE", detail: "授权内容过大")
        }
        let request = try buildRequest(path: "sync/v1/s3-config-transfers/\(action.rawValue)",
            method: action == .pending ? "GET" : "POST", additionalHeaders: ["Cache-Control": "no-store"],
            contentType: body == nil ? nil : "application/json", body: body)
        let (data, response) = try await performPinnedRequest(session: session, delegate: delegate,
            request: request, maxResponseBytes: 4096)
        guard response.statusCode == 200 else {
            throw SyncCoreError.network(statusCode: response.statusCode, code: "S3_TRANSFER_FAILED", detail: "授权已失效，请重新授权")
        }
        return data
    }

    func providerTransfer(_ action: ProviderAction, grantId: String? = nil) async throws -> Data {
        let body = try grantId.map { try makeWireEncoder().encode(["grant_id": $0]) }
        let request = try buildRequest(
            path: "sync/v1/provider-transfers/\(action.rawValue)",
            method: action == .pending ? "GET" : "POST",
            additionalHeaders: ["Cache-Control": "no-store"],
            contentType: body == nil ? nil : "application/json",
            body: body
        )
        let (data, response) = try await performPinnedRequest(
            session: session, delegate: delegate, request: request, maxResponseBytes: 1024 * 1024
        )
        guard response.statusCode == 200 else {
            // Never pass response bodies, which may contain secrets, to diagnostic strings.
            throw SyncCoreError.network(
                statusCode: response.statusCode, code: "PROVIDER_TRANSFER_FAILED",
                detail: response.statusCode == 401 ? "配对凭据已失效。" : "授权不可用，请检查电脑版本并重新授权。"
            )
        }
        return data
    }

    public func hello() async throws -> SyncHello {
        let req = try buildRequest(path: "sync/v1/hello", method: "GET")
        let (data, httpResp) = try await performPinnedRequest(
            session: session,
            delegate: delegate,
            request: req,
            maxResponseBytes: 64 * 1024
        )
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

    /// Bidirectionally exchange human-readable device names over LAN without breaking `/hello`.
    /// Returns `nil` when talking to a legacy Windows host that does not expose `/device-profile` (404).
    public func exchangeDeviceProfile(
        instanceId: String,
        deviceName: String,
        platform: DevicePlatform = .ios
    ) async throws -> LocalDeviceProfile? {
        let payload = DeviceProfileExchangeRequestWire(
            instanceId: instanceId,
            deviceName: deviceName,
            platform: platform
        )
        let req = try buildRequest(
            path: "sync/v1/device-profile",
            method: "POST",
            additionalHeaders: ["Cache-Control": "no-store"],
            contentType: "application/json",
            body: try makeWireEncoder().encode(payload)
        )
        let (data, httpResp) = try await performPinnedRequest(
            session: session,
            delegate: delegate,
            request: req,
            maxResponseBytes: 16 * 1024
        )
        if httpResp.statusCode == 404 {
            return nil
        }
        guard (200..<300).contains(httpResp.statusCode) else {
            throw mapHttpStatusError(statusCode: httpResp.statusCode, data: data)
        }
        do {
            return try JSONDecoder().decode(DeviceProfileExchangeResponseWire.self, from: data).toDomain()
        } catch {
            throw SyncCoreError.validation(
                code: "INVALID_DEVICE_PROFILE",
                detail: "Invalid DeviceProfileExchangeResponse wire: \(error)"
            )
        }
    }

    public func waitForSyncRequest(timeoutSeconds: Double = 20.0) async throws -> SyncRequestOfferWire? {
        let clamped = max(0.0, min(timeoutSeconds, 25.0))
        let req = try buildRequest(
            path: "sync/v1/sync-requests/wait",
            method: "GET",
            queryItems: [URLQueryItem(name: "timeout", value: String(format: "%.1f", clamped))],
            additionalHeaders: ["Cache-Control": "no-store"]
        )
        let (data, httpResp) = try await performPinnedRequest(
            session: session,
            delegate: delegate,
            request: req,
            maxResponseBytes: 64 * 1024
        )
        guard (200..<300).contains(httpResp.statusCode) else {
            throw mapHttpStatusError(statusCode: httpResp.statusCode, data: data)
        }
        do {
            return try JSONDecoder().decode(SyncRequestWaitResponseWire.self, from: data).request
        } catch {
            throw SyncCoreError.validation(code: "INVALID_WIRE", detail: "Invalid sync request wait wire: \(error)")
        }
    }

    public func completeSyncRequest(_ report: SyncRequestCompleteRequestWire) async throws {
        let body = try makeWireEncoder().encode(report)
        let req = try buildRequest(
            path: "sync/v1/sync-requests/complete",
            method: "POST",
            additionalHeaders: ["Cache-Control": "no-store"],
            contentType: "application/json",
            body: body
        )
        let (data, httpResp) = try await performPinnedRequest(
            session: session,
            delegate: delegate,
            request: req,
            maxResponseBytes: 64 * 1024
        )
        guard (200..<300).contains(httpResp.statusCode) else {
            throw mapHttpStatusError(statusCode: httpResp.statusCode, data: data)
        }
    }

    private func activeSessionHeaders() -> [String: String] {
        sessionLeaseLock.lock()
        let lease = activeSessionLease
        sessionLeaseLock.unlock()
        guard let lease else { return [:] }
        return [
            SyncProtocolConstants.lanSessionHeaderName: lease.sessionId,
            SyncProtocolConstants.lanLeaseGenHeaderName: String(lease.leaseGeneration),
        ]
    }

    private func setActiveSessionLease(_ lease: LanSyncSessionLease?) {
        sessionLeaseLock.lock()
        activeSessionLease = lease
        sessionLeaseLock.unlock()
    }

    public func acquireSession(
        ttlSeconds: Double = SyncProtocolConstants.defaultLanSessionTtlSeconds
    ) async throws -> LanSyncSessionLease? {
        let req = try buildRequest(
            path: "sync/v1/sessions/acquire",
            method: "POST",
            additionalHeaders: ["Cache-Control": "no-store"],
            contentType: "application/json",
            body: try makeWireEncoder().encode(LanSessionAcquireRequestWire(ttlSeconds: ttlSeconds))
        )
        let (data, httpResp) = try await performPinnedRequest(
            session: session,
            delegate: delegate,
            request: req,
            maxResponseBytes: 4 * 1024
        )
        if httpResp.statusCode == 404 {
            setActiveSessionLease(nil)
            return nil
        }
        guard (200..<300).contains(httpResp.statusCode) else {
            throw mapHttpStatusError(statusCode: httpResp.statusCode, data: data)
        }
        let lease: LanSyncSessionLease
        do {
            lease = try JSONDecoder().decode(LanSessionLeaseResponseWire.self, from: data).toDomain()
        } catch let err as SyncCoreError {
            throw err
        } catch {
            throw SyncCoreError.validation(code: "INVALID_WIRE", detail: "Invalid LAN session acquire wire: \(error)")
        }
        setActiveSessionLease(lease)
        return lease
    }

    public func heartbeatSession(
        sessionId: String,
        leaseGeneration: Int64,
        ttlSeconds: Double? = nil
    ) async throws -> LanSyncSessionLease {
        let req = try buildRequest(
            path: "sync/v1/sessions/heartbeat",
            method: "POST",
            additionalHeaders: ["Cache-Control": "no-store"],
            contentType: "application/json",
            body: try makeWireEncoder().encode(
                LanSessionHeartbeatRequestWire(
                    sessionId: sessionId,
                    leaseGeneration: leaseGeneration,
                    ttlSeconds: ttlSeconds
                )
            )
        )
        let (data, httpResp) = try await performPinnedRequest(
            session: session,
            delegate: delegate,
            request: req,
            maxResponseBytes: 4 * 1024
        )
        guard (200..<300).contains(httpResp.statusCode) else {
            throw mapHttpStatusError(statusCode: httpResp.statusCode, data: data)
        }
        let lease: LanSyncSessionLease
        do {
            lease = try JSONDecoder().decode(LanSessionLeaseResponseWire.self, from: data).toDomain()
        } catch let err as SyncCoreError {
            throw err
        } catch {
            throw SyncCoreError.validation(code: "INVALID_WIRE", detail: "Invalid LAN session heartbeat wire: \(error)")
        }
        setActiveSessionLease(lease)
        return lease
    }

    public func releaseSession(sessionId: String, leaseGeneration: Int64) async throws {
        defer { setActiveSessionLease(nil) }
        let req = try buildRequest(
            path: "sync/v1/sessions/release",
            method: "POST",
            additionalHeaders: ["Cache-Control": "no-store"],
            contentType: "application/json",
            body: try makeWireEncoder().encode(
                LanSessionReleaseRequestWire(sessionId: sessionId, leaseGeneration: leaseGeneration)
            )
        )
        let (data, httpResp) = try await performPinnedRequest(
            session: session,
            delegate: delegate,
            request: req,
            maxResponseBytes: 4 * 1024
        )
        if httpResp.statusCode == 404 {
            return
        }
        guard (200..<300).contains(httpResp.statusCode) else {
            throw mapHttpStatusError(statusCode: httpResp.statusCode, data: data)
        }
    }

    public func pullChanges(
        clientInstanceId: String,
        sinceSeq: Int64,
        upperSeq: Int64? = nil,
        maxBytes: Int? = nil
    ) async throws -> SyncChangesPage {
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "client_instance_id", value: clientInstanceId),
            URLQueryItem(name: "since_seq", value: String(sinceSeq)),
        ]
        if let upperSeq = upperSeq {
            queryItems.append(URLQueryItem(name: "upper_seq", value: String(upperSeq)))
        }
        if let maxBytes = maxBytes {
            queryItems.append(URLQueryItem(name: "max_bytes", value: String(maxBytes)))
        }
        var hdrs = activeSessionHeaders()
        hdrs[SyncProtocolConstants.protocolHeaderName] = String(SyncProtocolConstants.protocolVersion)
        let req = try buildRequest(
            path: "sync/v1/changes",
            method: "GET",
            queryItems: queryItems,
            additionalHeaders: hdrs
        )
        let (data, httpResp) = try await performPinnedRequest(
            session: session,
            delegate: delegate,
            request: req,
            maxResponseBytes: SyncProtocolConstants.maxJsonResponseBytes
        )
        guard (200..<300).contains(httpResp.statusCode) else {
            throw mapHttpStatusError(statusCode: httpResp.statusCode, data: data)
        }
        do {
            return try JSONDecoder().decode(SyncChangesPageWire.self, from: data).toDomain()
        } catch let err as SyncCoreError {
            throw err
        } catch {
            throw SyncCoreError.validation(code: "INVALID_WIRE", detail: "Invalid pull page wire: \(error)")
        }
    }

    public func pushChanges(_ batch: SyncChangesBatch) async throws -> PushAck {
        let wireBody: Data
        if let preEncoded = batch.encodedWireData {
            wireBody = preEncoded
        } else {
            wireBody = try makeWireEncoder().encode(SyncChangesBatchWire(from: batch, hasMore: false))
        }
        guard wireBody.count <= SyncProtocolConstants.maxChangesPayloadBytes else {
            throw SyncCoreError.payloadTooLarge(
                code: "PAYLOAD_TOO_LARGE",
                detail: "Push batch encoded size (\(wireBody.count) bytes) exceeds \(SyncProtocolConstants.maxChangesPayloadBytes)-byte ceiling",
                limitBytes: SyncProtocolConstants.maxChangesPayloadBytes
            )
        }
        var pushHdrs = activeSessionHeaders()
        pushHdrs[SyncProtocolConstants.protocolHeaderName] = String(SyncProtocolConstants.protocolVersion)
        let req = try buildRequest(
            path: "sync/v1/changes",
            method: "POST",
            additionalHeaders: pushHdrs,
            contentType: "application/json",
            body: wireBody
        )
        let (data, httpResp) = try await performPinnedRequest(
            session: session,
            delegate: delegate,
            request: req,
            maxResponseBytes: 64 * 1024
        )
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
            additionalHeaders: activeSessionHeaders(),
            contentType: "application/json",
            body: wireBody
        )
        let (data, httpResp) = try await performPinnedRequest(
            session: session,
            delegate: delegate,
            request: req,
            maxResponseBytes: 2 * 1024 * 1024
        )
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
            ],
            additionalHeaders: activeSessionHeaders()
        )
        let (data, httpResp) = try await performPinnedRequest(
            session: session,
            delegate: delegate,
            request: req,
            maxResponseBytes: max(maxAllowed, 64 * 1024)
        )
        if httpResp.statusCode == 404 {
            let (code, _, _) = decodeErrorEnvelope(data: data, statusCode: 404)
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
        let req = try buildRequest(
            path: "sync/v1/blobs/\(checked)/upload-offset",
            method: "GET",
            additionalHeaders: activeSessionHeaders()
        )
        let (data, httpResp) = try await performPinnedRequest(
            session: session,
            delegate: delegate,
            request: req,
            maxResponseBytes: 64 * 1024
        )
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
            additionalHeaders: activeSessionHeaders(),
            contentType: "application/octet-stream",
            body: chunkData
        )
        let (data, httpResp) = try await performPinnedRequest(
            session: session,
            delegate: delegate,
            request: req,
            maxResponseBytes: 64 * 1024
        )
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
        let req = try buildRequest(
            path: "sync/v1/blobs/\(checked)/finalize",
            method: "POST",
            additionalHeaders: activeSessionHeaders()
        )
        let (data, httpResp) = try await performPinnedRequest(
            session: session,
            delegate: delegate,
            request: req,
            maxResponseBytes: 64 * 1024
        )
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
