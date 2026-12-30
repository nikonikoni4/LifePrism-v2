import CryptoKit
import Foundation
import LifePrismShared
import SyncContext

public struct S3SignedRequest: Sendable, Equatable {
    public let url: URL
    public let method: String
    public let headers: [String: String]
    public let payloadSha256: String
    public let authorizationHeader: String
    public let signedHeadersList: String
    public let canonicalRequest: String
}

/// Pure deterministic AWS Signature Version 4 signer matching botocore `s3v4` byte-for-byte.
public enum S3SigV4Signer {
    private static let hexUpper: [UInt8] = Array("0123456789ABCDEF".utf8)

    /// RFC 3986 unreserved byte encoding matching AWS SigV4 / botocore (`A-Z a-z 0-9 - _ . ~`).
    /// When `encodeSlash` is false, `'/'` is preserved as-is (S3 URI path encoding).
    public static func uriEncode(_ input: String, encodeSlash: Bool) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(input.utf8.count * 2)
        for byte in input.utf8 {
            let isUnreserved = (byte >= 65 && byte <= 90)   // A-Z
                || (byte >= 97 && byte <= 122)              // a-z
                || (byte >= 48 && byte <= 57)               // 0-9
                || byte == 45 || byte == 95 || byte == 46 || byte == 126 // - _ . ~
            if isUnreserved || (!encodeSlash && byte == 47) {
                out.append(byte)
            } else {
                out.append(37) // '%'
                out.append(hexUpper[Int(byte >> 4)])
                out.append(hexUpper[Int(byte & 0x0F)])
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    public static func formatAmzDate(_ date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d%02d%02dT%02d%02d%02dZ",
            c.year ?? 1970, c.month ?? 1, c.day ?? 1,
            c.hour ?? 0, c.minute ?? 0, c.second ?? 0
        )
    }

    public static func canonicalHeaderValue(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var out = ""
        var inSpace = false
        for ch in trimmed {
            if ch == " " || ch == "\t" {
                if !inSpace {
                    out.append(" ")
                    inSpace = true
                }
            } else {
                out.append(ch)
                inSpace = false
            }
        }
        return out
    }

    /// Sign a pre-encoded raw path and raw query string (used directly by both `S3Client` and SigV4 golden tests).
    public static func signRawRequest(
        method: String,
        config: S3Config,
        credentials: S3Credentials,
        encodedPath: String,
        encodedQuery: String,
        extraHeaders: [String: String] = [:],
        body: Data = Data(),
        amzDate: String
    ) throws -> S3SignedRequest {
        guard amzDate.count == 16, amzDate.hasSuffix("Z") else {
            throw SyncCoreError.validation(code: "INVALID_AMZ_DATE", detail: "Expected YYYYMMDDTHHMMSSZ")
        }
        let dateStamp = String(amzDate.prefix(8))
        let payloadHash = sha256Hex(body)
        let hostHeader = config.hostHeaderValue

        // Canonical query string: split raw query pairs, ensure every parameter has '=' (e.g. `uploads` -> `uploads=`),
        // sort by (encodedName, encodedValue) in exact ASCII/UTF-8 byte order.
        let canonicalQuery: String
        if encodedQuery.isEmpty {
            canonicalQuery = ""
        } else {
            var pairs: [(String, String)] = []
            for rawPair in encodedQuery.split(separator: "&", omittingEmptySubsequences: false) {
                if let eqIdx = rawPair.firstIndex(of: "=") {
                    let k = String(rawPair[..<eqIdx])
                    let v = String(rawPair[rawPair.index(after: eqIdx)...])
                    pairs.append((k, v))
                } else {
                    pairs.append((String(rawPair), ""))
                }
            }
            pairs.sort { lhs, rhs in
                if lhs.0 != rhs.0 { return utf8LessThan(lhs.0, rhs.0) }
                return utf8LessThan(lhs.1, rhs.1)
            }
            canonicalQuery = pairs.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
        }

        // Normalize all headers to lowercase keys for signing.
        var headerMap: [String: String] = [:]
        for (k, v) in extraHeaders {
            headerMap[k.lowercased()] = canonicalHeaderValue(v)
        }
        headerMap["host"] = hostHeader
        headerMap["x-amz-content-sha256"] = payloadHash
        headerMap["x-amz-date"] = amzDate

        let sortedHeaderKeys = headerMap.keys.sorted { utf8LessThan($0, $1) }
        let canonicalHeaders = sortedHeaderKeys.map { "\($0):\(headerMap[$0]!)\n" }.joined()
        let signedHeaders = sortedHeaderKeys.joined(separator: ";")

        // S3 does NOT normalize or double-encode the path; sign the exact path sent over the wire.
        let canonicalUri = encodedPath.isEmpty ? "/" : encodedPath
        let canonicalRequest = [
            method.uppercased(),
            canonicalUri,
            canonicalQuery,
            canonicalHeaders,
            signedHeaders,
            payloadHash,
        ].joined(separator: "\n")

        let credentialScope = "\(dateStamp)/\(config.region)/s3/aws4_request"
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            credentialScope,
            sha256Hex(Data(canonicalRequest.utf8)),
        ].joined(separator: "\n")

        let kDate = hmacSha256(key: Data(("AWS4" + credentials.secretAccessKey).utf8), msg: Data(dateStamp.utf8))
        let kRegion = hmacSha256(key: kDate, msg: Data(config.region.utf8))
        let kService = hmacSha256(key: kRegion, msg: Data("s3".utf8))
        let kSigning = hmacSha256(key: kService, msg: Data("aws4_request".utf8))
        let signature = bytesToLowerHex(hmacSha256(key: kSigning, msg: Data(stringToSign.utf8)))

        let authHeader =
            "AWS4-HMAC-SHA256 Credential=\(credentials.accessKeyId)/\(credentialScope), "
            + "SignedHeaders=\(signedHeaders), Signature=\(signature)"

        let urlStr = encodedQuery.isEmpty
            ? "\(config.scheme)://\(hostHeader)\(canonicalUri)"
            : "\(config.scheme)://\(hostHeader)\(canonicalUri)?\(encodedQuery)"
        guard let finalUrl = URL(string: urlStr) else {
            throw SyncCoreError.validation(code: "INVALID_S3_URL", detail: "Failed to build S3 URL")
        }

        var wireHeaders: [String: String] = extraHeaders
        wireHeaders["Host"] = hostHeader
        wireHeaders["X-Amz-Date"] = amzDate
        wireHeaders["X-Amz-Content-SHA256"] = payloadHash
        wireHeaders["Authorization"] = authHeader

        return S3SignedRequest(
            url: finalUrl,
            method: method.uppercased(),
            headers: wireHeaders,
            payloadSha256: payloadHash,
            authorizationHeader: authHeader,
            signedHeadersList: signedHeaders,
            canonicalRequest: canonicalRequest
        )
    }

