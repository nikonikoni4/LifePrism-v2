import CryptoKit
import Foundation
import LifePrismShared
import Security
import SyncContext

// MARK: - Minimal Read-Only X.509 Leaf DER Parser (Explicit Validity Dates & SAN DNS/IP Check)

/// Parses X.509v3 leaf certificate DER strictly to enforce validity dates and SAN host/IP matching
/// independent of platform-specific SecTrust self-anchored expiry quirks.
public enum X509LeafCertVerifier {
    public struct LeafMetadata: Sendable, Equatable {
        public let notBefore: Date
        public let notAfter: Date
        public let sanDnsNames: [String]
        public let sanIpAddresses: [String]
    }

    public static func verifyPinnedLeaf(
        der: Data,
        expectedHost: String,
        expectedSha256Pin: String,
        now: Date = Date()
    ) throws {
        guard !der.isEmpty else {
            throw SyncCoreError.network(statusCode: nil, code: "S3_TLS_PIN_MISMATCH", detail: "Empty leaf certificate DER")
        }
        let actualPin = sha256Hex(der)
        guard constantTimeUTF8Equal(actualPin, expectedSha256Pin) else {
            throw SyncCoreError.network(statusCode: nil, code: "S3_TLS_PIN_MISMATCH", detail: "S3 TLS pin mismatch")
        }
        let meta = try parseLeafMetadata(der: der)
        guard now >= meta.notBefore else {
            throw SyncCoreError.network(statusCode: nil, code: "S3_TLS_CERT_NOT_YET_VALID", detail: "S3 TLS cert not yet valid")
        }
        guard now < meta.notAfter else {
            throw SyncCoreError.network(statusCode: nil, code: "S3_TLS_CERT_EXPIRED", detail: "S3 TLS cert expired")
        }
        guard matchesHost(meta: meta, expectedHost: expectedHost) else {
            throw SyncCoreError.network(statusCode: nil, code: "S3_TLS_HOSTNAME_MISMATCH", detail: "S3 TLS SAN host mismatch")
        }
    }

    public static func matchesHost(meta: LeafMetadata, expectedHost: String) -> Bool {
        let host = expectedHost.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()
        if meta.sanIpAddresses.contains(where: { $0.lowercased() == host }) {
            return true
        }
        for dns in meta.sanDnsNames {
            if matchDnsWildcard(pattern: dns, host: host) {
                return true
            }
        }
        return false
    }

    private static func matchDnsWildcard(pattern: String, host: String) -> Bool {
        let pat = pattern.lowercased().hasSuffix(".") ? String(pattern.lowercased().dropLast()) : pattern.lowercased()
        let tgt = host.lowercased().hasSuffix(".") ? String(host.lowercased().dropLast()) : host.lowercased()
        if !pat.contains("*") { return pat == tgt }
        guard pat.hasPrefix("*."), pat.filter({ $0 == "*" }).count == 1 else { return false }
        let suffix = String(pat.dropFirst(1))
        guard suffix.filter({ $0 == "." }).count >= 2, tgt.hasSuffix(suffix) else { return false }
        let leftmost = tgt.dropLast(suffix.count)
        return !leftmost.isEmpty && !leftmost.contains(".")
    }

    public static func parseLeafMetadata(der: Data) throws -> LeafMetadata {
        let bytes = Array(der)
        var cursor = DERReader(bytes: bytes)
        let certSeq = try cursor.readTLV(expectedTag: 0x30)
        var certReader = DERReader(bytes: certSeq)
        let tbsBytes = try certReader.readTLV(expectedTag: 0x30)
        var tbs = DERReader(bytes: tbsBytes)

        // Optional [0] EXPLICIT version
        if tbs.peekTag() == 0xA0 {
            _ = try tbs.readTLV(expectedTag: 0xA0)
        }
        _ = try tbs.readTLV(expectedTag: 0x02) // serialNumber
        _ = try tbs.readTLV(expectedTag: 0x30) // signature AlgorithmIdentifier
        _ = try tbs.readTLV(expectedTag: 0x30) // issuer Name

        // Validity SEQUENCE { notBefore, notAfter }
        let validityBytes = try tbs.readTLV(expectedTag: 0x30)
        var valReader = DERReader(bytes: validityBytes)
        let notBefore = try valReader.readASN1Time()
        let notAfter = try valReader.readASN1Time()

        _ = try tbs.readTLV(expectedTag: 0x30) // subject Name
        _ = try tbs.readTLV(expectedTag: 0x30) // subjectPublicKeyInfo

        var dnsNames: [String] = []
        var ipAddrs: [String] = []
        // Scan remaining optional fields for [3] EXPLICIT extensions
        while !tbs.isAtEnd {
            let (tag, content) = try tbs.readAnyTLV()
            if tag == 0xA3 {
                var extWrap = DERReader(bytes: content)
                let extsSeq = try extWrap.readTLV(expectedTag: 0x30)
                var exts = DERReader(bytes: extsSeq)
                while !exts.isAtEnd {
                    let extBytes = try exts.readTLV(expectedTag: 0x30)
                    var ext = DERReader(bytes: extBytes)
                    let oid = try ext.readTLV(expectedTag: 0x06)
                    // OID 2.5.29.17 (subjectAltName) == 55 1D 11
                    if oid == [0x55, 0x1D, 0x11] {
                        if ext.peekTag() == 0x01 {
                            _ = try ext.readTLV(expectedTag: 0x01) // optional critical BOOLEAN
                        }
                        let octets = try ext.readTLV(expectedTag: 0x04)
                        var sanWrap = DERReader(bytes: octets)
                        let sanSeq = try sanWrap.readTLV(expectedTag: 0x30)
                        var sanReader = DERReader(bytes: sanSeq)
                        while !sanReader.isAtEnd {
                            let (gTag, gVal) = try sanReader.readAnyTLV()
                            if gTag == 0x82 { // dNSName [2] IMPLICIT IA5String
                                if let s = String(bytes: gVal, encoding: .ascii) {
                                    dnsNames.append(s)
                                }
                            } else if gTag == 0x87 { // iPAddress [7] IMPLICIT OCTET STRING
                                if gVal.count == 4 {
                                    ipAddrs.append("\(gVal[0]).\(gVal[1]).\(gVal[2]).\(gVal[3])")
                                } else if gVal.count == 16 {
                                    ipAddrs.append(formatIPv6(gVal))
                                }
                            }
                        }
                    }
                }
            }
        }
        return LeafMetadata(notBefore: notBefore, notAfter: notAfter, sanDnsNames: dnsNames, sanIpAddresses: ipAddrs)
    }

    private static func formatIPv6(_ bytes: [UInt8]) -> String {
        if bytes == [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1] { return "::1" }
        var groups: [String] = []
        for i in stride(from: 0, to: 16, by: 2) {
            let v = (UInt16(bytes[i]) << 8) | UInt16(bytes[i + 1])
            groups.append(String(v, radix: 16))
        }
        return groups.joined(separator: ":")
    }
}