    /// Build single-encoded path & query from unencoded S3 object key and query items, then sign.
    public static func buildAndSign(
        method: String,
        config: S3Config,
        credentials: S3Credentials,
        fullKey: String?,
        queryItems: [(String, String?)] = [],
        extraHeaders: [String: String] = [:],
        body: Data = Data(),
        date: Date = Date()
    ) throws -> S3SignedRequest {
        let encodedPath: String
        if config.addressingStyle == .path {
            if let k = fullKey, !k.isEmpty {
                encodedPath = "/\(uriEncode(config.bucket, encodeSlash: true))/\(uriEncode(k, encodeSlash: false))"
            } else {
                encodedPath = "/\(uriEncode(config.bucket, encodeSlash: true))"
            }
        } else {
            if let k = fullKey, !k.isEmpty {
                encodedPath = "/\(uriEncode(k, encodeSlash: false))"
            } else {
                encodedPath = "/"
            }
        }

        let encodedQuery = queryItems.map { name, value in
            let ek = uriEncode(name, encodeSlash: true)
            if let v = value {
                return "\(ek)=\(uriEncode(v, encodeSlash: true))"
            }
            return "\(ek)="
        }.joined(separator: "&")

        return try signRawRequest(
            method: method,
            config: config,
            credentials: credentials,
            encodedPath: encodedPath,
            encodedQuery: encodedQuery,
            extraHeaders: extraHeaders,
            body: body,
            amzDate: formatAmzDate(date)
        )
    }

    private static func hmacSha256(key: Data, msg: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: key)))
    }
}