private struct DERReader {
    let bytes: [UInt8]
    var idx: Int = 0

    var isAtEnd: Bool { idx >= bytes.count }
    func peekTag() -> UInt8? { idx < bytes.count ? bytes[idx] : nil }

    mutating func readTLV(expectedTag: UInt8) throws -> [UInt8] {
        let (tag, value) = try readAnyTLV()
        guard tag == expectedTag else {
            throw SyncCoreError.network(statusCode: nil, code: "S3_TLS_CERT_INVALID", detail: "Unexpected ASN.1 tag")
        }
        return value
    }

    mutating func readAnyTLV() throws -> (UInt8, [UInt8]) {
        guard idx < bytes.count else {
            throw SyncCoreError.network(statusCode: nil, code: "S3_TLS_CERT_INVALID", detail: "Truncated ASN.1 DER")
        }
        let tag = bytes[idx]
        idx += 1
        guard idx < bytes.count else {
            throw SyncCoreError.network(statusCode: nil, code: "S3_TLS_CERT_INVALID", detail: "Truncated ASN.1 length")
        }
        let lenByte = bytes[idx]
        idx += 1
        let length: Int
        if lenByte < 0x80 {
            length = Int(lenByte)
        } else {
            let countBytes = Int(lenByte & 0x7F)
            guard countBytes > 0 && countBytes <= 4 && idx + countBytes <= bytes.count else {
                throw SyncCoreError.network(statusCode: nil, code: "S3_TLS_CERT_INVALID", detail: "Invalid ASN.1 length")
            }
            var acc = 0
            for _ in 0..<countBytes {
                acc = (acc << 8) | Int(bytes[idx])
                idx += 1
            }
            length = acc
        }
        guard idx + length <= bytes.count else {
            throw SyncCoreError.network(statusCode: nil, code: "S3_TLS_CERT_INVALID", detail: "ASN.1 value exceeds bounds")
        }
        let slice = Array(bytes[idx..<(idx + length)])
        idx += length
        return (tag, slice)
    }

    mutating func readASN1Time() throws -> Date {
        let (tag, val) = try readAnyTLV()
        guard let str = String(bytes: val, encoding: .ascii), str.hasSuffix("Z") else {
            throw SyncCoreError.network(statusCode: nil, code: "S3_TLS_CERT_INVALID", detail: "Invalid ASN.1 time")
        }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        if tag == 0x17 { // UTCTime YYMMDDHHMMSSZ
            fmt.dateFormat = "yyMMddHHmmss'Z'"
            if let d = fmt.date(from: str) { return d }
        } else if tag == 0x18 { // GeneralizedTime YYYYMMDDHHMMSSZ
            fmt.dateFormat = "yyyyMMddHHmmss'Z'"
            if let d = fmt.date(from: str) { return d }
        }
        throw SyncCoreError.network(statusCode: nil, code: "S3_TLS_CERT_INVALID", detail: "Unparseable ASN.1 timestamp")
    }
}

// MARK: - Dedicated S3 TLS + Stream-Capped URLSession Delegate (Separate from LAN PinnedTlsSession!)

private final class S3TlsSessionDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let config: S3Config
    private let customCaCerts: [SecCertificate]
    private let nowProvider: @Sendable () -> Date

    private final class TaskEntry {
        let isHead: Bool
        let isControlRequest: Bool
        let expectedRangeStatus206: Bool
        let maxStreamBytes: Int64?
        let streamSink: BinaryWriterPort?
        var response: HTTPURLResponse?
        var buffer = Data()
        var totalBytes: Int64 = 0
        var overflowError: SyncCoreError?
        var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
        var cancelledByCaller = false

        // A short final range may be only a few bytes. An XML error describes
        // the request, so it uses the control limit and never enters the blob sink.
        var usesControlBody: Bool {
            isControlRequest || (response?.statusCode ?? 200) >= 300
        }

        func sizeError(for byteCount: Int64) -> SyncCoreError? {
            let limit = usesControlBody ? Int64(S3CryptoConstants.maxControlBodyBytes) : maxStreamBytes
            guard let limit, byteCount > limit else { return nil }
            return .dataIntegrity(code: "S3_RESPONSE_TOO_LARGE", detail: "S3 response body exceeds \(limit) bytes")
        }

        init(
            isHead: Bool,
            isControlRequest: Bool,
            expectedRangeStatus206: Bool,
            maxStreamBytes: Int64?,
            streamSink: BinaryWriterPort?
        ) {
            self.isHead = isHead
            self.isControlRequest = isControlRequest
            self.expectedRangeStatus206 = expectedRangeStatus206
            self.maxStreamBytes = maxStreamBytes
            self.streamSink = streamSink
        }
    }

    private let lock = NSLock()
    private var entries: [Int: TaskEntry] = [:]

    init(config: S3Config, nowProvider: @escaping @Sendable () -> Date = { Date() }) throws {
        self.config = config
        self.nowProvider = nowProvider
        if let pem = config.caCertPem {
            self.customCaCerts = try Self.parsePemCertificates(pem)
        } else {
            self.customCaCerts = []
        }
        super.init()
    }

    static func parsePemCertificates(_ pem: String) throws -> [SecCertificate] {
        var certs: [SecCertificate] = []
        let lines = pem.components(separatedBy: .newlines)
        var collecting = false
        var b64 = ""
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "-----BEGIN CERTIFICATE-----" {
                collecting = true
                b64 = ""
            } else if trimmed == "-----END CERTIFICATE-----" {
                collecting = false
                guard let der = Data(base64Encoded: b64),
                      let cert = SecCertificateCreateWithData(nil, der as CFData)
                else {
                    throw SyncCoreError.validation(code: "INVALID_S3_CONFIG", detail: "Invalid PEM certificate block")
                }
                certs.append(cert)
            } else if collecting {
                b64 += trimmed
            }
        }
        guard !certs.isEmpty else {
            throw SyncCoreError.validation(code: "INVALID_S3_CONFIG", detail: "No valid PEM certificates found")
        }
        return certs
    }

    func execute(
        session: URLSession,
        request: URLRequest,
        isControlRequest: Bool,
        expectedRangeStatus206: Bool = false,
        maxStreamBytes: Int64? = nil,
        streamSink: BinaryWriterPort? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        let task = session.dataTask(with: request)
        let entry = TaskEntry(
            isHead: request.httpMethod == "HEAD",
            isControlRequest: isControlRequest,
            expectedRangeStatus206: expectedRangeStatus206,
            maxStreamBytes: maxStreamBytes,
            streamSink: streamSink
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                entry.continuation = cont
                entries[task.taskIdentifier] = entry
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            lock.lock()
            entries[task.taskIdentifier]?.cancelledByCaller = true
            lock.unlock()
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        lock.lock()
        guard let entry = entries[dataTask.taskIdentifier] else {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        entry.response = http
        // Reject full-object HTTP 200 on Range GET immediately before buffering body bytes!
        // Non-200 error codes (412, 404, 409, 304, 5xx) pass through to classifyError untouched.
        if entry.expectedRangeStatus206 && http.statusCode == 200 {
            entry.overflowError = SyncCoreError.network(
                statusCode: 200,
                code: "S3_RANGE_UNSUPPORTED",
                detail: "Range GET expected 206, got 200; stream cancelled before buffering"
            )
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        // On HEAD and 304, Content-Length describes the selected representation
        // (RFC 9110 §8.6). Only a GET with a body transfers those bytes.
        if !entry.isHead, http.statusCode != 304,
           let error = entry.sizeError(for: response.expectedContentLength) {
            entry.overflowError = error
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard let entry = entries[dataTask.taskIdentifier] else {
            lock.unlock()
            return
        }
        entry.totalBytes += Int64(data.count)
        if let error = entry.sizeError(for: entry.totalBytes) {
            entry.overflowError = error
            lock.unlock()
            dataTask.cancel()
            return
        }
        if !entry.usesControlBody, let sink = entry.streamSink {
            lock.unlock()
            do {
                try sink.write(data)
            } catch {
                lock.lock()
                entry.overflowError = SyncCoreError.storage(detail: "Failed writing streamed S3 data")
                lock.unlock()
                dataTask.cancel()
            }
            return
        }
        entry.buffer.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let entry = entries.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let entry, let cont = entry.continuation else { return }

        if let overflow = entry.overflowError {
            cont.resume(throwing: overflow)
            return
        }
        if entry.cancelledByCaller {
            cont.resume(throwing: CancellationError())
            return
        }
        if let err = error {
            let nsErr = err as NSError
            if nsErr.domain == NSURLErrorDomain && (
                nsErr.code == NSURLErrorServerCertificateUntrusted
                || nsErr.code == NSURLErrorServerCertificateHasBadDate
                || nsErr.code == NSURLErrorServerCertificateNotYetValid
                || nsErr.code == NSURLErrorServerCertificateHasUnknownRoot
                || nsErr.code == NSURLErrorSecureConnectionFailed
                || nsErr.code == NSURLErrorCancelled
            ) {
                cont.resume(throwing: SyncCoreError.network(statusCode: nil, code: "S3_TLS_ERROR", detail: "S3 TLS verification failed"))
            } else {
                cont.resume(throwing: SyncCoreError.network(statusCode: nil, code: "S3_TRANSPORT_ERROR", detail: "S3 network error: \(nsErr.code)"))
            }
            return
        }
        guard let http = entry.response else {
            cont.resume(throwing: SyncCoreError.network(statusCode: nil, code: "S3_TRANSPORT_ERROR", detail: "Missing HTTP response"))
            return
        }
        cont.resume(returning: (entry.buffer, http))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Unconditionally block HTTP redirects; caller sees 3xx and classifies S3_REDIRECT_BLOCKED.
        completionHandler(nil)
    }

    func urlSession(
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
        let actualHost = challenge.protectionSpace.host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        guard actualHost == config.expectedRequestHost else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        let policy = SecPolicyCreateSSL(true, actualHost as CFString)
        guard SecTrustSetPolicies(trust, policy) == errSecSuccess else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        switch config.tlsMode {
        case .system:
            var cfErr: CFError?
            if SecTrustEvaluateWithError(trust, &cfErr) {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }

        case .customCa:
            guard !customCaCerts.isEmpty,
                  SecTrustSetAnchorCertificates(trust, customCaCerts as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess
            else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            var cfErr: CFError?
            if SecTrustEvaluateWithError(trust, &cfErr) {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }

        case .pinnedSha256:
            guard let expectedPin = config.pinnedCertFingerprint else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate]
            guard let leaf = chain?.first else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            let leafDer = SecCertificateCopyData(leaf) as Data
            // Explicit DER verification: SHA-256 pin + validity window + SAN DNS/IP match!
            do {
                try X509LeafCertVerifier.verifyPinnedLeaf(
                    der: leafDer,
                    expectedHost: actualHost,
                    expectedSha256Pin: expectedPin,
                    now: nowProvider()
                )
            } catch {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            // If custom CA is also specified, additionally validate the full chain against custom CA!
            if !customCaCerts.isEmpty {
                guard SecTrustSetAnchorCertificates(trust, customCaCerts as CFArray) == errSecSuccess,
                      SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess
                else {
                    completionHandler(.cancelAuthenticationChallenge, nil)
                    return
                }
                var cfErr: CFError?
                guard SecTrustEvaluateWithError(trust, &cfErr) else {
                    completionHandler(.cancelAuthenticationChallenge, nil)
                    return
                }
            }
            completionHandler(.useCredential, URLCredential(trust: trust))
        }
    }
}

// MARK: - Safe XML Parser (rejects DOCTYPE/ENTITY, truncated XML, extracts S3 Error/List/Multipart)

private final class SafeS3XMLParser: NSObject, XMLParserDelegate {
    struct ParsedError {
        let code: String
        let message: String
    }

    private var rootElement: String?
    private var elementStack: [String] = []
    private var currentText = ""

    var errorCode: String?
    var errorMessage: String?
    var uploadId: String?
    var completeEtag: String?
    var isTruncated: Bool = false
    var nextContinuationToken: String?
    var nextPartNumberMarker: Int?

    var objects: [(key: String, size: Int64, etag: String)] = []
    private var curKey = ""
    private var curSize: Int64 = 0
    private var curEtag = ""

    var parts: [S3UploadedPart] = []
    private var curPartNum = 0
    private var curPartEtag = ""
    private var curPartSize: Int64?

    static func parse(_ data: Data) throws -> SafeS3XMLParser {
        guard data.count <= S3CryptoConstants.maxControlBodyBytes else {
            throw SyncCoreError.dataIntegrity(code: "S3_RESPONSE_TOO_LARGE", detail: "XML body exceeds 4 MiB")
        }
        // Explicitly reject <!DOCTYPE / <!ENTITY before XMLParser touches bytes!
        if let probe = String(data: data, encoding: .utf8) {
            let upper = probe.uppercased()
            if upper.contains("<!DOCTYPE") || upper.contains("<!ENTITY") {
                throw SyncCoreError.dataIntegrity(code: "S3_UNSAFE_XML", detail: "XML contains forbidden DOCTYPE/ENTITY")
            }
        }
        let delegate = SafeS3XMLParser()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        guard parser.parse(), parser.parserError == nil, delegate.rootElement != nil else {
            throw SyncCoreError.network(statusCode: nil, code: "S3_MALFORMED_XML", detail: "Malformed or truncated S3 XML")
        }
        return delegate
    }

    var isErrorDocument: Bool { rootElement == "Error" }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        if rootElement == nil { rootElement = elementName }
        elementStack.append(elementName)
        currentText = ""
        if elementName == "Contents" {
            curKey = ""; curSize = 0; curEtag = ""
        } else if elementName == "Part" {
            curPartNum = 0; curPartEtag = ""; curPartSize = nil
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let parent = elementStack.count >= 2 ? elementStack[elementStack.count - 2] : ""
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if rootElement == "Error" {
            if elementName == "Code" { errorCode = trimmed }
            else if elementName == "Message" { errorMessage = trimmed }
        } else if parent == "Contents" {
            if elementName == "Key" { curKey = currentText }
            else if elementName == "Size" { curSize = Int64(trimmed) ?? 0 }
            else if elementName == "ETag" { curEtag = trimmed }
        } else if elementName == "Contents" {
            objects.append((key: curKey, size: curSize, etag: curEtag))
        } else if parent == "Part" {
            if elementName == "PartNumber" { curPartNum = Int(trimmed) ?? 0 }
            else if elementName == "ETag" { curPartEtag = trimmed }
            else if elementName == "Size" { curPartSize = Int64(trimmed) }
        } else if elementName == "Part" {
            parts.append(S3UploadedPart(partNumber: curPartNum, etag: curPartEtag, size: curPartSize))
        } else {
            if elementName == "UploadId" { uploadId = trimmed }
            else if elementName == "ETag" && rootElement == "CompleteMultipartUploadResult" { completeEtag = trimmed }
            else if elementName == "IsTruncated" { isTruncated = (trimmed.lowercased() == "true") }
            else if elementName == "NextContinuationToken" { nextContinuationToken = currentText }
            else if elementName == "NextPartNumberMarker" { nextPartNumberMarker = Int(trimmed) }
        }
        _ = elementStack.popLast()
        currentText = ""
    }
}

// MARK: - Swift S3Client (Native URLSession + SigV4 + Isolated Session Lifecycle)

public final class S3Client: ObjectStorePort, @unchecked Sendable {
    public let config: S3Config
    private let credentials: S3Credentials
    private let capabilities: S3CapabilityReport?
    private let delegate: S3TlsSessionDelegate
    private let session: URLSession
    private let dateProvider: @Sendable () -> Date

    public init(
        config: S3Config,
        credentials: S3Credentials,
        capabilities: S3CapabilityReport? = nil,
        timeoutSeconds: TimeInterval = 30.0,
        dateProvider: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        // Explicit HTTPS guard at client construction (never rely on Info.plist ATS).
        if config.scheme != "https" {
            let loopback: Set<String> = ["127.0.0.1", "localhost", "::1"]
            guard config.allowInsecureLoopbackHTTP && loopback.contains(config.host) else {
                throw SyncCoreError.validation(code: "S3_TLS_REQUIRED", detail: "Plaintext http:// S3 forbidden in production")
            }
        }
        self.config = config
        self.credentials = credentials
        self.capabilities = capabilities
        self.dateProvider = dateProvider
        self.delegate = try S3TlsSessionDelegate(config: config, nowProvider: dateProvider)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.urlCredentialStorage = nil
        cfg.timeoutIntervalForRequest = timeoutSeconds
        cfg.timeoutIntervalForResource = max(timeoutSeconds * 4, 120.0)
        cfg.httpAdditionalHeaders = ["User-Agent": "LifePrism-S3Sync/2.0"]
        self.session = URLSession(configuration: cfg, delegate: self.delegate, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func close() {
        session.invalidateAndCancel()
    }

    private func sendSigned(
        method: String,
        fullKey: String?,
        queryItems: [(String, String?)] = [],
        extraHeaders: [String: String] = [:],
        body: Data = Data(),
        isControlRequest: Bool,
        isWrite: Bool,
        expectedRangeStatus206: Bool = false,
        maxStreamBytes: Int64? = nil,
        streamSink: BinaryWriterPort? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        var hdrs = extraHeaders
        if !body.isEmpty || method == "PUT" {
            hdrs["Content-Length"] = String(body.count)
        }
        let signed = try S3SigV4Signer.buildAndSign(
            method: method,
            config: config,
            credentials: credentials,
            fullKey: fullKey,
            queryItems: queryItems,
            extraHeaders: hdrs,
            body: body,
            date: dateProvider()
        )
        // Pre-send origin & HTTPS lock.
        guard signed.url.scheme?.lowercased() == config.scheme,
              signed.url.host?.lowercased() == config.expectedRequestHost,
              (signed.url.port ?? (config.scheme == "https" ? 443 : 80)) == config.port
        else {
            throw SyncCoreError.validation(code: "S3_ORIGIN_MISMATCH", detail: "Request target violates configured S3 origin")
        }

        var req = URLRequest(url: signed.url)
        req.httpMethod = signed.method
        for (k, v) in signed.headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        if !body.isEmpty {
            req.httpBody = body
        }
        do {
            return try await delegate.execute(
                session: session,
                request: req,
                isControlRequest: isControlRequest,
                expectedRangeStatus206: expectedRangeStatus206,
                maxStreamBytes: maxStreamBytes,
                streamSink: streamSink
            )
        } catch let err as SyncCoreError {
            if isWrite && err.code == "S3_TRANSPORT_ERROR" {
                throw SyncCoreError.network(statusCode: nil, code: "S3_AMBIGUOUS_WRITE", detail: "Network failure during write; re-verify remote")
            }
            throw err
        }
    }

    private func classifyError(status: Int, body: Data, isWrite: Bool, returnNilOn404: Bool = false) throws -> Never? {
        // Priority 1: 304 NotModified handled by caller BEFORE classifyError!
        // Priority 2: Other 3xx redirects blocked.
        if (300..<400).contains(status) && status != 304 {
            throw SyncCoreError.validation(code: "S3_REDIRECT_BLOCKED", detail: "S3 HTTP \(status) redirect blocked")
        }
        // Priority 3: Parse XML <Error><Code> FIRST (handles CompleteMultipartUpload HTTP 200 XML <Error> too!).
        var s3Code: String?
        if !body.isEmpty {
            // Check XXE even on error bodies.
            if let probe = String(data: body, encoding: .utf8) {
                let upper = probe.uppercased()
                if upper.contains("<!DOCTYPE") || upper.contains("<!ENTITY") {
                    throw SyncCoreError.dataIntegrity(code: "S3_UNSAFE_XML", detail: "Error XML contains DOCTYPE/ENTITY")
                }
            }
            if let parsed = try? SafeS3XMLParser.parse(body), parsed.isErrorDocument {
                s3Code = parsed.errorCode
            }
        }
        if let code = s3Code {
            if code == "PreconditionFailed" {
                throw SyncCoreError.conflict(code: "S3_PRECONDITION_FAILED", detail: "S3 PreconditionFailed")
            }
            if code == "ConditionalRequestConflict" || code == "Conflict" {
                throw SyncCoreError.conflict(code: "S3_CONDITIONAL_CONFLICT", detail: "S3 \(code)")
            }
            if code == "NoSuchKey" || code == "NotFound" || code == "NoSuchUpload" {
                if returnNilOn404 { return nil }
                throw SyncCoreError.notFound(code: "S3_NOT_FOUND", detail: "S3 \(code)")
            }
            if code == "AccessDenied" || code == "InvalidAccessKeyId" || code == "SignatureDoesNotMatch" {
                throw SyncCoreError.validation(code: "S3_ACCESS_DENIED", detail: "S3 \(code)")
            }
        }
        // Priority 4: HTTP status fallback.
        if status == 412 {
            throw SyncCoreError.conflict(code: "S3_PRECONDITION_FAILED", detail: "S3 HTTP 412")
        }
        if status == 409 {
            throw SyncCoreError.conflict(code: "S3_CONDITIONAL_CONFLICT", detail: "S3 HTTP 409")
        }
        if status == 403 {
            throw SyncCoreError.validation(code: "S3_ACCESS_DENIED", detail: "S3 HTTP 403")
        }
        if status == 404 {
            if returnNilOn404 { return nil }
            throw SyncCoreError.notFound(code: "S3_NOT_FOUND", detail: "S3 HTTP 404")
        }
        if status == 501 || ["UnsupportedHeader", "UnsupportedOperation", "NotImplemented"].contains(s3Code ?? "") {
            throw SyncCoreError.network(statusCode: status, code: "S3_UNSUPPORTED", detail: "Unsupported S3 operation")
        }
        if status >= 500 && isWrite {
            throw SyncCoreError.network(statusCode: status, code: "S3_AMBIGUOUS_WRITE", detail: "S3 HTTP \(status) during write")
        }
        throw SyncCoreError.network(statusCode: status, code: "S3_STORAGE_ERROR", detail: "S3 HTTP \(status)")
    }

    private func stripPrefix(_ fullKey: String) -> String {
        guard !config.prefix.isEmpty else { return fullKey }
        let lead = "\(config.prefix)/"
        return fullKey.hasPrefix(lead) ? String(fullKey.dropFirst(lead.count)) : fullKey
    }

    private static func unquoteEtag(_ raw: String?) -> String {
        (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    // MARK: - 10 ObjectStorePort Primitives

    public func headObject(relKey: String) async throws -> S3HeadResult? {
        let fullKey = try config.fullKey(relKey)
        let (data, http) = try await sendSigned(method: "HEAD", fullKey: fullKey, isControlRequest: true, isWrite: false)
        if http.statusCode == 200 {
            let etag = http.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cl = Int64(http.value(forHTTPHeaderField: "Content-Length") ?? "0") ?? 0
            return S3HeadResult(etag: etag, contentLength: cl)
        }
        _ = try classifyError(status: http.statusCode, body: data, isWrite: false, returnNilOn404: true)
        return nil
    }

    public func getObject(
        relKey: String,
        ifNoneMatch: String? = nil,
        ifMatch: String? = nil,
        byteRange: (Int64, Int64)? = nil,
        maxBytes: Int64? = nil
    ) async throws -> S3GetResult? {
        let fullKey = try config.fullKey(relKey)
        var hdrs: [String: String] = [:]
        if let inm = ifNoneMatch { hdrs["If-None-Match"] = inm }
        if let im = ifMatch { hdrs["If-Match"] = im }
        var effectiveMaxBytes = maxBytes
        if let rng = byteRange {
            guard rng.0 >= 0 && rng.1 >= rng.0 else {
                throw SyncCoreError.validation(code: "INVALID_RANGE", detail: "Invalid byte range")
            }
            hdrs["Range"] = "bytes=\(rng.0)-\(rng.1)"
            let rangeLen = rng.1 - rng.0 + 1
            if let existingMax = effectiveMaxBytes {
                effectiveMaxBytes = min(existingMax, rangeLen)
            } else {
                effectiveMaxBytes = rangeLen
            }
        }
        let (data, http) = try await sendSigned(
            method: "GET",
            fullKey: fullKey,
            extraHeaders: hdrs,
            isControlRequest: false,
            isWrite: false,
            expectedRangeStatus206: byteRange != nil,
            maxStreamBytes: effectiveMaxBytes
        )

        // 304 NotModified BEFORE 3xx redirects!
        if http.statusCode == 304 && ifNoneMatch != nil {
            return S3GetResult(notModified: true)
        }
        if http.statusCode != 200 && http.statusCode != 206 {
            _ = try classifyError(status: http.statusCode, body: data, isWrite: false, returnNilOn404: true)
            return nil
        }

        let etag = http.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let contentRange = http.value(forHTTPHeaderField: "Content-Range")
        if let rng = byteRange {
            let expectedLen = Int(rng.1 - rng.0 + 1)
            guard http.statusCode == 206 else {
                throw SyncCoreError.network(statusCode: http.statusCode, code: "S3_RANGE_UNSUPPORTED", detail: "Range GET expected 206, got \(http.statusCode)")
            }
            guard let cr = contentRange, parseContentRange(cr, expectedStart: rng.0, expectedEnd: rng.1) else {
                throw SyncCoreError.network(statusCode: http.statusCode, code: "S3_RANGE_INVALID", detail: "Invalid Content-Range header")
            }
            guard data.count == expectedLen else {
                throw SyncCoreError.network(statusCode: http.statusCode, code: "S3_RANGE_INVALID", detail: "Range length mismatch")
            }
            if let im = ifMatch, Self.unquoteEtag(etag) != Self.unquoteEtag(im) {
                throw SyncCoreError.network(statusCode: http.statusCode, code: "S3_ETAG_MISMATCH", detail: "Range ETag mismatch")
            }
        }
        return S3GetResult(
            body: data,
            etag: etag,
            contentLength: Int64(data.count),
            notModified: false,
            contentRange: contentRange
        )
    }

    public func getObjectStream(
        relKey: String,
        sink: BinaryWriterPort,
        ifMatch: String? = nil,
        maxBytes: Int64? = nil
    ) async throws -> S3HeadResult? {
        let fullKey = try config.fullKey(relKey)
        var hdrs: [String: String] = [:]
        if let im = ifMatch { hdrs["If-Match"] = im }
        let countingSink = CountingWriterProxy(inner: sink)
        let (errBody, http) = try await sendSigned(
            method: "GET",
            fullKey: fullKey,
            extraHeaders: hdrs,
            isControlRequest: false,
            isWrite: false,
            maxStreamBytes: maxBytes,
            streamSink: countingSink
        )
        if http.statusCode != 200 {
            _ = try classifyError(status: http.statusCode, body: errBody, isWrite: false, returnNilOn404: true)
            return nil
        }
        let etag = http.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return S3HeadResult(etag: etag, contentLength: countingSink.bytesWritten)
    }

    // Missing native conditions: check the version before writing. A simultaneous write can still race.
    private func writeHeaders(_ key: String, create: String?, update: String? = nil,
                              multipart: Bool = false) async throws -> [String: String] {
        var headers: [String: String] = [:]
        headers["If-None-Match"] = create
        headers["If-Match"] = update
        guard let report = capabilities else { return headers }
        let canCreate = multipart ? report.multipartIfNoneMatchSupported
            : report.putIfNoneMatchSupported && report.concurrentCreateRaceSafe
        if create != nil && !canCreate {
            guard try await headObject(relKey: key) == nil else {
                throw SyncCoreError.conflict(code: "S3_PRECONDITION_FAILED", detail: "Object already exists")
            }
            if report.failedChecks.contains(multipart ? "multipart_header_unsupported" : "create_header_unsupported") {
                headers.removeValue(forKey: "If-None-Match")
            }
        }
        if let update, !report.putIfMatchSupported {
            guard let head = try await headObject(relKey: key), !head.etag.isEmpty,
                  Self.unquoteEtag(head.etag) == Self.unquoteEtag(update) else {
                throw SyncCoreError.conflict(code: "S3_PRECONDITION_FAILED", detail: "Object version changed")
            }
            if report.failedChecks.contains("update_header_unsupported") {
                headers.removeValue(forKey: "If-Match")
            }
        }
        return headers
    }

    public func putObject(
        relKey: String,
        body: Data,
        ifNoneMatch: String? = nil,
        ifMatch: String? = nil,
        contentType: String = "application/octet-stream"
    ) async throws -> S3PutResult {
        let fullKey = try config.fullKey(relKey)
        var hdrs = try await writeHeaders(relKey, create: ifNoneMatch, update: ifMatch)
        hdrs["Content-Type"] = contentType
        let (data, http) = try await sendSigned(method: "PUT", fullKey: fullKey, extraHeaders: hdrs, body: body, isControlRequest: true, isWrite: true)
        guard (200..<300).contains(http.statusCode) else {
            _ = try classifyError(status: http.statusCode, body: data, isWrite: true)
            fatalError("unreachable")
        }
        let etag = http.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return S3PutResult(etag: etag)
    }

    public func listObjects(
        prefix: String = "",
        continuationToken: String? = nil,
        maxKeys: Int = 1000
    ) async throws -> S3ListPage {
        let fullPrefix: String
        if prefix.isEmpty {
            fullPrefix = config.prefix.isEmpty ? "" : "\(config.prefix)/"
        } else {
            let trimmed = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            var joined = config.prefix.isEmpty ? trimmed : "\(config.prefix)/\(trimmed)"
            if prefix.hasSuffix("/") && !joined.hasSuffix("/") { joined += "/" }
            fullPrefix = joined
        }
        var q: [(String, String?)] = [
            ("list-type", "2"),
            ("max-keys", String(maxKeys)),
            ("prefix", fullPrefix),
        ]
        if let tok = continuationToken {
            q.append(("continuation-token", tok))
        }
        let (data, http) = try await sendSigned(method: "GET", fullKey: nil, queryItems: q, isControlRequest: true, isWrite: false)
        guard http.statusCode == 200 else {
            _ = try classifyError(status: http.statusCode, body: data, isWrite: false)
            fatalError("unreachable")
        }
        let parsed = try SafeS3XMLParser.parse(data)
        if parsed.isErrorDocument {
            _ = try classifyError(status: 200, body: data, isWrite: false)
            fatalError("unreachable")
        }
        if parsed.isTruncated {
            guard let nextTok = parsed.nextContinuationToken, !nextTok.isEmpty, nextTok != continuationToken else {
                throw SyncCoreError.network(statusCode: 200, code: "S3_PAGINATION_STALLED", detail: "ListObjectsV2 pagination stalled")
            }
        }
        let items = parsed.objects.map {
            S3ObjectSummary(relKey: stripPrefix($0.key), size: $0.size, etag: $0.etag)
        }
        return S3ListPage(
            objects: items,
            isTruncated: parsed.isTruncated,
            nextContinuationToken: parsed.isTruncated ? parsed.nextContinuationToken : nil
        )
    }

    public func deleteTransfer(relKey: String, ifMatch: String) async throws {
        guard relKey.hasPrefix("transfers/v1/"), !ifMatch.isEmpty, ifMatch != "*" else {
            throw SyncCoreError.validation(code: "INVALID_TRANSFER", detail: "临时对象无效")
        }
        let (data, http) = try await sendSigned(method: "DELETE", fullKey: try config.fullKey(relKey),
            extraHeaders: ["If-Match": ifMatch], isControlRequest: true, isWrite: true)
        guard !(200..<300).contains(http.statusCode) else { return }
        _ = try classifyError(status: http.statusCode, body: data, isWrite: true, returnNilOn404: true)
    }

    public func deleteObject(relKey: String) async throws {
        let fullKey = try config.fullKey(relKey)
        let (data, http) = try await sendSigned(method: "DELETE", fullKey: fullKey, isControlRequest: true, isWrite: true)
        if (200..<300).contains(http.statusCode) { return }
        _ = try classifyError(status: http.statusCode, body: data, isWrite: true, returnNilOn404: true)
    }

    public func createMultipartUpload(relKey: String, contentType: String = "application/octet-stream") async throws -> String {
        let fullKey = try config.fullKey(relKey)
        let (data, http) = try await sendSigned(
            method: "POST",
            fullKey: fullKey,
            queryItems: [("uploads", nil)],
            extraHeaders: ["Content-Type": contentType],
            isControlRequest: true,
            isWrite: true
        )
        guard http.statusCode == 200 else {
            _ = try classifyError(status: http.statusCode, body: data, isWrite: true)
            fatalError("unreachable")
        }
        let parsed = try SafeS3XMLParser.parse(data)
        if parsed.isErrorDocument {
            _ = try classifyError(status: 200, body: data, isWrite: true)
            fatalError("unreachable")
        }
        guard let uid = parsed.uploadId, !uid.isEmpty else {
            throw SyncCoreError.network(statusCode: 200, code: "S3_STORAGE_ERROR", detail: "Empty UploadId")
        }
        return uid
    }

    public func uploadPart(relKey: String, uploadId: String, partNumber: Int, body: Data) async throws -> S3UploadedPart {
        let fullKey = try config.fullKey(relKey)
        let (data, http) = try await sendSigned(
            method: "PUT",
            fullKey: fullKey,
            queryItems: [("partNumber", String(partNumber)), ("uploadId", uploadId)],
            body: body,
            isControlRequest: true,
            isWrite: true
        )
        guard (200..<300).contains(http.statusCode) else {
            _ = try classifyError(status: http.statusCode, body: data, isWrite: true)
            fatalError("unreachable")
        }
        let etag = http.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return S3UploadedPart(partNumber: partNumber, etag: etag, size: Int64(body.count))
    }

    public func listParts(relKey: String, uploadId: String) async throws -> [S3UploadedPart] {
        let fullKey = try config.fullKey(relKey)
        var collected: [S3UploadedPart] = []
        var marker: Int?
        for _ in 0..<1000 {
            var q: [(String, String?)] = [("uploadId", uploadId)]
            if let m = marker { q.append(("part-number-marker", String(m))) }
            let (data, http) = try await sendSigned(method: "GET", fullKey: fullKey, queryItems: q, isControlRequest: true, isWrite: false)
            guard http.statusCode == 200 else {
                _ = try classifyError(status: http.statusCode, body: data, isWrite: false)
                fatalError("unreachable")
            }
            let parsed = try SafeS3XMLParser.parse(data)
            if parsed.isErrorDocument {
                _ = try classifyError(status: 200, body: data, isWrite: false)
                fatalError("unreachable")
            }
            collected.append(contentsOf: parsed.parts)
            if !parsed.isTruncated { return collected }
            guard let nextMarker = parsed.nextPartNumberMarker, nextMarker > (marker ?? 0) else {
                throw SyncCoreError.network(statusCode: 200, code: "S3_PAGINATION_STALLED", detail: "ListParts pagination stalled")
            }
            marker = nextMarker
        }
        throw SyncCoreError.network(statusCode: 200, code: "S3_PAGINATION_STALLED", detail: "ListParts exceeded page ceiling")
    }

    public func completeMultipartUpload(
        relKey: String,
        uploadId: String,
        parts: [S3UploadedPart],
        ifNoneMatch: String? = nil
    ) async throws -> S3PutResult {
        let fullKey = try config.fullKey(relKey)
        let sorted = parts.sorted { $0.partNumber < $1.partNumber }
        let partsXml = sorted.map { p in
            "<Part><PartNumber>\(p.partNumber)</PartNumber><ETag>\(xmlEscape(p.etag))</ETag></Part>"
        }.joined()
        let xmlBody = Data("<CompleteMultipartUpload>\(partsXml)</CompleteMultipartUpload>".utf8)
        var hdrs = try await writeHeaders(relKey, create: ifNoneMatch, multipart: true)
        hdrs["Content-Type"] = "application/xml"
        let (data, http) = try await sendSigned(
            method: "POST",
            fullKey: fullKey,
            queryItems: [("uploadId", uploadId)],
            extraHeaders: hdrs,
            body: xmlBody,
            isControlRequest: true,
            isWrite: true
        )
        guard http.statusCode == 200 else {
            _ = try classifyError(status: http.statusCode, body: data, isWrite: true)
            fatalError("unreachable")
        }
        // Explicitly inspect HTTP 200 body for embedded XML <Error>!
        let parsed = try SafeS3XMLParser.parse(data)
        if parsed.isErrorDocument {
            _ = try classifyError(status: 200, body: data, isWrite: true)
            fatalError("unreachable")
        }
        return S3PutResult(etag: parsed.completeEtag ?? "")
    }

    public func abortMultipartUpload(relKey: String, uploadId: String) async throws {
        let fullKey = try config.fullKey(relKey)
        let (data, http) = try await sendSigned(
            method: "DELETE",
            fullKey: fullKey,
            queryItems: [("uploadId", uploadId)],
            isControlRequest: true,
            isWrite: true
        )
        if (200..<300).contains(http.statusCode) { return }
        _ = try classifyError(status: http.statusCode, body: data, isWrite: true, returnNilOn404: true)
    }

    // MARK: - Complete Capability Probe (incl. Concurrent Race & Multipart Conditional)

    public func probeCapabilities(probeId: String? = nil) async -> S3CapabilityReport {
        // Re-probe the provider, never the fallback checks on a previously configured client.
        if capabilities != nil {
            do {
                let raw = try S3Client(config: config, credentials: credentials, dateProvider: dateProvider)
                defer { raw.close() }
                return await raw.probeCapabilities(probeId: probeId)
            } catch {
                return Self.blockedProbe(error)
            }
        }
        let pid = probeId ?? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let base = "_probes/\(pid)"
        let keyPut = "\(base)/cond.bin"
        let keyRace = "\(base)/race.bin"
        let keyMp = "\(base)/mp.bin"
        let basic = "\(base)/basic.bin"
        var putInmOk = false
        var raceOk = false
        var putImOk = false
        var rangeImOk = false
        var mpInmOk = false
        var failed: [String] = []
        var createdKeys = [basic, keyPut]
        var uploadsToAbort: [(String, String)] = []
        var blocked = false
        func recordFailure(_ error: Error, unsupported: String) {
            let code = (error as? SyncCoreError)?.code ?? "S3_PROBE_FAILED"
            if code == "S3_UNSUPPORTED" || (unsupported == "range_unsupported" && code == "S3_RANGE_UNSUPPORTED") {
                failed.append(unsupported)
            } else {
                blocked = true
                failed.append(code)
            }
        }

        // Prove ordinary reads and writes even when the provider ignores conditional headers.
        let payload = Data("0123456789abcdef-lifeprism-probe".utf8)
        let etag: String
        do {
            let written = try await putObject(relKey: basic, body: payload)
            guard !written.etag.isEmpty,
                  let head = try await headObject(relKey: basic),
                  let got = try await getObject(relKey: basic, maxBytes: 4096),
                  got.body == payload,
                  Self.unquoteEtag(head.etag) == Self.unquoteEtag(written.etag),
                  Self.unquoteEtag(got.etag) == Self.unquoteEtag(written.etag) else {
                throw SyncCoreError.dataIntegrity(code: "S3_READBACK_MISMATCH", detail: "Probe content or version changed")
            }
            etag = head.etag
        } catch {
            try? await deleteObject(relKey: basic)
            return Self.blockedProbe(error)
        }
        do {
            guard let range = try await getObject(relKey: basic, ifMatch: etag, byteRange: (0, 15)),
                  range.body == payload.prefix(16) else {
                throw SyncCoreError.dataIntegrity(code: "S3_READBACK_MISMATCH", detail: "Unexpected range body")
            }
            rangeImOk = true
        } catch { recordFailure(error, unsupported: "range_unsupported") }

        do {
            let r1 = try await putObject(relKey: keyPut, body: payload, ifNoneMatch: "*")
            guard !r1.etag.isEmpty else {
                throw SyncCoreError.dataIntegrity(code: "S3_READBACK_MISMATCH", detail: "Missing version")
            }
            do {
                _ = try await putObject(relKey: keyPut, body: Data("dup".utf8), ifNoneMatch: "*")
                failed.append("put_if_none_match_duplicate_not_rejected")
            } catch let err as SyncCoreError where err.code == "S3_PRECONDITION_FAILED" || err.code == "S3_CONDITIONAL_CONFLICT" {
                putInmOk = true
            }
        } catch { recordFailure(error, unsupported: "create_header_unsupported") }

        // 2. Concurrent conditional create race (2 parallel tasks -> strictly 1 ok + 1 conflict)
        createdKeys.append(keyRace)
        let raceOutcomes: [String] = await withTaskGroup(of: String.self) { group in
            for idx in 1...2 {
                group.addTask {
                    do {
                        let r = try await self.putObject(relKey: keyRace, body: Data("race-\(idx)".utf8), ifNoneMatch: "*")
                        return r.etag.isEmpty ? "no_etag" : "ok"
                    } catch let err as SyncCoreError where err.code == "S3_PRECONDITION_FAILED" || err.code == "S3_CONDITIONAL_CONFLICT" {
                        return "conflict"
                    } catch {
                        return (error as? SyncCoreError)?.code ?? "S3_PROBE_FAILED"
                    }
                }
            }
            var res: [String] = []
            for await item in group { res.append(item) }
            return res.sorted()
        }
        if raceOutcomes == ["conflict", "ok"] {
            raceOk = true
        } else if raceOutcomes == ["ok", "ok"] || raceOutcomes == ["S3_UNSUPPORTED", "S3_UNSUPPORTED"] {
            failed.append("concurrent_create_unprotected")
        } else {
            blocked = true
            failed.append(raceOutcomes.first { $0.hasPrefix("S3_") } ?? "S3_PROBE_FAILED")
        }

        let wrongEtag = Self.unquoteEtag(etag) == "00000000000000000000000000000000"
            ? "\"11111111111111111111111111111111\"" : "\"00000000000000000000000000000000\""
        do {
            do {
                _ = try await putObject(relKey: basic, body: Data("wrong".utf8), ifMatch: wrongEtag)
                failed.append("put_if_match_wrong_not_rejected")
            } catch let err as SyncCoreError where err.code == "S3_PRECONDITION_FAILED" || err.code == "S3_CONDITIONAL_CONFLICT" {
                let r2 = try await putObject(relKey: basic, body: Data("valid".utf8), ifMatch: etag)
                guard !r2.etag.isEmpty else {
                    throw SyncCoreError.dataIntegrity(code: "S3_READBACK_MISMATCH", detail: "Missing update version")
                }
                putImOk = true
            }
        } catch { recordFailure(error, unsupported: "update_header_unsupported") }

        // 4. CompleteMultipartUpload If-None-Match: * create + duplicate reject (incl. HTTP 200 XML <Error>)
        var mpFeature = "multipart_unavailable"
        do {
            let u1 = try await createMultipartUpload(relKey: keyMp)
            uploadsToAbort.append((keyMp, u1))
            let p1 = try await uploadPart(relKey: keyMp, uploadId: u1, partNumber: 1, body: Data("mp-probe-1".utf8))
            mpFeature = "multipart_header_unsupported"
            let resMp = try await completeMultipartUpload(relKey: keyMp, uploadId: u1, parts: [p1], ifNoneMatch: "*")
            uploadsToAbort.removeAll { $0.1 == u1 }
            createdKeys.append(keyMp)
            if !resMp.etag.isEmpty {
                mpFeature = "multipart_unavailable"
                let u2 = try await createMultipartUpload(relKey: keyMp)
                uploadsToAbort.append((keyMp, u2))
                let p2 = try await uploadPart(relKey: keyMp, uploadId: u2, partNumber: 1, body: Data("mp-dup".utf8))
                mpFeature = "multipart_header_unsupported"
                do {
                    _ = try await completeMultipartUpload(relKey: keyMp, uploadId: u2, parts: [p2], ifNoneMatch: "*")
                    uploadsToAbort.removeAll { $0.1 == u2 }
                    failed.append("multipart_if_none_match_duplicate_not_rejected")
                } catch let err as SyncCoreError where err.code == "S3_PRECONDITION_FAILED" || err.code == "S3_CONDITIONAL_CONFLICT" {
                    mpInmOk = true
                }
            } else {
                throw SyncCoreError.dataIntegrity(code: "S3_READBACK_MISMATCH", detail: "Missing multipart version")
            }
        } catch { recordFailure(error, unsupported: mpFeature) }

        // Cleanup all probe artifacts.
        for (k, uid) in uploadsToAbort {
            try? await abortMultipartUpload(relKey: k, uploadId: uid)
        }
        for k in createdKeys {
            try? await deleteObject(relKey: k)
        }

        return S3CapabilityReport(
            writable: !blocked,
            readOnlyRestoreOnly: blocked,
            putIfNoneMatchSupported: putInmOk,
            concurrentCreateRaceSafe: raceOk,
            putIfMatchSupported: putImOk,
            rangeIfMatchSupported: rangeImOk,
            multipartIfNoneMatchSupported: mpInmOk,
            failedChecks: failed,
            detail: failed.isEmpty ? "all capability checks passed" : failed.joined(separator: "; ")
        )
    }

    private static func blockedProbe(_ error: Error) -> S3CapabilityReport {
        let code = (error as? SyncCoreError)?.code ?? "S3_PROBE_FAILED"
        return S3CapabilityReport(
            writable: false, readOnlyRestoreOnly: true, putIfNoneMatchSupported: false,
            concurrentCreateRaceSafe: false, putIfMatchSupported: false, rangeIfMatchSupported: false,
            multipartIfNoneMatchSupported: false, failedChecks: [code], detail: code
        )
    }

    private func parseContentRange(_ header: String, expectedStart: Int64, expectedEnd: Int64) -> Bool {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return false }
        let rest = trimmed.dropFirst(6)
        let parts = rest.split(separator: "/")
        guard parts.count == 2 else { return false }
        let bounds = parts[0].split(separator: "-")
        guard bounds.count == 2,
              let s = Int64(bounds[0]), let e = Int64(bounds[1]),
              s == expectedStart, e == expectedEnd
        else { return false }
        return parts[1] == "*" || Int64(parts[1]) != nil
    }

    private func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

private final class CountingWriterProxy: BinaryWriterPort {
    let inner: BinaryWriterPort
    private(set) var bytesWritten: Int64 = 0
    init(inner: BinaryWriterPort) { self.inner = inner }
    func write(_ data: Data) throws {
        try inner.write(data)
        bytesWritten += Int64(data.count)
    }
}
